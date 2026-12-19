"""Summarise the invariant call logs into results/invariants.json.

Usage: invariants.py <forge output file>. Run by record.sh after the recorded campaigns.
Fails unless the logged calls match forge's own count exactly. See test/invariant/HandlerBase.sol.
"""
import json
import re
import sys

RUNS, DEPTH = 256, 500

forge = open(sys.argv[1], encoding="utf-8").read()
out = {}
for name, suite in (("pool", "MiniPoolInvariant"), ("book", "MiniBookInvariant")):
    m = re.search(suite + r" invariants \(runs: (\d+), calls: (\d+), reverts: (\d+)\)", forge)
    assert m, f"{suite}: no summary line in forge's output"
    runs, calls, reverts = map(int, m.groups())

    logged = [[]]
    for line in open(f"results/invariants/{name}.log", encoding="utf-8"):
        if line.strip() == "E":
            logged.append([])
        else:
            logged[-1].append(line.strip().split(","))
    assert logged.pop() == [], f"{name}: log does not end with a finished run"
    assert len(logged) == RUNS + 1, f"{name}: expected {RUNS} runs and one replay"
    replay = logged.pop()
    new_last = [e for e in logged[-1]]
    assert replay[-len(new_last):] == new_last, f"{name}: the extra row does not replay the last run"

    per_run = [sum(e[0] == "C" for e in run) for run in logged]
    assert set(per_run) == {DEPTH} and (runs, calls) == (RUNS, sum(per_run)), f"{name}: call counts differ"

    actions = {}
    for a in sorted({e[1] for run in logged for e in run if e[0] == "C"}):
        c = [sum(e == ["C", a] for e in run) for run in logged]
        s = [sum(e == ["S", a] for e in run) for run in logged]
        # The gate of amendment A1 on exact counts; the one in HandlerBase sees inherited ones too.
        assert all(2 * y <= x for x, y in zip(c, s) if x >= 20), f"{name}: {a} skipped on over half of a run"
        actions[a] = {
            "calls": sum(c),
            "skips": sum(s),
            "worst_run_skip_pct": round(max(100 * y / x for x, y in zip(c, s) if x), 1),
        }
    out[name] = {"runs": runs, "calls": calls, "reverts": reverts, "actions": actions}
    if name == "book":
        top = [max((int(e[1]) for e in run if e[0] == "F"), default=0) for run in logged]
        out[name]["runs_reaching_32_fills"] = sum(t == 32 for t in top)
        out[name]["crossing_orders_rejected"] = sum(e[0] == "X" for run in logged for e in run)

with open("results/invariants.json", "w", encoding="utf-8", newline="\n") as f:
    json.dump(out, f, indent=1)
    f.write("\n")
