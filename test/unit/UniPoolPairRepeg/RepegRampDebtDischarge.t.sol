// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_RAMP_TIME } from "../../../src/libraries/CryptoSwapConstants.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { RepegSurfaceHarness, RepegSurfaceTest } from "./RepegCandidateFoldDomain.t.sol";

contract RepegRampDebtDischargeTest is RepegSurfaceTest {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint256 internal constant STALE_HIGH_VIRTUAL_PRICE = 2e18;

    function _owing(uint256 rampStart, uint256 rampEnd) internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(1e18, 1e18, WAD);
        harness_.setRamp(ANN, 2 * ANN, rampStart, rampEnd);
        harness_.setProfit(STALE_HIGH_VIRTUAL_PRICE, WAD);
    }

    function _assertRefreshBooksTheLowerVirtualPrice(RepegSurfaceHarness harness) internal {
        assertTrue(harness.refresh(), "the reserves price");
        RepegSurfaceHarness.Surface memory booked = harness.surface();
        assertLt(booked.virtualPrice, STALE_HIGH_VIRTUAL_PRICE, "the refresh did not re-base the virtual price");
        assertEq(
            booked.xcpProfit,
            FixedPointMathLib.fullMulDiv(WAD, booked.virtualPrice, STALE_HIGH_VIRTUAL_PRICE),
            "the profit tracker follows the re-base"
        );
    }

    function _assertADecreaseReverts(RepegSurfaceHarness harness) internal {
        harness.setProfit(STALE_HIGH_VIRTUAL_PRICE, WAD);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector);
        harness.tweak();
    }

    function _assertADecreaseIsBooked(RepegSurfaceHarness harness) internal {
        harness.setProfit(STALE_HIGH_VIRTUAL_PRICE, WAD);
        assertTrue(harness.tweak());
        assertLt(harness.virtualPriceView(), STALE_HIGH_VIRTUAL_PRICE, "the open debt did not absorb the decrease");
    }

    function test_refreshCheckpoint_midRampKeepsTheDebt() public {
        RepegSurfaceHarness harness = _owing(NOW - 1 days, NOW + 1 days);

        _assertRefreshBooksTheLowerVirtualPrice(harness);

        assertEq(harness.surface().rampDebt, NOW + 1 days, "a mid-ramp refresh settled the debt");
        _assertADecreaseIsBooked(harness);
        assertEq(harness.surface().rampDebt, NOW + 1 days, "a mid-ramp pass settled the debt");
    }

    function test_refreshCheckpoint_oneSecondBeforeTheRampEndKeepsTheDebt() public {
        RepegSurfaceHarness harness = _owing(NOW - 1 days, NOW + 1);

        _assertRefreshBooksTheLowerVirtualPrice(harness);

        assertEq(harness.surface().rampDebt, NOW + 1);
        _assertADecreaseIsBooked(harness);
    }

    function test_refreshCheckpoint_atTheRampEndSettlesTheDebt_andTheNextDecreaseReverts() public {
        RepegSurfaceHarness harness = _owing(NOW - 1 days, NOW);

        _assertRefreshBooksTheLowerVirtualPrice(harness);

        assertEq(harness.surface().rampDebt, 0, "the refresh at the ramp end left the debt open");
        _assertADecreaseReverts(harness);
    }

    function test_refreshCheckpoint_afterTheRampEndSettlesTheDebt_andTheNextDecreaseReverts() public {
        RepegSurfaceHarness harness = _owing(NOW - 3 days, NOW - 1 days);

        _assertRefreshBooksTheLowerVirtualPrice(harness);

        assertEq(harness.surface().rampDebt, 0, "the refresh after the ramp end left the debt open");
        _assertADecreaseReverts(harness);
    }

    function test_refreshCheckpoint_withNoDebtBooksADecreaseAndOpensNone() public {
        RepegSurfaceHarness harness = _seeded(1e18, 1e18, WAD);
        harness.setProfit(STALE_HIGH_VIRTUAL_PRICE, WAD);

        _assertRefreshBooksTheLowerVirtualPrice(harness);

        assertEq(harness.surface().rampDebt, 0);
        _assertADecreaseReverts(harness);
    }

    function test_refreshCheckpoint_theUnpriceableSkipKeepsADebtPastItsEnd() public {
        RepegSurfaceHarness harness = _owing(NOW - 3 days, NOW - 1 days);
        harness.setReserves(1e17, 1e22);

        assertFalse(harness.refresh(), "the drained reserves priced");

        RepegSurfaceHarness.Surface memory skipped = harness.surface();
        assertEq(skipped.rampDebt, NOW - 1 days, "a refresh that booked nothing settled the debt");
        assertEq(
            skipped.virtualPrice, STALE_HIGH_VIRTUAL_PRICE, "a refresh that priced nothing moved the virtual price"
        );
        harness.setReserves(1e18, 1e18);
        _assertADecreaseIsBooked(harness);
        assertEq(harness.surface().rampDebt, 0, "the first priced pass after the ramp end settles the debt");
    }

    function test_rampAndStopInOneBlock_leaveTheShapeAndOpenTheDebtForExactlyOnePass() public {
        RepegSurfaceHarness harness = _seeded(1e18, 1e18, WAD);
        vm.warp(NOW + MIN_RAMP_TIME);
        uint256 start = NOW + MIN_RAMP_TIME;

        harness.rampAGamma(ANN, GAMMA, uint64(start + MIN_RAMP_TIME));
        assertEq(harness.surface().rampDebt, start + MIN_RAMP_TIME, "the ramp start opens the debt at its end");
        harness.stopRampAGamma();

        (uint256 ann, uint256 gamma,) = harness.currentAGammaAndD();
        assertEq(ann, ANN, "the shape moved");
        assertEq(gamma, GAMMA, "the shape moved");
        assertEq(harness.surface().rampDebt, start, "the stop moves the open debt's end to its own block");

        _assertADecreaseIsBooked(harness);
        assertEq(harness.surface().rampDebt, 0, "the one pass settled the debt");
        _assertADecreaseReverts(harness);
    }

    function test_rampToTheSameShape_keepsTheDebtOpenForEveryPassUntilItsEnd() public {
        RepegSurfaceHarness harness = _seeded(1e18, 1e18, WAD);
        vm.warp(NOW + MIN_RAMP_TIME);
        uint256 end = NOW + 2 * MIN_RAMP_TIME;
        harness.rampAGamma(ANN, GAMMA, uint64(end));

        _assertADecreaseIsBooked(harness);
        vm.warp(end - 1);
        _assertADecreaseIsBooked(harness);
        assertEq(harness.surface().rampDebt, end, "a pass before the end settled the debt");

        vm.warp(end);
        _assertADecreaseIsBooked(harness);
        assertEq(harness.surface().rampDebt, 0, "the pass at the end left the debt open");
        _assertADecreaseReverts(harness);
    }

    function test_withoutARamp_theSameDecreaseReverts() public {
        RepegSurfaceHarness harness = _seeded(1e18, 1e18, WAD);
        vm.warp(NOW + MIN_RAMP_TIME);

        _assertADecreaseReverts(harness);
    }
}
