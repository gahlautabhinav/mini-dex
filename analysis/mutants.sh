#!/usr/bin/env bash
# Plants seven bugs in MiniBook, one at a time, and checks that the named suite fails for each.
# An ad hoc check, not a mutation campaign. Works in a temporary copy; writes results/mutants.txt.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -r src test lib foundry.toml remappings.txt "$tmp"
cd "$tmp"
cp src/MiniBook.sol original.sol
: >mutants.txt

mutant() { # name, suite, python expression mapping source s to the mutated source
    cp original.sol src/MiniBook.sol
    /usr/bin/python3 - "$3" <<'PY'
import sys
p = "src/MiniBook.sol"
s = open(p).read()
n = eval(sys.argv[1])
assert n != s, "mutation did not apply"
open(p, "w").write(n)
PY
    forge build >/dev/null 2>&1 || { echo "$1: does not compile" >&2; exit 1; }
    rm -rf cache/invariant
    if FOUNDRY_INVARIANT_RUNS=24 forge test --match-contract "$2" >/dev/null 2>&1; then
        verdict=SURVIVED
    else
        verdict=killed
    fi
    echo "$1 | $2 | $verdict" | tee -a mutants.txt
}

drop_guard() { # function name
    mutant "nonReentrant removed from $1" MiniBookTest \
        "s[:s.index('function $1(')] + s[s.index('function $1('):].replace('nonReentrant', '', 1)"
}

# Control: the unmodified code passes both suites, so a failure below is caused by the mutant.
FOUNDRY_INVARIANT_RUNS=24 forge test --match-contract 'MiniBookTest|MiniBookInvariant' >control.txt 2>&1 || {
    cat control.txt >&2
    exit 1
}

mutant "post-only checks removed" MiniBookInvariant \
    "s.replace('if (exists && tick >= bestAsk_) revert WouldCross();', '').replace('if (exists && tick <= bestBid_) revert WouldCross();', '')"
mutant "new orders join the head of the queue" MiniBookInvariant \
    "(s[:s.index('        uint32 prev = lv.tail;')] + 'uint32 nx = lv.head; if (nx == 0) { (isBid ? _bids : _asks).set(tick); lv.tail = orderId; } else { _orders[nx].prev = orderId; } lv.head = orderId;' + s[s.index('        lv.totalLots += lots;'):]).replace('Order(msg.sender, lots, 0, prev, tick, isBid)', 'Order(msg.sender, lots, nx, 0, tick, isBid)')"
for f in placeLimit cancel withdraw marketOrder; do drop_guard "$f"; done
mutant "RemainderCancelled not emitted" MiniBookTest \
    "s.replace('emit RemainderCancelled(id, maker, rest);', '')"

cp mutants.txt "$root/results/mutants.txt"
! grep -q SURVIVED mutants.txt
