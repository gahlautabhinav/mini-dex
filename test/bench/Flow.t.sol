// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {console2} from "forge-std/Test.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {BenchBase} from "./BenchBase.sol";

/// Pre-registered generated order flow: seed 42, 2,000 operations on the equal-capital N = 200 book.
/// Writes the net gas of every operation, by the type actually emitted, to results/flow.json.
///
/// Read the percentiles with care. Market orders are small (at most 1,200 lots) next to the
/// 502,525 lots at each best tick, so every one is a single partial fill, mostly into a credit slot
/// that is already warm. The best ticks never move, so no placement ever crosses. The flow shows
/// the cost of routine operations, not of walking the book: T3-T5 cover that.
contract FlowBench is BenchBase {
    uint256 constant SEED = 42;
    uint256 constant OPS = 2_000;

    MiniBook book;
    address[4] makers;
    address[4] takers;
    mapping(address => uint32[]) ids;
    uint256 draws;

    uint256[] placeGas;
    uint256[] cancelGas;
    uint256[] marketGas;
    uint256 substitutions; // cancels that became placements
    uint256 moves; // placements moved because they would have crossed

    function setUp() public override {
        super.setUp();
        uint64 s = _equalCapitalLots(200);
        book = _uniformBook(200, s, s);
        for (uint256 i; i < 4; ++i) {
            makers[i] = makeAddr(string.concat("flowMaker", vm.toString(i)));
            takers[i] = makeAddr(string.concat("flowTaker", vm.toString(i)));
            _fund(makers[i], address(book));
            _fund(takers[i], address(book));
        }
    }

    function test_flow() public {
        for (uint256 i; i < OPS; ++i) {
            uint256 op = _rand(100);
            uint256 actor = _rand(4);
            if (op >= 80) {
                _market(takers[actor]);
            } else {
                address maker = makers[actor];
                if (op < 60) {
                    _place(maker);
                } else if (!_cancel(maker)) {
                    ++substitutions;
                    _place(maker);
                }
            }
        }
        assertEq(placeGas.length + cancelGas.length + marketGas.length, OPS);
        console2.log("place / cancel / market", placeGas.length, cancelGas.length, marketGas.length);
        console2.log("substitutions / moves", substitutions, moves);

        vm.serializeUint("flow", "seed", SEED);
        vm.serializeUint("flow", "ops", OPS);
        vm.serializeUint("flow", "cancel_to_place_substitutions", substitutions);
        vm.serializeUint("flow", "cross_moves", moves);
        vm.serializeUint("flow", "placeLimit_gas_net", placeGas);
        vm.serializeUint("flow", "cancel_gas_net", cancelGas);
        string memory json = vm.serializeUint("flow", "marketOrder_gas_net", marketGas);
        if (_recording()) vm.writeJson(json, "results/flow.json");
    }

    function _place(address maker) internal {
        bool isBid = _rand(2) == 0;
        uint16 offset = uint16(1 + _geometric(5, 199)); // p = 0.05, at most 200 ticks from mid
        uint16 tick = isBid ? MID - offset : MID + offset;
        uint64 lots = uint64(100 * (1 + _geometric(50, 9))); // p = 0.5, at most 10 x the minimum
        (bool e, uint16 best) = isBid ? book.bestAsk() : book.bestBid();
        if (e && (isBid ? tick >= best : tick <= best)) {
            tick = isBid ? best - 1 : best + 1;
            ++moves;
        }
        vm.prank(maker);
        uint32 id = book.placeLimit(isBid, tick, lots, block.timestamp + 1);
        placeGas.push(_net());
        ids[maker].push(id);
    }

    /// Cancel a uniformly random live order of `maker`; false if there is none. Filled orders are
    /// dropped when drawn and the draw repeated, which stays uniform over the live ones.
    function _cancel(address maker) internal returns (bool) {
        uint32[] storage live = ids[maker];
        while (live.length > 0) {
            uint256 i = _rand(live.length);
            uint32 id = live[i];
            live[i] = live[live.length - 1];
            live.pop();
            if (book.getOrder(id).maker == address(0)) continue;
            vm.prank(maker);
            book.cancel(id);
            cancelGas.push(_net());
            return true;
        }
        return false;
    }

    function _market(address who) internal {
        bool isBuy = _rand(2) == 0;
        uint64 lots = uint64(100 * (1 + _geometric(30, type(uint256).max))); // p = 0.3
        vm.prank(who);
        book.marketOrder(isBuy, lots, isBuy ? MID + 300 : MID - 300, 0, block.timestamp + 1);
        marketGas.push(_net());
    }

    function _net() internal view returns (uint256 net) {
        (, net) = _receiptGas();
    }

    /// Uniform in [0, n). The modulo bias is below n / 2^256.
    function _rand(uint256 n) internal returns (uint256) {
        return uint256(keccak256(abi.encode(SEED, draws++))) % n;
    }

    /// Failures before the first success at p = percent / 100, capped.
    function _geometric(uint256 percent, uint256 cap) internal returns (uint256 k) {
        while (k < cap && _rand(100) >= percent) ++k;
    }
}
