// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";

/// @notice Gas of the last external call, as pre-registered (amendment A1).
abstract contract GasLib is Test {
    /// @return gross gasTotalUsed: includes the 21,000 base cost and calldata (isolation is on).
    /// @return net   receipt-equivalent gas: gross - min(refund, gross / 5), the EIP-3529 cap.
    function _receiptGas() internal view returns (uint256 gross, uint256 net) {
        Vm.Gas memory g = vm.lastFrameGas();
        assertEq(g.gasStateUsed, 0, "EIP-8037 state gas must be off (prague)");
        gross = g.gasTotalUsed;
        uint256 refund = g.gasRefunded > 0 ? uint256(uint64(g.gasRefunded)) : 0;
        uint256 cap = gross / 5;
        net = gross - (refund < cap ? refund : cap);
    }

    /// @notice Least-squares slope of ys[i] against x = i + 1, rounded down.
    function _slope(uint256[] memory ys) internal pure returns (uint256) {
        uint256 n = ys.length;
        (uint256 sx, uint256 sy, uint256 sxx, uint256 sxy) = (0, 0, 0, 0);
        for (uint256 i; i < n; ++i) {
            uint256 x = i + 1;
            sx += x;
            sy += ys[i];
            sxx += x * x;
            sxy += x * ys[i];
        }
        return (n * sxy - sx * sy) / (n * sxx - sx * sx);
    }
}
