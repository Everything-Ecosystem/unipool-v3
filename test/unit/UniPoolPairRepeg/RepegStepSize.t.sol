// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { RepegSurfaceHarness, RepegSurfaceTest } from "./RepegCandidateFoldDomain.t.sol";

contract RepegStepSizeTest is RepegSurfaceTest {
    uint256 internal constant SCALE = 1e18;
    uint256 internal constant ADJUSTMENT_STEP = 2e15;

    function _assertNoStep(uint256 oracle, string memory where) internal {
        RepegSurfaceHarness harness = _seeded(SCALE, oracle, WAD);
        _assertUnavailable(harness, where);

        vm.recordLogs();
        assertTrue(harness.tweak(), where);
        assertFalse(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), where);
        assertEq(harness.priceScaleView(), SCALE, where);
        assertEq(harness.surface().lastStepTimestamp, 0, where);

        assertFalse(_seeded(SCALE, oracle, WAD).forceRepegWrapper(), where);
    }

    function _assertStepsTo(uint256 oracle, uint256 expected, string memory where) internal {
        RepegSurfaceHarness harness = _seeded(SCALE, oracle, WAD);
        Preview memory v = _preview(harness);
        assertTrue(v.available, where);
        assertEq(v.priceScaleCandidate, expected, where);
        assertTrue(v.gatePassed, where);

        vm.recordLogs();
        assertTrue(harness.tweak(), where);
        assertTrue(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), where);
        assertEq(harness.priceScaleView(), expected, where);

        RepegSurfaceHarness forced = _seeded(SCALE, oracle, WAD);
        assertTrue(forced.forceRepegWrapper(), where);
        assertEq(forced.priceScaleView(), expected, where);
    }

    function test_tweakPrice_takesNoStepWhileTheOracleIsWithinOneAdjustmentStep() public {
        _assertNoStep(SCALE, "the oracle on the scale");
        _assertNoStep(SCALE + 1e15, "half an adjustment step above");
        _assertNoStep(SCALE - 1e15, "half an adjustment step below");
        _assertNoStep(SCALE + ADJUSTMENT_STEP, "exactly one adjustment step above");
        _assertNoStep(SCALE - ADJUSTMENT_STEP, "exactly one adjustment step below");
    }

    function test_tweakPrice_stepsOnceTheOracleIsOneWeiPastOneAdjustmentStep() public {
        _assertStepsTo(SCALE + ADJUSTMENT_STEP + 1, SCALE + ADJUSTMENT_STEP, "one wei past, above");
        _assertStepsTo(SCALE - ADJUSTMENT_STEP - 1, SCALE - ADJUSTMENT_STEP, "one wei past, below");
    }

    function test_tweakPrice_stepsExactlyOneAdjustmentStepWhileItDominatesAFifthOfTheDistance() public {
        _assertStepsTo(1.005e18, SCALE + ADJUSTMENT_STEP, "oracle 0.5% above");
        _assertStepsTo(1.009e18, SCALE + ADJUSTMENT_STEP, "oracle 0.9% above");
        _assertStepsTo(0.995e18, SCALE - ADJUSTMENT_STEP, "oracle 0.5% below");
        _assertStepsTo(0.991e18, SCALE - ADJUSTMENT_STEP, "oracle 0.9% below");
    }

    function test_tweakPrice_switchesToAFifthOfTheDistanceOnceItExceedsTheAdjustmentStep() public {
        _assertStepsTo(1.01e18, SCALE + ADJUSTMENT_STEP, "a fifth of the distance equals the adjustment step, above");
        _assertStepsTo(0.99e18, SCALE - ADJUSTMENT_STEP, "a fifth of the distance equals the adjustment step, below");
        _assertStepsTo(1.0100001e18, SCALE + 2.00002e15, "just past the switch, above");
        _assertStepsTo(0.9899999e18, SCALE - 2.00002e15, "just past the switch, below");
        _assertStepsTo(1.05e18, 1.01e18, "oracle 5% above");
        _assertStepsTo(0.95e18, 0.99e18, "oracle 5% below");
        _assertStepsTo(1.5e18, 1.1e18, "oracle 50% above");
    }

    /// forge-config: default.isolate = false
    function test_tweakPrice_takesTheStepItFrozeOnceNoSideIsParked() public {
        RepegSurfaceHarness harness = _seeded(SCALE, 1.05e18, WAD);

        harness.setParked(true, false);
        _assertUnavailable(harness, "token0 parked");
        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), SCALE, "a step committed while token0 is parked");

        harness.setParked(false, true);
        _assertUnavailable(harness, "token1 parked");
        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), SCALE, "a step committed while token1 is parked");
        assertEq(harness.surface().lastStepTimestamp, 0, "a frozen call spent the block's step");

        harness.setParked(false, false);
        assertEq(_preview(harness).priceScaleCandidate, 1.01e18, "the step is announced again");
        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), 1.01e18, "the step stayed frozen after the park cleared");
    }

    function test_tweakPrice_stepNeverOvershootsTheOracle() public {
        for (uint256 distance = ADJUSTMENT_STEP + 1; distance < 4e17; distance = distance * 3 / 2) {
            uint256 above = _candidateScale(SCALE, SCALE + distance, ADJUSTMENT_STEP);
            uint256 below = _candidateScale(SCALE, SCALE - distance, ADJUSTMENT_STEP);
            assertEq(_preview(_seeded(SCALE, SCALE + distance, WAD)).priceScaleCandidate, above);
            assertEq(_preview(_seeded(SCALE, SCALE - distance, WAD)).priceScaleCandidate, below);
            assertGt(above, SCALE);
            assertLe(above, SCALE + distance, "the step passed the oracle above");
            assertLt(below, SCALE);
            assertGe(below, SCALE - distance, "the step passed the oracle below");
        }
    }
}
