# mini-dex

The same token pair traded two ways, written from scratch in Solidity: a constant-product AMM (x·y = k) and an on-chain limit order book. The project compares them at equal capital, and tests both with fuzzing, invariants and a written self-audit.

Targets, benchmark design and security properties were [fixed before any contract code](docs/preregistration.md) (git tag `preregistration`). Misses are reported as misses.

> **Not for real use.** The code has a [self-audit](docs/security-review.md) by its author and no independent audit. It is not deployed on any network. Five Medium findings are open by design.

## Results at a glance

<!-- gen:headline -->
- **Targets:** every target from T2 to T11 passed. Three other expectations [did not hold](#what-missed).
- **Gas:** an AMM swap costs about 65k at any size. A market order on the book costs 93k with one fill, and about 35k for each extra one.
<!-- /gen:headline -->
- **Price:** with equal capital, the order book was closer to mid than the AMM, fee included, at every tested size it filled in one call. Before its fee, the AMM is better or equal at the smallest sizes. That follows from where the capital sits, not from order books being better ([why](#what-the-comparison-does-not-show)).
- **Size:** one order-book call stops after 32 fills. The AMM fills any size in one call, at a price that worsens quickly.

### Targets

<!-- gen:targets -->
| # | What | Opcode budget (net vs budget) | Gross gas | Measured (net gas) | Target | Result |
| --- | --- | --- | --- | --- | --- | --- |
| T2 | AMM swap | 65,400 (-0.1%) | 65,335 | **65,335** | ≤ 80,000 | pass |
| T3 | Market order, 1 fill | 90,200 (+3.6%) | 107,869 | **93,469** | ≤ 110,000 | pass |
| T4 | Each extra fill (least-squares slope, 1 to 32 fills) | 32,240 (+9.5%) |  | **35,288** | ≤ 40,000 | pass |
| T5 | Market order, 32 fills (the cap) |  | 1,477,213 | **1,181,771** | ≤ 1,500,000 | pass |
| T6 | Place a limit order at an empty tick | 127,100 (+0.6%) | 127,917 | **127,917** | ≤ 150,000 | pass |
| T7 | Cancel the only order at a tick | 49,600 (-0.9%) | 61,461 | **49,169** | ≤ 70,000 | pass |
| T8 | Invariant violations, pool and book |  |  | **0** in 256 runs × 500 calls each | 0 at 256 × 500 | pass |
| T9 | Fuzz failures, seed `0x2a` |  |  | **0** in 12 tests × 10,000 runs | 0 at 10,000 runs | pass |
| T10 | Coverage of `src/` |  |  | **100%** of lines (225/225), **100%** of branches (100/100) | ≥ 95%, ≥ 85% | pass |
| T11 | Unresolved Slither High/Medium ([has a blind spot](#security)) |  |  | **0** | 0 | pass |
<!-- /gen:targets -->

The budget is the gas predicted from opcode costs before the code was written. **Net** gas is what a receipt would show, and is what the targets apply to: base cost and calldata included, refunds subtracted. **Gross** gas is before refunds.

The fuzz and invariant tests use a fixed seed so that every run is repeatable. A fixed seed explores less of the input space than a new one each time, and CI runs only this seed.

<!-- gen:reference -->
T1 is a reference line, not a pass. Uniswap v2's own test suite reports 101,876 gas for a swap through its router, and the swap here costs 65,335. The two are not like for like: the v2 figure includes the router and was measured on an older gas schedule (Istanbul).
<!-- /gen:reference -->

### What missed

Three pre-registered expectations did not hold:

**Copying the AMM's curve.** A book with each price level sized to match the AMM's curve was meant to trade within 1 tick of it at every size.

<!-- gen:replica -->
13 of 14 cases are within 1 tick (the worst is 0.90). **Buying 50,000 BASE misses, at 5.02 ticks.**
<!-- /gen:replica -->

Order sizes round down to whole lots, and that purchase walks about 30,000 thin price levels, so the rounding adds up ([amendment A2](docs/preregistration-amendments.md)).

**The cost of a dust wall.** An attacker can put 32 minimum-size orders in front of the book, so that a large taker needs a second call. The estimate was that the attacker would pay about 3.7× the gas it imposes. The measurement is 3.34×, and 2.09× if the attacker batches the orders into one transaction.

**The severity of that dust wall.** The expected rating was Low. It is [Medium](docs/security-review.md#m-4-dust-wall-blocks-or-delays-large-takers).

## AMM and order book at equal capital

Each venue holds 2,000,000 QUOTE of capital, valued at a mid price of 10 QUOTE per BASE. The AMM holds 100,000 BASE and 1,000,000 QUOTE. The book spreads the same value evenly over 200 price levels on each side, within ±2% of mid, with one maker order per level.

![Cost of buying, by trade size. The AMM with its fee costs about 30 bp on small trades and over 1,000 bp at 10,000 BASE. The order book costs 1 bp on small trades and about 10 bp at 10,000 BASE, the largest tested size it fills in one call.](docs/img/slippage.svg)

**Buying BASE.** Cost is the average price against mid, in basis points. Positive is worse for the trader.

<!-- gen:slippage-buy -->
| Size (BASE) | Share of capital | AMM cost, all-in (bp) | AMM price | AMM cost, no fee (bp) | CLOB cost (bp) | CLOB price | CLOB filled in one call | AMM gas | CLOB gas |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 0.0005% | +30.2 | 10.0302 | +0.1 | +1.0 | 10.0010 | 100.0% | 65,353 | 98,850 |
| 10 | 0.005% | +31.1 | 10.0311 | +1.0 | +1.0 | 10.0010 | 100.0% | 65,365 | 98,850 |
| 100 | 0.05% | +40.1 | 10.0401 | +10.0 | +1.0 | 10.0010 | 100.0% | 65,365 | 98,862 |
| 1,000 | 0.5% | +131.4 | 10.1314 | +101.0 | +1.5 | 10.0015 | 100.0% | 65,377 | 131,434 |
| 10,000 | 5% | +1,144.5 | 11.1445 | +1,111.1 | +10.5 | 10.0105 | 100.0% | 65,377 | 752,744 |
| 20,000 | 10% | +2,537.6 | 12.5376 | +2,500.0 | partial | partial | 80.4% | 65,377 | 1,181,789 |
| 50,000 | 25% | +10,060.2 | 20.0602 | +10,000.0 | partial | partial | 32.2% | 65,377 | 1,181,799 |
<!-- /gen:slippage-buy -->

"Partial" means one call could not fill the order. The book's average price would then cover only the part that filled, so it is left out instead of being set beside the AMM's price for the full size.

<details>
<summary>Selling BASE</summary>

<!-- gen:slippage-sell -->
| Size (BASE) | Share of capital | AMM cost, all-in (bp) | AMM price | AMM cost, no fee (bp) | CLOB cost (bp) | CLOB price | CLOB filled in one call | AMM gas | CLOB gas |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 0.0005% | +30.1 | 9.9699 | +0.1 | +1.0 | 9.9990 | 100.0% | 65,335 | 98,609 |
| 10 | 0.005% | +31.0 | 9.9690 | +1.0 | +1.0 | 9.9990 | 100.0% | 65,335 | 98,609 |
| 100 | 0.05% | +39.9 | 9.9601 | +10.0 | +1.0 | 9.9990 | 100.0% | 65,347 | 98,621 |
| 1,000 | 0.5% | +128.4 | 9.8716 | +99.0 | +1.5 | 9.9985 | 100.0% | 65,347 | 130,947 |
| 10,000 | 5% | +933.9 | 9.0661 | +909.1 | +10.5 | 9.9895 | 100.0% | 65,359 | 755,069 |
| 20,000 | 10% | +1,687.5 | 8.3125 | +1,666.7 | partial | partial | 80.4% | 65,359 | 1,181,728 |
| 50,000 | 25% | +3,346.7 | 6.6533 | +3,333.3 | partial | partial | 32.2% | 65,359 | 1,181,738 |
<!-- /gen:slippage-sell -->

</details>

### Prediction P1

<!-- gen:p1 -->
- **(a)** **Hit.** At every tested size the book fills in one call, its all-in average price is closer to mid than the AMM's. Buying 1,000 BASE costs +1.5 bp on the book and +131.4 bp on the AMM. Before its fee, the AMM is better at 1 BASE (+0.1 bp against +1.0) and level at 10 (+1.0 against +1.0).
- **(b)** **Hit.** One call to the book fills only 80.4% of a 20,000 BASE order and 32.2% of a 50,000 BASE order. The AMM fills both in full.

In (b), the cap of 32 fills per call stops the order, not a lack of liquidity. Each side of the book holds about 100,505 BASE, and the rest of the order needs more calls. A narrower book with the same capital fills 50,000 BASE in one call, at +12.98 bp. The pre-registration says concentrated capital "must run dry" on large trades. That wording was imprecise, and this is the correction.
<!-- /gen:p1 -->

### What the comparison does not show

P1 was largely decided by the design. Capital packed within ±2% of mid has to beat the same capital spread over every possible price, for trades small enough to stay inside that range. This is the capital-efficiency trade-off behind Uniswap v3's concentrated liquidity. **It is not evidence that an order book is a better exchange.** The comparison leaves out:

- what makers lose to better-informed traders, and their inventory risk;
- what liquidity providers earn in fees, and lose to arbitrage;
- front-running on either venue;
- the gas makers pay to place, cancel and re-quote.

How the book is shaped matters as much as the venue. The first three books below hold the same capital:

<!-- gen:sweep -->
| Cost of buying, in bp | 1 | 10 | 100 | 1,000 | 10,000 | 20,000 | 50,000 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Book ±0.5%, equal capital | +1.0 | +1.0 | +1.0 | +1.0 | +3.0 | +5.5 | +13.0 |
| Book ±2%, equal capital (main case) | +1.0 | +1.0 | +1.0 | +1.5 | +10.5 | fills 80.4% | fills 32.2% |
| Book ±10%, equal capital | +1.0 | +1.0 | +1.0 | +5.4 | fills 32.8% | fills 16.4% | fills 6.6% |
| Book ±2%, only as deep as the AMM is within ±2% | +1.0 | +1.5 | +10.7 | fills 15.8% | fills 1.6% | fills 0.8% | fills 0.3% |
| AMM, all-in | +30.2 | +31.1 | +40.1 | +131.4 | +1,144.5 | +2,537.6 | +10,060.2 |
<!-- /gen:sweep -->

### Gas

![Gas of a market order against the number of maker orders filled. It rises in a straight line to about 1.18 million at 32 fills. An AMM swap costs about 65 thousand.](docs/img/gas_vs_fills.svg)

A generated order flow (seed 42, 2,000 operations) gives these figures for routine operations:

<!-- gen:flow -->
| Operation | Count | Gas, p50 | Gas, p95 |
| --- | --- | --- | --- |
| Place | 1,212 | 110,668 | 110,692 |
| Cancel | 397 | 56,725 | 56,870 |
| Market order | 391 | 81,521 | 81,750 |
<!-- /gen:flow -->

**This flow is weak evidence, and the market-order row is not typical trading.** Its market orders are small next to the size resting at the best price, so each one is a single partial fill, and the best prices never move. T3 to T5 measure what it costs to walk the book.

## Design

| | `MiniPool` | `MiniBook` |
|---|---|---|
| **Pricing** | x·y = k with a 0.30% fee | Limit orders, best price first, then oldest first |
| **Large trades** | Any size in one call | At most 32 maker orders per call |
| **Rounding** | Always in the pool's favour | None: lot and tick sizes make every amount exact |
| **Paying makers and LPs** | LP shares, with 1,000 locked forever | Makers are credited, then withdraw |
| **Trader protection** | Minimum output, deadline | Worst price, minimum output, deadline |

The order book finds its best price with a two-level bitmap over 65,536 ticks, which takes two storage reads. Orders at a price form a linked list, so cancelling costs the same however long the queue is. Limit orders are post-only: an order that would trade at once is rejected.

Neither contract has an owner, an admin key, a pause or an upgrade path. Tokens must have 18 decimals. Fee-on-transfer, rebasing and hook tokens are not supported, and [tests show what breaks](docs/security-review.md#info-findings).

Uniswap v2 and v3 are references for the ideas. No code was copied from them.

## Security

The [self-audit](docs/security-review.md) found no Critical or High issues. Five Medium findings are open by design:

| | Finding | What protects you |
|---|---|---|
| M-1 | The first depositor can skew the price of a tiny pool | Set minimum amounts when you deposit |
| M-2 | A tiny trade can knock a small resting order out of the book, for less gas than the maker wasted | Nothing, except resting larger orders |
| M-3 | Trades with loose limits can be front-run | Set a tight price limit |
| M-4 | 32 dust orders can block or delay a large taker | Accept partial fills and send another call |
| M-5 | One order at an extreme price can block every limit order on the other side, if placed while that side of the book is empty | Anyone can clear it, at a price far in their favour |

**Invariant tests.** Random sequences of calls check 11 properties: for example, that k never falls across swaps, that the book holds exactly what it owes, and that it is never crossed. Any revert fails the suite. So does an action that does nothing on more than half of its calls. Forge can carry call counts over from earlier runs, so the recording script also checks that limit on each run alone.

<!-- gen:invariants -->
| Suite | Action | Calls | Skipped | Skipped, worst run |
| --- | --- | --- | --- | --- |
| pool | add | 32,060 | 6.8% | 27.9% |
| pool | donate | 32,144 | 1.4% | 8.3% |
| pool | remove | 31,903 | 2.7% | 23.3% |
| pool | swap | 31,893 | 6.1% | 27.1% |
| book | cancel | 31,876 | 4.1% | 23.3% |
| book | market | 32,246 | 3.9% | 24.0% |
| book | place | 32,042 | 0.0% | 0.0% |
| book | withdraw | 31,836 | 1.4% | 16.5% |

No call reverted. In the book suite, 253 of 256 runs reached the 32-fill cap, and 63,794 crossing limit orders were sent and rejected, so neither check passes just because nothing tried to break it.
<!-- /gen:invariants -->

**Mutation checks.** 7 of 7 bugs planted in the order book are caught ([`analysis/mutants.sh`](analysis/mutants.sh)). This is an ad hoc check, not a full mutation campaign.

**Slither 0.11.6, and what T11 does not cover.** Every High and Medium finding is a false positive inside OpenZeppelin, [explained one by one](docs/security-review.md#slither-triage).

<!-- gen:slither -->
| Findings in | High | Medium | Low | Informational |
| --- | --- | --- | --- | --- |
| `src/` | 0 | 0 | 0 | 2 |
| OpenZeppelin | 1 | 9 | 0 | 31 |
<!-- /gen:slither -->

**On this code, Slither cannot see reentrancy.** OpenZeppelin makes its token transfers in inline assembly, which Slither does not treat as external calls. It missed a reentrancy bug planted as a test. A second pass, on a copy with plain transfers, does catch that bug and reports no reentrancy in the real logic. The swap itself adds 15 High `unchecked-transfer` findings to that pass: they concern the plain calls, which the real code does not use. Reentrancy is also tested directly, from every guarded function into every other.

## Reproduce

Gas depends on the compiler and the EVM version, so both are pinned:

| Setting | Value |
|---|---|
| solc | 0.8.30, optimizer on with 10,000 runs, no via-IR |
| EVM version | prague |
| Foundry | 1.11.0, with `isolate = true` (each call is measured as its own transaction) |
| OpenZeppelin, forge-std | v5.7.0, v1.18.0 |

```bash
git clone --recurse-submodules https://github.com/gahlautabhinav/mini-dex.git
cd mini-dex
forge test                          # about 5 minutes
bash analysis/record.sh             # rewrites results/ (needs slither 0.11.6)
python3 -m venv .venv && .venv/bin/pip install -r analysis/requirements.txt
.venv/bin/python analysis/make_tables.py   # rewrites the tables and figures here
```

Use the virtual environment: the figures only match with the pinned matplotlib version.

Result tables and figures are generated from [`results/`](results). CI records the results again for every pull request and every push to `main`, and fails if a number changes or a table is out of date.

**Changes since the pre-registration** are in [the amendments](docs/preregistration-amendments.md), and none changes a target:

- **A1** (`b8fcf63`): gas is read with a newer Foundry cheatcode, and invariant suites fail on any revert, which is stricter than planned.
- **A2** (`b176a6e`, wording corrected in `df3e91d`): records the curve-copying miss above.

## How this was made

Built with AI assistance. Claude helped write the code, tests and drafts, and fresh Claude sessions reviewed each phase. Abhinav Gahlaut owns the design decisions and reviews.

Licensed under [MIT](LICENSE).
