// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.0;

import { LibBit } from "solady-0.1/utils/LibBit.sol";
import { LibBitmap } from "solady-0.1/utils/LibBitmap.sol";

/// @title UniPoolBitmap
/// @notice A 24-bit bitmap indexed by region (`top`) and by word (`mid`): every bounded search is O(1).
/// @dev Maintain `top` and `mid` ONLY via {set}/{unset}, or they desync and searches under-report.
library UniPoolBitmap {
    using LibBitmap for LibBitmap.Bitmap;

    /// @dev Sentinel for "no set bit found", mirroring {LibBitmap.NOT_FOUND}.
    uint256 internal constant NOT_FOUND = type(uint256).max;

    /// @dev The region `top` never records and searches always visit; every int16 tick's index lies in it.
    uint256 internal constant HOME_REGION = 0x80;

    /// @dev {HOME_REGION}'s bit in a region mask.
    uint256 private constant HOME_BIT = uint256(1) << HOME_REGION;

    /// @notice The bitmap; an index below 2^24 is `region << 16 | word << 8 | bit`.
    /// @param map The underlying flat bitmap, at the struct's own slot.
    /// @param top Bit `r` set ⟺ `mid[r]` is nonzero, for every region `r` but {HOME_REGION}, never set.
    /// @param mid Bit `w` of `mid[r]` set ⟺ `map`'s word `r << 8 | w` is nonzero.
    struct Bitmap {
        LibBitmap.Bitmap map;
        uint256 top;
        uint256[256] mid;
    }

    /// @param b The bitmap.
    /// @param index The bit index.
    /// @return isSet_ True iff the bit is set.
    function get(Bitmap storage b, uint256 index) internal view returns (bool isSet_) {
        isSet_ = b.map.get(index);
    }

    /// @notice The raw map word holding `index` — one SLOAD for a bounded window's membership; bit `index & 0xff`
    /// is `index`'s own.
    /// @param b The bitmap.
    /// @param index Any index inside the wanted word.
    /// @return word_ The word's bits.
    function wordOf(Bitmap storage b, uint256 index) internal view returns (uint256 word_) {
        word_ = b.map.map[index >> 8];
    }

    /// @notice Sets `index` in the map, its word's `mid` bit and, outside {HOME_REGION}, its region's `top` bit.
    /// @param b The bitmap.
    /// @param index The bit index, below 2^24.
    function set(Bitmap storage b, uint256 index) internal {
        assembly ("memory-safe") {
            // map[index >> 8] |= bit: `map` sits at `b.slot`, so its words at keccak256(word, b.slot)
            mstore(0x00, shr(8, index))
            mstore(0x20, b.slot)
            let slot := keccak256(0x00, 0x40)
            let word := sload(slot)
            sstore(slot, or(word, shl(and(index, 0xff), 1)))
            // the mid invariant (mid bit set iff word nonzero): only a word's first bit moves `mid` and `top`
            if iszero(word) {
                // mid[region] at b.slot + 2 + region (after `top`); region < 256 as index < 2^24
                let region := shr(16, index)
                slot := add(add(b.slot, 2), region)
                let midWord := sload(slot)
                sstore(slot, or(midWord, shl(and(shr(8, index), 0xff), 1)))
                // the region's first word outside HOME: record the region in `top` (b.slot + 1)
                if iszero(or(midWord, eq(region, HOME_REGION))) {
                    let topSlot := add(b.slot, 1)
                    sstore(topSlot, or(sload(topSlot), shl(region, 1)))
                }
            }
        }
    }

    /// @notice Unsets `index`, clearing its word's `mid` bit when the word empties and, outside {HOME_REGION}, its
    /// region's `top` bit when the region empties.
    /// @param b The bitmap.
    /// @param index The bit index, below 2^24.
    function unset(Bitmap storage b, uint256 index) internal {
        assembly ("memory-safe") {
            // map[index >> 8] &= ~bit, keeping the new word for the emptiness check
            mstore(0x00, shr(8, index))
            mstore(0x20, b.slot)
            let slot := keccak256(0x00, 0x40)
            let word := and(sload(slot), not(shl(and(index, 0xff), 1)))
            sstore(slot, word)
            if iszero(word) {
                // the word emptied: clear its bit in mid[region] (b.slot + 2 + region)
                let region := shr(16, index)
                slot := add(add(b.slot, 2), region)
                word := and(sload(slot), not(shl(and(shr(8, index), 0xff), 1)))
                sstore(slot, word)
                // the region emptied outside HOME: clear it from `top` (b.slot + 1)
                if iszero(or(word, eq(region, HOME_REGION))) {
                    let topSlot := add(b.slot, 1)
                    sstore(topSlot, and(sload(topSlot), not(shl(region, 1))))
                }
            }
        }
    }

    /// @notice The highest set index in `[floorIndex, upTo]`, or {NOT_FOUND}.
    /// @param b The bitmap.
    /// @param upTo The inclusive upper bound, below 2^24.
    /// @param floorIndex The inclusive lower bound, below 2^24.
    /// @return index_ The found index, or {NOT_FOUND} when no bit in the range is set.
    function findLastSet(Bitmap storage b, uint256 upTo, uint256 floorIndex) internal view returns (uint256 index_) {
        uint256 wordIndex = upTo >> 8;
        uint256 word = b.map.map[wordIndex];
        uint256 region;
        uint256 midWord;
        assembly ("memory-safe") {
            // the word's bits at or below `upTo`'s: max >> (255 - (upTo & 0xff))
            word := and(word, shr(and(not(upTo), 0xff), not(0)))
            if iszero(word) {
                // mid[region] (b.slot + 2 + region), keeping the region's words strictly below `wordIndex`
                region := shr(16, upTo)
                midWord := and(sload(add(add(b.slot, 2), region)), sub(shl(and(wordIndex, 0xff), 1), 1))
            }
        }
        if (word == 0) {
            if (midWord == 0) {
                uint256 floorRegion = floorIndex >> 16;
                if (floorRegion >= region) return NOT_FOUND;
                // `top` omits HOME: HOME is always a candidate, and the only one whose mid word may be zero
                uint256 regions =
                    (b.top | HOME_BIT) & ~(type(uint256).max << region) & (type(uint256).max << floorRegion);
                do {
                    if (regions == 0) return NOT_FOUND;
                    region = LibBit.fls(regions);
                    regions ^= uint256(1) << region;
                    midWord = b.mid[region];
                } while (midWord == 0);
            }
            // the mid invariant guarantees the word is nonzero
            wordIndex = (region << 8) | LibBit.fls(midWord);
            word = b.map.map[wordIndex];
        }
        index_ = (wordIndex << 8) | LibBit.fls(word);
        if (index_ < floorIndex) index_ = NOT_FOUND;
    }

    /// @notice The lowest set index in `[from, ceilIndex]`, or {NOT_FOUND}.
    /// @param b The bitmap.
    /// @param from The inclusive lower bound, below 2^24.
    /// @param ceilIndex The inclusive upper bound, below 2^24.
    /// @return index_ The found index, or {NOT_FOUND} when no bit in the range is set.
    function findFirstSet(Bitmap storage b, uint256 from, uint256 ceilIndex) internal view returns (uint256 index_) {
        uint256 wordIndex = from >> 8;
        uint256 word = b.map.map[wordIndex];
        uint256 region;
        uint256 midWord;
        assembly ("memory-safe") {
            // the word's bits at or above `from`'s
            word := and(word, shl(and(from, 0xff), not(0)))
            if iszero(word) {
                // mid[region] (b.slot + 2 + region), keeping the region's words strictly above `wordIndex`; a
                // shift by 256 (the region's last word) yields 0 — exactly "nothing above"
                region := shr(16, from)
                let above := add(and(wordIndex, 0xff), 1)
                midWord := shl(above, shr(above, sload(add(add(b.slot, 2), region))))
            }
        }
        if (word == 0) {
            if (midWord == 0) {
                uint256 ceilRegion = ceilIndex >> 16;
                if (ceilRegion <= region) return NOT_FOUND;
                // `top` omits HOME: HOME is always a candidate, and the only one whose mid word may be zero
                uint256 regions = (b.top | HOME_BIT) & (type(uint256).max << (region + 1))
                    & (type(uint256).max >> (255 - ceilRegion));
                do {
                    if (regions == 0) return NOT_FOUND;
                    region = LibBit.ffs(regions);
                    regions ^= uint256(1) << region;
                    midWord = b.mid[region];
                } while (midWord == 0);
            }
            // the mid invariant guarantees the word is nonzero
            wordIndex = (region << 8) | LibBit.ffs(midWord);
            word = b.map.map[wordIndex];
        }
        index_ = (wordIndex << 8) | LibBit.ffs(word);
        if (index_ > ceilIndex) index_ = NOT_FOUND;
    }

    /// @notice Where a search from `from` toward `to` can start, read from the summaries instead of `from`'s word.
    /// @param b The bitmap.
    /// @param from The search's inclusive near bound, below 2^24.
    /// @param to The search's inclusive far bound, below 2^24.
    /// @param down Whether the search runs to lower indices ({findLastSet}) or to higher ones ({findFirstSet}).
    /// @return start_ `from`, or the near end of the nearest populated word past `from`'s, no bit set strictly between
    /// the two; {NOT_FOUND} only when no bit between `from` and `to` is set.
    function searchStart(Bitmap storage b, uint256 from, uint256 to, bool down) internal view returns (uint256 start_) {
        uint256 region = from >> 16;
        uint256 words;
        uint256 midWord;
        uint256 regions;
        assembly ("memory-safe") {
            // the words of `from`'s region from its word on, that word included: it is not read
            let wordBit := and(shr(8, from), 0xff)
            words := shl(wordBit, not(0))
            if down { words := shr(xor(wordBit, 0xff), not(0)) }
            // HOME, which `top` omits, reads its mid word (b.slot + 2 + HOME) first; any other region reads `top` first
            let near := region
            if eq(region, HOME_REGION) {
                midWord := and(sload(add(b.slot, add(2, HOME_REGION))), words)
                near := add(region, 1)
                if down { near := sub(region, 1) }
            }
            // the candidate regions left between the bounds: `top | HOME_BIT` (`top` at b.slot + 1) over [lo, hi]
            if iszero(midWord) {
                let lo := near
                let hi := shr(16, to)
                if down {
                    lo := hi
                    hi := near
                }
                if iszero(gt(lo, hi)) {
                    regions := and(
                        or(sload(add(b.slot, 1)), shl(HOME_REGION, 1)),
                        and(shr(xor(hi, 0xff), not(0)), shl(lo, not(0)))
                    )
                }
            }
        }
        while (midWord == 0) {
            if (regions == 0) return NOT_FOUND;
            uint256 r = LibBit.fls(_nearest(regions, down));
            assembly ("memory-safe") {
                // region r, nearest first and once: its mid word (b.slot + 2 + r), cut to `words` in `from`'s region;
                // `region` then steps to r, as only the first region visited can be `from`'s
                regions := xor(regions, shl(r, 1))
                midWord := sload(add(add(b.slot, 2), r))
                if eq(r, region) { midWord := and(midWord, words) }
                region := r
            }
        }
        start_ = (region << 16) | (LibBit.fls(_nearest(midWord, down)) << 8);
        assembly ("memory-safe") {
            // the word's near end, its top bit going down; `from` itself in `from`'s own word
            if down { start_ := or(start_, 0xff) }
            if xor(down, lt(start_, from)) { start_ := from }
        }
    }

    /// @param x A nonzero mask.
    /// @param down Whether its highest bit is the nearest; else its lowest is.
    /// @return x_ `x` going down, its lowest bit alone going up: either way, {LibBit.fls} finds the nearest bit.
    function _nearest(uint256 x, bool down) private pure returns (uint256 x_) {
        assembly ("memory-safe") {
            // x & -x isolates the lowest bit
            x_ := x
            if iszero(down) { x_ := and(x, sub(0, x)) }
        }
    }
}
