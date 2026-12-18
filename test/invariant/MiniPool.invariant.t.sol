// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniPool} from "../../src/MiniPool.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {PoolHandler} from "./PoolHandler.sol";

/// Pre-registered properties 1-4 and 10 (docs/preregistration.md).
/// The handler never reverts by design, so any revert here is a real failure.
/// forge-config: default.invariant.fail-on-revert = true
contract MiniPoolInvariant is Test {
    MockERC20 t0;
    MockERC20 t1;
    MiniPool pool;
    PoolHandler handler;

    function setUp() public {
        t0 = new MockERC20("Base", "BASE", 18);
        t1 = new MockERC20("Quote", "QUOTE", 18);
        pool = new MiniPool(IERC20(address(t0)), IERC20(address(t1)));
        handler = new PoolHandler(pool, t0, t1);

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = PoolHandler.swap.selector;
        selectors[1] = PoolHandler.add.selector;
        selectors[2] = PoolHandler.remove.selector;
        selectors[3] = PoolHandler.donate.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// Test quality: no action may skip (do nothing) on more than half of its calls in a run.
    /// With MINIDEX_RECORD=1, per-run calls/skips are appended to results/invariants/pool.csv
    /// (columns: action,calls,skips) for the README table; normal runs write nothing.
    function afterInvariant() public {
        string[4] memory actions = ["swap", "add", "remove", "donate"];
        bool record = vm.envOr("MINIDEX_RECORD", false);
        for (uint256 i; i < 4; ++i) {
            (uint256 c, uint256 sk) = handler.stats(actions[i]);
            if (c >= 20) assertLe(sk * 2, c, actions[i]); // judged on real runs, not shrunk sequences
            if (record) {
                vm.writeLine(
                    "results/invariants/pool.csv",
                    string.concat(actions[i], ",", vm.toString(c), ",", vm.toString(sk))
                );
            }
        }
    }

    /// 1. k never decreases across swaps.
    function invariant_kNeverDecreasesOnSwap() public view {
        assertFalse(handler.kDecreasedOnSwap());
    }

    /// 2. sqrt(k) / totalSupply never decreases (swaps, adds, removes, donations).
    function invariant_sqrtKPerShareNonDecreasing() public view {
        assertFalse(handler.sqrtKPerShareDecreased());
    }

    /// 3. LP supply = locked minimum at 0xdEaD + sum of holders.
    function invariant_lpSupplyAccounting() public view {
        uint256 sum = pool.balanceOf(pool.DEAD());
        assertEq(pool.balanceOf(pool.DEAD()), pool.MINIMUM_LIQUIDITY());
        for (uint256 i; i < 3; ++i) sum += pool.balanceOf(handler.actors(i));
        assertEq(pool.totalSupply(), sum);
    }

    /// 4. Each token balance covers its reserve; equal once donations are subtracted.
    function invariant_balanceCoversReserves() public view {
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(t0.balanceOf(address(pool)), uint256(r0) + handler.donated0());
        assertEq(t1.balanceOf(address(pool)), uint256(r1) + handler.donated1());
    }

    /// 10. Per token, nothing is created or destroyed: pool + actors = total minted.
    function invariant_conservation() public view {
        uint256 s0 = t0.balanceOf(address(pool));
        uint256 s1 = t1.balanceOf(address(pool));
        for (uint256 i; i < 3; ++i) {
            s0 += t0.balanceOf(handler.actors(i));
            s1 += t1.balanceOf(handler.actors(i));
        }
        assertEq(s0, t0.totalSupply());
        assertEq(s1, t1.totalSupply());
    }
}
