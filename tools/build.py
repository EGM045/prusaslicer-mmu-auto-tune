# Builds the installable plugin bundle in plugin/ from src/: each print goal becomes one
# self-contained .lua file (modules inlined), and manifest.txt is regenerated.
"""
PrusaSlicer 3.0 print goals load no other files, so every goal file carries its own
copy of the modules behind a small local loader. Module files themselves are
not shipped, because the slicer scans every .lua file in a bundle.

    python3 -I tools/build.py              # build plugin/
    python3 -I tools/build.py --zip        # also write dist/mmu-auto-tune-<version>.zip (unzip into the plugins folder)
    python3 -I tools/build.py --install    # also copy plugin/ into PrusaSlicer's plugin folder
    python3 -I tools/build.py --install-dir PATH   # same, to a plugin folder you choose
    python3 -I tools/build.py --sign KEY   # also write a signed dist/mmu-auto-tune-<version>-signed.zip (Plugins > Install plugin bundle)
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
OUT = ROOT / "plugin"
DIST = ROOT / "dist"
MODULES = ["purge_model", "material_db", "colour_index", "temp_table", "temps", "tune"]
GOALS = {"auto_tune.lua": "mode_auto_tune.lua"}


def default_plugin_dir() -> Path:
    if sys.platform == "darwin":
        return Path.home() / "Library/Application Support/PrusaSlicer3-dev/lua"
    if sys.platform.startswith("win"):
        return Path(os.environ.get("APPDATA", Path.home())) / "PrusaSlicer3-dev/lua"
    return Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "PrusaSlicer3-dev/lua"


def find_slicer(given=None):
    for cand in (given, os.environ.get("PRUSASLICER")):
        if cand:
            return Path(cand).expanduser()
    for app in sorted(Path("/Applications").glob("PrusaSlicer*3.*.app"), reverse=True):
        exe = app / "Contents/MacOS/PrusaSlicer"
        if exe.exists():
            return exe
    found = shutil.which("prusa-slicer") or shutil.which("PrusaSlicer")
    return Path(found) if found else None


REQUIRE_CALL = re.compile(r'\brequire\("([A-Za-z_][A-Za-z0-9_]*)"\)')


def inline(code: str) -> str:
    # Point module imports at the bundle's own loader. The marketplace scanner
    # rejects any require call whose argument is not a literal, so the loader
    # must not be called require.
    return REQUIRE_CALL.sub(r'load_module("\1")', code)


def build_goal(goal_src: str) -> str:
    head, body = [], goal_src.splitlines()
    # Keep the goal's header comment first.
    while body and body[0].startswith("--"):
        head.append(body.pop(0))
    parts = head + [
        "-- Built by tools/build.py from src/: print goals load no other files, so the",
        "-- modules are inlined below. Edit src/, not this file.",
        "",
        "local __modules, __loaded = {}, {}",
        "local load_module",
    ]
    for name in MODULES:
        code = inline((SRC / f"{name}.lua").read_text().rstrip())
        parts += [f'__modules["{name}"] = function()', code, "end", ""]
    parts += [
        "load_module = function(name)",
        "    if __loaded[name] == nil then __loaded[name] = __modules[name]() end",
        "    return __loaded[name]",
        "end",
        "",
    ]
    out = "\n".join(parts + [inline(line) for line in body]) + "\n"
    if re.search(r"\brequire\s*\(", out):
        sys.exit("build: a require( call is left in the bundle; the marketplace scanner rejects it")
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--zip", action="store_true", help="write dist/mmu-auto-tune-<version>.zip")
    ap.add_argument("--install", action="store_true", help="copy the bundle into PrusaSlicer's plugin folder")
    ap.add_argument("--install-dir", help="plugin folder to install into (implies --install)")
    ap.add_argument("--sign", metavar="KEY", help="private key: also write a signed bundle zip")
    ap.add_argument("--slicer", help="PrusaSlicer 3.0 executable for signing (default: auto-detect or $PRUSASLICER)")
    a = ap.parse_args()

    manifest = json.loads((OUT / "manifest.json").read_text())
    plugin_id, version = manifest["id"], manifest["version"]

    for f in OUT.glob("*.lua"):
        f.unlink()
    for out_name, src_name in GOALS.items():
        (OUT / out_name).write_text(build_goal((SRC / src_name).read_text()))
    files = sorted(list(OUT.glob("*.lua")) + [OUT / "manifest.json"], key=lambda p: p.name)
    lines = [f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}" for p in files]
    (OUT / "manifest.txt").write_text("\n".join(lines) + "\n")
    print(f"built {plugin_id} {version}:", ", ".join(p.name for p in files))

    if a.zip:
        DIST.mkdir(exist_ok=True)
        # A folder named after the plugin id, ready to unzip into PrusaSlicer's
        # plugins folder. Plugins > Install plugin bundle needs the signed
        # zip from --sign instead.
        for old in DIST.glob("*.zip"):
            old.unlink()
        zpath = DIST / f"mmu-auto-tune-{version}.zip"
        with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED) as z:
            for p in files + [OUT / "manifest.txt"]:
                z.write(p, f"{plugin_id}/{p.name}")
        print("zip:", zpath)

    if a.sign:
        # Signed bundle for Plugins > Install plugin bundle, made with PrusaSlicer's
        # own signer. The slicer only installs it once the author's public key
        # (keys/<author>.pem) is in its authorized_authors folder.
        slicer = find_slicer(a.slicer)
        if not slicer:
            sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH or set $PRUSASLICER.")
        DIST.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / plugin_id
            shutil.copytree(OUT, work)
            r = subprocess.run([str(slicer), "plugin", "sign", "-P", str(Path(a.sign).expanduser()), plugin_id],
                               cwd=tmp, capture_output=True, text=True)
            made = Path(tmp) / f"{plugin_id}.zip"
            if r.returncode != 0 or not made.exists():
                sys.exit(f"Signing failed:\n{r.stdout}\n{r.stderr}")
            signed = DIST / f"mmu-auto-tune-{version}-signed.zip"
            shutil.copy2(made, signed)
        print("signed bundle:", signed)

    if a.install or a.install_dir:
        target = Path(a.install_dir).expanduser() if a.install_dir else default_plugin_dir()
        dest = target / plugin_id
        if dest.exists():
            shutil.rmtree(dest)
        shutil.copytree(OUT, dest)
        print("installed to", dest)


if __name__ == "__main__":
    main()
