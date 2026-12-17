// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { CheckpointStampHarness } from "./CheckpointStamp.t.sol";

contract RepegCheckpointStampMidRampTest is Test {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint64 internal constant FUTURE_ANN = 8_000_000;
    uint64 internal constant FUTURE_GAMMA = 2e16;
    uint256 internal constant NOW = 1_700_000_000;

    CheckpointStampHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(NOW);
        harness = new CheckpointStampHarness();
    }

    function _seedMidRamp(uint256 oracle) internal {
        harness.seed(ANN, FUTURE_ANN, GAMMA, FUTURE_GAMMA, uint64(NOW - 1 days), uint64(NOW + 1 days), oracle);
        (uint256 ann, uint256 gamma) = harness.currentAGamma();
        assertGt(ann, ANN, "premise: the ramp has moved ann off its start");
        assertLt(ann, FUTURE_ANN, "premise: and not yet onto its end");
        assertGt(gamma, GAMMA, "premise: the ramp has moved gamma off its start");
        assertLt(gamma, FUTURE_GAMMA, "premise: and not yet onto its end");
    }

    function _assertStampsTheLiveAGamma() internal view {
        (uint256 d, uint256 stampAnn, uint256 stampGamma) = harness.stamps();
        (uint256 ann, uint256 gamma) = harness.currentAGamma();
        assertEq(stampAnn, ann, "the checkpoint is stamped with the live ann");
        assertEq(stampGamma, gamma, "the checkpoint is stamped with the live gamma");
        assertEq(d, harness.coldD(), "the checkpoint is the cold solve at the live parameters");
    }

    function test_forceRepeg_midRampCommitStampsTheCheckpointWithTheLiveAGamma() public {
        _seedMidRamp(2 * WAD);

        assertTrue(harness.forceRepegWrapper(), "a displaced oracle commits a repeg");

        _assertStampsTheLiveAGamma();
    }

    function test_forceRepeg_midRampWithoutACandidateStampsTheCheckpointWithTheLiveAGamma() public {
        _seedMidRamp(WAD);

        assertFalse(harness.forceRepegWrapper(), "an oracle on the scale has no candidate");

        _assertStampsTheLiveAGamma();
    }

    function test_refreshCheckpoint_midRampStampsTheCheckpointWithTheLiveAGamma() public {
        _seedMidRamp(WAD);
        harness.setReserve1(1.1e22);

        assertTrue(harness.refresh(), "the moved reserves are priceable");

        _assertStampsTheLiveAGamma();
    }

    function test_refreshCheckpoint_aLaterMidRampRefreshRestampsAtTheNewLiveAGamma() public {
        _seedMidRamp(WAD);
        assertTrue(harness.refresh());
        (, uint256 firstAnn, uint256 firstGamma) = harness.stamps();

        vm.warp(NOW + 12 hours);
        harness.setReserve1(0.9e22);
        assertTrue(harness.refresh());

        (, uint256 secondAnn, uint256 secondGamma) = harness.stamps();
        assertGt(secondAnn, firstAnn, "the later refresh stamps the ann the ramp has reached since");
        assertGt(secondGamma, firstGamma, "the later refresh stamps the gamma the ramp has reached since");
        _assertStampsTheLiveAGamma();
    }
}
