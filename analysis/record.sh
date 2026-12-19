#!/usr/bin/env bash
# Regenerates every file in results/ (about 15 minutes). Run inside Linux or WSL from the repo root.
# Needs forge and slither on PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p results

copy() { # a throwaway copy of the project, so that nothing here is edited or slowed down by this disk
    mkdir "$1"
    cp -r src test lib analysis foundry.toml remappings.txt "$1"
}

# Gas (T1-T7), slippage (P1), generated flow, dust wall.
MINIDEX_RECORD=1 forge test --match-path 'test/bench/*'

# T8. Every handler call is logged as it runs, and the log must match forge's own count.
copy "$tmp/inv"
(
    cd "$tmp/inv"
    mkdir -p results/invariants
    MINIDEX_RECORD=1 forge test --match-path 'test/invariant/*' >forge.txt
    /usr/bin/python3 analysis/invariants.py forge.txt
)
cp "$tmp/inv/results/invariants.json" results/

# T10. Invariants and benches are left out: coverage builds without the optimizer, so gas limits do
# not apply, and unit plus fuzz tests alone must reach the floors.
forge coverage --no-match-coverage '^(test|lib)/' --no-match-path 'test/{bench/*,invariant/*}' >"$tmp/cov.txt"
grep '^| \(File\|src\|Total\)' "$tmp/cov.txt" >results/coverage.txt

# T11. Two passes, both unfiltered, so findings inside dependencies are recorded too.
#   1. The code as it is.
#   2. A copy with SafeERC20 swapped for plain ERC-20 calls. SafeERC20 makes its calls in inline
#      assembly, which Slither does not treat as external calls, so pass 1 cannot see reentrancy.
#      Pass 2 adds one unchecked-transfer finding per swapped call: an artefact of the swap.
# Slither exits non-zero when it finds anything; success is read from its JSON.
run_slither() { # directory, output
    echo '{}' >"$tmp/empty.json"
    rm -f "$tmp/slither.json"
    (cd "$1" && slither . --config-file "$tmp/empty.json" --json "$tmp/slither.json" >/dev/null 2>&1) || true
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
run_slither . results/slither.json
copy "$tmp/plain"
sed -i 's/\.safeTransferFrom(/.transferFrom(/; s/\.safeTransfer(/.transfer(/' "$tmp"/plain/src/*.sol
run_slither "$tmp/plain" results/slither_plain_calls.json

# Seven planted bugs; writes results/mutants.txt.
bash analysis/mutants.sh
