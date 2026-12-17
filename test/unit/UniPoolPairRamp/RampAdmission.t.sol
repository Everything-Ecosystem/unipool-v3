// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MAX_RAMP_TIME,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { RampHarness } from "./Ramp.t.sol";

contract RampAdmissionTest is Test {
    uint256 internal constant ANN0 = 4_000_000;
    uint256 internal constant GAMMA0 = 1e15;
    uint256 internal constant NOW = 1_000_000;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(NOW);
    }

    function _resting(uint256 ann, uint256 gamma) internal returns (RampHarness h_) {
        h_ = new RampHarness();
        h_.setRampState(ann, gamma, ann, gamma, NOW - MIN_RAMP_TIME, NOW - MIN_RAMP_TIME);
    }

    function _midRamp(uint256 annFrom, uint256 gammaFrom, uint256 annTo, uint256 gammaTo)
        internal
        returns (RampHarness h_)
    {
        h_ = new RampHarness();
        h_.setRampState(annFrom, gammaFrom, annTo, gammaTo, NOW - 5 days, NOW + 5 days);
    }

    function _assertRefused(RampHarness h, uint256 ann, uint256 gamma, bytes4 error_) internal {
        vm.expectRevert(error_);
        h.rampAGamma(ann, gamma, NOW + MIN_RAMP_TIME);
    }

    function _assertAccepted(RampHarness h, uint256 ann, uint256 gamma) internal {
        uint256 snapshot = vm.snapshotState();
        (uint256 annNow, uint256 gammaNow) = h.currentAGamma();
        h.rampAGamma(ann, gamma, NOW + MIN_RAMP_TIME);
        (uint256 initialAnn, uint256 initialGamma, uint256 futureAnn, uint256 futureGamma, uint256 start, uint256 end) =
            h.getRampState();
        assertEq(initialAnn, annNow, "the ramp starts from the current ann");
        assertEq(initialGamma, gammaNow, "the ramp starts from the current gamma");
        assertEq(futureAnn, ann);
        assertEq(futureGamma, gamma);
        assertEq(start, NOW);
        assertEq(end, NOW + MIN_RAMP_TIME);
        vm.revertToState(snapshot);
    }

    function test_rampAGamma_revertsWhenGammaChangesMoreThanTenfoldFromARestingShape() public {
        RampHarness h = _resting(ANN0, GAMMA0);
        bytes4 tooLarge = IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge.selector;

        _assertRefused(h, ANN0, GAMMA0 * MAX_GAMMA_CHANGE + 1, tooLarge);
        _assertRefused(h, ANN0, GAMMA0 / MAX_GAMMA_CHANGE - 1, tooLarge);
        _assertAccepted(h, ANN0, GAMMA0 * MAX_GAMMA_CHANGE);
        _assertAccepted(h, ANN0, GAMMA0 / MAX_GAMMA_CHANGE);
        _assertAccepted(h, ANN0, GAMMA0);
    }

    function test_rampAGamma_refusesAGammaChangeEvenWhereTheAnnChangeIsWithinItsCap() public {
        RampHarness h = _resting(ANN0, GAMMA0);
        bytes4 tooLarge = IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge.selector;

        _assertRefused(h, ANN0 * MAX_A_CHANGE, GAMMA0 * MAX_GAMMA_CHANGE + 1, tooLarge);
        _assertRefused(h, ANN0 / MAX_A_CHANGE, GAMMA0 / MAX_GAMMA_CHANGE - 1, tooLarge);
        _assertRefused(h, ANN0 * MAX_A_CHANGE + 1, GAMMA0 * MAX_GAMMA_CHANGE, tooLarge);
        _assertRefused(h, ANN0 / MAX_A_CHANGE - 1, GAMMA0 / MAX_GAMMA_CHANGE, tooLarge);
        _assertAccepted(h, ANN0 * MAX_A_CHANGE, GAMMA0 * MAX_GAMMA_CHANGE);
        _assertAccepted(h, ANN0 / MAX_A_CHANGE, GAMMA0 / MAX_GAMMA_CHANGE);
        _assertAccepted(h, ANN0 * MAX_A_CHANGE, GAMMA0 / MAX_GAMMA_CHANGE);
    }

    function test_rampAGamma_measuresTheGammaChangeAgainstTheInterpolatedStart() public {
        RampHarness h = _midRamp(ANN0, GAMMA0, ANN0, 10 * GAMMA0);
        (, uint256 gammaNow) = h.currentAGamma();
        assertEq(gammaNow, 5.5e15, "half way through the ramp");
        bytes4 tooLarge = IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge.selector;

        _assertAccepted(h, ANN0, gammaNow * MAX_GAMMA_CHANGE);
        _assertRefused(h, ANN0, gammaNow * MAX_GAMMA_CHANGE + 1, tooLarge);
        _assertAccepted(h, ANN0, gammaNow / MAX_GAMMA_CHANGE);
        _assertRefused(h, ANN0, gammaNow / MAX_GAMMA_CHANGE - 1, tooLarge);
    }

    function test_rampAGamma_measuresTheAnnChangeAgainstTheInterpolatedStart() public {
        RampHarness h = _midRamp(ANN0, GAMMA0, 10 * ANN0, GAMMA0);
        (uint256 annNow,) = h.currentAGamma();
        assertEq(annNow, 22_000_000, "half way through the ramp");
        bytes4 tooLarge = IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge.selector;

        _assertAccepted(h, annNow * MAX_A_CHANGE, GAMMA0);
        _assertRefused(h, annNow * MAX_A_CHANGE + 1, GAMMA0, tooLarge);
        _assertAccepted(h, annNow / MAX_A_CHANGE, GAMMA0);
        _assertRefused(h, annNow / MAX_A_CHANGE - 1, GAMMA0, tooLarge);
    }

    function test_rampAGamma_acceptsATargetExactlyAtTheLowestAnnAndGamma() public {
        RampHarness h = _resting(MIN_A * MAX_A_CHANGE, MIN_GAMMA * MAX_GAMMA_CHANGE);
        bytes4 outOfBounds = IUniPoolPairCore.UniPoolPairAGammaOutOfBounds.selector;

        _assertRefused(h, MIN_A - 1, MIN_GAMMA, outOfBounds);
        _assertRefused(h, MIN_A, MIN_GAMMA - 1, outOfBounds);
        _assertAccepted(h, MIN_A, MIN_GAMMA);

        h.rampAGamma(MIN_A, MIN_GAMMA, NOW + MIN_RAMP_TIME);
        vm.warp(NOW + MIN_RAMP_TIME - 1);
        (uint256 ann, uint256 gamma) = h.currentAGamma();
        assertGt(ann, MIN_A, "one second before the end the ramp is above the floor");
        assertGt(gamma, MIN_GAMMA, "one second before the end the ramp is above the floor");
        vm.warp(NOW + MIN_RAMP_TIME);
        (ann, gamma) = h.currentAGamma();
        assertEq(ann, MIN_A, "the ramp rests on the lowest ann");
        assertEq(gamma, MIN_GAMMA, "the ramp rests on the lowest gamma");
    }

    function test_rampAGamma_acceptsATargetExactlyAtTheHighestAnnAndGamma() public {
        RampHarness h = _resting(MAX_A / MAX_A_CHANGE, MAX_GAMMA / MAX_GAMMA_CHANGE);
        bytes4 outOfBounds = IUniPoolPairCore.UniPoolPairAGammaOutOfBounds.selector;

        _assertRefused(h, MAX_A + 1, MAX_GAMMA, outOfBounds);
        _assertRefused(h, MAX_A, MAX_GAMMA + 1, outOfBounds);
        _assertAccepted(h, MAX_A, MAX_GAMMA);
    }

    function test_rampAGamma_revertsOneSecondPastMaxRampTime() public {
        RampHarness h = _resting(ANN0, GAMMA0);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTimeTooLong.selector);
        h.rampAGamma(ANN0, GAMMA0, NOW + MAX_RAMP_TIME + 1);

        h.rampAGamma(ANN0, GAMMA0, NOW + MAX_RAMP_TIME);
        (,,,,, uint256 end) = h.getRampState();
        assertEq(end, NOW + MAX_RAMP_TIME, "the longest ramp is stored");
    }

    function test_rampAGamma_revertsOneSecondUnderMinRampTime() public {
        RampHarness h = _resting(ANN0, GAMMA0);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTimeTooShort.selector);
        h.rampAGamma(ANN0, GAMMA0, NOW + MIN_RAMP_TIME - 1);

        h.rampAGamma(ANN0, GAMMA0, NOW + MIN_RAMP_TIME);
        (,,,,, uint256 end) = h.getRampState();
        assertEq(end, NOW + MIN_RAMP_TIME, "the shortest ramp is stored");
    }

    function test_rampAGamma_emitsStartedWithTheInterpolatedStart() public {
        RampHarness h = _midRamp(ANN0, GAMMA0, 10 * ANN0, 10 * GAMMA0);

        vm.expectEmit(address(h));
        emit IUniPoolPairCore.AGammaRampStarted(
            22_000_000, 5.5e15, uint64(ANN0), uint64(GAMMA0 * 2), uint64(NOW + 30 days)
        );
        h.rampAGamma(ANN0, GAMMA0 * 2, NOW + 30 days);
    }

    function test_rampAGamma_emitsStartedOnceWithTheRestingShapeAsItsStart() public {
        RampHarness h = _resting(ANN0, GAMMA0);

        vm.recordLogs();
        h.rampAGamma(2 * ANN0, GAMMA0 / 2, NOW + 10 days);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 started;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.AGammaRampStarted.selector) continue;
            ++started;
            assertEq(logs[i].topics.length, 1, "no field is indexed");
            (uint64 initialAnn, uint64 initialGamma, uint64 futureAnn, uint64 futureGamma, uint64 end) =
                abi.decode(logs[i].data, (uint64, uint64, uint64, uint64, uint64));
            assertEq(initialAnn, ANN0);
            assertEq(initialGamma, GAMMA0);
            assertEq(futureAnn, 2 * ANN0);
            assertEq(futureGamma, GAMMA0 / 2);
            assertEq(end, NOW + 10 days);
        }
        assertEq(started, 1, "one start per ramp");
    }

    function test_stopRampAGamma_emitsStoppedWithTheFrozenShape() public {
        RampHarness h = _midRamp(ANN0, GAMMA0, 10 * ANN0, 10 * GAMMA0);
        vm.warp(NOW + 1 days);
        (uint256 ann, uint256 gamma) = h.currentAGamma();
        assertEq(ann, ANN0 + 9 * ANN0 * 6 / 10);
        assertEq(gamma, GAMMA0 + 9 * GAMMA0 * 6 / 10);

        vm.expectEmit(address(h));
        emit IUniPoolPairCore.AGammaRampStopped(uint64(ann), uint64(gamma));
        h.stopRampAGamma();

        vm.warp(NOW + 30 days);
        (uint256 annLater, uint256 gammaLater) = h.currentAGamma();
        assertEq(annLater, ann, "the stopped shape moved");
        assertEq(gammaLater, gamma, "the stopped shape moved");
    }
}
