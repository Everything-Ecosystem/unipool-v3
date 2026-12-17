// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { ExecBucket, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";

contract RangeNettingHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    function setLoanTick(int24 tick, uint232 version, uint128 amount) external {
        TokenStorage storage token = _token();
        token.tickBitmap.set(Utils._calcBitmapIndex(tick));
        token.tickVersion[tick] = version;
        token.tick[Ticks._calcTickId(tick, version)].amount = amount;
    }

    function setLentTick(int24 tick, uint120 version, uint256 norm, uint128 remainingFactor) external {
        TokenStorage storage side = _token();
        side.execBitmap.set(Utils._calcBitmapIndex(tick));
        _setBucket(side, tick, version, norm, remainingFactor);
    }

    function fillLoanWords(int24 lower, int24 upper, uint256 firstWord, uint256 lastWord, uint256 salt) external {
        TokenStorage storage token = _token();
        (uint256 first, uint256 last) = _wordsOf(lower, upper);
        token.tickBitmap.map.map[first] = firstWord;
        token.tickBitmap.map.map[last] = lastWord;
        for (uint256 w = first; w <= last; w++) {
            uint256 bits = token.tickBitmap.map.map[w];
            for (uint256 bit = 0; bit < 256; bit++) {
                if ((bits >> bit) & 1 == 0) continue;
                int24 tick = Utils._calcTickFromIndex((w << 8) | bit);
                uint256 r = uint256(keccak256(abi.encode(salt, tick)));
                uint232 version = uint232(r & 1);
                token.tickVersion[tick] = version;
                token.tick[Ticks._calcTickId(tick, version)].amount = uint128(r >> 128);
            }
        }
    }

    function fillLentWords(int24 lower, int24 upper, uint256 firstWord, uint256 lastWord, uint256 salt) external {
        TokenStorage storage side = _token();
        (uint256 first, uint256 last) = _wordsOf(lower, upper);
        side.execBitmap.map.map[first] = firstWord;
        side.execBitmap.map.map[last] = lastWord;
        for (uint256 w = first; w <= last; w++) {
            uint256 bits = side.execBitmap.map.map[w];
            for (uint256 bit = 0; bit < 256; bit++) {
                if ((bits >> bit) & 1 == 0) continue;
                int24 tick = Utils._calcTickFromIndex((w << 8) | bit);
                uint256 r = uint256(keccak256(abi.encode(salt, tick)));
                _setBucket(
                    side, tick, uint120(r & 1), uint128(r >> 128), uint128(((r >> 1) & type(uint96).max) % (RAY + 1))
                );
            }
        }
    }

    function borrowedInRange(int24 lower, int24 upper) external view returns (uint256) {
        return Availability._borrowedInRange(_token(), lower, upper);
    }

    function restingLentInRange(int24 lower, int24 upper) external view returns (uint256) {
        return Availability._restingLentInRange(_token(), lower, upper);
    }

    function referenceBorrowedInRange(int24 lower, int24 upper) external view returns (uint256 borrowed_) {
        TokenStorage storage token = _token();
        if (lower >= upper) {
            return 0;
        }
        uint256 index = Utils._calcBitmapIndex(lower);
        uint256 wordIndex = index >> 8;
        uint256 word = token.tickBitmap.wordOf(index);
        for (int24 i = lower; i < upper; i++) {
            if (index >> 8 != wordIndex) {
                wordIndex = index >> 8;
                word = token.tickBitmap.wordOf(index);
            }
            if (word & (1 << (index & 0xff)) != 0) {
                borrowed_ += token.tick[Ticks._calcTickId(i, token.tickVersion[i])].amount;
            }
            unchecked {
                --index;
            }
        }
    }

    function referenceRestingLentInRange(int24 lower, int24 upper) external view returns (uint256 resting_) {
        TokenStorage storage side = _token();
        if (lower >= upper) {
            return 0;
        }
        uint256 index = Utils._calcBitmapIndex(lower);
        uint256 wordIndex = index >> 8;
        uint256 word = side.execBitmap.wordOf(index);
        for (int24 i = lower; i < upper; i++) {
            if (index >> 8 != wordIndex) {
                wordIndex = index >> 8;
                word = side.execBitmap.wordOf(index);
            }
            if (word & (1 << (index & 0xff)) != 0) {
                resting_ += Availability._restingLentOnTick(side, i);
            }
            unchecked {
                --index;
            }
        }
    }

    function _setBucket(TokenStorage storage side, int24 tick, uint120 version, uint256 norm, uint128 remainingFactor)
        private
    {
        if (version != 0) ExecVersions._bump(side, tick, true, version - 1);
        ExecBucket storage bucket = side.execTick[Ticks._calcTickId(tick, version)];
        bucket.orderYieldPrincipalNorm = norm;
        bucket.remainingFactor = remainingFactor;
    }

    function _token() private view returns (TokenStorage storage token_) {
        token_ = Utils._getMainStorage().token0;
    }

    function _wordsOf(int24 lower, int24 upper) private pure returns (uint256 first_, uint256 last_) {
        first_ = Utils._calcBitmapIndex(upper - 1) >> 8;
        last_ = Utils._calcBitmapIndex(lower) >> 8;
    }
}

contract RangeNettingTest is Test {
    int256 internal constant TICK_CAP = TickMath.TICK_CAP;

    RangeNettingHarness internal harness;

    function setUp() public {
        harness = new RangeNettingHarness();
    }

    function _range(int24 anchor, uint8 size, uint8 straddle) internal pure returns (int24 lower_, int24 upper_) {
        int256 span = int256(bound(size, 1, TickMath.MAX_RANGE_SIZE));
        int256 lower = bound(anchor, -TICK_CAP + 1, TICK_CAP - span);
        if (straddle != 0 && span > 1) {
            int256 wordTop = Utils._calcTickFromIndex(Utils._calcBitmapIndex(int24(lower)) & ~uint256(0xff));
            lower = bound(wordTop - int256(uint256(straddle) % uint256(span - 1)), -TICK_CAP + 1, TICK_CAP - span);
        }
        lower_ = int24(lower);
        upper_ = int24(lower + span);
    }

    function _setLoanEnds(int24 lower, int24 upper, int24 boundary) internal {
        harness.setLoanTick(lower - 1, 0, 1);
        harness.setLoanTick(lower, 1, 2);
        harness.setLoanTick(boundary - 1, 0, 4);
        harness.setLoanTick(boundary, 1, 8);
        harness.setLoanTick(upper - 1, 2, 16);
        harness.setLoanTick(upper, 0, 32);
    }

    function _setLentEnds(int24 lower, int24 upper, int24 boundary) internal {
        harness.setLentTick(lower - 1, 0, 1, uint128(RAY));
        harness.setLentTick(lower, 1, 2, uint128(RAY));
        harness.setLentTick(boundary - 1, 0, 4, uint128(RAY));
        harness.setLentTick(boundary, 1, 8, uint128(RAY));
        harness.setLentTick(upper - 1, 2, 16, uint128(RAY));
        harness.setLentTick(upper, 0, 32, uint128(RAY));
    }

    function test_borrowedInRange_sumsTheRangesTicksOnBothSidesOfAWordBoundary() public {
        _setLoanEnds(250, 260, 256);
        _setLoanEnds(-5, 5, 0);
        assertEq(harness.borrowedInRange(250, 260), 30);
        assertEq(harness.borrowedInRange(-5, 5), 30);
    }

    function test_restingLentInRange_sumsTheRangesTicksOnBothSidesOfAWordBoundary() public {
        _setLentEnds(250, 260, 256);
        _setLentEnds(-5, 5, 0);
        assertEq(harness.restingLentInRange(250, 260), 30);
        assertEq(harness.restingLentInRange(-5, 5), 30);
    }

    function test_borrowedInRange_isZeroOnAnEmptyRange() public {
        _setLoanEnds(250, 260, 256);
        _setLentEnds(250, 260, 256);
        assertEq(harness.borrowedInRange(255, 255), 0);
        assertEq(harness.borrowedInRange(259, 250), 0);
        assertEq(harness.restingLentInRange(255, 255), 0);
        assertEq(harness.restingLentInRange(259, 250), 0);
    }

    function test_borrowedInRange_matchesTheTickByTickWalkAtTheTickDomainEnds() public {
        int24 top = int24(TICK_CAP);
        int24 bottom = int24(-TICK_CAP + 1);
        uint256 full = type(uint256).max;
        harness.fillLoanWords(top - 255, top, full, full, 1);
        harness.fillLoanWords(bottom, bottom + 255, full, full, 2);
        harness.fillLentWords(top - 255, top, full, full, 3);
        harness.fillLentWords(bottom, bottom + 255, full, full, 4);
        assertEq(harness.borrowedInRange(top - 255, top), harness.referenceBorrowedInRange(top - 255, top));
        assertEq(harness.borrowedInRange(bottom, bottom + 255), harness.referenceBorrowedInRange(bottom, bottom + 255));
        assertEq(harness.restingLentInRange(top - 255, top), harness.referenceRestingLentInRange(top - 255, top));
        assertEq(
            harness.restingLentInRange(bottom, bottom + 255), harness.referenceRestingLentInRange(bottom, bottom + 255)
        );
    }

    function testFuzz_borrowedInRange_matchesTheTickByTickWalk(
        int24 anchor,
        uint8 size,
        uint8 straddle,
        uint256 firstWord,
        uint256 lastWord,
        uint256 salt
    ) public {
        (int24 lower, int24 upper) = _range(anchor, size, straddle);
        harness.fillLoanWords(lower, upper, firstWord, lastWord, salt);
        assertEq(harness.borrowedInRange(lower, upper), harness.referenceBorrowedInRange(lower, upper));
    }

    function testFuzz_restingLentInRange_matchesTheTickByTickWalk(
        int24 anchor,
        uint8 size,
        uint8 straddle,
        uint256 firstWord,
        uint256 lastWord,
        uint256 salt
    ) public {
        (int24 lower, int24 upper) = _range(anchor, size, straddle);
        harness.fillLentWords(lower, upper, firstWord, lastWord, salt);
        assertEq(harness.restingLentInRange(lower, upper), harness.referenceRestingLentInRange(lower, upper));
    }
}
