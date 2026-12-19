// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {TickBitmap} from "./lib/TickBitmap.sol";

/// @title MiniBook
/// @notice On-chain central limit order book for one BASE/QUOTE pair. Post-only limit orders with
///         price-time priority; market orders that stop after MAX_FILLS maker orders.
/// @dev Units: 1 lot = 0.001 BASE; price = tick x 0.001 QUOTE per BASE; the QUOTE for `lots` at
///      `tick` is lots * tick * 1e12 wei, so all matching math is exact (no rounding).
///      Maker proceeds are credited and withdrawn by the maker (pull payments), so a maker whose
///      token transfer reverts can never block matching. No admin, owner, pause or upgrade path.
///      Fee-on-transfer and rebasing tokens are unsupported.
contract MiniBook is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using TickBitmap for TickBitmap.Bitmap;

    uint256 public constant LOT = 1e15;
    uint256 public constant QUOTE_PER_LOT_TICK = 1e12;
    uint256 public constant MAX_FILLS = 32;
    uint64 public constant MIN_ORDER_LOTS = 100;

    IERC20 public immutable base;
    IERC20 public immutable quote;

    /// @dev Two storage slots: {maker, lots, next} and {prev, tick, isBid}.
    struct Order {
        address maker;
        uint64 lots;
        uint32 next;
        uint32 prev;
        uint16 tick;
        bool isBid;
    }

    /// @dev One storage slot. Orders at a tick form a doubly linked FIFO from head to tail.
    struct Level {
        uint32 head;
        uint32 tail;
        uint64 totalLots;
    }

    uint32 public nextOrderId = 1;
    mapping(uint32 => Order) private _orders;
    mapping(uint16 => Level) private _bidLevels;
    mapping(uint16 => Level) private _askLevels;
    TickBitmap.Bitmap private _bids;
    TickBitmap.Bitmap private _asks;
    mapping(address => mapping(IERC20 => uint256)) private _credit;

    event Placed(uint32 indexed orderId, address indexed maker, bool isBid, uint16 tick, uint64 lots);
    event Cancelled(uint32 indexed orderId, address indexed maker, uint64 lotsReturned);
    event Filled(uint32 indexed orderId, address indexed maker, address indexed taker, uint16 tick, uint64 lots);
    /// @dev A partial fill left less than MIN_ORDER_LOTS: the rest was cancelled and its escrow credited.
    event RemainderCancelled(uint32 indexed orderId, address indexed maker, uint64 lots);
    event Withdrawn(address indexed maker, IERC20 indexed token, uint256 amount);

    error Expired();
    error BadDecimals();
    error IdenticalTokens();
    error BadTick();
    error TooSmall();
    error ZeroAmount();
    error WouldCross();
    error NotOwner();
    error UnknownOrder();
    error NothingFilled();
    error InsufficientOutput();
    error NothingToWithdraw();

    modifier ensure(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    constructor(IERC20 base_, IERC20 quote_) {
        if (address(base_) == address(quote_)) revert IdenticalTokens();
        if (IERC20Metadata(address(base_)).decimals() != 18 || IERC20Metadata(address(quote_)).decimals() != 18) {
            revert BadDecimals();
        }
        base = base_;
        quote = quote_;
    }

    // ------------------------------------------------------------------ maker side

    /// @notice Rest a post-only limit order; reverts if it would cross the book.
    function placeLimit(bool isBid, uint16 tick, uint64 lots, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint32 orderId)
    {
        if (tick == 0) revert BadTick();
        if (lots < MIN_ORDER_LOTS) revert TooSmall();
        if (isBid) {
            (bool exists, uint16 bestAsk_) = _asks.lowest();
            if (exists && tick >= bestAsk_) revert WouldCross();
        } else {
            (bool exists, uint16 bestBid_) = _bids.highest();
            if (exists && tick <= bestBid_) revert WouldCross();
        }

        orderId = nextOrderId++;
        Level storage lv = isBid ? _bidLevels[tick] : _askLevels[tick];
        uint32 prev = lv.tail;
        if (prev == 0) {
            (isBid ? _bids : _asks).set(tick);
            lv.head = orderId;
        } else {
            _orders[prev].next = orderId;
        }
        lv.tail = orderId;
        lv.totalLots += lots;
        _orders[orderId] = Order(msg.sender, lots, 0, prev, tick, isBid);

        if (isBid) quote.safeTransferFrom(msg.sender, address(this), quoteFor(lots, tick));
        else base.safeTransferFrom(msg.sender, address(this), uint256(lots) * LOT);
        emit Placed(orderId, msg.sender, isBid, tick, lots);
    }

    /// @notice Cancel your own resting order; its escrow is returned immediately.
    function cancel(uint32 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        address maker = o.maker;
        if (maker == address(0)) revert UnknownOrder();
        if (maker != msg.sender) revert NotOwner();
        (uint64 lots, uint16 tick, bool isBid) = (o.lots, o.tick, o.isBid);
        _remove(orderId, lots);

        if (isBid) quote.safeTransfer(maker, quoteFor(lots, tick));
        else base.safeTransfer(maker, uint256(lots) * LOT);
        emit Cancelled(orderId, maker, lots);
    }

    /// @notice Withdraw everything credited to you in `token` (fill proceeds, auto-cancelled remainders).
    function withdraw(IERC20 token) external nonReentrant returns (uint256 amount) {
        amount = _credit[msg.sender][token];
        if (amount == 0) revert NothingToWithdraw();
        _credit[msg.sender][token] = 0;
        token.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, token, amount);
    }

    // ------------------------------------------------------------------ taker side

    /// @notice Take liquidity: best price first, FIFO within a tick, stopping after MAX_FILLS maker
    ///         orders, at `worstTick`, or when `lots` are filled. The taker pays only for what filled.
    /// @param isBuy true: pay QUOTE, receive BASE (minOut in BASE wei). false: pay BASE, receive QUOTE.
    function marketOrder(bool isBuy, uint64 lots, uint16 worstTick, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint64 filledLots, uint256 amountOut, uint256 fills)
    {
        if (lots == 0) revert ZeroAmount();
        uint256 quoteTotal = 0;
        uint64 remaining = lots;
        while (remaining > 0 && fills < MAX_FILLS) {
            (bool exists, uint16 tick) = isBuy ? _asks.lowest() : _bids.highest();
            if (!exists || (isBuy ? tick > worstTick : tick < worstTick)) break;
            uint64 filled = _fillHead(isBuy, tick, remaining);
            remaining -= filled;
            filledLots += filled;
            quoteTotal += quoteFor(filled, tick);
            ++fills;
        }
        if (filledLots == 0) revert NothingFilled();
        uint256 baseTotal = uint256(filledLots) * LOT;
        amountOut = isBuy ? baseTotal : quoteTotal;
        if (amountOut < minOut) revert InsufficientOutput();

        if (isBuy) {
            quote.safeTransferFrom(msg.sender, address(this), quoteTotal);
            base.safeTransfer(msg.sender, baseTotal);
        } else {
            base.safeTransferFrom(msg.sender, address(this), baseTotal);
            quote.safeTransfer(msg.sender, quoteTotal);
        }
    }

    // ------------------------------------------------------------------ views

    function quoteFor(uint64 lots, uint16 tick) public pure returns (uint256) {
        return uint256(lots) * tick * QUOTE_PER_LOT_TICK;
    }

    function getOrder(uint32 orderId) external view returns (Order memory) {
        return _orders[orderId];
    }

    function getLevel(bool isBid, uint16 tick) external view returns (Level memory) {
        return isBid ? _bidLevels[tick] : _askLevels[tick];
    }

    function isLive(bool isBid, uint16 tick) external view returns (bool) {
        return (isBid ? _bids : _asks).isSet(tick);
    }

    function bestBid() external view returns (bool exists, uint16 tick) {
        return _bids.highest();
    }

    function bestAsk() external view returns (bool exists, uint16 tick) {
        return _asks.lowest();
    }

    function credit(address maker, IERC20 token) external view returns (uint256) {
        return _credit[maker][token];
    }

    // ------------------------------------------------------------------ internals

    /// @dev Fill up to `want` lots from the head order at `tick`. Credits the maker; a remainder
    ///      below MIN_ORDER_LOTS is cancelled and its escrow credited back to the maker.
    function _fillHead(bool isBuy, uint16 tick, uint64 want) private returns (uint64 filled) {
        // A taker buy hits asks; a taker sell hits bids.
        uint32 id = (isBuy ? _askLevels[tick] : _bidLevels[tick]).head;
        Order storage o = _orders[id];
        (address maker, uint64 lots) = (o.maker, o.lots);
        filled = want < lots ? want : lots;
        uint64 rest = lots - filled;

        if (isBuy) _credit[maker][quote] += quoteFor(filled, tick);
        else _credit[maker][base] += uint256(filled) * LOT;
        emit Filled(id, maker, msg.sender, tick, filled);

        if (rest >= MIN_ORDER_LOTS) {
            o.lots = rest;
            (isBuy ? _askLevels[tick] : _bidLevels[tick]).totalLots -= filled;
        } else {
            if (rest > 0) {
                // Escrow of the cancelled remainder goes back to the maker's credit.
                if (isBuy) _credit[maker][base] += uint256(rest) * LOT;
                else _credit[maker][quote] += quoteFor(rest, tick);
                emit RemainderCancelled(id, maker, rest);
            }
            _remove(id, lots);
        }
    }

    /// @dev Unlink an order holding `lots` from its level, clearing the level and bitmap bit when empty.
    function _remove(uint32 id, uint64 lots) private {
        Order storage o = _orders[id];
        (uint32 prev, uint32 next, uint16 tick, bool isBid) = (o.prev, o.next, o.tick, o.isBid);
        Level storage lv = isBid ? _bidLevels[tick] : _askLevels[tick];
        if (prev == 0) lv.head = next;
        else _orders[prev].next = next;
        if (next == 0) lv.tail = prev;
        else _orders[next].prev = prev;

        if (lv.head == 0) {
            lv.totalLots = 0; // head and tail are already 0: the level slot is now cleared
            (isBid ? _bids : _asks).clear(tick);
        } else {
            lv.totalLots -= lots;
        }
        delete _orders[id];
    }
}
