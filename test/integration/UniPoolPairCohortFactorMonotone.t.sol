// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BucketRescaleFixture } from "./UniPoolPairBucketRescale.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using FillHarnessBook for UniPoolPairFillHarness;

contract UniPoolPairCohortFactorMonotoneTest is BucketRescaleFixture {
    address internal carol = address(0xCA401);

    function _assertWithinDeposit(uint256 orderId) internal view returns (uint256 resting_) {
        Order memory o = _views().getOrder(orderId);
        uint256 shares;
        (resting_, shares,) = pair.memberResting(orderId);
        assertLe(resting_, o.inputAmount, "no member reads above its deposit");
        if (o.isLent) assertLe(shares, o.inputShares, "no lent member reads above its deposited shares");
    }

    function _fillRound(bool isToken0, int24 tick, bool lent) internal returns (bool rescaled_) {
        ExecBucket memory pre = _bucketAt(isToken0, tick, lent);
        _fillOutAt(isToken0, tick, _bucketResting(isToken0, tick, lent) * 9 / 10);
        ExecBucket memory post = _bucketAt(isToken0, tick, lent);
        assertEq(post.count, pre.count, "the cohort is still the live one");
        assertGe(post.remainingFactor, ExecMath.RESCALE_FLOOR, "the factor stays at or above the rescale floor");
        assertLe(post.remainingFactor, RAY, "the factor stays at or under RAY");
        if (post.scale == pre.scale) {
            assertLt(post.remainingFactor, pre.remainingFactor, "within a scale a partial fill lowers the factor");
        } else {
            assertEq(post.scale, pre.scale + 1, "within a cohort the scale only steps up");
            rescaled_ = true;
        }
    }

    function _walkCohort(bool isToken0, int24 tick, bool lent, uint128 first, uint128 second, uint256 rounds)
        internal
        returns (uint256 rescales_)
    {
        uint256[] memory ids = new uint256[](3);
        uint256[] memory last = new uint256[](3);
        ids[0] = _placeAt(alice, isToken0, tick, first, lent);
        _fillOutAt(isToken0, tick, first / 2);
        ids[1] = _placeAt(bob, isToken0, tick, second, lent);
        assertLt(
            _views().getOrder(ids[1]).entryFactor, _views().getOrder(ids[0]).entryFactor, "the members joined apart"
        );
        uint256 members = 2;
        for (uint256 j; j < members; ++j) {
            last[j] = _assertWithinDeposit(ids[j]);
        }
        for (uint256 i; i < rounds; ++i) {
            bool rescaled = _fillRound(isToken0, tick, lent);
            for (uint256 j; j < members; ++j) {
                uint256 resting = _assertWithinDeposit(ids[j]);
                assertLe(resting, last[j], "a member's resting never rises");
                last[j] = resting;
            }
            if (rescaled) {
                ++rescales_;
                if (members == 2) {
                    ids[2] = _placeAt(carol, isToken0, tick, second, lent);
                    last[2] = _assertWithinDeposit(ids[2]);
                    members = 3;
                }
            }
        }
    }

    function test_fillTick_partialFillsOfAToken0Cohort_lowerTheFactorWithinAScaleAndKeepEveryMemberUnderItsDeposit()
        public
    {
        uint256 rescales = _walkCohort(true, TICK, false, 1e18, 3e17, 8);
        assertEq(rescales, 1, "the walk crossed one rescale");
    }

    function test_fillTick_partialFillsOfAToken1Cohort_lowerTheFactorWithinAScaleAndKeepEveryMemberUnderItsDeposit()
        public
    {
        uint256 rescales = _walkCohort(false, TICK1, false, 1e30, 3e29, 8);
        assertEq(rescales, 1, "the walk crossed one rescale");
    }

    function test_fillTick_partialFillsOfALentToken0Cohort_lowerTheFactorAndKeepEveryMemberUnderItsDeposit() public {
        (uint256 onTick, uint256 inRange) = _views().getAvailableLentOrder(TICK, true);
        uint256 room = onTick < inRange ? onTick : inRange;
        _walkCohort(true, TICK, true, uint128(room / 2), uint128(room / 4), 4);
    }
}
