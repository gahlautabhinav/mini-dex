// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {TickBitmap} from "../src/lib/TickBitmap.sol";

contract BitmapHarness {
    using TickBitmap for TickBitmap.Bitmap;

    TickBitmap.Bitmap internal b;

    function set(uint16 t) external {
        b.set(t);
    }

    function clear(uint16 t) external {
        b.clear(t);
    }

    function isSet(uint16 t) external view returns (bool) {
        return b.isSet(t);
    }

    function lowest() external view returns (bool, uint16) {
        return b.lowest();
    }

    function highest() external view returns (bool, uint16) {
        return b.highest();
    }

    function above(uint16 t) external view returns (bool, uint16) {
        return b.nextAtOrAbove(t);
    }

    function below(uint16 t) external view returns (bool, uint16) {
        return b.nextAtOrBelow(t);
    }

    function summary() external view returns (uint256) {
        return b.summary;
    }

    function word(uint256 w) external view returns (uint256) {
        return b.words[w];
    }
}

contract TickBitmapTest is Test {
    BitmapHarness h;

    function setUp() public {
        h = new BitmapHarness();
    }

    function _eq(bool f, uint16 t, bool ef, uint16 et) internal pure {
        assertEq(f, ef, "found");
        if (ef) assertEq(t, et, "tick");
    }

    function test_empty() public view {
        (bool f,) = h.lowest();
        assertFalse(f);
        (f,) = h.highest();
        assertFalse(f);
        (f,) = h.above(0);
        assertFalse(f);
        (f,) = h.below(65535);
        assertFalse(f);
    }

    function test_edgeTicks() public {
        uint16[4] memory ts = [uint16(1), 255, 256, 65535];
        for (uint256 i; i < 4; ++i) h.set(ts[i]);
        for (uint256 i; i < 4; ++i) assertTrue(h.isSet(ts[i]));
        assertFalse(h.isSet(254));
        assertFalse(h.isSet(0));
        (bool f, uint16 t) = h.lowest();
        _eq(f, t, true, 1);
        (f, t) = h.highest();
        _eq(f, t, true, 65535);
        (f, t) = h.above(2);
        _eq(f, t, true, 255);
        (f, t) = h.above(256);
        _eq(f, t, true, 256);
        (f, t) = h.above(257); // crosses 254 empty words
        _eq(f, t, true, 65535);
        (f, t) = h.below(65534);
        _eq(f, t, true, 256);
        (f, t) = h.below(255);
        _eq(f, t, true, 255);
        (f, t) = h.below(0);
        _eq(f, t, false, 0);
        assertEq(h.summary(), (1 << 0) | (1 << 1) | (1 << 255));
    }

    function test_clearMaintainsSummary() public {
        h.set(300);
        h.set(301);
        h.clear(300);
        assertEq(h.summary(), 1 << 1);
        h.clear(301);
        assertEq(h.summary(), 0);
        assertEq(h.word(1), 0);
        (bool f,) = h.lowest();
        assertFalse(f);
    }

    function test_setTwiceAndClearUnset() public {
        h.set(10);
        h.set(10);
        h.clear(11); // clearing an unset bit leaves the word untouched
        assertTrue(h.isSet(10));
        assertEq(h.summary(), 1);
    }

    /// Naive answers for lowest, highest, at-or-above q, at-or-below q.
    function _naive(uint16[8] memory ts, bool[8] memory live, uint16 q)
        internal
        pure
        returns (bool[4] memory e, uint16[4] memory v)
    {
        for (uint256 i; i < 8; ++i) {
            if (!live[i]) continue;
            uint16 t = ts[i];
            if (!e[0] || t < v[0]) (e[0], v[0]) = (true, t);
            if (!e[1] || t > v[1]) (e[1], v[1]) = (true, t);
            if (t >= q && (!e[2] || t < v[2])) (e[2], v[2]) = (true, t);
            if (t <= q && (!e[3] || t > v[3])) (e[3], v[3]) = (true, t);
        }
    }

    /// Reference: linear scan over the ticks the test set and did not clear.
    function testFuzz_matchesNaive(uint16[8] memory ts, uint8 clearMask, uint16 q) public {
        bool[8] memory live;
        for (uint256 i; i < 8; ++i) {
            h.set(ts[i]);
            live[i] = true;
        }
        for (uint256 i; i < 8; ++i) {
            if (clearMask & (1 << i) != 0) {
                h.clear(ts[i]);
                for (uint256 j; j < 8; ++j) if (ts[j] == ts[i]) live[j] = false;
            }
        }
        (bool[4] memory e, uint16[4] memory v) = _naive(ts, live, q);
        for (uint256 i; i < 8; ++i) if (live[i]) assertTrue(h.isSet(ts[i]));
        (bool f, uint16 t2) = h.lowest();
        _eq(f, t2, e[0], v[0]);
        (f, t2) = h.highest();
        _eq(f, t2, e[1], v[1]);
        (f, t2) = h.above(q);
        _eq(f, t2, e[2], v[2]);
        (f, t2) = h.below(q);
        _eq(f, t2, e[3], v[3]);
        // summary bit set <=> word non-zero, for every word the test touched
        for (uint256 i; i < 8; ++i) {
            uint256 w = uint256(ts[i]) >> 8;
            assertEq(h.summary() & (1 << w) != 0, h.word(w) != 0);
        }
    }
}
