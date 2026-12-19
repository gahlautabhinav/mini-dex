// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {MiniBook} from "../../src/MiniBook.sol";
import {BenchBase} from "./BenchBase.sol";

/// Dust-wall griefing (docs/preregistration.md): 32 minimum-size asks inside the spread force a
/// large taker into a second call. Writes what each side pays to results/dustwall.json.
contract DustWallBench is BenchBase {
    MiniBook book;

    function setUp() public override {
        super.setUp();
        // The pre-registered shape (502.525 BASE per tick, 2-tick spread around mid 10,000),
        // truncated to 10 ticks per side: a 1,000 BASE order only reaches 2 of them.
        uint64 s = _equalCapitalLots(200);
        book = _uniformBook(10, s, s);
    }

    function test_dustWall() public {
        uint256 snap = vm.snapshotState();
        // Worst case for the taker: 32 distinct addresses, so every fill writes a fresh credit slot.
        // This is the case the pre-registered estimate (about 3.7x) describes.
        string memory many = _wall(true);
        vm.revertToState(snap);
        // One attacker address: 31 of the 32 credit writes hit a warm slot, so the taker pays less.
        string memory one = _wall(false);
        vm.serializeString("dustwall", "distinct_addresses_32", many);
        string memory json = vm.serializeString("dustwall", "one_address", one);
        if (_recording()) vm.writeJson(json, "results/dustwall.json");
    }

    /// Attacker gas counts the 32 placements only: funding and approving the addresses is extra.
    function _wall(bool distinct) internal returns (string memory) {
        // Without a wall, 1,000 BASE fills in one call.
        uint256 snap = vm.snapshotState();
        (uint64 filled, uint256 fills, uint256 noWallGas) = _take(1_000_000);
        assertEq(filled, 1_000_000);
        assertEq(fills, 2);
        vm.revertToState(snap);

        // The wall: 32 orders of 0.1 BASE at the empty mid tick, ahead of every real ask.
        uint256 attackerGas;
        address who;
        for (uint160 i; i < 32; ++i) {
            if (distinct || i == 0) {
                who = address(0x30_0000 + i);
                _fund(who, address(book));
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
        assertGt(attackerGas, takerExtra);
        vm.serializeUint("wall", "attacker_gas_net", attackerGas);
        vm.serializeUint("wall", "taker_extra_gas_net", takerExtra);
        return vm.serializeUint("wall", "ratio_x100", attackerGas * 100 / takerExtra);
    }

    function _take(uint64 lots) internal returns (uint64 filled, uint256 fills, uint256 net) {
        vm.prank(taker);
        (filled,, fills) = book.marketOrder(true, lots, 10_200, 0, block.timestamp + 1);
        (, net) = _receiptGas();
    }
}
