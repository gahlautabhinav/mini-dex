#!/usr/bin/env bash
# Regenerates every file in results/ (about 15 minutes). Run inside Linux or WSL.
# Needs forge and slither on PATH.
set -euo pipefail
CDPATH='' cd -- "$(dirname -- "$0")/.."
[ -f src/MiniBook.sol ] && [ -f foundry.toml ] || { echo "not the project root: $PWD" >&2; exit 1; }
export LC_ALL=C
# Windows line endings shift the line numbers that Slither reports.
if grep -rl $'\r' src test; then echo "the files above have CRLF line endings: convert them to LF" >&2; exit 1; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
rm -rf results # so that a result nothing writes any more disappears instead of going stale
mkdir results

copy() { # a throwaway copy of the project, so that nothing here is edited or slowed down by this disk
    mkdir "$1"
    cp -r src test lib analysis foundry.toml remappings.txt "$1"
    # Without this, a clone made with --recurse-submodules gives other invariant call counts: forge finds
    # more remappings in there, which changes the bytecode hash, which feeds the fuzzer.
    rm -rf "${1:?}"/lib/*/lib
}
logged() { # output file, command...: run quietly, but show everything if the command fails
    local out=$1
    shift
    "$@" >"$out" 2>&1 || { cat "$out" >&2; return 1; }
}

# Gas (T1-T7), slippage (P1), generated flow, dust wall, curve replica. The gas bench writes its file before
# it checks the targets, so a miss is recorded, shown as a miss, and still fails this script at the end.
# Anything else that fails below is a bug, not a result, and stops the script.
bench=0
MINIDEX_RECORD=1 forge test --match-path 'test/bench/*' || bench=$?

# T9. Unit and fuzz tests.
logged "$tmp/fuzz.txt" forge test --no-match-path 'test/{bench,invariant}/*'
/usr/bin/python3 - "$tmp/fuzz.txt" <<'PY'
import json, pathlib, re, sys
out = open(sys.argv[1]).read()
defined = sum(len(re.findall(r"^\s*function testFuzz", p.read_text(), re.M)) for p in pathlib.Path("test").glob("*.sol"))
tests = re.findall(r"^\[(\w+)[^\]]*\] (testFuzz\w+)\(.*?\(runs: (\d+)", out, re.M)
assert len(tests) == defined > 0, f"{defined} fuzz tests defined, {len(tests)} in forge's output"
json.dump({
    "tests": len(tests),
    "failures": sum(status != "PASS" for status, _, _ in tests),
    "min_runs": min(int(runs) for _, _, runs in tests),
    "seed": re.search(r'^seed = "(.*)"', open("foundry.toml").read(), re.M)[1],
}, open("results/fuzz.json", "w"), indent=1)
PY

# T8. Every handler call is logged as it runs, and the log must match forge's own count.
copy "$tmp/inv"
(
    cd "$tmp/inv"
    mkdir -p results/invariants
    MINIDEX_RECORD=1 logged forge.txt forge test --match-path 'test/invariant/*'
    /usr/bin/python3 analysis/invariants.py forge.txt
)
cp "$tmp/inv/results/invariants.json" results/

# T10. Invariants and benches are left out: coverage builds without the optimizer, so gas limits do
# not apply, and unit plus fuzz tests alone must reach the floors.
logged "$tmp/cov.txt" forge coverage --no-match-coverage '^(test|lib)/' --no-match-path 'test/{bench/*,invariant/*}'
grep '^| \(File\|src\|Total\)' "$tmp/cov.txt" >results/coverage.txt

# T11. Two passes, both unfiltered, so findings inside dependencies are recorded too.
#   1. The code as it is.
#   2. A copy with SafeERC20 swapped for plain ERC-20 calls. SafeERC20 makes its calls in inline
#      assembly, which Slither does not treat as external calls, so pass 1 cannot see reentrancy.
#      Pass 2 adds one unchecked-transfer finding per swapped call: an artefact of the swap.
run_slither() { # directory, output
    echo '{}' >"$tmp/empty.json"
    rm -f "$tmp/slither.json"
    # Slither exits non-zero when it finds anything; success is read from its JSON.
    (cd "$1" && slither . --config-file "$tmp/empty.json" --json "$tmp/slither.json") >"$tmp/slither.txt" 2>&1 || true
    [ -s "$tmp/slither.json" ] || { cat "$tmp/slither.txt" >&2; return 1; }
    /usr/bin/python3 - "$tmp/slither.json" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["success"], d["error"]
rows = []
for r in d["results"]["detectors"]:
    src = [e["source_mapping"] for e in r["elements"]]
    rows.append({
        "impact": r["impact"], "confidence": r["confidence"], "check": r["check"],
        "in_src": any(m["filename_relative"].startswith("src/") for m in src),
        "where": f'{src[0]["filename_relative"]}:{src[0]["lines"][0]}',
        "what": r["description"].split("\n")[0].strip()[:200],
    })
rows.sort(key=lambda r: (not r["in_src"], r["impact"], r["check"], r["where"], r["what"]))
with open(sys.argv[2], "w", newline="\n") as f:
    json.dump(rows, f, indent=1)
    f.write("\n")
PY
}
plain_calls() { sed -i 's/\.safeTransferFrom(/.transferFrom(/; s/\.safeTransfer(/.transfer(/' "$1"/src/*.sol; }
run_slither . results/slither.json
copy "$tmp/plain"
plain_calls "$tmp/plain"
run_slither "$tmp/plain" results/slither_plain_calls.json

# Controls for the two passes: what each reports about reentrancy when there is something to find.
copy "$tmp/bug" # withdraw without its guard, paying out before it clears the credit
/usr/bin/python3 - "$tmp/bug/src/MiniBook.sol" <<'PY'
import sys
s = open(sys.argv[1]).read()
for old, new in (
    ("function withdraw(IERC20 token) external nonReentrant", "function withdraw(IERC20 token) external"),
    ("        _credit[msg.sender][token] = 0;\n        token.safeTransfer(msg.sender, amount);\n",
     "        token.safeTransfer(msg.sender, amount);\n        _credit[msg.sender][token] = 0;\n"),
):
    assert s.count(old) == 1, old
    s = s.replace(old, new)
open(sys.argv[1], "w").write(s)
PY
run_slither "$tmp/bug" "$tmp/bug_as_is.json"
plain_calls "$tmp/bug"
run_slither "$tmp/bug" "$tmp/bug_plain.json"
sed -i 's/nonReentrant//' "$tmp"/plain/src/*.sol
run_slither "$tmp/plain" "$tmp/unguarded_plain.json"
/usr/bin/python3 - "$tmp" <<'PY'
import json, sys
from collections import Counter
out = {}
for name in ("bug_as_is", "bug_plain", "unguarded_plain"):
    rows = json.load(open(f"{sys.argv[1]}/{name}.json"))
    out[name] = dict(sorted(Counter(f'{r["impact"]} {r["check"]}' for r in rows if "reentrancy" in r["check"]).items()))
with open("results/slither_controls.json", "w", newline="\n") as f:
    json.dump(out, f, indent=1)
    f.write("\n")
PY

# Seven planted bugs; writes results/mutants.txt.
bash analysis/mutants.sh

exit "$bench"
