// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title TickBitmap
/// @notice Two-level bitmap over uint16 ticks: 256 words of 256 bits, plus one summary word whose
///         bit w is set iff word w is non-zero. Any lookup reads at most 3 storage words.
/// @dev Written from scratch. The idea of a tick bitmap comes from Uniswap v3's TickBitmap
///      (BUSL-1.1, cited, not copied); the summary level and the search order are this repo's.
library TickBitmap {
    struct Bitmap {
        uint256 summary;
        mapping(uint256 => uint256) words;
    }

    function set(Bitmap storage b, uint16 tick) internal {
        (uint256 w, uint256 bit) = (uint256(tick) >> 8, uint256(tick) & 0xff);
        uint256 word = b.words[w];
        if (word == 0) b.summary |= 1 << w;
        b.words[w] = word | (1 << bit);
    }

    function clear(Bitmap storage b, uint16 tick) internal {
        (uint256 w, uint256 bit) = (uint256(tick) >> 8, uint256(tick) & 0xff);
        uint256 word = b.words[w] & ~(1 << bit);
        b.words[w] = word;
        if (word == 0) b.summary &= ~(1 << w);
    }

    function isSet(Bitmap storage b, uint16 tick) internal view returns (bool) {
        return b.words[uint256(tick) >> 8] & (1 << (uint256(tick) & 0xff)) != 0;
    }

    /// @notice Lowest set tick. Reads 2 words.
    function lowest(Bitmap storage b) internal view returns (bool found, uint16 tick) {
        uint256 s = b.summary;
        if (s == 0) return (false, 0);
        uint256 w = _lsb(s);
        return (true, _tick(w, _lsb(b.words[w])));
    }

    /// @notice Highest set tick. Reads 2 words.
    function highest(Bitmap storage b) internal view returns (bool found, uint16 tick) {
        uint256 s = b.summary;
        if (s == 0) return (false, 0);
        uint256 w = Math.log2(s);
        return (true, _tick(w, Math.log2(b.words[w])));
    }

    /// @notice Lowest set tick >= `tick`. Reads at most 3 words.
    function nextAtOrAbove(Bitmap storage b, uint16 tick) internal view returns (bool found, uint16 next) {
        (uint256 w, uint256 bit) = (uint256(tick) >> 8, uint256(tick) & 0xff);
        uint256 masked = b.words[w] & ~((1 << bit) - 1);
        if (masked != 0) return (true, _tick(w, _lsb(masked)));
        if (w == 255) return (false, 0);
        uint256 s = (b.summary >> (w + 1)) << (w + 1);
        if (s == 0) return (false, 0);
        uint256 w2 = _lsb(s);
        return (true, _tick(w2, _lsb(b.words[w2])));
    }

    /// @notice Highest set tick <= `tick`. Reads at most 3 words.
    function nextAtOrBelow(Bitmap storage b, uint16 tick) internal view returns (bool found, uint16 next) {
        (uint256 w, uint256 bit) = (uint256(tick) >> 8, uint256(tick) & 0xff);
        uint256 mask = bit == 255 ? type(uint256).max : (1 << (bit + 1)) - 1;
        uint256 masked = b.words[w] & mask;
        if (masked != 0) return (true, _tick(w, Math.log2(masked)));
        uint256 s = b.summary & ((1 << w) - 1);
        if (s == 0) return (false, 0);
        uint256 w2 = Math.log2(s);
        return (true, _tick(w2, Math.log2(b.words[w2])));
    }

    /// @dev Word index and bit index are both <= 255, so the result always fits in uint16.
    function _tick(uint256 w, uint256 bit) private pure returns (uint16) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint16((w << 8) | bit);
    }

    /// @dev Index of the least significant set bit; x must be non-zero.
    function _lsb(uint256 x) private pure returns (uint256) {
        unchecked {
            return Math.log2(x & (0 - x));
        }
    }
}
