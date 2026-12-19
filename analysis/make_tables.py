"""Write every generated number and figure in the docs from results/.

    make_tables.py           rewrite the generated blocks and figures
    make_tables.py --check   change nothing; exit 1 if anything is out of date

Generated blocks sit between <!-- gen:NAME --> and <!-- /gen:NAME --> in README.md and
docs/security-review.md. Numbers quoted in prose are listed in QUOTED and checked as well.
"""
import io
import json
import re
import sys
from collections import Counter
from pathlib import Path

import matplotlib

matplotlib.use("svg")
import matplotlib.pyplot as plt  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
SIZES = (1, 10, 100, 1_000, 10_000, 20_000, 50_000)


def load(name):
    return json.loads((ROOT / "results" / f"{name}.json").read_text(encoding="utf-8"))


gas, slip, flow, wall = load("gas"), load("slippage"), load("flow"), load("dustwall")
inv, curve = load("invariants"), load("curve_replica")
slither, slither_plain, controls = load("slither"), load("slither_plain_calls"), load("slither_controls")
fuzz = load("fuzz")
mutants = (ROOT / "results/mutants.txt").read_text().splitlines()
TICK_BASE = 4 * 10**12 // (200 * (39_999 - 200)) / 1_000  # BASE per tick of the main book, as in BenchBase
MAIN = slip["clob_equalCapital_N200"]


def table(header, rows):
    lines = [header, ["---"] * len(header), *rows]
    return "\n".join("| " + " | ".join(map(str, r)) + " |" for r in lines)


def n(x):
    return f"{x:,}"


def bp(row, key="cost_bp_e4"):
    return f"{row[key] / 1e4:+,.1f}"


def pct(row):
    return f"{row['fill_fraction_bp'] / 100:.1f}%"


def full(row):
    return row["fill_fraction_bp"] == 10_000


def price(row):
    return f"{row['price_e15'] / 1e15:.4f}"


def verdict(ok):
    return "pass" if ok else "**MISS**"


# ---------------------------------------------------------------- README blocks


def coverage():
    total = next(r for r in (ROOT / "results/coverage.txt").read_text().splitlines() if "Total" in r)
    cells = re.findall(r"([\d.]+)% \((\d+/\d+)\)", total)
    return cells[0], cells[2]  # lines, branches


def unresolved():
    """High/Medium findings beyond those explained in docs/security-review.md, by exact place and count."""
    math = "lib/openzeppelin-contracts/contracts/utils/math/Math.sol"
    explained = Counter({("High", "incorrect-exp", math): 1, ("Medium", "divide-before-multiply", math): 9})
    found = Counter((r["impact"], r["check"], r["where"].rsplit(":", 1)[0]) for r in slither if r["impact"] in ("High", "Medium"))
    return sum((found - explained).values())


def target_rows():
    """(id, what, budget cell, gross cell, measured cell, target cell, passed)"""
    rows = []
    for t, what, budget, key, target in (
        ("T2", "AMM swap", 65_400, "swapExactIn", 80_000),
        ("T3", "Market order, 1 fill", 90_200, "market_k1", 110_000),
        ("T4", "Each extra fill (least-squares slope, 1 to 32 fills)", 32_240, None, 40_000),
        ("T5", "Market order, 32 fills (the cap)", None, "market_k32", 1_500_000),
        ("T6", "Place a limit order at an empty tick", 127_100, "placeLimit_emptyTick", 150_000),
        ("T7", "Cancel the only order at a tick", 49_600, "cancel_soleOrder", 70_000),
    ):
        net = gas[key]["net"] if key else gas["market_slope_net"]
        vs = f"{n(budget)} ({100 * (net / budget - 1):+.1f}%)" if budget else ""
        rows.append((t, what, vs, n(gas[key]["gross"]) if key else "", f"**{n(net)}**", "≤ " + n(target), net <= target))
    runs = {(v["runs"], v["calls"]) for v in inv.values()}
    assert len(runs) == 1
    (r, c), reverts = runs.pop(), sum(v["reverts"] for v in inv.values())
    (line, lines), (branch, branches) = coverage()
    return rows + [
        # forge fails, and nothing is recorded, if an invariant is violated; a revert counts as a violation
        ("T8", "Invariant violations, pool and book", "", "", f"**{reverts}** in {r} runs × {c // r} calls each",
         "0 at 256 × 500", reverts == 0 and (r, c // r) == (256, 500)),
        ("T9", f"Fuzz failures, seed `{fuzz['seed']}`", "", "",
         f"**{fuzz['failures']}** in {fuzz['tests']} tests × {n(fuzz['min_runs'])} runs", "0 at 10,000 runs",
         fuzz["failures"] == 0 and fuzz["min_runs"] >= 10_000),
        ("T10", "Coverage of `src/`", "", "",
         f"**{float(line):g}%** of lines ({lines}), **{float(branch):g}%** of branches ({branches})",
         "≥ 95%, ≥ 85%", float(line) >= 95 and float(branch) >= 85),
        ("T11", "Unresolved Slither High/Medium ([has a blind spot](#security))", "", "", f"**{unresolved()}**", "0",
         unresolved() == 0),
    ]


def targets():
    return table(("#", "What", "Opcode budget (net vs budget)", "Gross gas", "Measured (net gas)", "Target", "Result"),
                 [(*row[:-1], verdict(row[-1])) for row in target_rows()])


def headline():
    missed = [row[0] for row in target_rows() if not row[-1]]
    result = f"**{', '.join(missed)} missed**" if missed else "every target from T2 to T11 passed"
    return (f"- **Targets:** {result}. Three other expectations [did not hold](#what-missed).\n"
            f"- **Gas:** an AMM swap costs about {gas['swapExactIn']['net'] / 1e3:.0f}k at any size. A market order on the book "
            f"costs {gas['market_k1']['net'] / 1e3:.0f}k with one fill, and about {gas['market_slope_net'] / 1e3:.0f}k for each extra one.")


def reference():
    return (f"T1 is a reference line, not a pass. Uniswap v2's own test suite reports 101,876 gas for a swap through its "
            f"router, and the swap here costs {n(gas['swapExactIn']['net'])}. The two are not like for like: the v2 figure "
            f"includes the router and was measured on an older gas schedule (Istanbul).")


def slippage(side):
    rows = []
    for size in SIZES:
        a, c = slip["amm"][f"{side}_{size}"], MAIN[f"{side}_{size}"]
        clob = (bp(c), price(c)) if full(c) else ("partial", "partial")
        rows.append((n(size), f"{a['share_of_capital_bp_e4'] / 1e6:g}%", bp(a), price(a), bp(a, "cost_noFee_bp_e4"),
                     *clob, pct(c), n(a["gas_net"]), n(c["gas_net"])))
    return table(("Size (BASE)", "Share of capital", "AMM cost, all-in (bp)", "AMM price", "AMM cost, no fee (bp)",
                  "CLOB cost (bp)", "CLOB price", "CLOB filled in one call", "AMM gas", "CLOB gas"), rows)


def sweep():
    rows = []
    for key, label in (
        ("clob_equalCapital_N50", "Book ±0.5%, equal capital"),
        ("clob_equalCapital_N200", "Book ±2%, equal capital (main case)"),
        ("clob_equalCapital_N1000", "Book ±10%, equal capital"),
        ("clob_equalDepth2pct_N200", "Book ±2%, only as deep as the AMM is within ±2%"),
    ):
        cells = [slip[key][f"buy_{s}"] for s in SIZES]
        rows.append((label, *(bp(r) if full(r) else f"fills {pct(r)}" for r in cells)))
    rows.append(("AMM, all-in", *(bp(slip["amm"][f"buy_{s}"]) for s in SIZES)))
    return table(("Cost of buying, in bp", *map(n, SIZES)), rows)


def p1():
    amm, c20, c50 = slip["amm"], MAIN["buy_20000"], MAIN["buy_50000"]
    narrow = slip["clob_equalCapital_N50"]["buy_50000"]
    assert full(narrow) and all(full(r) for r in amm.values())
    # A miss would need this text, the headline and the README's summary rewritten by hand.
    assert slip["P1a_hit"] and slip["P1b_hit"], "P1 missed: rewrite the prose about it"
    fee = lambda q: (bp(amm[f"buy_{q}"], "cost_noFee_bp_e4"), bp(MAIN[f"buy_{q}"]))  # noqa: E731
    assert fee(1)[0] < fee(1)[1] and fee(10)[0] == fee(10)[1]  # both rounded to 0.1 bp, as shown
    return "\n".join((
        f"- **(a)** **Hit.** At every tested size the book fills in one call, its all-in average price is closer to "
        f"mid than the AMM's. Buying 1,000 BASE costs {bp(MAIN['buy_1000'])} bp on the book and {bp(amm['buy_1000'])} bp on the AMM. Before its "
        f"fee, the AMM is better at 1 BASE ({fee(1)[0]} bp against {fee(1)[1]}) and level at 10 ({fee(10)[0]} against {fee(10)[1]}).",
        f"- **(b)** **Hit.** One call to the book fills only {pct(c20)} of a 20,000 BASE order and {pct(c50)} "
        f"of a 50,000 BASE order. The AMM fills both in full.",
        "",
        f"In (b), the cap of 32 fills per call stops the order, not a lack of liquidity. Each side of the book holds about "
        f"{200 * TICK_BASE:,.0f} BASE, and the rest of the order needs more calls. A narrower book with the same capital fills 50,000 BASE "
        f"in one call, at {narrow['cost_bp_e4'] / 1e4:+.2f} bp. The pre-registration says concentrated capital \"must run "
        f"dry\" on large trades. That wording was imprecise, and this is the correction.",
    ))


def flow_table():
    def q(v, p):  # nearest rank
        return n(sorted(v)[-(-len(v) * p // 100) - 1])
    rows = [(name, n(len(flow[k])), q(flow[k], 50), q(flow[k], 95)) for name, k in (
        ("Place", "placeLimit_gas_net"), ("Cancel", "cancel_gas_net"), ("Market order", "marketOrder_gas_net"))]
    return table(("Operation", "Count", "Gas, p50", "Gas, p95"), rows)


def invariants():
    rows = [(v, a, n(d["calls"]), f"{100 * d['skips'] / d['calls']:.1f}%", f"{d['worst_run_skip_pct']:.1f}%")
            for v in ("pool", "book") for a, d in inv[v]["actions"].items()]
    b = inv["book"]
    return table(("Suite", "Action", "Calls", "Skipped", "Skipped, worst run"), rows) + (
        f"\n\nNo call reverted. In the book suite, {b['runs_reaching_32_fills']} of 256 runs reached the 32-fill cap, and "
        f"{n(b['crossing_orders_rejected'])} crossing limit orders were sent and rejected, so neither check passes just "
        f"because nothing tried to break it.")


def replica():
    miss = [k for k, v in curve.items() if not v["within_one_tick"]]
    assert miss == ["buy_50000"], miss
    worst = max(v["deviation_milliticks"] for k, v in curve.items() if k not in miss)
    return (f"{len(curve) - len(miss)} of {len(curve)} cases are within 1 tick (the worst is {worst / 1000:.2f}). "
            f"**Buying 50,000 BASE misses, at {curve[miss[0]]['deviation_milliticks'] / 1000:.2f} ticks.**")


def slither_table():
    count = Counter(("`src/`" if r["in_src"] else "OpenZeppelin", r["impact"]) for r in slither)
    levels = ("High", "Medium", "Low", "Informational")
    assert not any("reentrancy" in r["check"] for r in slither + slither_plain)
    assert controls["bug_as_is"] == {} and "Medium reentrancy-no-eth" in controls["bug_plain"], controls
    assert controls["unguarded_plain"] == {"Low reentrancy-events": 6}, controls
    return table(("Findings in", *levels), [(w, *(count[(w, lv)] for lv in levels)) for w in ("`src/`", "OpenZeppelin")])


# ---------------------------------------------------------------- self-audit blocks


def findings():
    text = (ROOT / "docs/security-review.md").read_text(encoding="utf-8")
    found = Counter(re.findall(r"^\| [MLI]-\d+ \| (\w+) \|.*?\| (Open|Fixed)", text, re.M))
    assert sum(found.values()) == len(re.findall(r"^\| [A-Z]-\d+ \|", text, re.M))
    return found


def counts():
    found = findings()
    return table(("Severity", "Open by design", "Fixed"),
                 [(lv, found[(lv, "Open")], found[(lv, "Fixed")]) for lv in ("Critical", "High", "Medium", "Low", "Info")])


def knockout():
    place, withdraw = gas["placeLimit_emptyTick"]["net"], gas["knockout_victim_withdrawEscrow"]["net"]
    rows = []
    for label, key, orders, loss in (
        ("One order per transaction, maker without credit", "knockout_take_freshCredit", 1, place + withdraw),
        ("One order per transaction, maker with credit in both tokens", "knockout_take_warmCredit", 1, place),
        ("32 makers in one transaction, without credit", "knockout_batch32_freshCredit", 32, place + withdraw),
        ("32 makers in one transaction, with credit in both tokens", "knockout_batch32_warmCredit", 32, place),
    ):
        per = gas[key]["net"] / orders
        rows.append((label, n(round(per)), n(loss), f"{per / loss:.2f}×"))
    return table(("Attack", "Attacker, per order", "Maker, per order", "Attacker / maker"), rows) + (
        f"\n\nThe maker wastes {n(place)} on the placement. A maker who had no credit also needs {n(withdraw)} to withdraw the "
        f"returned escrow. One who already had credit was going to withdraw anyway, so that is not counted.")


def ratio(case):
    return wall[case]["attacker_gas_net"] / wall[case]["taker_extra_gas_net"]


def dustwall():
    rows = []
    for label, key in (
        ("32 addresses, one transaction each", "distinct_addresses_32"),
        ("32 addresses, one batched transaction", "distinct_addresses_32_batched"),
        ("1 address, one transaction per order", "one_address"),
        ("1 address, one batched transaction", "one_address_batched"),
    ):
        w = wall[key]
        rows.append((label, n(w["attacker_gas_net"]), n(w["taker_extra_gas_net"]), f"{ratio(key):.2f}×",
                     n(w["reverted_take_gas_net"])))
    return table(("Wall built from", "Attacker", "Taker's extra gas, partial fills", "Attacker / taker",
                  "Taker's loss per reverted call"), rows)


BLOCKS = {
    "README.md": {
        "headline": headline, "targets": targets, "reference": reference, "p1": p1, "slippage-buy": lambda: slippage("buy"),
        "slippage-sell": lambda: slippage("sell"), "sweep": sweep, "flow": flow_table, "invariants": invariants,
        "replica": replica, "slither": slither_table,
    },
    "docs/security-review.md": {"counts": counts, "knockout": knockout, "dustwall": dustwall},
}

# Results repeated in prose. Each string must appear, word for word, in the file.
MANY, BATCHED = wall["distinct_addresses_32"], wall["distinct_addresses_32_batched"]
REPLICA_MISS = f"{curve['buy_50000']['deviation_milliticks'] / 1000:.2f} ticks"


FOUND = findings()
assert not any(FOUND[(lv, st)] for lv in ("Critical", "High") for st in ("Open", "Fixed")), "the README says there are none"
MEDIUM = ("no", "one", "two", "three", "four", "five", "six", "seven")[FOUND[("Medium", "Open")]]


def millions(x):
    return f"{x / 1e6:.2f}M"


QUOTED = {
    "README.md": [
        f"deployed on any network. {MEDIUM.capitalize()} Medium findings are open by design",
        f"no Critical or High issues. {MEDIUM.capitalize()} Medium findings are open by design",
        f"The measurement is {ratio('distinct_addresses_32'):.2f}×, and {ratio('distinct_addresses_32_batched'):.2f}× if",
        f"{sum(m.endswith('killed') for m in mutants)} of {len(mutants)} bugs planted",
        f"adds {sum(r['check'] == 'unchecked-transfer' for r in slither_plain)} High `unchecked-transfer` findings",
        f"costs about {slip['amm']['buy_1']['cost_bp_e4'] / 1e4:.0f} bp on small trades",
        f"book costs {MAIN['buy_1']['cost_bp_e4'] / 1e4:.0f} bp on small trades and about {MAIN['buy_10000']['cost_bp_e4'] / 1e4:.0f} bp at 10,000 BASE",
        f"about {gas['market_k32']['net'] / 1e6:.2f} million at 32 fills",
        f"An AMM swap costs about {gas['swapExactIn']['net'] / 1e3:.0f} thousand",
    ],
    "docs/security-review.md": [
        f"None of the {MEDIUM} Medium findings is fixed",
        f"the measurement is {ratio('distinct_addresses_32'):.2f}×",
        f"({millions(MANY['taker_extra_gas_net'])} against 1.09M)",
        f"({millions(MANY['attacker_gas_net'])} against 4.07M)",
        f"({millions(2 * MANY['reverted_take_gas_net'])})",
        f"({millions(BATCHED['attacker_gas_net'])})",
        f"{len(slither)} findings",
        f"{len(slither_plain)} findings",
        *(f"| {level.replace('Informational', 'Info')} | `{check}` | {k} |"
          for (level, check), k in Counter((r["impact"], r["check"]) for r in slither).items()),
    ],
    "docs/preregistration-amendments.md": [REPLICA_MISS],
}

# ---------------------------------------------------------------- figures

INK, MUTED, GRID = "#191919", "#666666", "#e4e4e4"
CLOB, AMM = "#257de0", "#f47230"


def figure(title, subtitle, xlabel, ylabel):
    plt.rcParams.update({"svg.hashsalt": "mini-dex", "font.family": "DejaVu Sans", "font.size": 10})
    fig, ax = plt.subplots(figsize=(8, 4.6), facecolor="white")  # opaque, so it reads on dark themes too
    fig.text(0.012, 0.945, title, fontsize=13, fontweight="bold", color=INK)
    fig.text(0.012, 0.895, subtitle, color=MUTED)
    ax.set_xlabel(xlabel, color=MUTED)
    ax.set_ylabel(ylabel, color=MUTED)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)
    for side in ("top", "right", "left"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    return fig, ax


def save(fig, ax):
    ax.minorticks_off()
    ax.tick_params(colors=MUTED, length=0)
    fig.subplots_adjust(left=0.1, right=0.97, top=0.85, bottom=0.13)
    out = io.BytesIO()
    fig.savefig(out, format="svg", metadata={"Date": None, "Creator": None})
    plt.close(fig)
    return out.getvalue().replace(b"\r\n", b"\n")


def slippage_figure():
    fig, ax = figure("Cost of buying, by trade size", "Equal capital, 2,000,000 QUOTE each. Basis points above mid. Log scales.",
                     "Trade size (BASE)", "Cost (bp)")
    amm = [slip["amm"][f"buy_{s}"] for s in SIZES]
    sizes = [s for s in SIZES if full(MAIN[f"buy_{s}"])]
    clob = [MAIN[f"buy_{s}"]["cost_bp_e4"] / 1e4 for s in sizes]
    style = {"lw": 2, "marker": "o", "ms": 7, "mec": "white"}
    ax.plot(SIZES, [r["cost_bp_e4"] / 1e4 for r in amm], color=AMM, **style)
    ax.plot(SIZES, [r["cost_noFee_bp_e4"] / 1e4 for r in amm], color=AMM, ls=(0, (4, 2)), **style)
    ax.plot(sizes, clob, color=CLOB, **style)
    ax.set(xscale="log", yscale="log", xlim=(0.7, 90_000), ylim=(0.06, 30_000))
    ax.set_xticks([1, 10, 100, 1_000, 10_000, 50_000], ["1", "10", "100", "1,000", "10,000", "50,000"])
    ax.set_yticks([0.1, 1, 10, 100, 1_000, 10_000], ["0.1", "1", "10", "100", "1,000", "10,000"])
    ax.text(1, 48, "AMM, with its 0.30% fee", color=INK)
    ax.text(2.2, 0.13, "AMM, before its fee", color=INK)
    ax.text(150, 0.5, "Order book", color=INK)
    ax.annotate(f"One call stops at 32 fills\n({32 * TICK_BASE:,.1f} BASE)", (sizes[-1], clob[-1]), (5_500, 0.28), color=MUTED, fontsize=9,
                arrowprops={"arrowstyle": "-", "color": MUTED, "lw": 0.8, "shrinkB": 6})
    return save(fig, ax)


def gas_figure():
    fig, ax = figure("Gas of a market order, by maker orders filled",
                     "Net gas per transaction. An AMM swap costs about the same at any size.",
                     "Maker orders filled in the call", "Gas (thousands)")
    ks = range(1, 33)
    ax.plot(ks, [gas[f"market_k{k}"]["net"] / 1e3 for k in ks], color=CLOB, lw=2, marker="o", ms=5, mec="white", mew=0.5)
    swap = gas["swapExactIn"]["net"] / 1e3
    ax.axhline(swap, color=AMM, lw=2)
    ax.set(xlim=(0, 33), ylim=(0, 1_300))
    ax.set_xticks([1, 8, 16, 24, 32])
    ax.set_yticks(range(0, 1_201, 200), [n(v) for v in range(0, 1_201, 200)])
    ax.text(14.5, 640, f"Order book: about {gas['market_slope_net'] / 1e3:.0f}k per extra fill", color=INK, ha="right")
    ax.text(32.5, swap + 24, f"AMM swap: {swap:.0f}k", color=INK, ha="right")
    return save(fig, ax)


FIGURES = {"docs/img/slippage.svg": slippage_figure, "docs/img/gas_vs_fills.svg": gas_figure}

# ---------------------------------------------------------------- main


def render(path):
    text = (ROOT / path).read_text(encoding="utf-8")
    for name, make in BLOCKS[path].items():
        pattern = re.compile(rf"(<!-- gen:{name} -->\n).*?(<!-- /gen:{name} -->)", re.S)
        text, found = pattern.subn(lambda m: f"{m[1]}{make()}\n{m[2]}", text)
        assert found == 1, f"{path}: expected one gen:{name} block, found {found}"
    return text.encode()


def main():
    check = "--check" in sys.argv[1:]
    bad = []
    for path, new in ({p: render(p) for p in BLOCKS} | {p: make() for p, make in FIGURES.items()}).items():
        file = ROOT / path
        if not check:
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(new)
        elif not file.exists() or file.read_bytes().replace(b"\r\n", b"\n") != new:
            bad.append(f"{path} is out of date: run analysis/make_tables.py")
    for path, quotes in QUOTED.items():
        text = (ROOT / path).read_text(encoding="utf-8")
        bad += [f"{path}: the prose does not quote the current result {q!r}" for q in quotes if q not in text]
    print("\n".join(bad) or "ok")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
