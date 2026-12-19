// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

/// @notice Counts calls and skips per action, and with MINIDEX_RECORD=1 logs each call as it runs.
///
/// The stored counters are not per-run totals. From the second run on, forge can start a run from a
/// state saved in an earlier one, and the counters come with it; after the last run it also replays
/// that run once. The log has neither problem: it is written when a call executes, and the line "E"
/// ends each run, so analysis/invariants.py can drop the replay and match forge's own call count.
abstract contract HandlerBase is Test {
    mapping(bytes32 => uint256) internal _calls;
    mapping(bytes32 => uint256) internal _skips;
    bool private immutable RECORD = vm.envOr("MINIDEX_RECORD", false);

    function _logPath() internal pure virtual returns (string memory);

    function _call(string memory action) internal {
        _calls[keccak256(bytes(action))]++;
        _log("C,", action);
    }

    function _skip(string memory action) internal {
        _skips[keccak256(bytes(action))]++;
        _log("S,", action);
    }

    function _log(string memory kind, string memory value) internal {
        if (RECORD) vm.writeLine(_logPath(), string.concat(kind, value));
    }

    /// Test quality gate, called from afterInvariant: no action may skip (do nothing) on more than
    /// half of its calls. Uses the stored counters, so it judges the whole history behind the state;
    /// analysis/invariants.py applies the same limit to each run's own calls.
    function endRun(string[4] calldata actions) external {
        for (uint256 i; i < 4; ++i) {
            bytes32 key = keccak256(bytes(actions[i]));
            if (_calls[key] >= 20) assertLe(_skips[key] * 2, _calls[key], actions[i]); // not on shrunk sequences
        }
        _log("E", "");
    }
}
