// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLiquidationLadderFixture } from "./UniPoolPairLiquidationLadderFixture.t.sol";

contract UniPoolPairLiquidationLowestTickTest is UniPoolPairLiquidationLadderFixture {
    int24 internal constant HEALTHY_OFFSET = 30;
    uint256 internal constant DUE_AGE = 7 days;
    uint256 internal constant HEALTHY_DUE_AGE = 30 days;

    function _seedThreeDueAndOneHealthy(bool isToken0) internal returns (int24 first_) {
        first_ = _firstBorrowableTick(isToken0);
        _borrowAt(isToken0, DUST_LOAN, first_);
        _borrowAt(isToken0, DUST_LOAN, first_ + 1);
        _borrowAt(isToken0, DUST_LOAN, first_ + 2);
        _borrowAt(isToken0, DUST_LOAN, first_ + HEALTHY_OFFSET);
    }

    function _assertLowest(bool isToken0, int24 expected, string memory stage) internal view {
        (int24 stored,) = pair.loanPresence(isToken0);
        string memory side = isToken0 ? "token0 " : "token1 ";
        assertEq(stored, expected, string.concat(side, "stored lowestTick ", stage));
        int24 viewed = isToken0 ? _view().getLowestTick0() : _view().getLowestTick1();
        assertEq(viewed, expected, string.concat(side, "getLowestTick ", stage));
    }

    function test_liquidate_lowestTickFollowsTheWalkToTheSentinel() public {
        _setRates(HOT_RATE_BPS);
        int24 first0 = _seedThreeDueAndOneHealthy(true);
        int24 first1 = _seedThreeDueAndOneHealthy(false);
        vm.warp(vm.getBlockTimestamp() + DUE_AGE);
        pair.updateState();
        (uint256 due0, uint256 due1) = _dueTicks();
        assertEq(due0, 3, "three token0 ticks are due, the healthy one is not");
        assertEq(due1, 3, "three token1 ticks are due, the healthy one is not");
        _assertLowest(true, first0, "before any liquidation");
        _assertLowest(false, first1, "before any liquidation");

        LiquidationResult memory partialWalk = pair.liquidate(1);

        assertEq(partialWalk.liquidatedTicks0 + partialWalk.liquidatedTicks1, 2, "one tick a side");
        _assertLowest(true, first0 + 1, "after a partial walk is the second due tick");
        _assertLowest(false, first1 + 1, "after a partial walk is the second due tick");

        LiquidationResult memory fullPass = pair.liquidate(type(uint256).max);

        assertEq(fullPass.liquidatedTicks0 + fullPass.liquidatedTicks1, 4, "the two due ticks left on each side");
        _assertLowest(true, first0 + HEALTHY_OFFSET, "after a full pass is the healthy tick");
        _assertLowest(false, first1 + HEALTHY_OFFSET, "after a full pass is the healthy tick");

        vm.warp(vm.getBlockTimestamp() + HEALTHY_DUE_AGE);
        LiquidationResult memory last = pair.liquidate(type(uint256).max);

        assertEq(last.liquidatedTicks0, 1, "the healthy token0 tick came due and settled");
        assertEq(last.liquidatedTicks1, 1, "the healthy token1 tick came due and settled");
        _assertLowest(true, type(int24).max, "of an emptied side is the int24.max sentinel");
        _assertLowest(false, type(int24).max, "of an emptied side is the int24.max sentinel");
    }
}
