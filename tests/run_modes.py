# Offline test: runs the built print goal in a real Lua engine (lupa) against a fake api.config
# and prints the override table it returns.
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/run_modes.py
"""
import json
import sys
from pathlib import Path

from lupa import LuaRuntime

ROOT = Path(__file__).resolve().parent.parent
BUNDLE = ROOT / "plugin"

# Example project: five PLA slots, some on the Generic PLA Silk base preset.
CONFIG = {
    "extruder_colour": ["#EBF7FF", "#000000", "#3EC0FF", "#FF4F4F", "#FF0A00"],
    "filament_colour": ["", "", "", "", ""],
    "filament_type": ["PLA"] * 5,
    # 3.0 has no preset names in the config; the silk profile shows as a 7.5 flow cap.
    "filament_max_volumetric_speed": [7.5, 7.5, 15.0, 15.0, 7.5],
    "multimaterial_purging": 80,
    "filament_purge_multiplier": [100] * 5,
    "temperature": [225] * 5,
    "first_layer_temperature": [225, 230, 230, 230, 230],
    "perimeters": [2] * 5,
    "filament_vendor": ["Generic", "Generic", "Prusa Polymers", "Prusa Polymers", "Generic"],
}


def lua_to_py(v):
    if hasattr(v, "items"):
        d = {k: lua_to_py(x) for k, x in v.items()}
        return d
    return v


def run(mode_file, opts, config=CONFIG, label=None):
    lua = LuaRuntime(unpack_returned_tuples=True)
    g = lua.globals()
    cfg = lua.table_from({k: (lua.table_from(v) if isinstance(v, list) else v) for k, v in config.items()})
    api = lua.eval("function(cfg) return {config = {value = function(self, k) return cfg[k] end}} end")(cfg)
    g.api = api
    lua.execute((BUNDLE / mode_file).read_text())
    info = lua_to_py(g.info)
    defaults = {p["name"]: p["default"] for p in info["params"].values()}
    defaults.update(opts)
    out = g.execute(lua.table_from(defaults))
    res = lua_to_py(out)
    print(f"== {label or mode_file} {opts}")
    for k in sorted(res):
        print(f"  {k} = {res[k]}")
    return res


if __name__ == "__main__":
    r = run("auto_tune.lua", {})
    run("auto_tune.lua", {"skip": 34}, label="skip 3+4")

    t = run("auto_tune.lua", {"strength": 125}, label="strength 125")
    json.dump({"purge": r, "tune": t}, sys.stdout if "--json" in sys.argv else open("/dev/null", "w"), default=str)
