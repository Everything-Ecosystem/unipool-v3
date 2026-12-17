// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";

contract UniPoolPairRampEventsTest is UniPoolPairPriceSurfaceFixture {
    struct Started {
        uint64 initialAnn;
        uint64 initialGamma;
        uint64 futureAnn;
        uint64 futureGamma;
        uint64 end;
    }

    function setUp() public override {
        super.setUp();
        vm.warp(GENESIS + MIN_RAMP_TIME);
    }

    function _shape() internal view returns (uint64 ann_, uint64 gamma_) {
        (ann_, gamma_,,,,) = views.getCurveParams();
    }

    function _rampAndDecode(uint64 ann, uint64 gamma, uint64 end) internal returns (Started memory started_) {
        vm.recordLogs();
        factory.rampAGamma(ann, gamma, end, _pairs());
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_count(logs, IUniPoolPairCore.AGammaRampStarted.selector), 1, "one start per ramp");
        (, uint256 at) = _first(logs, IUniPoolPairCore.AGammaRampStarted.selector);
        assertEq(logs[at].topics.length, 1, "no field of the start is indexed");
        (started_.initialAnn, started_.initialGamma, started_.futureAnn, started_.futureGamma, started_.end) =
            abi.decode(logs[at].data, (uint64, uint64, uint64, uint64, uint64));

        uint256 heartbeats;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || !_isSync(logs[i].topics[0])) continue;
            assertGt(i, at, "a sync heartbeat precedes the ramp's start");
            ++heartbeats;
        }
        assertGt(heartbeats, 0, "the ramp settled a pending window and synced nothing");
    }

    function _assertRampState(Started memory started) internal view {
        (uint64 initialAnn, uint64 initialGamma, uint64 futureAnn, uint64 futureGamma, uint64 start, uint64 end) =
            views.getAGammaRampState();
        assertEq(started.initialAnn, initialAnn, "the start's ann is the stored one");
        assertEq(started.initialGamma, initialGamma, "the start's gamma is the stored one");
        assertEq(started.futureAnn, futureAnn);
        assertEq(started.futureGamma, futureGamma);
        assertEq(started.end, end);
        assertEq(start, vm.getBlockTimestamp());
    }

    function test_rampAGamma_emitsStartedWithTheRestingShapeBeforeItsSyncHeartbeats() public {
        (uint64 ann, uint64 gamma) = _shape();
        uint64 end = uint64(vm.getBlockTimestamp() + 10 days);

        Started memory started = _rampAndDecode(2 * ann, gamma / 2, end);

        assertEq(started.initialAnn, ann, "the ramp starts from the resting ann");
        assertEq(started.initialGamma, gamma, "the ramp starts from the resting gamma");
        assertEq(started.futureAnn, 2 * ann);
        assertEq(started.futureGamma, gamma / 2);
        assertEq(started.end, end);
        _assertRampState(started);
    }

    function test_rampAGamma_aRedirectEmitsTheInterpolatedShapeAsItsStart() public {
        (uint64 ann, uint64 gamma) = _shape();
        factory.rampAGamma(2 * ann, gamma / 2, uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 4 days);
        (uint64 annNow, uint64 gammaNow) = _shape();
        assertEq(annNow, ann + ann * 4 / 10, "four tenths of the way up");
        assertEq(gammaNow, gamma - (gamma - gamma / 2) * 4 / 10, "four tenths of the way down");
        uint64 end = uint64(vm.getBlockTimestamp() + 3 days);

        Started memory started = _rampAndDecode(ann, gamma, end);

        assertEq(started.initialAnn, annNow, "the redirect starts from the interpolated ann");
        assertEq(started.initialGamma, gammaNow, "the redirect starts from the interpolated gamma");
        assertEq(started.futureAnn, ann);
        assertEq(started.futureGamma, gamma);
        assertEq(started.end, end);
        _assertRampState(started);
    }

    function test_stopRampAGamma_emitsStoppedWithTheFrozenShapeAndNoSync() public {
        (uint64 ann, uint64 gamma) = _shape();
        factory.rampAGamma(2 * ann, gamma / 2, uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 7 days);
        (uint64 annNow, uint64 gammaNow) = _shape();
        assertGt(annNow, ann, "the ramp moved the shape");
        assertLt(annNow, 2 * ann, "the ramp is still running");

        vm.recordLogs();
        factory.stopRampAGamma(_pairs());
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_count(logs, IUniPoolPairCore.AGammaRampStopped.selector), 1, "one stop");
        (, uint256 at) = _first(logs, IUniPoolPairCore.AGammaRampStopped.selector);
        assertEq(logs[at].topics.length, 1, "no field of the stop is indexed");
        (uint64 stoppedAnn, uint64 stoppedGamma) = abi.decode(logs[at].data, (uint64, uint64));
        assertEq(stoppedAnn, annNow, "the stop announces the ann it froze");
        assertEq(stoppedGamma, gammaNow, "the stop announces the gamma it froze");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair)) assertFalse(_isSync(logs[i].topics[0]), "the stop synced a group");
        }

        vm.warp(vm.getBlockTimestamp() + 30 days);
        (uint64 annLater, uint64 gammaLater) = _shape();
        assertEq(annLater, stoppedAnn, "the announced shape is the one the pair keeps");
        assertEq(gammaLater, stoppedGamma, "the announced shape is the one the pair keeps");
    }

    function test_rampAGamma_theStartEventAloneReconstructsTheLiveShape() public {
        (uint64 ann, uint64 gamma) = _shape();
        uint256 start = vm.getBlockTimestamp();
        Started memory started = _rampAndDecode(3 * ann, gamma / 4, uint64(start + 20 days));

        for (uint256 day = 1; day < 20; day += 6) {
            vm.warp(start + day * 1 days);
            (uint64 annNow, uint64 gammaNow) = _shape();
            assertEq(
                annNow,
                started.initialAnn + uint256(started.futureAnn - started.initialAnn) * day / 20,
                "the live ann is the start event's line"
            );
            assertEq(
                gammaNow,
                started.initialGamma - uint256(started.initialGamma - started.futureGamma) * day / 20,
                "the live gamma is the start event's line"
            );
        }

        vm.warp(start + 20 days);
        (uint64 annEnd, uint64 gammaEnd) = _shape();
        assertEq(annEnd, started.futureAnn);
        assertEq(gammaEnd, started.futureGamma);
    }

    function _rampAndStopInOneBlock(uint64 ann, uint64 gamma)
        internal
        returns (uint64 stoppedAnn_, uint64 stoppedGamma_)
    {
        vm.recordLogs();
        factory.rampAGamma(2 * ann, gamma / 2, uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        factory.stopRampAGamma(_pairs());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, uint256 startedAt) = _first(logs, IUniPoolPairCore.AGammaRampStarted.selector);
        (bool stopped, uint256 stoppedAt) = _first(logs, IUniPoolPairCore.AGammaRampStopped.selector);
        assertTrue(stopped && stoppedAt > startedAt, "the stop follows the start");
        (stoppedAnn_, stoppedGamma_) = abi.decode(logs[stoppedAt].data, (uint64, uint64));
    }

    function _assertRestsAt(uint64 ann, uint64 gamma, uint256 since, uint256 debt) internal view {
        (uint64 initialAnn, uint64 initialGamma, uint64 futureAnn, uint64 futureGamma, uint64 from, uint64 end) =
            views.getAGammaRampState();
        assertEq(initialAnn, ann, "the ramp's start ann");
        assertEq(futureAnn, ann, "the ramp's target ann");
        assertEq(initialGamma, gamma, "the ramp's start gamma");
        assertEq(futureGamma, gamma, "the ramp's target gamma");
        assertEq(from, since, "the ramp's start");
        assertEq(end, debt, "the open ramp debt");
    }

    function test_rampAndStopInOneBlock_leaveTheShapeAndOpenTheDebtUntilTheNextSwap() public {
        (uint64 ann, uint64 gamma) = _shape();
        uint256 start = vm.getBlockTimestamp();

        (uint64 stoppedAnn, uint64 stoppedGamma) = _rampAndStopInOneBlock(ann, gamma);

        assertEq(stoppedAnn, ann, "a ramp stopped in its own block moved the ann");
        assertEq(stoppedGamma, gamma, "a ramp stopped in its own block moved the gamma");
        _assertRestsAt(ann, gamma, start, start);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairNoRampInProgress.selector);
        factory.stopRampAGamma(_pairs());

        _swap(true, 1e18);
        _assertRestsAt(ann, gamma, start, 0);
        vm.warp(start + 30 days);
        (uint64 annLater, uint64 gammaLater) = _shape();
        assertEq(annLater, ann);
        assertEq(gammaLater, gamma);
    }
}
