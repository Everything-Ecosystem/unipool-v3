// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { RepegForceAndDonateHarness } from "./PreviewRepeg.t.sol";

contract RepegCandidateRoundingHarness is RepegForceAndDonateHarness {
    function setAdjustmentStep(uint64 adjustmentStep) external {
        Utils._getMainStorage().adjustmentStep = adjustmentStep;
    }

    function setLastPrices(uint256 lastPrices) external {
        Utils._getMainStorage().lastPrices = lastPrices;
    }
}

contract RepegCandidateRoundingTest is Test {
    uint256 internal constant SCALE = 2e18;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
    }

    function _seeded(uint256 priceScale, uint256 oracle, uint64 adjustmentStep)
        internal
        returns (RepegCandidateRoundingHarness harness_)
    {
        harness_ = new RepegCandidateRoundingHarness();
        harness_.seed(priceScale, oracle, WAD);
        harness_.setAdjustmentStep(adjustmentStep);
    }

    function _emitted(bytes32 selector) internal returns (bool found_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == selector) return true;
        }
    }

    function test_previewRepeg_reportsNoStepWhenZeroStepRoundsOntoScaleFromBelow() public {
        RepegCandidateRoundingHarness harness = _seeded(SCALE, SCALE + 3, 0);

        (bool available, uint256 candidate,,,,,) = harness.previewWrapper();

        assertFalse(available);
        assertEq(candidate, 0);
    }

    function test_previewRepeg_reportsNoStepWhenZeroStepRoundsOntoScaleFromAbove() public {
        RepegCandidateRoundingHarness harness = _seeded(SCALE, SCALE - 3, 0);

        (bool available,,,,,,) = harness.previewWrapper();

        assertFalse(available);
    }

    function test_forceRepeg_returnsFalseWithoutEventWhenStepRoundsOntoScale() public {
        RepegCandidateRoundingHarness harness = _seeded(SCALE, SCALE + 3, 0);

        vm.recordLogs();
        assertFalse(harness.forceRepegWrapper());

        assertFalse(_emitted(IUniPoolPairCore.RepegForced.selector));
        assertEq(harness.priceScaleView(), SCALE);
    }

    function test_tweakPrice_booksTheDefaultStepCheckpointWhenStepRoundsOntoScale() public {
        RepegCandidateRoundingHarness harness = _seeded(SCALE, SCALE + 3, 0);
        RepegCandidateRoundingHarness sibling = _seeded(SCALE, SCALE + 3, 2e15);

        vm.recordLogs();
        assertTrue(harness.tweak());
        assertFalse(_emitted(IUniPoolPairCore.RepegCommitted.selector));
        assertTrue(sibling.tweak());

        assertEq(harness.priceScaleView(), SCALE);
        assertEq(harness.virtualPriceView(), sibling.virtualPriceView());
        assertEq(harness.xcpProfitView(), sibling.xcpProfitView());
    }

    function test_tweakPrice_skipsTinyStepThatRoundsOntoScaleNearPriceFloor() public {
        RepegCandidateRoundingHarness harness = _seeded(25_000, 25_001, 1e13);

        vm.recordLogs();
        assertTrue(harness.tweak());

        assertFalse(_emitted(IUniPoolPairCore.RepegCommitted.selector));
        assertEq(harness.priceScaleView(), 25_000);
    }

    function test_tweakPrice_skipsRepegWhenOracleWalksIntoRoundingWindow() public {
        RepegCandidateRoundingHarness harness = _seeded(SCALE, SCALE, 0);
        harness.setLastPrices(SCALE + 2000);
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.recordLogs();
        assertTrue(harness.tweak());

        assertFalse(_emitted(IUniPoolPairCore.RepegCommitted.selector));
        assertEq(harness.priceScaleView(), SCALE);
    }

    function test_tweakPrice_zeroStepStillRepegsOutsideRoundingWindow() public {
        RepegCandidateRoundingHarness harness = _seeded(SCALE, SCALE + 1e6, 0);

        vm.recordLogs();
        assertTrue(harness.tweak());

        assertTrue(_emitted(IUniPoolPairCore.RepegCommitted.selector));
        assertGt(harness.priceScaleView(), SCALE);
        assertLt(harness.priceScaleView(), SCALE + 1e6);
    }

    function testFuzz_previewRepeg_candidateMovesTowardOracleWithoutOvershoot(
        uint256 priceScale,
        uint256 oracleSeed,
        uint64 adjustmentStep
    ) public {
        priceScale = bound(priceScale, Constants.MIN_PRICE_SCALE, 1e24);
        adjustmentStep = uint64(bound(adjustmentStep, 0, 5e15));
        uint256 oracle = oracleSeed % 2 == 0
            ? bound(oracleSeed, priceScale / 2, 2 * priceScale)
            : bound(oracleSeed, priceScale - 64, priceScale + 64);
        RepegCandidateRoundingHarness harness = _seeded(priceScale, oracle, adjustmentStep);

        (bool available, uint256 candidate,,,,,) = harness.previewWrapper();

        if (!available) return;
        if (oracle > priceScale) {
            assertGt(candidate, priceScale);
            assertLe(candidate, oracle);
        } else {
            assertLt(candidate, priceScale);
            assertGe(candidate, oracle);
        }
    }
}
