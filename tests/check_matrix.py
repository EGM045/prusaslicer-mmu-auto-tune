# Offline checks for the purge matrix: the built goal must leave a slot's minimal purge to the
# project's matrix only when the matrix covers every change into that slot.
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/check_matrix.py
"""
import contextlib
import io
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
import run_modes  # noqa: E402
from matrix import Goal  # noqa: E402

KEY = "filament_minimal_purge_on_wipe_tower"
BASE = dict(run_modes.CONFIG, wiping_volumes_use_custom_matrix=False, wiping_volumes_matrix=[140.0] * 25)
for i in range(5):
    BASE["wiping_volumes_matrix"][i * 5 + i] = 0.0

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(name)


def goal(config, opts=None):
    with contextlib.redirect_stdout(io.StringIO()):
        return run_modes.run("auto_tune.lua", opts or {}, config=config)


matrix, n = Goal().matrix(BASE, {})
check("matrix is 5 x 5 with a zero diagonal", n == 5 and all(matrix[i * 6] == 0 for i in range(5)))
check("matrix: dark to light costs more than light to dark", matrix[1 * 5 + 0] > matrix[0 * 5 + 1],
      f"black->white {matrix[1 * 5 + 0]:.0f}, white->black {matrix[0 * 5 + 1]:.0f}")

off = goal(BASE)
check("no custom matrix: every slot's minimal purge is raised", len(off.get(KEY, {})) == 5, str(off.get(KEY)))

own = goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=matrix))
check("own matrix: no minimal purge is raised", not own.get(KEY), str(own.get(KEY)))
check("own matrix: temperatures and wall order still set",
      "external_perimeters_first" in own and own.get("wipe_tower_no_sparse_layers") is False)

stale = goal(dict(BASE, wiping_volumes_use_custom_matrix=True))
raised = stale.get(KEY, {})
check("leftover 140 matrix: white slot 1 raised to the worst case", raised.get(1, 0) > 140, str(raised))
check("leftover 140 matrix: black slot 2 left to the matrix", 2 not in raised, str(raised))

check("matrix of the wrong size: every slot raised",
      len(goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=[300.0] * 16)).get(KEY, {})) == 5)

plain_goal = goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=matrix))
old_saved = goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=matrix),
                 {"strength": 150, "skip": 34, "tip_step": 2, "tower": 0})
check("the goal ignores settings an older version saved in a project", old_saved == plain_goal)
NS = "wipe_tower_no_sparse_layers"
sw = goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=matrix), {"no_sparse_layers": 1})
check("No sparse layers switch: off by default, on when switched on, and nothing else changes",
      plain_goal.get(NS) is False and sw.get(NS) is True and {k: v for k, v in sw.items() if k != NS}
      == {k: v for k, v in plain_goal.items() if k != NS})
prof_on = goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=matrix, wipe_tower_no_sparse_layers=True))
check("switch off beats a profile that has it on", prof_on.get(NS) is False)
check("anything but 1 leaves it off", all(goal(BASE, {"no_sparse_layers": v}).get(NS) is False for v in (0, 2, -1, "1")))
with contextlib.redirect_stdout(io.StringIO()):
    from lupa import LuaRuntime  # noqa: E402
    lua_info = LuaRuntime(unpack_returned_tuples=True)
    lua_info.execute((run_modes.BUNDLE / "auto_tune.lua").read_text())
    prm = [dict(p.items()) for p in lua_info.globals().info.params.values()]
check("the switch is the only setting, and a whole number: the goal card can't edit any other type",
      [(p["name"], p["type"], p["default"]) for p in prm] == [("no_sparse_layers", "int", 0)], str(prm))
import matrix as mxs  # noqa: E402
check("tools read the switch saved in a project",
      mxs.goal_params({"macro_overrides": {mxs.GOAL_KEY: {"params": {"no_sparse_layers": {"label": "x", "value": 1}}}}})[1]["no_sparse_layers"] is True
      and mxs.goal_params({"macro_overrides": {mxs.GOAL_KEY: {"params": {}}}})[1]["no_sparse_layers"] is False
      and mxs.goal_params({})[1]["no_sparse_layers"] is False)
import matrix as mxm  # noqa: E402
check("tools run the goal with the goal's own fixed options",
      mxm.AUTO == {k: v for k, v in run_modes.lua_to_py(Goal().tune.AUTO).items()}, str(mxm.AUTO))
check("the goal makes the compact tower (purge lines at 100 % spacing)",
      set((plain_goal.get("wipe_tower_extra_spacing") or {}).values()) == {100}, str(plain_goal.get("wipe_tower_extra_spacing")))

weaker = goal(dict(BASE, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=matrix), {"strength": 80})
check("strength lowered: matrix still covers, nothing raised", not weaker.get(KEY), str(weaker.get(KEY)))

print(f"\n{len(failures)} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
