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
        // The pre-registered shape (502.525 BASE per tick, 2-tick spread around mid 10,000),
        // truncated to 10 ticks per side: a 1,000 BASE order only reaches 2 of them.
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

    /// Worst case for the taker: 32 distinct addresses, so every fill writes a fresh credit slot.
    /// This is the case the pre-registered estimate describes.
    function test_dustWall_distinctAddresses() public {
        _wall(true);
    }

    /// One attacker address: 31 of the 32 credit writes hit a warm slot, so the taker pays less.
    function test_dustWall_oneAddress() public {
        _wall(false);
    }

    /// Attacker gas counts the 32 placements only: funding and approving the addresses is extra.
    function _wall(bool distinct) internal {
        // Without a wall, 1,000 BASE fills in one call.
        uint256 snap = vm.snapshotState();
        (uint64 filled, uint256 fills, uint256 noWallGas) = _take(1_000_000);
        assertEq(filled, 1_000_000);
        assertEq(fills, 2);
        vm.revertToState(snap);

        // The wall: 32 orders of 0.1 BASE at the empty mid tick, ahead of every real ask.
        uint256 attackerGas;
        for (uint256 i; i < 32; ++i) {
            address who = attacker;
            if (distinct) {
                who = address(uint160(0x30_000 + i));
                _fund(who);
            }
            vm.prank(who);
            book.placeLimit(false, 10_000, 100, block.timestamp + 1);
            (, uint256 net) = _receiptGas();
            attackerGas += net;
        }

        uint256 wallCallGas;
        (filled, fills, wallCallGas) = _take(1_000_000);
        assertEq(fills, 32, "first call stops at the cap");
        assertEq(filled, 3_200, "first call only clears the wall: 3.2 BASE");

        uint256 secondCallGas;
        (filled, fills, secondCallGas) = _take(1_000_000 - 3_200);
        assertEq(filled, 996_800, "second call completes the trade");
        assertEq(fills, 2);

        uint256 takerExtra = wallCallGas + secondCallGas - noWallGas;
        console2.log("attacker gas, 32 placements", attackerGas);
        console2.log("taker extra gas vs no wall", takerExtra);
        console2.log("attacker/taker gas ratio x100", attackerGas * 100 / takerExtra);
        assertGt(attackerGas, takerExtra);
    }

    function _take(uint64 lots) internal returns (uint64 filled, uint256 fills, uint256 net) {
        vm.prank(taker);
        (filled,, fills) = book.marketOrder(true, lots, 10_200, 0, block.timestamp + 1);
        (, net) = _receiptGas();
    }
}
