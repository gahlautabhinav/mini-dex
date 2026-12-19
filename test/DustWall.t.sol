// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniBook} from "../src/MiniBook.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {GasLib} from "./bench/GasLib.sol";

/// Dust-wall griefing (docs/preregistration.md): 32 minimum-size asks inside the spread force a
/// large taker into a second call. Measures what each side pays, in receipt-equivalent gas.
contract DustWallTest is GasLib {
    uint256 constant FAR = type(uint256).max;
    uint64 constant TICK_LOTS = 502_525; // 502.525 BASE per tick, the pre-registered book shape

    MockERC20 base;
    MockERC20 quote;
    MiniBook book;
    address attacker = makeAddr("attacker");
    address taker = makeAddr("taker");

    function setUp() public {
        base = new MockERC20("Base", "BASE", 18);
        quote = new MockERC20("Quote", "QUOTE", 18);
        book = new MiniBook(IERC20(address(base)), IERC20(address(quote)));
        _fund(attacker);
        _fund(taker);
        // Best bid 9,999 and asks from 10,001: the pre-registered 2-tick spread around mid 10,000.
        for (uint16 i; i < 10; ++i) {
            address m = address(uint160(0x20_000 + i));
            _fund(m);
            vm.startPrank(m);
            book.placeLimit(true, 9_999 - i, TICK_LOTS, FAR);
            book.placeLimit(false, 10_001 + i, TICK_LOTS, FAR);
            vm.stopPrank();
        }
    }

    function _fund(address who) internal {
        base.mint(who, 1e24);
        quote.mint(who, 1e24);
        vm.startPrank(who);
        base.approve(address(book), FAR);
        quote.approve(address(book), FAR);
        vm.stopPrank();
    }

    function test_dustWall_forcesSecondCall_and_costs() public {
        // Without a wall, 1,000 BASE fills in one call.
        uint256 snap = vm.snapshotState();
        vm.prank(taker);
        (uint64 filled,, uint256 fills) = book.marketOrder(true, 1_000_000, 10_200, 0, block.timestamp + 1);
        (, uint256 noWallGas) = _receiptGas();
        assertEq(filled, 1_000_000);
        assertEq(fills, 2);
        vm.revertToState(snap);

        // The wall: 32 orders of 0.1 BASE at the empty mid tick, ahead of every real ask.
        uint256 attackerGas;
        for (uint256 i; i < 32; ++i) {
            vm.prank(attacker);
            book.placeLimit(false, 10_000, 100, block.timestamp + 1);
            (, uint256 net) = _receiptGas();
            attackerGas += net;
        }

        vm.prank(taker);
        (filled,, fills) = book.marketOrder(true, 1_000_000, 10_200, 0, block.timestamp + 1);
        (, uint256 wallCallGas) = _receiptGas();
        assertEq(fills, 32, "first call stops at the cap");
        assertEq(filled, 3_200, "first call only clears the wall: 3.2 BASE");

        vm.prank(taker);
        (filled,, fills) = book.marketOrder(true, 1_000_000 - 3_200, 10_200, 0, block.timestamp + 1);
        (, uint256 secondCallGas) = _receiptGas();
        assertEq(filled, 996_800, "second call completes the trade");
        assertEq(fills, 2);

        uint256 takerExtra = wallCallGas + secondCallGas - noWallGas;
        console2.log("attacker gas, 32 placements", attackerGas);
        console2.log("taker wall-clearing call", wallCallGas);
        console2.log("taker extra gas vs no wall", takerExtra);
        console2.log("attacker/taker gas ratio x100", attackerGas * 100 / takerExtra);

        // The attacker is not robbed: it sold 3.2 BASE at its own quote, 10.000.
        assertEq(book.credit(attacker, IERC20(address(quote))), 3_200 * uint256(10_000) * 1e12);
        assertGt(attackerGas, takerExtra);
    }
}
