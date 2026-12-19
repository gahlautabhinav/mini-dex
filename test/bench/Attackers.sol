// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniBook} from "../../src/MiniBook.sol";

/// Test-only. One maker address controlled by a batching attacker.
contract WallMaker {
    MiniBook immutable book;

    constructor(MiniBook book_, IERC20 base, IERC20 quote) {
        book = book_;
        base.approve(address(book_), type(uint256).max);
        quote.approve(address(book_), type(uint256).max);
    }

    function place(uint16 tick) external {
        book.placeLimit(false, tick, 100, type(uint256).max);
    }

    function knockout(uint256 n) external {
        for (uint256 i; i < n; ++i) book.marketOrder(true, 1, type(uint16).max, 0, type(uint256).max);
    }
}

/// Test-only. Builds the whole dust wall in one transaction.
contract WallBatcher {
    function build(WallMaker[] calldata makers, uint16 tick) external {
        for (uint256 i; i < makers.length; ++i) makers[i].place(tick);
    }
}
