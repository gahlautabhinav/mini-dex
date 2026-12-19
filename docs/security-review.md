# Security review (self-audit)

This is a **self-audit** by the project itself, with AI assistance. No independent auditor has reviewed the code. The contracts are not deployed anywhere and must not hold real funds.

**Scope:** `src/MiniPool.sol`, `src/MiniBook.sol` and `src/lib/TickBitmap.sol`. The topics were fixed before any contract code, in [the pre-registration](preregistration.md). OpenZeppelin v5.7.0 is a trusted dependency.

## Result

| Severity | Open by design | Fixed |
|---|---|---|
| Critical | 0 | 0 |
| High | 0 | 0 |
| Medium | 3 | 0 |
| Low | 2 | 1 |
| Info | 10 | 0 |

"Open by design" means the behaviour is known, has a test that demonstrates it, and is left as it is for the reason given. None of the three Medium findings is fixed in the contracts. M-1 and M-3 need callers to set minimums. M-2 has no user-side protection.

**Ratings.** High: funds can be taken from a user who uses the contract as intended. Medium: funds are lost if a caller leaves an offered protection off, or a core property can be broken for less than it costs the victim. Low: griefing that costs the attacker more than the victim, or a minor defect. Info: design limits and unsupported use.

## Method

- Manual review of every external function, plus a fresh-context AI reviewer after each phase.
- Unit and fuzz tests (10,000 runs each, seed `0x2a`), and invariant campaigns at 256 runs × 500 depth per contract.
- **Mutation checks, ad hoc:** seven mutants of the order book were run after its review, and the tests caught all seven. This was not a full mutation campaign. It was done because the first version of the "never crossed" invariant could not fail: its handler never sent a crossing order.
- **Slither 0.11.6**, in two passes. See [Slither triage](#slither-triage).
- Coverage of `src/`: see `results/coverage.txt`.

## Findings

| ID | Severity | Title | Status | Test |
|---|---|---|---|---|
| M-1 | Medium | First depositor can skew the price of a tiny pool | Open: callers set minimums | `test_skewAttack_noMins_victimLoses`, `test_skewAttack_blockedByMinAmounts` |
| M-2 | Medium | A 1-lot take can knock out a small resting order | Open: pre-registered rule | `test_knockout_oneLotRemovesMinimumOrder`, `testFuzz_knockout_anySize` |
| M-3 | Medium | Swaps without a tight minimum can be sandwiched | Open: callers set minimums | `test_sandwich_minOutProtects` |
| L-1 | Low | Dust wall forces a large taker into more calls | Open: bounded | `test_dustWall` |
| L-2 | Low | Limit orders can be front-run | Open: public mempool | `test_frontRun_postOnlyOrderReverts` |
| L-3 | Low | Auto-cancelled remainders emitted no event | Fixed in `c1d5832` | `test_market_walksLevels_and_autoCancelsDust`, `test_market_sell_autoCancelsBidRemainder` |
| I-1 | Info | Fee-on-transfer and rebasing tokens are unsupported | Open | `test_feeOnTransfer_breaks`, `test_rebase_breaks`, `test_unsupported_feeOnTransfer_underfunds`, `test_unsupported_rebase_lastMakerUnpaid` |
| I-2 | Info | Views can run ahead of balances with hook tokens | Open: unsupported | `test_readOnlyReentrancy_viewsRunAhead` |
| I-3 | Info | LPs cannot exit while one side rounds to zero | Open | `test_skewedPool_exitBlocked` |
| I-4 | Info | An order at an extreme tick blocks the other side | Open: self-clearing | `test_extremeTick_blocksOtherSideUntilTaken` |
| I-5 | Info | Resting orders do not expire | Open | `test_restingOrder_hasNoExpiry` |
| I-6 | Info | Order ids run out after 2³² − 1 orders | Open | `test_orderIdExhaustion_onlyStopsPlacing` |
| I-7 | Info | `addLiquidity` rejects amounts above `uint112` | Open | `test_addLiquidity_overflow_reverts` |
| I-8 | Info | Deadlines rely on `block.timestamp` | Open | `test_expired_reverts`, `test_place_reverts` |
| I-9 | Info | Tokens sent directly to a contract are stuck | Open | `test_inflationAttack_donationIgnored` |
| I-10 | Info | No admin, so no pause and no upgrade | Open: decision | none (nothing to call) |

### M-1: First depositor can skew the price of a tiny pool

The usual share-inflation attack (donate tokens so that the next depositor's shares round to zero) does not work. The pool prices shares from stored reserves, so donations are ignored, and 1,000 shares are locked forever on the first deposit.

A variant does work. The attacker seeds the pool with about 1,000 wei per side, then swaps it to an extreme price. The reserves really move, so the locked shares do not help. In the test, the next depositor offers 1e22 of each token and sets no minimums. The pool takes all of token0 and 1 wei of token1. The attacker then buys the token0 for 1e6 wei, and the victim can reclaim less than 1% of it.

**Protection:** `amount0Min` and `amount1Min`. With a 1% tolerance the same deposit reverts. Uniswap v2 leaves this to the same two parameters. It is Medium and not High because the loss needs a caller who turned the protection off.

### M-2: A 1-lot take can knock out a small resting order

When a partial fill leaves a maker with fewer than 100 lots (0.1 BASE), the book cancels the remainder and credits its escrow back. A taker can use this to remove an order they barely trade against.

**What is affected.** Any order whose remainder falls to 1–99 lots, not only minimum-size ones. The taker has to buy everything except that remainder, so the attack is cheap only against small orders: removing a 100-lot order takes 1 lot, and removing a 10,000-lot order takes at least 9,901. One call leaves at most one such remainder, so it knocks out at most one order and 99 lots.

**Cost, for a 100-lot ask at tick 10,001** (net gas from `results/gas.json`):

| | Gas | Tokens |
|---|---|---|
| Attacker, first time against this maker | 117,785 | pays 0.010001 QUOTE, receives 0.001 BASE: the maker's own price |
| Attacker, when the maker already has credit in both tokens | 83,585 | same |
| Maker: the wasted placement | 127,917 | none lost: 0.099 BASE is credited back |
| Maker: withdrawing the returned escrow | 40,243 | — |

The maker loses 168,160 gas, so the attacker pays 0.70× of that the first time and 0.50× afterwards. Placing the order again costs the maker another 127,917.

**What it breaks.** Price-time priority does not hold for small makers: an order can lose its place without being filled. An attacker can clear small orders from the top of the book and then rest their own order ahead of where those stood.

**Why Medium.** No funds are lost, which rules out High. It is not Low because the attack costs less than the harm, the attacker can gain queue position, and makers have no setting that prevents it. The only defence is to rest larger orders.

**Why the rule stays.** It was fixed in the pre-registration, and changing it after seeing the result would need an amendment. Alternatives considered:

| Alternative | Why it was not taken |
|---|---|
| Leave the small remainder resting until the next fill | Breaks the minimum order size. Remainders of 1 lot would each use one of the 32 fills, so takers could leave a dust wall behind that holds almost no BASE |
| Reject takes that would leave a small remainder | Honest takers would see reverts that depend on the size of a stranger's order, and any maker could cause them by choosing an awkward size |
| Minimum size for market orders, for example 100 lots | Best candidate for a later version. The attacker would have to trade at least 0.1 BASE per call. It reduces the problem but does not remove it: a 101-lot take can fill one 100-lot order and knock out the next |

### M-3: Swaps without a tight minimum can be sandwiched

An attacker who sees a pending swap can trade ahead of it and reverse the trade afterwards. In the test, the attacker moves the pool with 10% of its BASE reserve. A victim with `minAmountOut = 0` receives at least 15% less than the quoted amount, and the attacker profits after paying the 0.30% fee twice. With a 0.5% tolerance the victim's swap reverts instead.

**Protection:** `minAmountOut` and `deadline` on `swapExactIn`; `worstTick`, `minOut` and `deadline` on `marketOrder`. The contracts cannot choose a safe value, and neither computes one for the caller. A swap that reverts still costs the victim gas.

### L-1: Dust wall forces a large taker into more calls

An attacker rests 32 minimum-size orders at a better price than the rest of the book. A market order then stops at the 32-fill cap after 3.2 BASE, and the taker has to send another call.

| Wall built from | Attacker's gas | Taker's extra gas | Ratio |
|---|---|---|---|
| 32 addresses (worst case for the taker) | 3,550,720 | 1,061,732 | **3.34×** |
| 1 address | 3,550,720 | 518,612 | 6.84× |

**The pre-registered estimate was about 3.7× for the first case, so it missed: the attack is cheaper relative to its harm than expected.** The taker's cost was close to the estimate (1.06M against 1.09M). The attacker's was lower (3.55M against 4.07M), because the estimate charged all 32 placements at the empty-tick price and only the first one opens a tick. Funding and approving 32 addresses is not counted and would raise the ratio.

It is Low because the attacker pays more than the harm caused, the wall is real liquidity sold at the attacker's own price, and gas per call stays bounded. Takers must check `filledLots`: a call that hits the cap succeeds with a partial fill, unless `minOut` is set for the full size.

### L-2: Limit orders can be front-run

Pending orders are public. Someone who sees one can:
- rest an order one tick (0.001 QUOTE) better and take priority over it;
- rest the opposite side at its price, so that the post-only check rejects it. The attacker's order is then really on offer at that price, so this costs escrow and a placement.

The book does not mitigate either. The maker loses priority or the gas of a reverted call, never escrow. Commit-reveal placement or batch auctions would help and are out of scope.

### L-3: Auto-cancelled remainders emitted no event (fixed)

A partial fill that cancelled the remainder emitted only `Filled`. An indexer would have shown the rest of the order as still open. `RemainderCancelled` is now emitted. Found in the P2 review.

### Info findings

- **I-1, unsupported tokens.** Both contracts record the amount requested, not the amount received. With a fee-on-transfer token or a negative rebase they owe more than they hold, and whoever exits last is not paid in full. Nothing in the constructor detects such tokens. Tokens without 18 decimals are rejected.
- **I-2, views during a call.** State is written before tokens move. During a transfer, a hook token can let another contract read reserves that include a deposit that has not fully arrived. The contracts' own functions are guarded; their views are not. Hook tokens are unsupported, and integrators should not price from `getReserves` inside a callback.
- **I-3, blocked exit.** `removeLiquidity` reverts if either side rounds to zero, so that nobody burns shares for nothing. In a pool skewed until a reserve is 1 wei, holders have to wait until someone trades it back. Anyone can do that.
- **I-4, extreme ticks.** An ask at tick 1 blocks all bids, and a bid at tick 65,535 blocks all asks, because of the post-only rule. Taking the order clears it at a price far in the taker's favour. The test buys 0.1 BASE for 0.0001 QUOTE.
- **I-5, no expiry.** A placement's `deadline` covers the placement only. Makers must cancel stale orders themselves.
- **I-6, order ids.** `nextOrderId` is a `uint32`. Reaching the end takes about 4.3 billion placements. After that, cancelling, taking and withdrawing still work.
- **I-7, amount limit.** Callers that pass "max uint" as a desired amount get `Overflow`.
- **I-8, timestamps.** A block producer can shift the time slightly. Deadlines are measured in minutes, so this does not matter here.
- **I-9, direct transfers.** There is no `skim` or rescue function. Tokens sent without calling a function are lost.
- **I-10, no admin.** There are no owners, roles, fee switches, pauses or upgrades. Nobody can take user funds through a privileged key, and nobody can stop the contracts if a bug is found.

## Other topics reviewed

| Topic | Conclusion | Evidence |
|---|---|---|
| Reentrancy | Every state-changing function is `nonReentrant` (transient-storage guard) | Every function re-entered from every other: `test_reentrancy_blocked_allPairs` in both suites (16 pairs in the book, 9 in the pool) |
| Checks-effects-interactions | All state is written before the first token transfer in every function | Manual review; Slither pass 2 |
| Rounding | The pool rounds every result in its own favour. The book does not round: lot and tick units make every amount exact | Invariants 1–2 (k and √k per share never fall), invariant 5 (the book's balance is exactly what it owes), `testFuzz_addRemove_noProfit` |
| Unbounded loops | One loop in `src/`, capped at `MAX_FILLS` = 32 | Invariant 9; T5 in `results/gas.json` |
| Payments to makers | Fills credit makers, who withdraw. A maker who cannot receive tokens cannot block a taker | `test_withdraw`; `_fillHead` makes no external call |
| Access control | `cancel` checks the maker, and `withdraw` only reads the caller's credit | `test_cancel_notOwner_or_unknown_reverts`, `test_withdraw` |
| Self-trading | Allowed, and gains nothing | `test_selfTrade_conserves` |

## Slither triage

Both passes ran without a path filter. The output is in `results/`.

**Pass 1: the code as it is** (`slither.json`, 43 findings)

| Severity | Detector | Count | Where | Triage |
|---|---|---|---|---|
| High | `incorrect-exp` | 1 | OpenZeppelin `Math.mulDiv` | False positive. The `^` is an intended XOR: the first step of a modular inverse |
| Medium | `divide-before-multiply` | 9 | OpenZeppelin `Math.mulDiv` (8), `Math.invMod` (1) | False positive. In `mulDiv` the divisions are exact by construction. `invMod` uses truncating division on purpose (extended Euclid), and this project does not call it |
| Info | `costly-loop` | 1 | `MiniBook._remove` | Accepted. Deleting a filled order is the work of a fill, and the loop is capped at 32 |
| Info | `pragma` | 1 | all files | Accepted. Dependencies use version ranges; everything compiles with the pinned 0.8.30 |
| Info | `solc-version` | 4 | OpenZeppelin | Not applicable. The warnings are about old compilers that the ranges allow and this project does not use |
| Info | `assembly` | 26 | OpenZeppelin | Accepted. `src/` contains no assembly |
| Info | `too-many-digits` | 1 | OpenZeppelin `Math.log2` | Accepted. It is a lookup constant |

There are no High, Medium or Low findings in `src/`, and no High or Medium finding is unresolved.

**This pass cannot see reentrancy.** OpenZeppelin 5.7's `SafeERC20` makes its calls in inline assembly, and Slither does not treat those as external calls. This was found by planting a reentrancy bug in `withdraw` in a copy of the code: Slither reported nothing.

**Pass 2: the same code with `SafeERC20` swapped for plain ERC-20 calls** (`slither_plain_calls.json`, 58 findings). On this copy Slither does report the planted bug (`reentrancy-no-eth`, Medium). On the real logic it reports **no reentrancy finding**. The 15 extra findings are all `unchecked-transfer` (High). They are an artefact of the swap: they say the plain calls' return values are ignored, which is what `SafeERC20` checks in the real code.

## Limits of this review

- The author wrote the code, the tests and this review.
- There was no formal verification and no full mutation campaign.
- The invariant handlers use well-behaved tokens, three or four actors, and for the book a 41-tick range.
- Economic risks to makers and LPs, such as adverse selection and loss-versus-rebalancing, are outside the scope.
