// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniPool} from "../src/MiniPool.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {FeeOnTransferERC20} from "./mocks/FeeOnTransferERC20.sol";
import {ReentrantERC20} from "./mocks/ReentrantERC20.sol";
import {RebasingERC20} from "./mocks/RebasingERC20.sol";

contract MiniPoolTest is Test {
    uint256 constant R0 = 100_000e18; // BASE
    uint256 constant R1 = 1_000_000e18; // QUOTE
    uint256 constant FAR = type(uint256).max;

    MockERC20 t0;
    MockERC20 t1;
    MiniPool pool;
    address alice = makeAddr("alice"); // LP
    address bob = makeAddr("bob"); // trader

    function setUp() public {
        t0 = new MockERC20("Base", "BASE", 18);
        t1 = new MockERC20("Quote", "QUOTE", 18);
        pool = new MiniPool(IERC20(address(t0)), IERC20(address(t1)));
        _fund(alice, t0, t1, address(pool));
        _fund(bob, t0, t1, address(pool));
    }

    function _fund(address who, MockERC20 a, MockERC20 b, address spender) internal {
        a.mint(who, 1e30);
        b.mint(who, 1e30);
        vm.startPrank(who);
        a.approve(spender, FAR);
        b.approve(spender, FAR);
        vm.stopPrank();
    }

    function _seed() internal returns (uint256 shares) {
        vm.prank(alice);
        (,, shares) = pool.addLiquidity(R0, R1, 0, 0, alice, FAR);
    }

    function _k() internal view returns (uint256) {
        (uint112 r0, uint112 r1) = pool.getReserves();
        return uint256(r0) * r1;
    }

    // ---------------------------------------------------------------- construction

    function test_constructor_non18_reverts() public {
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        vm.expectRevert(MiniPool.BadDecimals.selector);
        new MiniPool(IERC20(address(six)), IERC20(address(t1)));
    }

    function test_constructor_identical_reverts() public {
        vm.expectRevert(MiniPool.IdenticalTokens.selector);
        new MiniPool(IERC20(address(t0)), IERC20(address(t0)));
    }

    // ---------------------------------------------------------------- liquidity

    function test_firstDeposit_locksMinimumLiquidity() public {
        uint256 shares = _seed();
        assertEq(shares, 316227766016837933198889);
        assertEq(shares, Math.sqrt(R0 * R1) - 1000);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        assertEq(pool.balanceOf(alice), shares);
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(r0, R0);
        assertEq(r1, R1);
        assertEq(t0.balanceOf(address(pool)), R0);
    }

    function test_firstDeposit_tooSmall_reverts() public {
        vm.prank(alice);
        vm.expectRevert(MiniPool.InsufficientLiquidityMinted.selector);
        pool.addLiquidity(1000, 1000, 0, 0, alice, FAR); // sqrt = 1000, not > 1000
    }

    function test_addLiquidity_zero_reverts() public {
        vm.prank(alice);
        vm.expectRevert(MiniPool.ZeroAmount.selector);
        pool.addLiquidity(0, 1, 0, 0, alice, FAR);
    }

    function test_secondDeposit_usesOptimalRatio() public {
        _seed();
        uint256 supply = pool.totalSupply();
        vm.prank(bob);
        (uint256 a0, uint256 a1, uint256 shares) = pool.addLiquidity(10e18, 1e30, 0, 0, bob, FAR);
        assertEq(a0, 10e18);
        assertEq(a1, Math.mulDiv(10e18, R1, R0, Math.Rounding.Ceil));
        assertEq(shares, Math.min(a0 * supply / R0, a1 * supply / R1));
    }

    function test_secondDeposit_token1Limited() public {
        _seed();
        vm.prank(bob);
        (uint256 a0, uint256 a1,) = pool.addLiquidity(1e30, 100e18, 0, 0, bob, FAR);
        assertEq(a1, 100e18);
        assertEq(a0, Math.mulDiv(100e18, R0, R1, Math.Rounding.Ceil));
    }

    function test_secondDeposit_roundsUpForPool() public {
        _seed();
        // At 1:10, 10,000,003 wei token1 pairs with 1,000,000.3 wei token0: the pool takes 1,000,001.
        vm.prank(bob);
        (uint256 a0, uint256 a1, uint256 shares) = pool.addLiquidity(1e30, 10_000_003, 0, 0, bob, FAR);
        assertEq(a0, 1_000_001);
        assertEq(a1, 10_000_003);
        assertGt(shares, 0);
    }

    function test_addLiquidity_belowMin_reverts() public {
        _seed();
        vm.prank(bob);
        vm.expectRevert(MiniPool.Slippage.selector);
        pool.addLiquidity(10e18, 1e30, 0, 101e18, bob, FAR); // takes only 100e18 of token1
    }

    function test_expired_reverts() public {
        _seed();
        vm.warp(1000);
        vm.startPrank(alice);
        vm.expectRevert(MiniPool.Expired.selector);
        pool.addLiquidity(1e18, 1e18, 0, 0, alice, 999);
        vm.expectRevert(MiniPool.Expired.selector);
        pool.removeLiquidity(1e18, 0, 0, alice, 999);
        vm.expectRevert(MiniPool.Expired.selector);
        pool.swapExactIn(true, 1e18, 0, alice, 999);
        vm.stopPrank();
    }

    function test_remove_roundsDown() public {
        uint256 shares = _seed();
        uint256 supply = pool.totalSupply();
        uint256 burn = shares / 3;
        uint256 before0 = t0.balanceOf(alice);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = pool.removeLiquidity(burn, 0, 0, alice, FAR);
        assertEq(a0, burn * R0 / supply);
        assertEq(a1, burn * R1 / supply);
        assertEq(t0.balanceOf(alice) - before0, a0);
    }

    function test_remove_dust_reverts() public {
        _seed();
        vm.prank(alice);
        vm.expectRevert(MiniPool.InsufficientOutput.selector);
        pool.removeLiquidity(3, 0, 0, alice, FAR); // 3 * 1e23 / 3.16e23 rounds to 0
    }

    function test_remove_zero_and_minOut_revert() public {
        _seed();
        vm.startPrank(alice);
        vm.expectRevert(MiniPool.ZeroAmount.selector);
        pool.removeLiquidity(0, 0, 0, alice, FAR);
        vm.expectRevert(MiniPool.Slippage.selector);
        pool.removeLiquidity(1e18, FAR, 0, alice, FAR);
        vm.stopPrank();
    }

    function test_remove_allButLocked() public {
        uint256 shares = _seed();
        vm.prank(alice);
        pool.removeLiquidity(shares, 0, 0, alice, FAR);
        assertEq(pool.totalSupply(), 1000);
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertGt(r0, 0);
        assertGt(r1, 0);
    }

    /// First-depositor attack, donation variant: donations are ignored because accounting uses reserves.
    function test_inflationAttack_donationIgnored() public {
        address attacker = makeAddr("attacker");
        _fund(attacker, t0, t1, address(pool));
        vm.startPrank(attacker);
        (,, uint256 attackerShares) = pool.addLiquidity(1001, 1001, 0, 0, attacker, FAR);
        assertEq(attackerShares, 1);
        t0.transfer(address(pool), 1e22); // donation
        t1.transfer(address(pool), 1e22);
        vm.stopPrank();

        vm.prank(bob);
        (uint256 a0,, uint256 victimShares) = pool.addLiquidity(1e22, 1e22, 0, 0, bob, FAR);
        assertEq(a0, 1e22);
        assertEq(victimShares, 1e22);

        vm.prank(bob);
        (uint256 out0, uint256 out1) = pool.removeLiquidity(victimShares, 0, 0, bob, FAR);
        assertGe(out0, 1e22 * 999 / 1000);
        assertGe(out1, 1e22 * 999 / 1000);
    }

    /// First-depositor attack, price-skew variant: the attacker swaps a tiny pool to an extreme
    /// price before the victim deposits. Reserves really move, so MINIMUM_LIQUIDITY does not help;
    /// the victim's protection is amount0Min / amount1Min (same as Uniswap v2). Self-audit item.
    function _skewTinyPool(address attacker) internal {
        _fund(attacker, t0, t1, address(pool));
        vm.startPrank(attacker);
        pool.addLiquidity(1001, 1001, 0, 0, attacker, FAR);
        pool.swapExactIn(true, 1e22, 0, attacker, FAR); // reserves -> (1e22 + 1001, 1)
        vm.stopPrank();
        (, uint112 r1) = pool.getReserves();
        assertEq(r1, 1);
    }

    function test_skewAttack_blockedByMinAmounts() public {
        _skewTinyPool(makeAddr("attacker"));
        vm.prank(bob);
        vm.expectRevert(MiniPool.Slippage.selector);
        pool.addLiquidity(1e22, 1e22, 0.99e22, 0.99e22, bob, FAR); // pool would take only 1 wei token1
    }

    /// Documents the risk when a depositor sets no minimums: the attacker swaps the deposit away.
    function test_skewAttack_noMins_victimLoses() public {
        address attacker = makeAddr("attacker");
        _skewTinyPool(attacker);
        vm.prank(bob);
        (uint256 a0, uint256 a1, uint256 shares) = pool.addLiquidity(1e22, 1e22, 0, 0, bob, FAR);
        assertEq(a0, 1e22);
        assertEq(a1, 1);
        vm.prank(attacker);
        pool.swapExactIn(false, 1e6, 0, attacker, FAR); // buys almost all token0 for 1e6 wei token1
        (uint112 r0,) = pool.getReserves();
        uint256 claim0 = shares * r0 / pool.totalSupply();
        assertLt(claim0, a0 / 100); // victim can reclaim < 1% of the token0 deposited
    }

    function test_addLiquidity_overflow_reverts() public {
        _seed();
        uint256 big = type(uint112).max;
        t0.mint(bob, big);
        t1.mint(bob, big);
        vm.startPrank(bob);
        vm.expectRevert(MiniPool.Overflow.selector); // desired beyond uint112
        pool.addLiquidity(big + 1, 1e18, 0, 0, bob, FAR);
        vm.expectRevert(MiniPool.Overflow.selector); // fits alone, but reserve1 + amount1 does not
        pool.addLiquidity(big, big, 0, 0, bob, FAR);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- swap

    function test_swap_matchesFormula() public {
        _seed();
        uint256 kBefore = _k();
        vm.prank(bob);
        uint256 out = pool.swapExactIn(true, 1000e18, 0, bob, FAR);
        assertEq(out, 9871580343970612988504);
        assertEq(out, pool.getAmountOut(1000e18, R0, R1));
        assertGt(_k(), kBefore);
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(r0, R0 + 1000e18);
        assertEq(r1, R1 - out);
        assertEq(t1.balanceOf(address(pool)), r1);
    }

    function test_swap_oneForZero() public {
        _seed();
        uint256 before0 = t0.balanceOf(bob);
        vm.prank(bob);
        uint256 out = pool.swapExactIn(false, 10_000e18, 0, bob, FAR);
        assertEq(out, pool.getAmountOut(10_000e18, R1, R0));
        assertEq(t0.balanceOf(bob) - before0, out);
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(r0, R0 - out);
        assertEq(r1, R1 + 10_000e18);
    }

    function test_getAmountIn_inverse() public view {
        uint256 x = 1000e18;
        uint256 a = pool.getAmountIn(x, R1, R0);
        assertGe(pool.getAmountOut(a, R1, R0), x);
        assertLt(pool.getAmountOut(a - 1, R1, R0), x);
    }

    function test_getAmount_errors() public {
        vm.expectRevert(MiniPool.InsufficientLiquidity.selector);
        pool.getAmountOut(1, 0, 1);
        vm.expectRevert(MiniPool.InsufficientLiquidity.selector);
        pool.getAmountIn(1, 1, 1);
        vm.expectRevert(MiniPool.ZeroAmount.selector);
        pool.getAmountIn(0, 1, 1);
    }

    function test_swap_minOut_reverts() public {
        _seed();
        vm.prank(bob);
        vm.expectRevert(MiniPool.InsufficientOutput.selector);
        pool.swapExactIn(true, 1000e18, 9871580343970612988505, bob, FAR);
    }

    function test_swap_zeroIn_reverts() public {
        _seed();
        vm.prank(bob);
        vm.expectRevert(MiniPool.ZeroAmount.selector);
        pool.swapExactIn(true, 0, 0, bob, FAR);
    }

    /// Review Focus 2: an input whose output rounds to zero reverts even with minOut = 0.
    function test_swap_tinyInput_zeroOut_reverts() public {
        _seed();
        uint256 before = t1.balanceOf(bob);
        vm.prank(bob);
        vm.expectRevert(MiniPool.InsufficientOutput.selector);
        pool.swapExactIn(false, 1, 0, bob, FAR); // 1 wei QUOTE -> 0.0997 wei BASE -> 0
        assertEq(t1.balanceOf(bob), before);
    }

    function test_swap_reserveOverflow_reverts() public {
        _seed();
        t0.mint(bob, type(uint112).max);
        vm.prank(bob);
        vm.expectRevert(MiniPool.Overflow.selector);
        pool.swapExactIn(true, type(uint112).max, 0, bob, FAR);
    }

    /// Every state-changing function, re-entered from every other one through a hook token.
    function test_reentrancy_blocked_allPairs() public {
        ReentrantERC20 hook = new ReentrantERC20();
        MiniPool p = new MiniPool(IERC20(address(hook)), IERC20(address(t1)));
        _fund(alice, hook, t1, address(p));
        vm.startPrank(alice);
        p.addLiquidity(R0, R1, 0, 0, alice, FAR);
        bytes[3] memory fns = [
            abi.encodeCall(MiniPool.addLiquidity, (1e18, 10e18, 0, 0, alice, FAR)),
            abi.encodeCall(MiniPool.removeLiquidity, (1e18, 0, 0, alice, FAR)),
            abi.encodeCall(MiniPool.swapExactIn, (true, 1e18, 0, alice, FAR))
        ];
        for (uint256 outer; outer < 3; ++outer) {
            for (uint256 inner; inner < 3; ++inner) {
                hook.arm(address(p), fns[inner]);
                (bool ok, bytes memory ret) = address(p).call(fns[outer]);
                assertFalse(ok, "re-entry went through");
                assertEq(bytes4(ret), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
            }
        }
        hook.arm(address(0), ""); // control: the same calls succeed without the hook
        for (uint256 i; i < 3; ++i) {
            (bool ok,) = address(p).call(fns[i]);
            assertTrue(ok, "control call failed");
        }
        vm.stopPrank();
    }

    /// Views are not guarded: during addLiquidity a hook token lets others read reserves that
    /// already include a deposit whose second token has not arrived.
    function test_readOnlyReentrancy_viewsRunAhead() public {
        ReentrantERC20 hook = new ReentrantERC20();
        MiniPool p = new MiniPool(IERC20(address(hook)), IERC20(address(t1)));
        _fund(alice, hook, t1, address(p));
        ReserveProbe probe = new ReserveProbe(p, t1);
        hook.arm(address(probe), abi.encodeCall(ReserveProbe.look, ()));
        vm.prank(alice);
        p.addLiquidity(R0, R1, 0, 0, alice, FAR);
        assertEq(probe.seenReserve1(), R1);
        assertEq(probe.seenBalance1(), 0);
    }

    /// Sandwich: without a minimum the victim pays the attacker; with one the victim's swap reverts.
    function test_sandwich_minOutProtects() public {
        _seed();
        address victim = makeAddr("victim");
        _fund(victim, t0, t1, address(pool));
        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 fair = pool.getAmountOut(1_000e18, r0, r1);
        uint256 before = t0.balanceOf(bob);

        vm.prank(bob);
        uint256 front = pool.swapExactIn(true, 10_000e18, 0, bob, FAR);
        vm.prank(victim);
        vm.expectRevert(MiniPool.InsufficientOutput.selector);
        pool.swapExactIn(true, 1_000e18, fair * 995 / 1000, victim, FAR); // 0.5% tolerance
        vm.prank(victim);
        uint256 got = pool.swapExactIn(true, 1_000e18, 0, victim, FAR);
        vm.prank(bob);
        pool.swapExactIn(false, front, 0, bob, FAR);

        assertLt(got, fair * 85 / 100); // the unprotected victim loses more than 15%
        assertGt(t0.balanceOf(bob), before); // and the attacker profits after paying fees twice
    }

    /// A pool skewed until one reserve is 1 wei: no holder can withdraw until someone trades it back.
    function test_skewedPool_exitBlocked() public {
        address attacker = makeAddr("attacker");
        _skewTinyPool(attacker);
        vm.startPrank(attacker);
        vm.expectRevert(MiniPool.InsufficientOutput.selector);
        pool.removeLiquidity(1, 0, 0, attacker, FAR);
        pool.swapExactIn(false, 1e6, 0, attacker, FAR); // rebalance
        pool.removeLiquidity(1, 0, 0, attacker, FAR);
        vm.stopPrank();
    }

    /// Unsupported: after a negative rebase the pool records more than it holds and a full exit fails.
    function test_rebase_breaks() public {
        RebasingERC20 reb = new RebasingERC20();
        MiniPool p = new MiniPool(IERC20(address(reb)), IERC20(address(t1)));
        _fund(alice, reb, t1, address(p));
        vm.startPrank(alice);
        (,, uint256 shares) = p.addLiquidity(R0, R1, 0, 0, alice, FAR);
        reb.slash(address(p), 1_000); // -10%
        vm.expectPartialRevert(IERC20Errors.ERC20InsufficientBalance.selector);
        p.removeLiquidity(shares, 0, 0, alice, FAR);
        vm.stopPrank();
    }

    /// Fee-on-transfer tokens are unsupported: the pool records more than it receives, the gap
    /// grows with every swap in, and a full exit reverts for lack of balance.
    function test_feeOnTransfer_breaks() public {
        FeeOnTransferERC20 fot = new FeeOnTransferERC20();
        MiniPool p = new MiniPool(IERC20(address(fot)), IERC20(address(t1)));
        _fund(alice, fot, t1, address(p));
        _fund(bob, fot, t1, address(p));
        vm.prank(alice);
        (,, uint256 shares) = p.addLiquidity(R0, R1, 0, 0, alice, FAR);
        (uint112 r0,) = p.getReserves();
        uint256 gapAfterAdd = r0 - fot.balanceOf(address(p));
        assertEq(gapAfterAdd, R0 / 100);

        vm.prank(bob);
        p.swapExactIn(true, 1000e18, 0, bob, FAR);
        (r0,) = p.getReserves();
        assertEq(r0 - fot.balanceOf(address(p)), gapAfterAdd + 10e18);

        vm.prank(alice);
        vm.expectPartialRevert(IERC20Errors.ERC20InsufficientBalance.selector);
        p.removeLiquidity(shares, 0, 0, alice, FAR);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_firstDeposit(uint256 a0, uint256 a1) public {
        a0 = bound(a0, 1, 1e30);
        a1 = bound(a1, 1, 1e30);
        uint256 root = Math.sqrt(a0 * a1);
        vm.prank(alice);
        if (root <= 1000) {
            vm.expectRevert(MiniPool.InsufficientLiquidityMinted.selector);
            pool.addLiquidity(a0, a1, 0, 0, alice, FAR);
        } else {
            (,, uint256 shares) = pool.addLiquidity(a0, a1, 0, 0, alice, FAR);
            assertEq(shares, root - 1000);
            assertEq(pool.totalSupply(), root);
        }
    }

    function testFuzz_swap_kNonDecreasing(uint256 amountIn, bool zeroForOne) public {
        _seed();
        amountIn = bound(amountIn, 1e6, 1e27);
        uint256 kBefore = _k();
        vm.prank(bob);
        pool.swapExactIn(zeroForOne, amountIn, 0, bob, FAR);
        assertGe(_k(), kBefore);
    }

    function testFuzz_swap_outputBelowSpot(uint256 amountIn, bool zeroForOne) public {
        _seed();
        amountIn = bound(amountIn, 1e6, 1e27);
        (uint256 rIn, uint256 rOut) = zeroForOne ? (R0, R1) : (R1, R0);
        vm.prank(bob);
        uint256 out = pool.swapExactIn(zeroForOne, amountIn, 0, bob, FAR);
        assertLe(out * rIn, amountIn * rOut);
        assertEq(out, pool.getAmountOut(amountIn, rIn, rOut));
    }

    function testFuzz_addRemove_noProfit(uint256 a0, uint256 a1) public {
        _seed();
        a0 = bound(a0, 1e12, 1e26);
        a1 = bound(a1, 1e12, 1e27);
        vm.startPrank(bob);
        (uint256 used0, uint256 used1, uint256 shares) = pool.addLiquidity(a0, a1, 0, 0, bob, FAR);
        assertLe(used0, a0);
        assertLe(used1, a1);
        (uint256 got0, uint256 got1) = pool.removeLiquidity(shares, 0, 0, bob, FAR);
        vm.stopPrank();
        assertLe(got0, used0);
        assertLe(got1, used1);
    }

    function testFuzz_getAmountIn_roundTrip(uint256 out, uint256 rIn, uint256 rOut) public view {
        rIn = bound(rIn, 1e3, type(uint112).max);
        rOut = bound(rOut, 2, type(uint112).max);
        out = bound(out, 1, rOut / 2); // keeps the required input inside uint112 range
        uint256 a = pool.getAmountIn(out, rIn, rOut);
        assertGe(pool.getAmountOut(a, rIn, rOut), out);
        if (a > 1) assertLt(pool.getAmountOut(a - 1, rIn, rOut), out);
    }

    function testFuzz_remove_proRata(uint256 shares) public {
        uint256 held = _seed();
        shares = bound(shares, 1e6, held);
        uint256 supply = pool.totalSupply();
        vm.prank(alice);
        (uint256 a0, uint256 a1) = pool.removeLiquidity(shares, 0, 0, alice, FAR);
        assertEq(a0, shares * R0 / supply);
        assertEq(a1, shares * R1 / supply);
        assertEq(pool.balanceOf(alice), held - shares);
    }

    /// A later deposit too small to earn one share is refused instead of being donated to the pool.
    function test_secondDeposit_zeroShares_reverts() public {
        vm.startPrank(alice);
        pool.addLiquidity(1e24, 1e6, 0, 0, alice, FAR); // supply 1e15, far below reserve0
        vm.expectRevert(MiniPool.InsufficientLiquidityMinted.selector);
        pool.addLiquidity(1, 1, 0, 0, alice, FAR); // 1 wei of token0 is worth 1e-9 shares
        vm.stopPrank();
    }
}

/// Reads the pool in the middle of someone else's call.
contract ReserveProbe {
    MiniPool immutable pool;
    MockERC20 immutable token1;
    uint256 public seenReserve1;
    uint256 public seenBalance1;

    constructor(MiniPool pool_, MockERC20 token1_) {
        (pool, token1) = (pool_, token1_);
    }

    function look() external {
        (, uint112 r1) = pool.getReserves();
        (seenReserve1, seenBalance1) = (r1, token1.balanceOf(address(pool)));
    }
}
