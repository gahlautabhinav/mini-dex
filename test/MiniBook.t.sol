// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {MiniBook} from "../src/MiniBook.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {ReentrantERC20} from "./mocks/ReentrantERC20.sol";
import {FeeOnTransferERC20} from "./mocks/FeeOnTransferERC20.sol";
import {RebasingERC20} from "./mocks/RebasingERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Test, stdError, stdStorage, StdStorage} from "forge-std/Test.sol";

contract MiniBookTest is Test {
    using stdStorage for StdStorage;

    uint256 constant FAR = type(uint256).max;
    uint256 constant LOT = 1e15;

    MockERC20 base;
    MockERC20 quote;
    MiniBook book;
    address alice = makeAddr("alice"); // maker
    address carol = makeAddr("carol"); // second maker
    address bob = makeAddr("bob"); // taker

    function setUp() public {
        base = new MockERC20("Base", "BASE", 18);
        quote = new MockERC20("Quote", "QUOTE", 18);
        book = new MiniBook(IERC20(address(base)), IERC20(address(quote)));
        _fund(alice, base, quote, address(book));
        _fund(carol, base, quote, address(book));
        _fund(bob, base, quote, address(book));
    }

    function _fund(address who, MockERC20 a, MockERC20 b, address spender) internal {
        a.mint(who, 1e30);
        b.mint(who, 1e30);
        vm.startPrank(who);
        a.approve(spender, FAR);
        b.approve(spender, FAR);
        vm.stopPrank();
    }

    function _place(address who, bool isBid, uint16 tick, uint64 lots) internal returns (uint32 id) {
        vm.prank(who);
        id = book.placeLimit(isBid, tick, lots, FAR);
    }

    function _buy(uint64 lots, uint16 worst) internal returns (uint64 filled, uint256 out, uint256 fills) {
        vm.prank(bob);
        (filled, out, fills) = book.marketOrder(true, lots, worst, 0, FAR);
    }

    function _sell(uint64 lots, uint16 worst) internal returns (uint64 filled, uint256 out, uint256 fills) {
        vm.prank(bob);
        (filled, out, fills) = book.marketOrder(false, lots, worst, 0, FAR);
    }

    function _q(uint64 lots, uint16 tick) internal pure returns (uint256) {
        return uint256(lots) * tick * 1e12;
    }

    // ---------------------------------------------------------------- construction

    function test_constructor_errors() public {
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        vm.expectRevert(MiniBook.BadDecimals.selector);
        new MiniBook(IERC20(address(base)), IERC20(address(six)));
        vm.expectRevert(MiniBook.IdenticalTokens.selector);
        new MiniBook(IERC20(address(base)), IERC20(address(base)));
    }

    // ---------------------------------------------------------------- place

    function test_place_ask_escrow() public {
        uint32 id = _place(alice, false, 10_001, 500);
        assertEq(id, 1);
        assertEq(base.balanceOf(address(book)), 500 * LOT);
        MiniBook.Order memory o = book.getOrder(id);
        assertEq(o.maker, alice);
        assertEq(o.lots, 500);
        assertEq(o.tick, 10_001);
        assertFalse(o.isBid);
        MiniBook.Level memory lv = book.getLevel(false, 10_001);
        assertEq(lv.head, 1);
        assertEq(lv.tail, 1);
        assertEq(lv.totalLots, 500);
        assertTrue(book.isLive(false, 10_001));
        (bool e, uint16 t) = book.bestAsk();
        assertTrue(e);
        assertEq(t, 10_001);
        assertEq(book.nextOrderId(), 2);
    }

    function test_place_bid_escrow() public {
        _place(alice, true, 9_999, 500);
        assertEq(quote.balanceOf(address(book)), _q(500, 9_999));
        assertEq(book.quoteFor(500, 9_999), _q(500, 9_999));
        (bool e, uint16 t) = book.bestBid();
        assertTrue(e);
        assertEq(t, 9_999);
    }

    function test_place_reverts() public {
        vm.warp(1000);
        vm.startPrank(alice);
        vm.expectRevert(MiniBook.BadTick.selector);
        book.placeLimit(true, 0, 500, FAR);
        vm.expectRevert(MiniBook.TooSmall.selector);
        book.placeLimit(true, 9_999, 99, FAR);
        vm.expectRevert(MiniBook.Expired.selector);
        book.placeLimit(true, 9_999, 500, 999);
        vm.stopPrank();
    }

    function test_place_postOnly_neverCrosses() public {
        _place(alice, false, 10_001, 500);
        vm.startPrank(carol);
        vm.expectRevert(MiniBook.WouldCross.selector);
        book.placeLimit(true, 10_001, 500, FAR);
        vm.expectRevert(MiniBook.WouldCross.selector);
        book.placeLimit(true, 10_500, 500, FAR);
        book.placeLimit(true, 10_000, 500, FAR); // joins inside the spread
        vm.expectRevert(MiniBook.WouldCross.selector);
        book.placeLimit(false, 10_000, 500, FAR);
        vm.expectRevert(MiniBook.WouldCross.selector);
        book.placeLimit(false, 9_000, 500, FAR);
        vm.stopPrank();
    }

    function test_fifo_links() public {
        for (uint256 i; i < 3; ++i) _place(alice, false, 10_001, 100);
        MiniBook.Level memory lv = book.getLevel(false, 10_001);
        assertEq(lv.head, 1);
        assertEq(lv.tail, 3);
        assertEq(lv.totalLots, 300);
        assertEq(book.getOrder(1).next, 2);
        assertEq(book.getOrder(2).prev, 1);
        assertEq(book.getOrder(2).next, 3);
        assertEq(book.getOrder(3).prev, 2);
        assertEq(book.getOrder(3).next, 0);
    }

    // ---------------------------------------------------------------- cancel

    function test_cancel_relinks_and_clears() public {
        uint256 before = base.balanceOf(alice);
        for (uint256 i; i < 3; ++i) _place(alice, false, 10_001, 100);
        vm.startPrank(alice);
        book.cancel(2); // middle
        assertEq(book.getOrder(1).next, 3);
        assertEq(book.getOrder(3).prev, 1);
        assertEq(book.getLevel(false, 10_001).totalLots, 200);
        book.cancel(1); // head
        assertEq(book.getLevel(false, 10_001).head, 3);
        assertEq(book.getOrder(3).prev, 0);
        book.cancel(3); // last
        vm.stopPrank();
        MiniBook.Level memory lv = book.getLevel(false, 10_001);
        assertEq(lv.head, 0);
        assertEq(lv.tail, 0);
        assertEq(lv.totalLots, 0);
        assertFalse(book.isLive(false, 10_001));
        (bool e,) = book.bestAsk();
        assertFalse(e);
        assertEq(base.balanceOf(alice), before);
        assertEq(base.balanceOf(address(book)), 0);
    }

    function test_cancel_tail_relinks() public {
        _place(alice, true, 9_999, 100);
        _place(alice, true, 9_999, 100);
        vm.prank(alice);
        book.cancel(2);
        assertEq(book.getLevel(true, 9_999).tail, 1);
        assertEq(book.getOrder(1).next, 0);
    }

    /// Review Focus 4.
    function test_cancel_notOwner_or_unknown_reverts() public {
        _place(alice, false, 10_001, 100);
        vm.prank(bob);
        vm.expectRevert(MiniBook.NotOwner.selector);
        book.cancel(1);
        vm.startPrank(alice);
        vm.expectRevert(MiniBook.UnknownOrder.selector);
        book.cancel(2); // never placed
        book.cancel(1);
        vm.expectRevert(MiniBook.UnknownOrder.selector);
        book.cancel(1); // already cancelled
        vm.stopPrank();
        _place(alice, false, 10_001, 100);
        _buy(100, 10_001);
        vm.prank(alice);
        vm.expectRevert(MiniBook.UnknownOrder.selector);
        book.cancel(2); // already filled
    }

    // ---------------------------------------------------------------- market

    function test_market_buy_oneFill() public {
        _place(alice, false, 10_001, 500);
        uint256 q0 = quote.balanceOf(bob);
        uint256 b0 = base.balanceOf(bob);
        (uint64 filled, uint256 out, uint256 fills) = _buy(500, 10_001);
        assertEq(filled, 500);
        assertEq(out, 500 * LOT);
        assertEq(fills, 1);
        assertEq(q0 - quote.balanceOf(bob), _q(500, 10_001));
        assertEq(base.balanceOf(bob) - b0, 500 * LOT);
        assertEq(book.credit(alice, IERC20(address(quote))), _q(500, 10_001));
        assertEq(base.balanceOf(address(book)), 0);
        assertEq(book.getOrder(1).maker, address(0));
        assertFalse(book.isLive(false, 10_001));
    }

    function test_market_sell_oneFill() public {
        _place(alice, true, 9_999, 500);
        uint256 q0 = quote.balanceOf(bob);
        (uint64 filled, uint256 out,) = _sell(500, 1);
        assertEq(filled, 500);
        assertEq(out, _q(500, 9_999));
        assertEq(quote.balanceOf(bob) - q0, out);
        assertEq(book.credit(alice, IERC20(address(base))), 500 * LOT);
    }

    function test_market_partialMaker() public {
        _place(alice, false, 10_001, 500);
        _buy(200, 10_001);
        assertEq(book.getOrder(1).lots, 300);
        assertEq(book.getLevel(false, 10_001).totalLots, 300);
        assertEq(base.balanceOf(address(book)), 300 * LOT);
        assertEq(book.credit(alice, IERC20(address(quote))), _q(200, 10_001));
    }

    function test_market_walksLevels_and_autoCancelsDust() public {
        _place(alice, false, 10_003, 100);
        _place(alice, false, 10_001, 100);
        _place(alice, false, 10_002, 100);
        uint256 q0 = quote.balanceOf(bob);
        vm.expectEmit(address(book));
        emit MiniBook.Filled(1, alice, bob, 10_003, 50);
        vm.expectEmit(address(book));
        emit MiniBook.RemainderCancelled(1, alice, 50);
        (uint64 filled, uint256 out, uint256 fills) = _buy(250, 10_100);
        assertEq(filled, 250);
        assertEq(out, 250 * LOT);
        assertEq(fills, 3);
        assertEq(q0 - quote.balanceOf(bob), _q(100, 10_001) + _q(100, 10_002) + _q(50, 10_003));
        // 50 lots left at 10,003 is below the minimum: cancelled, escrow credited back.
        assertEq(book.credit(alice, IERC20(address(base))), 50 * LOT);
        assertFalse(book.isLive(false, 10_003));
    }

    function test_market_sell_autoCancelsBidRemainder() public {
        _place(alice, true, 9_999, 150);
        vm.expectEmit(address(book));
        emit MiniBook.RemainderCancelled(1, alice, 50);
        (uint64 filled, uint256 out,) = _sell(100, 9_000);
        assertEq(filled, 100);
        assertEq(out, _q(100, 9_999));
        assertEq(book.credit(alice, IERC20(address(base))), 100 * LOT);
        assertEq(book.credit(alice, IERC20(address(quote))), _q(50, 9_999));
        assertFalse(book.isLive(true, 9_999));
        assertEq(quote.balanceOf(address(book)), _q(50, 9_999));
    }

    function test_market_fifoWithinTick() public {
        _place(alice, false, 10_001, 200);
        _place(carol, false, 10_001, 200);
        _buy(200, 10_001);
        assertEq(book.credit(alice, IERC20(address(quote))), _q(200, 10_001));
        assertEq(book.credit(carol, IERC20(address(quote))), 0);
        assertEq(book.getOrder(2).lots, 200);
        assertEq(book.getOrder(2).prev, 0);
        assertEq(book.getLevel(false, 10_001).head, 2);
    }

    function test_market_stopsAtFillCap() public {
        for (uint16 i; i < 40; ++i) _place(alice, false, 10_001 + i, 100);
        (uint64 filled,, uint256 fills) = _buy(4_000, 65_535);
        assertEq(fills, 32);
        assertEq(filled, 3_200);
        (bool e, uint16 t) = book.bestAsk();
        assertTrue(e);
        assertEq(t, 10_033);
        assertEq(book.getLevel(false, 10_033).totalLots, 100);
    }

    function test_market_worstTickAndMinOut() public {
        _place(alice, false, 10_001, 100);
        _place(alice, false, 10_005, 100);
        (uint64 filled,, uint256 fills) = _buy(200, 10_003);
        assertEq(filled, 100);
        assertEq(fills, 1);
        vm.prank(bob);
        vm.expectRevert(MiniBook.InsufficientOutput.selector);
        book.marketOrder(true, 100, 10_005, 100 * LOT + 1, FAR);
        assertEq(book.getLevel(false, 10_005).totalLots, 100); // unchanged
    }

    /// Review Focus 3.
    function test_market_nothingFilled_reverts() public {
        uint256 q0 = quote.balanceOf(bob);
        vm.startPrank(bob);
        vm.expectRevert(MiniBook.NothingFilled.selector);
        book.marketOrder(true, 100, 65_535, 0, FAR); // empty side
        vm.stopPrank();
        _place(alice, false, 10_001, 100);
        vm.startPrank(bob);
        vm.expectRevert(MiniBook.NothingFilled.selector);
        book.marketOrder(true, 100, 10_000, 0, FAR); // worst tick below best ask
        vm.expectRevert(MiniBook.ZeroAmount.selector);
        book.marketOrder(true, 0, 65_535, 0, FAR);
        vm.stopPrank();
        vm.warp(1000);
        vm.prank(bob);
        vm.expectRevert(MiniBook.Expired.selector);
        book.marketOrder(true, 100, 65_535, 0, 999);
        assertEq(quote.balanceOf(bob), q0);
    }

    /// Review Focus 5: self-trade is allowed and leaves the trader's total unchanged.
    function test_selfTrade_conserves() public {
        uint256 b0 = base.balanceOf(alice);
        uint256 q0 = quote.balanceOf(alice);
        _place(alice, false, 10_001, 500);
        vm.prank(alice);
        book.marketOrder(true, 500, 10_001, 0, FAR);
        vm.prank(alice);
        book.withdraw(IERC20(address(quote)));
        assertEq(base.balanceOf(alice), b0);
        assertEq(quote.balanceOf(alice), q0);
    }

    function test_withdraw() public {
        _place(alice, false, 10_001, 500);
        _buy(500, 10_001);
        uint256 q0 = quote.balanceOf(alice);
        vm.startPrank(alice);
        assertEq(book.withdraw(IERC20(address(quote))), _q(500, 10_001));
        assertEq(quote.balanceOf(alice) - q0, _q(500, 10_001));
        vm.expectRevert(MiniBook.NothingToWithdraw.selector);
        book.withdraw(IERC20(address(quote)));
        vm.expectRevert(MiniBook.NothingToWithdraw.selector);
        book.withdraw(IERC20(address(0xdead)));
        vm.stopPrank();
        assertEq(quote.balanceOf(address(book)), 0);
    }

    /// Every state-changing function, re-entered from every other one through a hook token.
    function test_reentrancy_blocked_allPairs() public {
        ReentrantERC20 hook = new ReentrantERC20();
        IERC20 hookToken = IERC20(address(hook));
        MiniBook b = new MiniBook(hookToken, IERC20(address(quote)));
        _fund(alice, hook, quote, address(b));
        _fund(bob, hook, quote, address(b));
        vm.startPrank(alice);
        b.placeLimit(false, 10_001, 500, FAR); // id 1, cancelled below
        b.placeLimit(true, 9_999, 100, FAR);
        vm.stopPrank();
        vm.prank(bob);
        b.marketOrder(false, 100, 9_999, 0, FAR); // alice now has hook-token credit

        bytes[4] memory fns = [
            abi.encodeCall(MiniBook.placeLimit, (false, 10_002, 100, FAR)),
            abi.encodeCall(MiniBook.cancel, (1)),
            abi.encodeCall(MiniBook.withdraw, (hookToken)),
            abi.encodeCall(MiniBook.marketOrder, (true, 100, 10_001, 0, FAR))
        ];
        for (uint256 outer; outer < 4; ++outer) {
            for (uint256 inner; inner < 4; ++inner) {
                hook.arm(address(b), fns[inner]);
                vm.prank(outer == 3 ? bob : alice);
                (bool ok, bytes memory ret) = address(b).call(fns[outer]);
                assertFalse(ok, "re-entry went through");
                assertEq(bytes4(ret), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
            }
        }
        // Control: with the hook disarmed the same calls succeed (market first, it needs order 1).
        hook.arm(address(0), "");
        for (uint256 i = 4; i > 0; --i) {
            vm.prank(i == 4 ? bob : alice);
            (bool ok,) = address(b).call(fns[i - 1]);
            assertTrue(ok, "control call failed");
        }
    }

    // ---------------------------------------------------------------- known limits (docs/security-review.md)

    /// Griefing limit of the auto-cancel rule: 1 lot removes a 100-lot order. The maker loses queue
    /// position and gas, but no funds.
    function test_knockout_oneLotRemovesMinimumOrder() public {
        uint256 b0 = base.balanceOf(alice);
        _place(alice, false, 10_001, 100);
        _buy(1, 10_001);
        assertFalse(book.isLive(false, 10_001));
        vm.startPrank(alice);
        book.withdraw(IERC20(address(base)));
        assertEq(book.withdraw(IERC20(address(quote))), _q(1, 10_001));
        vm.stopPrank();
        assertEq(b0 - base.balanceOf(alice), LOT); // sold exactly 1 lot, the rest came back
    }

    /// The same holds for an order of any size: a take that leaves 1-99 lots removes it. The taker
    /// must buy everything but that remainder, so at most 99 lots are knocked out per maker order.
    function testFuzz_knockout_anySize(uint64 lots, uint64 rest) public {
        lots = uint64(bound(lots, 100, 1e9));
        rest = uint64(bound(rest, 1, 99));
        _place(alice, false, 10_001, lots);
        (uint64 filled,,) = _buy(lots - rest, 10_001);
        assertEq(filled, lots - rest);
        assertFalse(book.isLive(false, 10_001));
        assertEq(book.credit(alice, IERC20(address(base))), uint256(rest) * LOT);
    }

    /// A maker's order in the mempool can be made to revert: someone rests the other side at its price.
    function test_frontRun_postOnlyOrderReverts() public {
        _place(bob, true, 10_000, 100); // seen alice's pending ask at 10,000
        vm.prank(alice);
        vm.expectRevert(MiniBook.WouldCross.selector);
        book.placeLimit(false, 10_000, 5_000, FAR);
    }

    /// A maker who sees a pending take can cancel and re-quote up to the taker's limit. For a
    /// buy, `worstTick` is the only price protection: `minOut` is in BASE and limits quantity.
    function test_frontRun_makerRequotesUpToWorstTick() public {
        _place(alice, false, 10_001, 500);
        vm.startPrank(alice); // seen bob's pending buy with worstTick 10,050
        book.cancel(1);
        book.placeLimit(false, 10_050, 500, FAR);
        vm.stopPrank();
        uint256 q0 = quote.balanceOf(bob);
        _buy(500, 10_050);
        assertEq(q0 - quote.balanceOf(bob), _q(500, 10_050)); // 49 ticks worse than quoted
    }

    /// For a sell, `minOut` is in QUOTE, so it protects the price as well as `worstTick` does.
    function test_frontRun_sellMinOutProtects() public {
        _place(alice, true, 9_999, 500);
        vm.startPrank(alice); // seen bob's pending sell with worstTick 9,950
        book.cancel(1);
        book.placeLimit(true, 9_950, 500, FAR);
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert(MiniBook.InsufficientOutput.selector);
        book.marketOrder(false, 500, 9_950, _q(500, 9_999), FAR);
    }

    /// A minimum ask at tick 1 blocks every bid until someone takes it, which costs almost nothing.
    /// It can only be placed while no bid is resting.
    function test_extremeTick_blocksOtherSideUntilTaken() public {
        _place(alice, false, 1, 100);
        vm.prank(carol);
        vm.expectRevert(MiniBook.WouldCross.selector);
        book.placeLimit(true, 9_999, 100, FAR);
        uint256 q0 = quote.balanceOf(bob);
        _buy(100, 1);
        assertEq(q0 - quote.balanceOf(bob), _q(100, 1)); // 0.0001 QUOTE for 0.1 BASE
        _place(carol, true, 9_999, 100);
    }

    /// The deadline guards the placement only: a resting order stays fillable until cancelled.
    function test_restingOrder_hasNoExpiry() public {
        vm.prank(alice);
        book.placeLimit(false, 10_001, 100, block.timestamp + 1);
        vm.warp(block.timestamp + 365 days);
        (uint64 filled,,) = _buy(100, 10_001);
        assertEq(filled, 100);
    }

    /// After 2^32 - 2 orders (ids start at 1) no new order can be placed; everything else keeps working.
    function test_orderIdExhaustion_onlyStopsPlacing() public {
        _place(alice, false, 10_001, 100);
        _place(alice, false, 10_002, 100);
        stdstore.enable_packed_slots().target(address(book)).sig("nextOrderId()").checked_write(type(uint32).max);
        vm.prank(alice);
        vm.expectRevert(stdError.arithmeticError);
        book.placeLimit(false, 10_003, 100, FAR);
        _buy(100, 10_001);
        vm.startPrank(alice);
        book.cancel(2);
        book.withdraw(IERC20(address(quote)));
        vm.stopPrank();
    }

    /// Unsupported: with a fee-on-transfer token the book receives less than it records as escrow.
    function test_unsupported_feeOnTransfer_underfunds() public {
        FeeOnTransferERC20 fee = new FeeOnTransferERC20();
        MiniBook b = new MiniBook(IERC20(address(fee)), IERC20(address(quote)));
        _fund(alice, fee, quote, address(b));
        vm.startPrank(alice);
        b.placeLimit(false, 10_001, 500, FAR);
        assertEq(fee.balanceOf(address(b)), 495 * LOT); // owes 500
        vm.expectPartialRevert(IERC20Errors.ERC20InsufficientBalance.selector);
        b.cancel(1);
        vm.stopPrank();
    }

    /// Unsupported: a negative rebase leaves the last maker to exit unpaid.
    function test_unsupported_rebase_lastMakerUnpaid() public {
        RebasingERC20 reb = new RebasingERC20();
        MiniBook b = new MiniBook(IERC20(address(reb)), IERC20(address(quote)));
        _fund(alice, reb, quote, address(b));
        _fund(carol, reb, quote, address(b));
        vm.prank(alice);
        b.placeLimit(false, 10_001, 500, FAR);
        vm.prank(carol);
        b.placeLimit(false, 10_001, 500, FAR);
        reb.slash(address(b), 1_000); // -10%
        vm.prank(alice);
        b.cancel(1); // first out is paid in full
        vm.prank(carol);
        vm.expectPartialRevert(IERC20Errors.ERC20InsufficientBalance.selector);
        b.cancel(2);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_placeCancel_escrowExact(bool isBid, uint16 tick, uint64 lots) public {
        tick = uint16(bound(tick, 1, 65_535));
        lots = uint64(bound(lots, 100, 1e12));
        MockERC20 t = isBid ? quote : base;
        uint256 expected = isBid ? _q(lots, tick) : uint256(lots) * LOT;
        uint256 b0 = t.balanceOf(alice);
        uint32 id = _place(alice, isBid, tick, lots);
        assertEq(t.balanceOf(address(book)), expected);
        assertEq(book.getLevel(isBid, tick).totalLots, lots);
        assertTrue(book.isLive(isBid, tick));
        vm.prank(alice);
        book.cancel(id);
        assertEq(t.balanceOf(alice), b0);
        assertEq(t.balanceOf(address(book)), 0);
        assertFalse(book.isLive(isBid, tick));
    }

    /// Payment and output match a hand-walk of the levels; unfilled lots cost nothing.
    function testFuzz_market_payoutExact(bool isBuy, uint64 lots, uint64[5] memory sizes) public {
        uint256 avail;
        for (uint256 i; i < 5; ++i) {
            sizes[i] = uint64(bound(sizes[i], 100, 10_000));
            _place(alice, !isBuy, isBuy ? uint16(10_001 + i) : uint16(9_999 - i), sizes[i]);
            avail += sizes[i];
        }
        lots = uint64(bound(lots, 1, avail + 5_000));
        uint256 left = lots;
        uint256 quoteSum;
        for (uint256 i; i < 5 && left > 0; ++i) {
            uint256 f = left < sizes[i] ? left : sizes[i];
            quoteSum += f * (isBuy ? 10_001 + i : 9_999 - i) * 1e12;
            left -= f;
        }
        uint256 filledExp = uint256(lots) - left;
        (MockERC20 tIn, MockERC20 tOut) = isBuy ? (quote, base) : (base, quote);
        uint256 in0 = tIn.balanceOf(bob);
        uint256 out0 = tOut.balanceOf(bob);
        (uint64 filled, uint256 out,) = isBuy ? _buy(lots, 65_535) : _sell(lots, 1);
        assertEq(filled, filledExp);
        assertEq(out, isBuy ? filledExp * LOT : quoteSum);
        assertEq(tOut.balanceOf(bob) - out0, out);
        assertEq(in0 - tIn.balanceOf(bob), isBuy ? quoteSum : filledExp * LOT);
    }

    function testFuzz_market_neverExceedsCap(uint8 n, uint64 lots) public {
        n = uint8(bound(n, 1, 50));
        lots = uint64(bound(lots, 1, 6_000));
        for (uint16 i; i < n; ++i) _place(alice, false, 10_001 + (i % 10), 100);
        (uint64 filled,, uint256 fills) = _buy(lots, 65_535);
        assertLe(fills, 32);
        uint256 cap = 100 * uint256(n < 32 ? n : 32);
        assertEq(filled, lots < cap ? lots : cap);
    }

    function testFuzz_withdraw_exact(uint64 lots) public {
        lots = uint64(bound(lots, 100, 1e9));
        _place(alice, true, 9_999, lots);
        _sell(lots, 1);
        uint256 b0 = base.balanceOf(alice);
        vm.prank(alice);
        assertEq(book.withdraw(IERC20(address(base))), uint256(lots) * LOT);
        assertEq(base.balanceOf(alice) - b0, uint256(lots) * LOT);
        assertEq(base.balanceOf(address(book)), 0);
    }
}
