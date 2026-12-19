// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {console2} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {BenchBase} from "./BenchBase.sol";

/// Pre-registered check: a book sized tick by tick to the fee-less x y = k curve trades within one
/// tick of the curve's average price, at every trade size. Large sizes need many calls because of
/// the fill cap. Writes results/curve_replica.json.
///
/// One case misses: buying 50,000 BASE (half the pool) is about 5 ticks off. It walks 30,000 ticks
/// of about 1,700 lots on average (about 620 at the far end), and rounding every one down to whole
/// lots adds up (amendment A2).
contract CurveReplicaBench is BenchBase {
    uint256 constant ONE_TICK = 1e15; // 0.001 QUOTE

    MiniBook book;

    function setUp() public override {
        super.setUp();
        vm.pauseGasMetering(); // 36,000 placements exceed forge's gas limit per test
        book = _newBook();
        address maker = makeAddr("replica");
        _fund(maker, address(book));
        vm.startPrank(maker);
        // 50,000 BASE moves the curve to 10 / 0.5^2 = 40 up and 10 / 1.5^2 = 4.44 down.
        for (uint16 t = MID + 1; t <= 40_100; ++t) book.placeLimit(false, t, _lots(t - 1, t), FAR);
        for (uint16 t = MID - 1; t >= 4_400; --t) book.placeLimit(true, t, _lots(t, t + 1), FAR);
        vm.stopPrank();
    }

    /// BASE the curve trades between two tick prices: sqrt(k / p) differences, in lots, rounded down.
    function _lots(uint256 lo, uint256 hi) internal pure returns (uint64) {
        return uint64((_reserveAt(lo) - _reserveAt(hi)) / LOT);
    }

    function _reserveAt(uint256 tick) internal pure returns (uint256) {
        // k = 1e5 x 1e6 (whole tokens), price = tick / 1000: sqrt(1e14 / tick) BASE.
        return Math.sqrt(1e50 / tick);
    }

    function test_curveReplica() public {
        vm.pauseGasMetering();
        uint256[7] memory sizes = [uint256(1), 10, 100, 1_000, 10_000, 20_000, 50_000];
        string memory json;
        bool[14] memory hit;
        for (uint256 i; i < 14; ++i) {
            bool isBuy = i % 2 == 0;
            uint256 dev = _deviation(isBuy, sizes[i / 2] * 1e18);
            hit[i] = dev <= ONE_TICK;
            string memory key = string.concat(isBuy ? "buy_" : "sell_", vm.toString(sizes[i / 2]));
            console2.log(key, dev);
            vm.serializeBool("case", "within_one_tick", hit[i]);
            json = vm.serializeString("replica", key, vm.serializeUint("case", "deviation_milliticks", dev / 1e12));
        }
        if (_recording()) vm.writeJson(json, "results/curve_replica.json");
        // Pins the recorded outcome: 13 hits, and the 50,000 BASE buy is the one miss.
        for (uint256 i; i < 14; ++i) assertEq(hit[i], i != 12);
    }

    /// |book average price - curve average price|, 1e18 QUOTE per BASE.
    function _deviation(bool isBuy, uint256 size) internal returns (uint256) {
        uint256 snap = vm.snapshotState();
        uint256 q0 = quote.balanceOf(taker);
        uint64 left = uint64(size / LOT);
        while (left > 0) {
            vm.prank(taker);
            (uint64 f,,) = book.marketOrder(isBuy, left, isBuy ? type(uint16).max : 1, 0, FAR);
            left -= f;
        }
        uint256 q1 = quote.balanceOf(taker);
        vm.revertToState(snap);
        uint256 clob = (isBuy ? q0 - q1 : q1 - q0) * 1e18 / size;
        uint256 curve = 1_000_000e18 * 1e18 / (isBuy ? 100_000e18 - size : 100_000e18 + size);
        return clob > curve ? clob - curve : curve - clob;
    }
}
