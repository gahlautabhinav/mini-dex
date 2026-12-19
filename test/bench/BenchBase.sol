// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {MiniPool} from "../../src/MiniPool.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {GasLib} from "./GasLib.sol";

/// @notice Shared setup of the pre-registered benchmarks (docs/preregistration.md, "Benchmark design").
///         Results are written only with MINIDEX_RECORD=1, so a coverage or plain test run
///         (different compiler settings, or no intent to record) never overwrites them.
abstract contract BenchBase is GasLib {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant LOT = 1e15;
    uint16 internal constant MID = 10_000; // 10 QUOTE per BASE
    uint256 internal constant P0 = 10e18;

    MockERC20 internal base;
    MockERC20 internal quote;
    MiniPool internal pool; // token0 = BASE, token1 = QUOTE
    address internal taker = makeAddr("taker");
    uint160 private _nextMaker = 0x10_0000;

    function setUp() public virtual {
        vm.warp(1_800_000_000); // realistic deadline calldata
        base = new MockERC20("Base", "BASE", 18);
        quote = new MockERC20("Quote", "QUOTE", 18);
        pool = new MiniPool(IERC20(address(base)), IERC20(address(quote)));
        _fund(address(this), address(pool));
        pool.addLiquidity(100_000e18, 1_000_000e18, 0, 0, address(this), FAR);
        _fund(taker, address(pool));
    }

    function _newBook() internal returns (MiniBook book) {
        book = new MiniBook(IERC20(address(base)), IERC20(address(quote)));
        _fund(taker, address(book));
    }

    function _fund(address who, address spender) internal {
        base.mint(who, 1e30);
        quote.mint(who, 1e30);
        vm.startPrank(who);
        base.approve(spender, FAR);
        quote.approve(spender, FAR);
        vm.stopPrank();
    }

    /// Rest one order from a new, funded maker.
    function _rest(MiniBook book, bool isBid, uint16 tick, uint64 lots) internal returns (uint32) {
        address maker = address(_nextMaker++);
        _fund(maker, address(book));
        vm.prank(maker);
        return book.placeLimit(isBid, tick, lots, FAR);
    }

    /// Uniform book: one order per tick and side on the `n` ticks next to the (empty) mid tick.
    function _uniformBook(uint16 n, uint64 askLots, uint64 bidLots) internal returns (MiniBook book) {
        book = _newBook();
        for (uint16 i = 1; i <= n; ++i) {
            _rest(book, false, MID + i, askLots);
            _rest(book, true, MID - i, bidLots);
        }
    }

    /// Lots per tick that make an n-tick uniform book worth 2,000,000 QUOTE at mid, rounded down.
    /// Asks: n s x 10. Bids: sum over i of s x (10 - i / 1000). In lots: 4e12 / (n (39,999 - n)).
    function _equalCapitalLots(uint256 n) internal pure returns (uint64) {
        return uint64(4e12 / (n * (39_999 - n)));
    }

    function _recording() internal view returns (bool) {
        return vm.envOr("MINIDEX_RECORD", false);
    }
}
