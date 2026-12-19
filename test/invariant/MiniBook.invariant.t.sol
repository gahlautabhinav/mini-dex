// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {BookHandler} from "./BookHandler.sol";

/// Pre-registered properties 5-11 (docs/preregistration.md).
/// The handler never reverts by design, so any revert here is a real failure.
/// forge-config: default.invariant.fail-on-revert = true
contract MiniBookInvariant is Test {
    MockERC20 base;
    MockERC20 quote;
    MiniBook book;
    BookHandler handler;
    uint16 lo;
    uint16 hi;

    function setUp() public {
        base = new MockERC20("Base", "BASE", 18);
        quote = new MockERC20("Quote", "QUOTE", 18);
        book = new MiniBook(IERC20(address(base)), IERC20(address(quote)));
        handler = new BookHandler(book, base, quote);
        (lo, hi) = (handler.LO(), handler.HI());

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = BookHandler.place.selector;
        selectors[1] = BookHandler.cancel.selector;
        selectors[2] = BookHandler.market.selector;
        selectors[3] = BookHandler.withdraw.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// Test quality gate and optional recording, as in MiniPoolInvariant.
    function afterInvariant() public {
        string[4] memory actions = ["place", "cancel", "market", "withdraw"];
        bool record = vm.envOr("MINIDEX_RECORD", false);
        for (uint256 i; i < 4; ++i) {
            (uint256 c, uint256 sk) = handler.stats(actions[i]);
            if (c >= 20) assertLe(sk * 2, c, actions[i]);
            if (record) {
                vm.writeLine(
                    "results/invariants/book.csv",
                    string.concat(actions[i], ",", vm.toString(c), ",", vm.toString(sk))
                );
            }
        }
        // Evidence that invariants 8 and 9 are not vacuous in this run.
        if (record) {
            vm.writeLine("results/invariants/book.csv", string.concat("maxFills,", vm.toString(handler.maxFillsSeen()), ",0"));
            vm.writeLine(
                "results/invariants/book.csv",
                string.concat("crossingAttempts,", vm.toString(handler.crossingAttempts()), ",0")
            );
        }
    }

    /// 5. Per token: book balance = escrow of open orders + maker credits.
    /// 6. Per tick: level total = sum of its orders, walked head -> tail along the FIFO links.
    /// 7. Bitmap bit set <=> level non-empty.
    /// 11. No resting order below MIN_ORDER_LOTS.
    /// One pass over the live orders covers all four, so the campaign stays fast.
    function invariant_escrowLevelsBitmapDust() public view {
        uint256 span = uint256(hi) - lo + 1;
        uint256[] memory sums = new uint256[](span * 2); // asks, then bids
        uint256 escrowBase;
        uint256 escrowQuote;
        uint256 n = handler.liveCount();
        for (uint256 i; i < n; ++i) {
            MiniBook.Order memory o = book.getOrder(handler.liveId(i));
            assertTrue(o.maker != address(0), "live id is open");
            assertGe(o.lots, book.MIN_ORDER_LOTS(), "dust resting");
            if (o.isBid) escrowQuote += book.quoteFor(o.lots, o.tick);
            else escrowBase += uint256(o.lots) * book.LOT();
            sums[(o.isBid ? span : 0) + o.tick - lo] += o.lots;
        }

        uint256 creditBase;
        uint256 creditQuote;
        for (uint256 i; i < 4; ++i) {
            creditBase += book.credit(handler.actors(i), IERC20(address(base)));
            creditQuote += book.credit(handler.actors(i), IERC20(address(quote)));
        }
        assertEq(base.balanceOf(address(book)), escrowBase + creditBase, "base escrow");
        assertEq(quote.balanceOf(address(book)), escrowQuote + creditQuote, "quote escrow");

        for (uint256 i; i < span * 2; ++i) {
            bool isBid = i >= span;
            uint16 tick = uint16(lo + (i % span));
            MiniBook.Level memory lv = book.getLevel(isBid, tick);
            assertEq(lv.totalLots, sums[i], "level total");
            assertEq(book.isLive(isBid, tick), sums[i] > 0, "bitmap bit");
            if (sums[i] > 0) _walk(lv, sums[i]);
        }
    }

    function _walk(MiniBook.Level memory lv, uint256 expected) internal view {
        uint256 sum;
        uint32 prev;
        uint32 id = lv.head;
        while (id != 0) {
            MiniBook.Order memory o = book.getOrder(id);
            assertEq(o.prev, prev, "fifo prev link");
            assertLt(prev, id, "time priority: ids grow along the queue");
            sum += o.lots;
            (prev, id) = (id, o.next);
        }
        assertEq(prev, lv.tail, "fifo tail");
        assertEq(sum, expected, "fifo sum");
    }

    /// 8. Never crossed: best bid < best ask, and no crossing limit order was ever accepted.
    function invariant_neverCrossed() public view {
        assertFalse(handler.crossingAccepted(), "crossing order accepted");
        (bool b, uint16 bid) = book.bestBid();
        (bool a, uint16 ask) = book.bestAsk();
        if (a && b) assertLt(bid, ask);
    }

    /// 9. No market order touched more than MAX_FILLS maker orders.
    function invariant_fillCap() public view {
        assertLe(handler.maxFillsSeen(), book.MAX_FILLS());
    }

    /// 10. Per token: actors + book = total minted.
    function invariant_conservation() public view {
        uint256 b = base.balanceOf(address(book));
        uint256 q = quote.balanceOf(address(book));
        for (uint256 i; i < 4; ++i) {
            b += base.balanceOf(handler.actors(i));
            q += quote.balanceOf(handler.actors(i));
        }
        assertEq(b, base.totalSupply());
        assertEq(q, quote.totalSupply());
    }
}
