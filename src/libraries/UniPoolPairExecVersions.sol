// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { ExecVersionsSlot, TokenStorage } from "../UniPoolTypes.sol";

/// @title The exec sub-buckets' current versions and occupancy tags, two ticks to a slot.
/// @notice `execVersions[tick >> 1]` holds four 64-bit legs, from the low bits: the even tick's lent and non-lent
/// sub-buckets, then the odd tick's; the shift floors, so ticks `2k` and `2k + 1` share key `k` below zero too. A leg
/// is its sub-bucket's version over a 4-bit tag the sweep reads before the bucket: 0 means the current version
/// registered no norm, so the sub-bucket is skipped unread; a set tag may outlive the last exit, the bucket's norm
/// then decides. A bump clears it.
library UniPoolPairExecVersions {
    /// @notice The highest version a sub-bucket reaches: a leg keeps 60 bits for it.
    uint256 internal constant MAX_VERSION = (1 << 60) - 1;

    /// @notice A leg's tag bits, under its version.
    uint256 private constant TAG_BITS = 4;

    /// @notice A leg's tag, in place.
    uint256 private constant TAG_MASK = 2 ** TAG_BITS - 1;

    /// @notice A whole leg, in place.
    uint256 private constant LEG_MASK = type(uint64).max;

    /// @notice Moves a sub-bucket to its next version, untagged.
    /// @param side The sub-bucket's token side.
    /// @param tick The exec tick.
    /// @param isLent Whether the lent sub-bucket, else the non-lent one.
    /// @param version The sub-bucket's current version.
    function _bump(TokenStorage storage side, int24 tick, bool isLent, uint256 version) internal {
        if (version >= MAX_VERSION) revert SafeCastLib.Overflow();
        uint256 shift = _shift(tick, isLent);
        _write(side.execVersions[tick >> 1], LEG_MASK << shift, (version + 1) << TAG_BITS << shift);
    }

    /// @notice Writes a sub-bucket's occupancy tag, its version kept.
    /// @param side The sub-bucket's token side.
    /// @param tick The exec tick.
    /// @param isLent Whether the lent sub-bucket, else the non-lent one.
    /// @param tag The tag, an OR of the {UniPoolPairExecMath} `SLOT_*` bits.
    function _setTag(TokenStorage storage side, int24 tick, bool isLent, uint8 tag) internal {
        uint256 shift = _shift(tick, isLent);
        _write(side.execVersions[tick >> 1], TAG_MASK << shift, uint256(tag) << shift);
    }

    /// @param side The sub-bucket's token side.
    /// @param tick The exec tick.
    /// @param isLent Whether the lent sub-bucket, else the non-lent one.
    /// @return version_ The sub-bucket's current version.
    /// @return tag_ Its occupancy tag.
    function _read(TokenStorage storage side, int24 tick, bool isLent)
        internal
        view
        returns (uint232 version_, uint8 tag_)
    {
        (version_, tag_) = _leg(_load(side, tick), tick, isLent);
    }

    /// @param side The token side.
    /// @param tick The exec tick.
    /// @return word_ The tick's version slot, its pair tick's legs included.
    function _load(TokenStorage storage side, int24 tick) internal view returns (uint256 word_) {
        word_ = side.execVersions[tick >> 1].legs;
    }

    /// @param word The tick's version slot ({_load}).
    /// @param tick The exec tick.
    /// @param isLent Whether the lent sub-bucket, else the non-lent one.
    /// @return version_ The sub-bucket's current version.
    /// @return tag_ Its occupancy tag.
    function _leg(uint256 word, int24 tick, bool isLent) internal pure returns (uint232 version_, uint8 tag_) {
        uint256 leg = word >> _shift(tick, isLent);
        // SAFETY: masked to 60 and 4 bits
        // forge-lint: disable-next-item(unsafe-typecast)
        (version_, tag_) = (uint232((leg >> TAG_BITS) & MAX_VERSION), uint8(leg & TAG_MASK));
    }

    /// @notice Replaces the `mask` bits of a version slot with `bits`, the slot's other bits kept.
    /// @param versions The version slot.
    /// @param mask The bits replaced.
    /// @param bits Their new value, within `mask`.
    function _write(ExecVersionsSlot storage versions, uint256 mask, uint256 bits) private {
        versions.legs = versions.legs & ~mask | bits;
    }

    /// @param tick The exec tick.
    /// @param isLent Whether the lent sub-bucket, else the non-lent one.
    /// @return shift_ The leg's offset in its slot.
    function _shift(int24 tick, bool isLent) private pure returns (uint256 shift_) {
        assembly ("memory-safe") {
            // 128 for an odd tick, its low bit in two's complement, plus 64 for the non-lent leg
            shift_ := or(shl(7, and(tick, 1)), shl(6, iszero(isLent)))
        }
    }
}
