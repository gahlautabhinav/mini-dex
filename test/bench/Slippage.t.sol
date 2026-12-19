// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {BenchBase} from "./BenchBase.sol";

/// Execution price vs trade size, AMM and CLOB, each trade from a fresh state. One call per trade:
/// where the fill cap stops a CLOB order, its price covers only what filled. Writes results/slippage.json.
contract SlippageBench is BenchBase {
    struct Row {
        uint256 filled; // BASE wei
        uint256 price; // average QUOTE per BASE, 1e18
        uint256 net; // receipt-equivalent gas
    }

    uint256[7] SIZES = [uint256(1), 10, 100, 1_000, 10_000, 20_000, 50_000];

    function test_slippage() public {
        string memory amm;
        Row[14] memory ammRows;
        for (uint256 i; i < 14; ++i) {
            ammRows[i] = _amm(i % 2 == 0, SIZES[i / 2] * 1e18);
            amm = _add("amm", i, ammRows[i], _noFeePrice(i % 2 == 0, SIZES[i / 2] * 1e18));
        }

        uint64 s = _equalCapitalLots(200);
        assertEq(s, 502_525); // pre-registered: 502.525 BASE per tick
        (string memory main, Row[14] memory clobRows) = _clob("clob_equalCapital_N200", _uniformBook(200, s, s));
        _scoreP1(ammRows, clobRows);

        s = _equalCapitalLots(50);
        (string memory n50,) = _clob("clob_equalCapital_N50", _uniformBook(50, s, s));
        s = _equalCapitalLots(1_000);
        (string memory n1000,) = _clob("clob_equalCapital_N1000", _uniformBook(1_000, s, s));

        // Equal +-2% depth: BASE the fee-less curve trades until its price has moved 2%, spread
        // evenly over 200 ticks. Up: x (1 - 1/sqrt(1.02)). Down: x (1/sqrt(0.98) - 1).
        uint256 up = 100_000e18 - 100_000e18 * 1e18 / Math.sqrt(1.02e36);
        uint256 down = 100_000e18 * 1e18 / Math.sqrt(0.98e36) - 100_000e18;
        (string memory depth,) =
            _clob("clob_equalDepth2pct_N200", _uniformBook(200, uint64(up / 200 / LOT), uint64(down / 200 / LOT)));

        vm.serializeString("slippage", "amm", amm);
        vm.serializeString("slippage", "clob_equalCapital_N200", main);
        vm.serializeString("slippage", "clob_equalCapital_N50", n50);
        vm.serializeString("slippage", "clob_equalCapital_N1000", n1000);
        string memory json = vm.serializeString("slippage", "clob_equalDepth2pct_N200", depth);
        if (_recording()) vm.writeJson(json, "results/slippage.json");
    }

    /// Scored, not asserted: a miss is a result, not a test failure.
    function _scoreP1(Row[14] memory amm, Row[14] memory clob) internal {
        bool a = true;
        bool b = true;
        for (uint256 i; i < 14; ++i) {
            uint256 size = SIZES[i / 2] * 1e18;
            bool isBuy = i % 2 == 0;
            if (clob[i].filled == size && _costBp(isBuy, clob[i].price) >= _costBp(isBuy, amm[i].price)) a = false;
            if (i >= 10 && (clob[i].filled >= size || amm[i].filled < size)) b = false;
        }
        vm.serializeBool("slippage", "P1a_hit", a);
        vm.serializeBool("slippage", "P1b_hit", b);
    }

    function _amm(bool isBuy, uint256 size) internal returns (Row memory r) {
        uint256 snap = vm.snapshotState();
        (uint112 rb, uint112 rq) = pool.getReserves();
        uint256 amountIn = isBuy ? pool.getAmountIn(size, rq, rb) : size;
        vm.prank(taker);
        uint256 out = pool.swapExactIn(!isBuy, amountIn, 0, taker, block.timestamp + 1);
        (, r.net) = _receiptGas();
        r.filled = size;
        if (isBuy) assertGe(out, size);
        r.price = isBuy ? amountIn * 1e18 / out : out * 1e18 / amountIn;
        vm.revertToState(snap);
    }

    /// x y = k with no fee: average price y / (x -+ q).
    function _noFeePrice(bool isBuy, uint256 size) internal view returns (uint256) {
        (uint112 rb, uint112 rq) = pool.getReserves();
        return uint256(rq) * 1e18 / (isBuy ? rb - size : rb + size);
    }

    function _clob(string memory name, MiniBook book) internal returns (string memory json, Row[14] memory rows) {
        for (uint256 i; i < 14; ++i) {
            bool isBuy = i % 2 == 0;
            uint256 snap = vm.snapshotState();
            uint256 quoteBefore = quote.balanceOf(taker);
            vm.prank(taker);
            (uint64 lots,,) = book.marketOrder(
                isBuy, uint64(SIZES[i / 2] * 1_000), isBuy ? type(uint16).max : 1, 0, block.timestamp + 1
            );
            (, rows[i].net) = _receiptGas();
            uint256 quoteAfter = quote.balanceOf(taker);
            uint256 paid = isBuy ? quoteBefore - quoteAfter : quoteAfter - quoteBefore;
            rows[i].filled = uint256(lots) * LOT;
            rows[i].price = paid * 1e18 / rows[i].filled;
            vm.revertToState(snap);
            json = _add(name, i, rows[i], rows[i].price); // the CLOB has no fee
        }
    }

    /// Cost vs mid in 1e-4 bp; positive = worse for the taker.
    function _costBp(bool isBuy, uint256 price) internal pure returns (int256) {
        int256 d = int256(price) - int256(P0);
        return (isBuy ? d : -d) * 1e8 / int256(P0);
    }

    function _add(string memory venue, uint256 i, Row memory r, uint256 noFeePrice) internal returns (string memory) {
        bool isBuy = i % 2 == 0;
        uint256 size = SIZES[i / 2] * 1e18;
        // 1e15 and not 1e18: larger values would be written as strings, not numbers.
        vm.serializeUint("row", "price_e15", r.price / 1_000);
        vm.serializeUint("row", "price_noFee_e15", noFeePrice / 1_000);
        // Size at mid over the 2,000,000 QUOTE deployed, in 1e-4 bp.
        vm.serializeUint("row", "share_of_capital_bp_e4", size * P0 / 1e18 * 1e8 / 2_000_000e18);
        vm.serializeInt("row", "cost_bp_e4", _costBp(isBuy, r.price));
        vm.serializeInt("row", "cost_noFee_bp_e4", _costBp(isBuy, noFeePrice));
        vm.serializeUint("row", "fill_fraction_bp", r.filled * 10_000 / size);
        string memory row = vm.serializeUint("row", "gas_net", r.net);
        return vm.serializeString(venue, string.concat(isBuy ? "buy_" : "sell_", vm.toString(SIZES[i / 2])), row);
    }
}
