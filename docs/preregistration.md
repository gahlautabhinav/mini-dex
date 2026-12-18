# Pre-registration

This file is committed **before any contract, test, generator or benchmark code exists** (git tag `preregistration`).
The targets, the benchmark design and the compiler settings below are frozen at that commit. Check with:

```
git show preregistration --stat
git log --oneline preregistration..HEAD -- docs/preregistration.md foundry.toml
```

- Misses are reported as misses. Targets are not changed after this commit.
- Any later change to a value here is a dated amendment, disclosed in the README with its commit hash.
- Every number in the README is written by a script in this repo, and CI fails if one drifts.
- This is a local study: no mainnet or testnet deployment, no real funds, no keys. The security work is a **self-audit**, not an audit.
- Uniswap v2 (GPL-3.0) and v3 (BUSL-1.1) are cited as references for figures and ideas. No code from them is copied.

## What is built

- **AMM pool:** constant product x·y = k, 0.30% fee, ERC20 LP shares, `MINIMUM_LIQUIDITY = 1000` shares locked to `0x…dEaD` on the first deposit, `swapExactIn` with `minAmountOut` and `deadline`, add/remove liquidity, rounding in the pool's favour. No admin, owner, pause or upgrade path.
- **Central limit order book (CLOB)** for the same pair:
  - Price ticks `uint16`, 1..65,535; price = tick × 0.001 QUOTE per BASE. Lot = 0.001 BASE. Quote for `lots` at `tick` = `lots × tick × 1e12` QUOTE-wei, so matching math is exact.
  - Two-level tick bitmap (256 words + 1 summary word per side), so finding the next live tick takes at most 3 word reads. The idea comes from Uniswap v3's TickBitmap; this implementation is written from scratch.
  - FIFO per tick (doubly linked, O(1) cancel), price-time priority, partial fills.
  - Limit orders are **post-only**: they revert if they would cross. Minimum order `MIN_ORDER_LOTS = 100` (0.1 BASE). A partial fill that leaves a maker remainder below the minimum cancels that remainder to the maker's credit.
  - Market orders take `worstTick`, `minOut`, `deadline`. Matching stops after **`MAX_FILLS = 32` maker orders touched**, at `worstTick`, or when filled. The taker pays only for what filled. The cap is on fills, not levels: one level can hold many orders.
  - Maker proceeds are credited inside the contract and withdrawn by the maker (pull payments). Cancel returns escrow immediately. No CLOB fee. No admin keys.
- Tokens: two 18-decimal ERC20 mocks, BASE and QUOTE. Fee-on-transfer and rebasing tokens are **unsupported**; tests demonstrate what breaks.

## Compiler and tool settings

Pinned in `foundry.toml` and printed in the README. Gas numbers depend on all of these.

| Setting | Value |
|---|---|
| solc | 0.8.30 |
| Optimizer | on, 10,000 runs, `via_ir = false` |
| EVM version | prague |
| Foundry | 1.11.0, `isolate = true` |
| Fuzz | 10,000 runs per test, `seed = 0x2a` |
| Invariant | 256 runs × 500 depth per invariant contract |
| Slither | 0.11.6 |

**Seeds.** The fixed fuzz seed and invariant settings make runs reproducible, at the cost of exploring less input space. CI runs the pinned seed, and the README says so. A local run with a random seed may be reported, with no target.

## Gas measurement

Checked on Foundry 1.11.0 before this commit, in a throwaway project:

- With `isolate = true`, each top-level call in a test runs as its own transaction. The reported gas **includes the 21,000 transaction base cost and calldata** (a 4 × uint256 no-op reported exactly the EIP-7623 calldata floor, 26,280). Storage is cold on every call.
- The reported gas is **gross**: SSTORE refunds are not subtracted (clearing a slot reported 26,401 with `gasRefunded = 4800` from `vm.lastCallGas()`).
- Uniswap's published figures are `receipt.gasUsed`, which includes base and calldata and has refunds already netted.
- So targets are judged on **receipt-equivalent gas = `gasTotalUsed − min(gasRefunded, ⌊gasTotalUsed / 5⌋)`** (EIP-3529 refund cap), read with `vm.lastCallGas()`. Gross gas is reported beside it. The EIP-7623 calldata floor is ignored: it binds only for calldata-heavy calls with little execution, far below every case here.

**Measurement cases.**
- AMM case: allowance = max (no allowance write); recipient already holds the output token; pool balances and reserves non-zero.
- CLOB case: allowance = max; taker and makers already hold non-zero balances of both tokens; order-id counter non-zero; the touched bitmap word stays non-zero (other ticks live in it), so the summary word is not written; maker credit slot fresh (the worst realistic case).

## Pre-registered targets

Gas rows are receipt-equivalent gas.

| # | Metric | Target | Source |
|---|---|---|---|
| T1 | AMM `swapExactIn`, AMM case | ≤ 101,876 | Uniswap v2-periphery `test/UniswapV2Router01.spec.ts:371`, `swapExactTokensForTokens` gas test (receipt gasUsed). See the note below |
| T2 | AMM `swapExactIn`, AMM case | ≤ 80,000 | Budget B2 = 65,400, +22% |
| T3 | CLOB `marketOrder`, 1 full fill, CLOB case | ≤ 110,000 | Budget B3 = 90,200 net, +22% |
| T4 | CLOB marginal gas per extra fill: least-squares slope over k = 1..32 fills, one order per tick at consecutive ticks, distinct makers, fresh credit slots | ≤ 40,000 | Budget B4 = 32,240 net, +24% |
| T5 | CLOB `marketOrder` at the cap (32 fills) | ≤ 1,500,000 | T3 + 31 × T4 = 110,000 + 1,240,000 = 1,350,000, +11%. Far below the block gas limit, so matching gas is bounded |
| T6 | `placeLimit` at an empty tick, CLOB case | ≤ 150,000 | Budget B6 = 127,100, +18% |
| T7 | `cancel`, sole order at its tick, CLOB case | ≤ 70,000 | Budget B7 = 49,600 net, +41% |
| T8 | Invariants | 0 violations at 256 runs × 500 depth per invariant contract | Foundry defaults, sized to finish in ~5 GB RAM |
| T9 | Fuzz | 10,000 runs per fuzz test, 0 failures, seed 0x2a | — |
| T10 | `forge coverage` on `src/` | lines ≥ 95%, branches ≥ 85% | — |
| T11 | Slither | 0 unresolved High/Medium; every Low/Info triaged in `docs/security-review.md` | — |
| P1 | Prediction, scored hit/miss | See "Prediction P1" | Worked expectation below |

**T1 is a reference line, not a separate pass.**
- T1's figure ran on the **Istanbul** gas schedule (solc 0.5.16, 999,999 optimizer runs). There, SLOAD cost 800 with no cold/warm split, and clearing a slot refunded 15,000 with a ½ cap.
- This repo runs on **Prague**, after EIP-2929 (cold SLOAD 2,100, cold account 2,600) and EIP-3529 (refund 4,800, ⅕ cap). The same work costs more today. No conversion factor is applied.
- Uniswap's path also includes a router hop, a pair call and TWAP cumulative-price writes, which this pool does not have.
- T1 is implied by T2, so the README shows T1 as the external reference next to the measured gas. T2 is the binding target.
- Also cited, not a target: v2-core `test/UniswapV2Pair.spec.ts:180`, `pair.swap` = 73,462 gas. It is push-style, with no `transferFrom`.

### Cost table (Prague: EIP-2929, EIP-2200, EIP-3529)

| Item | Gas |
|---|---|
| Transaction base | 21,000 |
| Calldata | 16 per non-zero byte, 4 per zero byte |
| Cold account (first CALL to an address) | 2,600 |
| Cold SLOAD | 2,100 (warm 100) |
| SSTORE 0 → x, cold | 2,100 + 20,000 = 22,100 |
| SSTORE x → y or x → 0, cold | 2,100 + 2,900 = 5,000; x → 0 refunds 4,800 |
| SSTORE on a slot already written in this transaction | 100 |
| LOG, 3 topics, 32 data bytes | 375 + 3 × 375 + 32 × 8 = 1,756 |
| Refund cap | ⅕ of gross gas |

Building blocks (OpenZeppelin v5 ERC20, max allowance, so no allowance write):
- `transferFrom` (cold token): 2,600 account + 2,100 allowance read + 5,000 from-balance + 5,000 to-balance + 1,756 Transfer log + ~1,000 call/ABI overhead = 17,456 → **17,500**.
- `transfer` (the other cold token): 2,600 + 5,000 + 5,000 + 1,756 + ~1,000 = 15,356 → **15,400**.
- Calldata: selector 4 × 16 = 64. `swapExactIn` has 5 words: ≈ 43 non-zero × 16 + 117 zero × 4 = 1,156, total ≈ 1,220, budgeted **1,500**. `marketOrder` **1,500**. `placeLimit` (4 words) **1,000**. `cancel` (1 word) **600**.

### Budgets

**B2, AMM `swapExactIn`:** 21,000 tx + 1,500 calldata + 5,000 reserves slot (read 2,100 + write 2,900) + 17,500 transferFrom in + 15,400 transfer out + 2,000 Swap event + 3,000 logic (checks, x·y math, transient reentrancy lock) = **65,400**. No refunds. Target 80,000 = +22%.

**B3, CLOB `marketOrder`, 1 full fill:**
- 21,000 tx + 1,500 calldata
- \+ 17,500 transferFrom (taker pays in) + 15,400 transfer (taker receives)
- \+ 7,100 bitmap (summary read 2,100 + word read 2,100 + word write 2,900)
- \+ 5,000 level slot (read + clear) + 10,000 order, 2 slots (read 4,200 + clear 5,800)
- \+ 22,100 fresh maker credit + 2,000 fill event + 3,000 logic
- = **104,600 gross**.
- Refunds: level 4,800 + 2 order slots 9,600 = 14,400. The cap is 104,600 / 5 = 20,920, so it does not bind.
- Net = 104,600 − 14,400 = **90,200**. Target 110,000 = +22%.

**B4, each extra fill** (next tick, same bitmap word, new maker): 200 bitmap (warm read 100 + write to an already-written slot 100) + 5,000 level + 10,000 order + 22,100 fresh credit + 2,000 event + 1,000 loop logic = **40,300 gross**. A fill's refunds (14,400) exceed ⅕ of its gas, so from k = 2 on the cap binds, and each extra fill nets 40,300 × (1 − ⅕) = **32,240**. Target 40,000 = +24%.

**B5:** the T5 ceiling is T3 + 31 × T4. From the budgets alone: 90,200 + 31 × 32,240 = 1,089,640.

**B6, `placeLimit` at an empty tick:**
- 21,000 tx + 1,000 calldata + 17,500 transferFrom (escrow)
- \+ 4,200 post-only check (opposite side's summary + word reads)
- \+ 5,000 own bitmap word (read + set bit) + 2,100 own summary read (bit already set, no write)
- \+ 22,100 new level slot + 44,200 order, 2 fresh slots + 5,000 order-id counter
- \+ 2,000 event + 3,000 logic
- = **127,100**. No refunds. Target 150,000 = +18%.

**B7, `cancel`, sole order at its tick:**
- 21,000 tx + 600 calldata
- \+ 10,000 order (read 4,200 + clear 5,800) + 5,000 level (read + clear)
- \+ 5,000 bitmap word (read + clear bit; the word stays non-zero, so the summary is untouched)
- \+ 15,400 escrow transfer back + 2,000 event + 3,000 logic (owner check, unlink)
- = **62,000 gross**.
- Refunds are 14,400. The cap is 62,000 / 5 = 12,400, and it binds.
- Net = 62,000 − 12,400 = **49,600**. Target 70,000 = +41%, the widest margin, because cancel's logic share is the least certain.

## Benchmark design

### Equal capital (primary)

Both venues are valued at mid **P0 = 10 QUOTE per BASE** (tick 10,000; 1 tick = 0.001 QUOTE = 1 bp at mid).

- **AMM:** 100,000 BASE + 1,000,000 QUOTE. Capital = 2,000,000 QUOTE.
- **Book:** one order of **s = 502.525 BASE** per tick on asks at ticks 10,001..10,200 and bids at ticks 9,800..9,999 (N = 200 ticks, ±2%).
  - `s` is set so that Σ asks × P0 + Σ bids' QUOTE = 2,000,000: bids hold 1,979.9 · s QUOTE and asks hold 2,000 · s, so s = 2,000,000 / 3,979.9 = 502.525, rounded down to whole lots.
  - Each maker order is a separate maker.
- **Book spread:** best bid at tick 9,999 and best ask at tick 10,001, each 1 tick (0.001 QUOTE, 1 bp) from mid. The quoted spread is 2 ticks (2 bp). The mid tick 10,000 is empty on both sides.

### Secondary views (reported, no target)

- **Book-width sweep:** N ∈ {50, 1,000} ticks, still at equal capital.
- **Equal ±2% depth:** the book is uniform over ±2% and sized to equal the AMM's BASE depth inside ±2%.

### Curve-replicating book (unit test)

Each tick is sized, in whole lots rounded down, to the AMM's marginal liquidity between consecutive tick prices. The test passes if the CLOB's average execution price is within 1 tick (≈ 1 bp at mid) of the AMM's fee-less average price for the same size. Exact equality is impossible: the book is a step function, the curve is continuous, and lots round.

### Trade sizes

1, 10, 100, 1,000, 10,000, 20,000 and 50,000 BASE, buy and sell, each from a fresh initial state.

- **CLOB:** `marketOrder` for that many lots.
- **AMM sell:** `swapExactIn` of that much BASE.
- **AMM buy:** QUOTE input = the smallest amount whose output is ≥ that much BASE (x·y = k inverse, rounded up).

Each size is also reported as a share of the 2,000,000 QUOTE of capital deployed, valued at mid:

| Size (BASE) | 1 | 10 | 100 | 1,000 | 10,000 | 20,000 | 50,000 |
|---|---|---|---|---|---|---|---|
| Share of capital | 0.0005% | 0.005% | 0.05% | **0.5%** | 5% | 10% | 25% |

1,000 BASE = 10,000 QUOTE: 1% of the AMM's BASE reserve and about 1% of the book's ask-side BASE (200 × 502.525 = 100,505 BASE).

**Metric:** the average execution price vs mid, in QUOTE per BASE and in bp. Three views are reported:
- **all-in**, which includes the AMM's 0.30% fee (primary);
- **no fee**, the AMM before its fee (reported, no target);
- **fill fraction**.

Gas is reported separately and is never folded into price.

### Prediction P1 (scored hit/miss)

- **(a)** At every trade size the CLOB fills in one call, its all-in average execution price is closer to mid than the AMM's.
- **(b)** At 20,000 and 50,000 BASE the CLOB fills only part of the trade in one call, while the AMM fills all of it. The cap is 32 fills × 502.525 = 16,080.8 BASE.

Worked expectation, buying 1,000 BASE:
- **CLOB:** 502.525 at 10.001 + 497.475 at 10.002 gives an average of 10.0014975, which is **+0.0015 QUOTE (+1.5 bp)**.
- **AMM before its fee:** the average is y / (x − q) = 1,000,000 / 99,000 = 10.1010, which is +101.0 bp.
- **AMM all-in:** ÷ 0.997 gives 10.1314, which is **+131.4 bp**.

Expected but not scored: in the no-fee view, the AMM beats the CLOB at the smallest sizes. At 1 BASE the AMM is +0.1 bp and the CLOB +1.0 bp, the half-spread. This is reported as found.

**What P1 shows and what it does not.** P1 is largely determined by the design. Equal capital concentrated within ±2% must beat a curve spread from 0 to ∞ on small trades, and it must run dry on large ones. P1 demonstrates that **capital-efficiency trade-off**, which is the motivation for Uniswap v3's concentrated liquidity. **It is not evidence that a CLOB is a better exchange.** The comparison leaves out:
- maker adverse selection and inventory risk;
- LP fee income vs loss-versus-rebalancing (LVR);
- MEV: sandwiching the AMM, and front-running book makers;
- the gas makers pay to place, cancel and re-quote orders.

The README will not headline "CLOB beats AMM".

### Generated order flow (gas distributions, no target)

Reported as gas p50/p95 per operation type.

- **Setup:** seed 42, 2,000 operations, starting from the equal-capital N = 200 book. The flow is generated inside a forge test with a keccak-based PRNG, results are written with `vm.writeJson`, and a Python script turns the JSON into README tables and figures.
- **Actors:** 4 makers and 4 takers, picked uniformly per operation.
- **Operation mix:** placeLimit 60%, cancel 20%, marketOrder 20%, drawn independently. A cancel when the chosen maker has no live order becomes a placeLimit, and is counted as the type actually emitted.
- **placeLimit:** side uniform. Tick = 10,000 ± (1 + Geometric(p = 0.05)), capped at 200 ticks from mid. If the order would cross, it moves to one tick behind the opposite best, and these moves are counted. Size = MIN_ORDER_LOTS × (1 + Geometric(p = 0.5)), capped at 10 × MIN_ORDER_LOTS.
- **marketOrder:** side uniform. Lots = MIN_ORDER_LOTS × (1 + Geometric(p = 0.3)). worstTick = 10,000 ± 300. minOut = 0.
- **cancel:** a uniformly random live order of the chosen maker.
- **Geometric(p)** means the number of failures before the first success, support {0, 1, 2, …}.

CI regenerates all benchmark output and fails on drift.

## Security properties

### Invariant tests

AMM:
1. k never decreases across swaps.
2. √k / totalSupply never decreases.
3. LP supply = `MINIMUM_LIQUIDITY` locked at `0x…dEaD` + Σ holders.
4. Each token balance ≥ its reserve (equal when there are no donations).

CLOB:

5. Per token, contract balance = Σ escrow of open orders + Σ maker credits.
6. Per tick, level total = Σ of its orders' remaining lots.
7. A bitmap bit is set ⇔ its level is non-empty.
8. The book is never crossed: best bid < best ask.
9. No call touches more than `MAX_FILLS` maker orders.
10. Per token, Σ over all actors and contracts is constant: nothing is created or destroyed.
11. No resting order is below `MIN_ORDER_LOTS`.

### Dust-wall griefing (property, self-audit finding, and test)

An attacker places 32 minimum-size orders (32 × 0.1 = 3.2 BASE) at the top of one side. A market order then stops after 3.2 BASE, and a taker who wants more has to send more calls.

- **What bounds it.** Gas per call is bounded by `MAX_FILLS` (T5), not by the minimum order size. The minimum only sets how much BASE the wall holds (32 × min) and keeps 1-wei orders out.
- **Attacker's cost per wall:**
  - about 32 × 127,100 (B6) ≈ 4.07M gas, plus 3.2 BASE (≈ 32 QUOTE) of escrow;
  - the wall is real liquidity at the top of the book, so when it is filled the attacker trades at their own quote: the capital is exposed but not lost;
  - FIFO time priority means a wall only gets ahead of existing orders at a new, better tick, so it must improve on the current quotes.
- **Taker's cost per wall:** one extra call, about B3 + 31 × B4 ≈ 1.09M gas net. The attacker pays about 3.7× the gas it imposes.
- **Why 0.1 BASE.** A larger minimum, such as 1 BASE, would raise the wall to 32 BASE but leave the attacker/victim gas ratio unchanged, and it would shut out small makers. 0.1 BASE (≈ 1 QUOTE at mid) keeps dust out and stays accessible.
- **Expected rating:** Low (griefing, no loss of funds). A test builds the wall and measures both sides' gas.

### Self-audit scope (`docs/security-review.md`)

Each finding gets a rating (Critical/High/Medium/Low/Info), a status and a test. Covered topics:
- reentrancy and checks-effects-interactions;
- rounding direction;
- first-depositor (share-inflation) attack;
- sandwich/MEV and slippage protection;
- deadline handling;
- fee-on-transfer and rebasing tokens (unsupported, demonstrated);
- unbounded loops;
- front-running of limit orders;
- dust-wall griefing;
- access control. **Decision: no admin keys or privileged roles of any kind.**
