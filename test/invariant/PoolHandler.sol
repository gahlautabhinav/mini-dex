// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniPool} from "../../src/MiniPool.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @notice Bounded handler: every action clamps its inputs to a range that succeeds,
///         and returns early only when no valid action exists. Intentional reverts: none.
contract PoolHandler is Test {
    uint256 constant FAR = type(uint256).max;
    uint256 constant ACTOR_FUNDS = 1e30;

    MiniPool public immutable pool;
    MockERC20 public immutable t0;
    MockERC20 public immutable t1;
    address[3] public actors;

    bool public kDecreasedOnSwap;
    bool public sqrtKPerShareDecreased;
    uint256 public donated0;
    uint256 public donated1;
    mapping(bytes32 => uint256) public calls;
    mapping(bytes32 => uint256) public skips;

    constructor(MiniPool pool_, MockERC20 t0_, MockERC20 t1_) {
        (pool, t0, t1) = (pool_, t0_, t1_);
        for (uint256 i; i < 3; ++i) {
            address a = makeAddr(string.concat("actor", vm.toString(i)));
            actors[i] = a;
            t0.mint(a, ACTOR_FUNDS);
            t1.mint(a, ACTOR_FUNDS);
            vm.startPrank(a);
            t0.approve(address(pool), FAR);
            t1.approve(address(pool), FAR);
            vm.stopPrank();
        }
        vm.prank(actors[0]);
        pool.addLiquidity(100_000e18, 1_000_000e18, 0, 0, actors[0], FAR);
    }

    // ------------------------------------------------------------------ actions

    function swap(uint256 actorSeed, uint256 amountIn, bool zeroForOne) external {
        calls[keccak256("swap")]++;
        address a = actors[actorSeed % 3];
        (uint256 r0, uint256 r1) = _reserves();
        (uint256 rIn, uint256 rOut) = zeroForOne ? (r0, r1) : (r1, r0);
        if (rOut < 2) return _skip("swap");
        uint256 bal = (zeroForOne ? t0 : t1).balanceOf(a);
        uint256 minIn = pool.getAmountIn(1, rIn, rOut);
        uint256 maxIn = Math.min(bal, type(uint112).max - rIn);
        if (maxIn < minIn) return _skip("swap");
        amountIn = bound(amountIn, minIn, maxIn);

        (uint256 kBefore, uint256 sBefore) = _state();
        vm.prank(a);
        pool.swapExactIn(zeroForOne, amountIn, 0, a, FAR);
        (uint256 kAfter,) = _state();
        if (kAfter < kBefore) kDecreasedOnSwap = true;
        _checkRatio(kBefore, sBefore);
    }

    function add(uint256 actorSeed, uint256 a0, uint256 a1) external {
        calls[keccak256("add")]++;
        (uint256 min0, uint256 min1) = _minDeposit();
        // Start at the seeded actor and take the first one that can afford the minimum deposit.
        address a;
        bool funded;
        for (uint256 i; i < 3 && !funded; ++i) {
            a = actors[(actorSeed % 3 + i) % 3];
            funded = t0.balanceOf(a) >= min0 && t1.balanceOf(a) >= min1;
        }
        if (!funded) return _skip("add");
        a0 = bound(a0, min0, t0.balanceOf(a));
        a1 = bound(a1, min1, t1.balanceOf(a));
        if (!_wouldMint(a0, a1)) return _skip("add");

        (uint256 kBefore, uint256 sBefore) = _state();
        vm.prank(a);
        pool.addLiquidity(a0, a1, 0, 0, a, FAR);
        _checkRatio(kBefore, sBefore);
    }

    /// Smallest deposit per side that mints at least one share.
    function _minDeposit() internal view returns (uint256, uint256) {
        (uint256 r0, uint256 r1) = _reserves();
        uint256 supply = pool.totalSupply();
        return (Math.max(1e3, Math.ceilDiv(r0, supply)), Math.max(1e3, Math.ceilDiv(r1, supply)));
    }

    /// Mirrors the pool's share formula, so a deposit that would mint 0 shares is skipped, not reverted.
    function _wouldMint(uint256 a0, uint256 a1) internal view returns (bool) {
        (uint256 r0, uint256 r1) = _reserves();
        uint256 supply = pool.totalSupply();
        uint256 u1 = Math.mulDiv(a0, r1, r0, Math.Rounding.Ceil);
        (uint256 u0, uint256 v1) = u1 <= a1 ? (a0, u1) : (Math.mulDiv(a1, r0, r1, Math.Rounding.Ceil), a1);
        return Math.min(u0 * supply / r0, v1 * supply / r1) > 0;
    }

    function remove(uint256 actorSeed, uint256 shares) external {
        calls[keccak256("remove")]++;
        // Start at the seeded actor and take the first one that holds shares.
        address a;
        uint256 held;
        for (uint256 i; i < 3 && held == 0; ++i) {
            a = actors[(actorSeed % 3 + i) % 3];
            held = pool.balanceOf(a);
        }
        if (held == 0) return _skip("remove");
        shares = bound(shares, 1, held);
        (uint256 r0, uint256 r1) = _reserves();
        uint256 supply = pool.totalSupply();
        if (shares * r0 / supply == 0 || shares * r1 / supply == 0) shares = held;
        if (shares * r0 / supply == 0 || shares * r1 / supply == 0) return _skip("remove");

        (uint256 kBefore, uint256 sBefore) = _state();
        vm.prank(a);
        pool.removeLiquidity(shares, 0, 0, a, FAR);
        _checkRatio(kBefore, sBefore);
    }

    /// Plain transfer to the pool: must not change reserves or share value.
    function donate(uint256 actorSeed, uint256 amount, bool token0) external {
        calls[keccak256("donate")]++;
        address a = actors[actorSeed % 3];
        MockERC20 t = token0 ? t0 : t1;
        uint256 bal = t.balanceOf(a);
        if (bal == 0) return _skip("donate");
        amount = bound(amount, 1, bal / 1000 + 1);
        (uint256 kBefore, uint256 sBefore) = _state();
        vm.prank(a);
        t.transfer(address(pool), amount);
        if (token0) donated0 += amount;
        else donated1 += amount;
        _checkRatio(kBefore, sBefore);
    }

    // ------------------------------------------------------------------ helpers

    function actorCount() external pure returns (uint256) {
        return 3;
    }

    function _reserves() internal view returns (uint256, uint256) {
        (uint112 r0, uint112 r1) = pool.getReserves();
        return (r0, r1);
    }

    function _state() internal view returns (uint256 k, uint256 supply) {
        (uint256 r0, uint256 r1) = _reserves();
        return (r0 * r1, pool.totalSupply());
    }

    /// sqrt(k)/supply must not fall, i.e. kNew / sNew^2 >= kOld / sOld^2.
    /// Both sides are only ever scaled by a ratio <= 1, so nothing can overflow, and rounding
    /// is chosen so it can only hide a violation of at most a few wei of k, never invent one.
    function _checkRatio(uint256 kOld, uint256 sOld) internal {
        (uint256 kNew, uint256 sNew) = _state();
        bool ok;
        if (sNew >= sOld) {
            uint256 lhs = Math.mulDiv(Math.mulDiv(kNew, sOld, sNew, Math.Rounding.Ceil), sOld, sNew, Math.Rounding.Ceil);
            ok = lhs >= kOld;
        } else {
            uint256 rhs = Math.mulDiv(Math.mulDiv(kOld, sNew, sOld), sNew, sOld);
            ok = kNew >= rhs;
        }
        if (!ok) sqrtKPerShareDecreased = true;
    }

    function _skip(string memory action) internal {
        skips[keccak256(bytes(action))]++;
    }

    /// Calls and skips for one action in the current run.
    function stats(string calldata action) external view returns (uint256, uint256) {
        bytes32 key = keccak256(bytes(action));
        return (calls[key], skips[key]);
    }
}
