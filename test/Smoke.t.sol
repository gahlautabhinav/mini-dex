// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

contract SmokeTest is Test {
    function test_mockMintAndDecimals() public {
        MockERC20 t = new MockERC20("Base", "BASE", 18);
        t.mint(address(1), 1e18);
        assertEq(t.balanceOf(address(1)), 1e18);
        assertEq(t.decimals(), 18);
        assertEq(new MockERC20("Six", "SIX", 6).decimals(), 6);
    }
}
