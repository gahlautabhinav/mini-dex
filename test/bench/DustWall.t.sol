// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {console2} from "forge-std/Test.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {BenchBase} from "./BenchBase.sol";
import {WallBatcher, WallMaker} from "./Attackers.sol";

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
        // Distinct addresses are the worst case for the taker: every fill writes a fresh credit
        // slot. That, with one transaction per placement, is what the pre-registered estimate
        // (about 3.7x) describes. Batching is the worst case overall: the attacker pays the base
        // cost once and its storage slots stay warm.
        _case("distinct_addresses_32", true, false);
        _case("one_address", false, false);
        _case("distinct_addresses_32_batched", true, true);
        string memory json = _case("one_address_batched", false, true);
        if (_recording()) vm.writeJson(json, "results/dustwall.json");
    }

    /// Attacker gas counts the 32 placements only: deploying, funding and approving are extra.
    function _case(string memory name, bool distinct, bool batched) internal returns (string memory) {
        uint256 snap = vm.snapshotState();
        (uint64 filled, uint256 fills, uint256 noWallGas) = _take(1_000_000);
        assertEq(filled, 1_000_000); // without a wall, 1,000 BASE fills in one call
        assertEq(fills, 2);
        vm.revertToState(snap);

        uint256 attackerGas = _build(distinct, batched);

        // Mode 1: a minOut for the full size. The take reverts, and the wall is still there.
        vm.prank(taker);
        vm.expectRevert(MiniBook.InsufficientOutput.selector);
        book.marketOrder(true, 1_000_000, 10_200, 1_000e18, block.timestamp + 1);
        uint256 revertedGas = _revertedTakeGas();
        assertEq(book.getLevel(false, MID).totalLots, 3_200, "the wall survives a reverted take");

        // Mode 2: the taker accepts a partial fill and sends a second call.
        uint256 wallCallGas;
        (filled, fills, wallCallGas) = _take(1_000_000);
        assertEq(fills, 32, "first call stops at the cap");
        assertEq(filled, 3_200, "first call only clears the wall: 3.2 BASE");
        uint256 secondCallGas;
        (filled, fills, secondCallGas) = _take(1_000_000 - 3_200);
        assertEq(filled, 996_800, "second call completes the trade");
        assertEq(fills, 2);
        uint256 takerExtra = wallCallGas + secondCallGas - noWallGas;

        vm.revertToState(snap);
        vm.serializeUint("wall", "attacker_gas_net", attackerGas);
        vm.serializeUint("wall", "taker_extra_gas_net", takerExtra);
        vm.serializeUint("wall", "reverted_take_gas_net", revertedGas);
        string memory row = vm.serializeUint("wall", "ratio_x100", attackerGas * 100 / takerExtra);
        console2.log(name, attackerGas, takerExtra, revertedGas);
        return vm.serializeString("dustwall", name, row);
    }

    /// 32 orders of 0.1 BASE at the empty mid tick, ahead of every real ask.
    function _build(bool distinct, bool batched) internal returns (uint256 gasNet) {
        WallMaker[] memory makers = new WallMaker[](32);
        for (uint256 i; i < 32; ++i) {
            if (distinct || i == 0) {
                makers[i] = new WallMaker(book, base, quote);
                base.mint(address(makers[i]), 1e30);
                quote.mint(address(makers[i]), 1e30);
            } else {
                makers[i] = makers[0];
            }
        }
        if (batched) {
            WallBatcher batcher = new WallBatcher();
            batcher.build(makers, MID);
            (, gasNet) = _receiptGas();
        } else {
            for (uint256 i; i < 32; ++i) {
                vm.prank(address(makers[i])); // a plain account sending one transaction per order
                book.placeLimit(false, MID, 100, block.timestamp + 1);
                (, uint256 net) = _receiptGas();
                gasNet += net;
            }
        }
    }

    /// Gas of the reverted full-size take. A reverted transaction gets no refund, so gross = net.
    function _revertedTakeGas() internal returns (uint256 gross) {
        vm.prank(taker);
        (bool ok,) = address(book).call(
            abi.encodeCall(MiniBook.marketOrder, (true, 1_000_000, 10_200, 1_000e18, block.timestamp + 1))
        );
        assertFalse(ok);
        (gross,) = _receiptGas();
    }

    function _take(uint64 lots) internal returns (uint64 filled, uint256 fills, uint256 net) {
        vm.prank(taker);
        (filled,, fills) = book.marketOrder(true, lots, 10_200, 0, block.timestamp + 1);
        (, net) = _receiptGas();
    }
}
