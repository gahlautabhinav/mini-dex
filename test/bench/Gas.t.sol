// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {console2} from "forge-std/Test.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {BenchBase} from "./BenchBase.sol";
import {WallMaker} from "./Attackers.sol";

/// Targets T1-T7 in the pre-registered measurement cases, plus the gas of a knockout (no target,
/// docs/security-review.md). Writes results/gas.json.
contract GasBench is BenchBase {
    string constant OUT = "gas";

    MiniBook book;

    function setUp() public override {
        super.setUp();
        book = _newBook();
        // One bid, so post-only checks read a live side, and 33 asks from distinct makers: one ask
        // is left after 32 fills, so the touched bitmap word never becomes zero.
        _rest(book, true, MID - 1, 100);
        for (uint16 i = 1; i <= 33; ++i) _rest(book, false, MID + i, 100);
    }

    function test_gasTargets() public {
        uint256 snap = vm.snapshotState();

        vm.prank(taker);
        pool.swapExactIn(true, 1e18, 0, taker, block.timestamp + 1);
        uint256 swapNet = _log("swapExactIn");
        vm.revertToState(snap);

        uint256[] memory nets = new uint256[](32);
        for (uint64 k = 1; k <= 32; ++k) {
            snap = vm.snapshotState();
            vm.prank(taker);
            (,, uint256 fills) = book.marketOrder(true, 100 * k, MID + 300, 0, block.timestamp + 1);
            nets[k - 1] = _log(string.concat("market_k", vm.toString(uint256(k))));
            assertEq(fills, k);
            vm.revertToState(snap);
        }
        uint256 slope = _slope(nets);
        vm.serializeUint(OUT, "market_slope_net", slope);
        console2.log("market_slope_net", slope);

        _knockout();

        address maker = makeAddr("maker");
        _fund(maker, address(book));
        vm.prank(maker);
        uint32 id = book.placeLimit(false, MID + 50, 100, block.timestamp + 1); // empty tick, live word
        uint256 placeNet = _log("placeLimit_emptyTick");
        vm.prank(maker);
        book.cancel(id);
        (uint256 gross, uint256 cancelNet) = _receiptGas();
        console2.log("cancel_soleOrder", gross, cancelNet);
        string memory json = vm.serializeString(OUT, "cancel_soleOrder", _pair(gross, cancelNet));

        // Record first, so that a missed target is written down as a miss before the test fails.
        if (_recording()) vm.writeJson(json, "results/gas.json");
        assertLe(swapNet, 101_876, "T1");
        assertLe(swapNet, 80_000, "T2");
        assertLe(nets[0], 110_000, "T3");
        assertLe(slope, 40_000, "T4");
        assertLe(nets[31], 1_500_000, "T5");
        assertLe(placeNet, 150_000, "T6");
        assertLe(cancelNet, 70_000, "T7");
    }

    /// A 1-lot buy auto-cancels a 100-lot ask. Attacker: the take. Victim: its placement (the same
    /// call as placeLimit_emptyTick) is wasted, and it must withdraw the returned escrow.
    function _knockout() internal {
        uint256 snap = vm.snapshotState();
        address victim = book.getOrder(book.getLevel(false, MID + 1).head).maker;
        vm.prank(taker);
        book.marketOrder(true, 1, MID + 1, 0, block.timestamp + 1);
        _log("knockout_take_freshCredit");
        assertFalse(book.isLive(false, MID + 1));
        vm.prank(victim);
        book.placeLimit(false, MID + 1, 100, block.timestamp + 1);
        vm.prank(taker);
        book.marketOrder(true, 1, MID + 1, 0, block.timestamp + 1);
        _log("knockout_take_warmCredit"); // the victim already has credit in both tokens
        vm.prank(victim);
        book.withdraw(base);
        _log("knockout_victim_withdrawEscrow");
        vm.revertToState(snap);

        snap = vm.snapshotState();
        // Batched: one transaction knocks out 32 orders of 32 makers. Makers without credit first,
        // then the cheapest case for the attacker: the same makers again, now with credit in both tokens.
        address[32] memory victims;
        for (uint16 i; i < 32; ++i) victims[i] = book.getOrder(book.getLevel(false, MID + 1 + i).head).maker;
        WallMaker attacker = new WallMaker(book, base, quote);
        quote.mint(address(attacker), 1e24);
        attacker.knockout(32);
        _log("knockout_batch32_freshCredit");
        assertFalse(book.isLive(false, MID + 32));
        assertTrue(book.isLive(false, MID + 33));
        for (uint16 i; i < 32; ++i) {
            vm.prank(victims[i]);
            book.placeLimit(false, MID + 1 + i, 100, block.timestamp + 1);
        }
        attacker.knockout(32);
        _log("knockout_batch32_warmCredit");
        assertFalse(book.isLive(false, MID + 32));
        vm.revertToState(snap);
    }

    function _log(string memory key) internal returns (uint256 net) {
        uint256 gross;
        (gross, net) = _receiptGas();
        console2.log(key, gross, net);
        vm.serializeString(OUT, key, _pair(gross, net));
    }

    function _pair(uint256 gross, uint256 net) internal returns (string memory) {
        vm.serializeUint("pair", "gross", gross);
        return vm.serializeUint("pair", "net", net);
    }
}
