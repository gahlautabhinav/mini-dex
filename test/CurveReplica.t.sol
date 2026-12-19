// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniBook} from "../src/MiniBook.sol";
import {BenchBase} from "./bench/BenchBase.sol";

/// A book sized tick by tick to the fee-less x y = k curve trades at the curve's average price to
/// within one tick. Large sizes need several calls because of the fill cap.
contract CurveReplicaTest is BenchBase {
    MiniBook book;

    function setUp() public override {
        super.setUp();
        book = _newBook();
        address maker = makeAddr("replica");
        _fund(maker, address(book));
        vm.startPrank(maker);
        // 10,000 BASE moves the curve to 10 / 0.9^2 = 12.35 up and 10 / 1.1^2 = 8.26 down.
        for (uint16 t = MID + 1; t <= 12_360; ++t) book.placeLimit(false, t, _lots(t - 1, t), FAR);
        for (uint16 t = MID - 1; t >= 8_250; --t) book.placeLimit(true, t, _lots(t, t + 1), FAR);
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

    function test_curveReplica_withinOneTick() public {
        uint256[5] memory sizes = [uint256(1), 10, 100, 1_000, 10_000];
        for (uint256 i; i < 10; ++i) {
            bool isBuy = i % 2 == 0;
            uint256 size = sizes[i / 2] * 1e18;
            uint256 snap = vm.snapshotState();
            uint256 q0 = quote.balanceOf(taker);
            uint64 left = uint64(size / LOT);
            while (left > 0) {
                vm.prank(taker);
                (uint64 f,,) = book.marketOrder(isBuy, left, isBuy ? type(uint16).max : 1, 0, FAR);
                left -= f;
            }
            uint256 q1 = quote.balanceOf(taker);
            uint256 clob = (isBuy ? q0 - q1 : q1 - q0) * 1e18 / size;
            uint256 curve = 1_000_000e18 * 1e18 / (isBuy ? 100_000e18 - size : 100_000e18 + size);
            assertApproxEqAbs(clob, curve, 1e15, vm.toString(size / 1e18)); // 1 tick = 0.001 QUOTE
            vm.revertToState(snap);
        }
    }
}
