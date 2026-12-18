# Pre-registration amendments

Changes to the method in `docs/preregistration.md` made after the `preregistration` tag. Each is dated, says why, and states whether any target value changed. The README lists every amendment.

## A1 — 2026-12-19: gas cheatcode and invariant revert policy

Both changes were decided during P1 (AMM pool), **before any scripted benchmark result existed**. **No target value changes.**

1. **Gas is read with `vm.lastFrameGas()` instead of `vm.lastCallGas()`.**
   - forge-std v1.18.0 deprecates `lastCallGas()` in favour of `lastFrameGas()`. Both return the same `Gas` struct, with the same semantics for CALL frames: with isolation, `gasTotalUsed` includes intrinsic gas and calldata, and `gasRefunded` is the refund counter.
   - The receipt-equivalent formula is unchanged: `gasTotalUsed − min(gasRefunded, ⌊gasTotalUsed / 5⌋)`.
   - The new struct also reports EIP-8037 state gas (`gasStateUsed`). This is not active on the pinned EVM (prague), so every gas measurement asserts `gasStateUsed == 0`. A future EVM change cannot silently move a number.
2. **Invariant suites fail on any revert.**
   - The pre-registration pins `fail_on_revert = false` in `foundry.toml`, which still holds as the project default.
   - Each invariant contract overrides it inline with `/// forge-config: default.invariant.fail-on-revert = true`. That is stricter: an unexpected revert inside a handler now fails the suite instead of being skipped silently.
   - Handlers are bounded, so they do not revert by design. They count *skips* instead (calls where no valid action exists), and `afterInvariant` fails any run in which an action skips on more than 50% of its calls (actions with ≥ 20 calls in the run).
   - Calls, reverts and skips per handler action are reported in the README.
