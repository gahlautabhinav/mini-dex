// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {MockERC20} from "./MockERC20.sol";

/// @notice Negative rebase, as one holder sees it: `slash` removes part of its balance without a
///         transfer. Test-only: demonstrates an unsupported token.
contract RebasingERC20 is MockERC20 {
    constructor() MockERC20("Rebase", "RBS", 18) {}

    function slash(address holder, uint256 bps) external {
        _burn(holder, balanceOf(holder) * bps / 10_000);
    }
}
