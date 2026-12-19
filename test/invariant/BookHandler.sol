// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniBook} from "../../src/MiniBook.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @notice Bounded handler for MiniBook: every action clamps its inputs to a range that succeeds,
///         and skips only when no valid action exists (counted, gated in afterInvariant).
contract BookHandler is Test {
    uint256 constant FAR = type(uint256).max;
    uint256 constant ACTOR_FUNDS = 1e30;
    /// Bids rest in [LO, HI - 1], asks in [LO + 1, HI], so a crossing price can always be moved
    /// to the nearest valid tick. Crossing prices are first submitted as they are and must be
    /// rejected by the contract (see `crossingAccepted`); only then is the order placed next to them.
    uint16 public constant LO = 9_980;
    uint16 public constant HI = 10_020;

    MiniBook public immutable book;
    MockERC20 public immutable base;
    MockERC20 public immutable quote;
    address[4] public actors;

    uint32[] internal _live;
    uint256 public maxFillsSeen;
    uint256 public crossingAttempts;
    bool public crossingAccepted;
    mapping(bytes32 => uint256) public calls;
    mapping(bytes32 => uint256) public skips;

    constructor(MiniBook book_, MockERC20 base_, MockERC20 quote_) {
        (book, base, quote) = (book_, base_, quote_);
        for (uint256 i; i < 4; ++i) {
            address a = makeAddr(string.concat("trader", vm.toString(i)));
            actors[i] = a;
            base.mint(a, ACTOR_FUNDS);
            quote.mint(a, ACTOR_FUNDS);
            vm.startPrank(a);
            base.approve(address(book), FAR);
            quote.approve(address(book), FAR);
            vm.stopPrank();
        }
    }

    // ------------------------------------------------------------------ actions

    /// Rest 1-4 orders (one actor, independent sides and ticks), so the book stays populated:
    /// cancels and market orders remove orders too.
    function place(uint256 actorSeed, uint256 seed) external {
        calls[keccak256("place")]++;
        address maker = actors[actorSeed % 4];
        uint256 r = uint256(keccak256(abi.encode(seed)));
        if (r % 16 == 0) {
            // A dust wall on one side, so market orders really reach MAX_FILLS.
            for (uint256 k; k < 33; ++k) _placeOne(maker, r & 16 == 0, r >> 8, 0);
            return;
        }
        uint256 n = 1 + seed % 4;
        for (uint256 k; k < n; ++k) {
            r = uint256(keccak256(abi.encode(seed, k)));
            _placeOne(maker, r & 1 == 0, r >> 1, r >> 128);
        }
    }

    function _placeOne(address maker, bool isBid, uint256 tickSeed, uint256 lotsSeed) internal {
        uint64 lots = uint64(bound(lotsSeed, book.MIN_ORDER_LOTS(), 5_000));
        uint16 tick = uint16(isBid ? bound(tickSeed, LO, HI - 1) : bound(tickSeed, LO + 1, HI));
        (bool e, uint16 best) = isBid ? book.bestAsk() : book.bestBid();
        if (e && (isBid ? tick >= best : tick <= best)) {
            _expectCrossRejected(maker, isBid, tick, lots);
            tick = isBid ? best - 1 : best + 1;
        }
        vm.prank(maker);
        _live.push(book.placeLimit(isBid, tick, lots, FAR));
    }

    /// A crossing limit order must revert with WouldCross, whatever its size or price.
    function _expectCrossRejected(address maker, bool isBid, uint16 tick, uint64 lots) internal {
        ++crossingAttempts;
        vm.prank(maker);
        try book.placeLimit(isBid, tick, lots, FAR) {
            crossingAccepted = true;
        } catch (bytes memory err) {
            require(bytes4(err) == MiniBook.WouldCross.selector, "unexpected revert on crossing order");
        }
    }

    function cancel(uint256 orderSeed) external {
        calls[keccak256("cancel")]++;
        uint256 n = _live.length;
        if (n == 0) return _skip("cancel");
        uint256 i = orderSeed % n;
        uint32 id = _live[i];
        vm.prank(book.getOrder(id).maker);
        book.cancel(id);
        _live[i] = _live[n - 1];
        _live.pop();
    }

    function market(uint256 actorSeed, bool isBuy, uint256 lotsSeed, uint256 worstSeed) external {
        calls[keccak256("market")]++;
        if (!_market(actors[actorSeed % 4], isBuy, uint64(bound(lotsSeed, 1, 10_000)), worstSeed)) _skip("market");
    }

    /// Withdraw some maker's credit. With no credit anywhere, first make a one-order fill so the
    /// withdraw path is still exercised; skip only if the book is empty too.
    function withdraw(uint256 actorSeed, bool isBase) external {
        calls[keccak256("withdraw")]++;
        if (_withdrawAny(actorSeed, isBase)) return;
        if (_market(actors[actorSeed % 4], isBase, 1, 0) && _withdrawAny(actorSeed, isBase)) return;
        _skip("withdraw");
    }

    /// Market order on the given side, or on the other one if it is empty. False if both are empty.
    function _market(address taker, bool isBuy, uint64 lots, uint256 worstSeed) internal returns (bool) {
        (bool e, uint16 best) = isBuy ? book.bestAsk() : book.bestBid();
        if (!e) {
            isBuy = !isBuy;
            (e, best) = isBuy ? book.bestAsk() : book.bestBid();
        }
        if (!e) return false;
        uint16 worst = uint16(isBuy ? bound(worstSeed, best, HI) : bound(worstSeed, LO, best));
        vm.prank(taker);
        (,, uint256 fills) = book.marketOrder(isBuy, lots, worst, 0, FAR);
        if (fills > maxFillsSeen) maxFillsSeen = fills;
        _prune();
        return true;
    }

    function _withdrawAny(uint256 actorSeed, bool isBase) internal returns (bool) {
        for (uint256 t; t < 2; ++t) {
            IERC20 token = IERC20(address((t == 0) == isBase ? base : quote));
            for (uint256 i; i < 4; ++i) {
                address a = actors[(actorSeed % 4 + i) % 4];
                if (book.credit(a, token) == 0) continue;
                vm.prank(a);
                book.withdraw(token);
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------ helpers

    function liveCount() external view returns (uint256) {
        return _live.length;
    }

    function liveId(uint256 i) external view returns (uint32) {
        return _live[i];
    }

    function stats(string calldata action) external view returns (uint256, uint256) {
        bytes32 key = keccak256(bytes(action));
        return (calls[key], skips[key]);
    }

    /// Drop ids that the last market order filled or auto-cancelled.
    function _prune() internal {
        uint256 i;
        while (i < _live.length) {
            if (book.getOrder(_live[i]).maker == address(0)) {
                _live[i] = _live[_live.length - 1];
                _live.pop();
            } else {
                ++i;
            }
        }
    }

    function _skip(string memory action) internal {
        skips[keccak256(bytes(action))]++;
    }
}
