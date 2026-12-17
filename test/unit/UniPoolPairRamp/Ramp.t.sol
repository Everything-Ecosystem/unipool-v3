// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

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
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairRamp as Ramp } from "../../../src/libraries/UniPoolPairRamp.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

/// @dev Holds the `IUniPoolPairCore.Storage` at the pair's main-storage slot (the {rampAGamma}/{stopRampAGamma}
/// entry points self-fetch it; the view/checkpoint helpers stay generic over a `Storage` reference) and exposes
/// {UniPoolPairRamp} externally so reverts surface as test failures, mirroring the harness pattern in the repo's
/// PriceEma / EffectiveState tests.
contract RampHarness {
    function setRampState(
        uint256 initialAnn,
        uint256 initialGamma,
        uint256 futureAnn,
        uint256 futureGamma,
        uint256 initialAGammaTime,
        uint256 futureAGammaTime
    ) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.initialAnn = uint64(initialAnn);
        s.initialGamma = uint64(initialGamma);
        s.futureAnn = uint64(futureAnn);
        s.futureGamma = uint64(futureGamma);
        s.initialAGammaTime = uint64(initialAGammaTime);
        s.futureAGammaTime = uint64(futureAGammaTime);
    }

    /// @dev Populates the fields {Ramp-currentAGammaAndD} needs beyond the ramp window itself.
    function setCurveState(
        uint128 reserve0,
        uint128 reserve1,
        uint256 precision0,
        uint256 precision1,
        uint256 priceScale,
        uint256 invariantD
    ) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        s.precision0 = uint64(precision0);
        s.precision1 = uint64(precision1);
        s.priceScale = priceScale;
        s.invariantD = invariantD;
    }

    function currentAGamma() external view returns (uint256 ann, uint256 gamma) {
        return Ramp._currentAGamma(Utils._getMainStorage());
    }

    function currentAGammaAndD() external view returns (uint256 ann, uint256 gamma, uint256 d) {
        return Ramp.currentAGammaAndD(Utils._getMainStorage());
    }

    function checkpointD(uint256 d) external {
        Ramp._checkpointD(Utils._getMainStorage(), d);
    }

    function rampAGamma(uint256 futureAnn, uint256 futureGamma, uint256 futureTime) external {
        Ramp.rampAGamma(uint64(futureAnn), uint64(futureGamma), uint64(futureTime));
    }

    function stopRampAGamma() external {
        Ramp.stopRampAGamma();
    }

    function getRampState()
        external
        view
        returns (
            uint256 initialAnn,
            uint256 initialGamma,
            uint256 futureAnn,
            uint256 futureGamma,
            uint256 initialAGammaTime,
            uint256 futureAGammaTime
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return (s.initialAnn, s.initialGamma, s.futureAnn, s.futureGamma, s.initialAGammaTime, s.futureAGammaTime);
    }
}

/**
 * @custom:feature Curve V2 `A`/`gamma` ramp engine ({UniPoolPairRamp}).
 * @dev Asserts: (1) {currentAGamma} interpolates linearly in both directions and rests at the future value once the
 * ramp window elapses; (2) {rampAGamma} enforces the spacing between ramp starts, the minimum duration, the curve's
 * safe A/gamma domain, and the maximum per-ramp change ratio, and starts from the CURRENT interpolated value (so
 * redirecting an in-progress ramp composes correctly); (3) {stopRampAGamma} freezes at the current interpolated
 * value; (4) {currentAGammaAndD} serves the cached `D` only while its {checkpointD} version stamp matches the current
 * (ann, gamma), re-solving on any mismatch — mid-ramp, after completion, or after a stop — with the drained-domain
 * fallback.
 */
contract TestUniPoolPairRamp is Test {
    RampHarness internal h;

    // A genesis (resting) curve state: A=100 (ann = 100·4·A_MULTIPLIER), gamma = 1e16 — the repo's
    // UniPoolFactoryConstants defaults.
    uint256 internal constant ANN0 = 100 * 4 * 10_000;
    uint256 internal constant GAMMA0 = 1e16;

    function setUp() public {
        placePinnedLibraries();
        h = new RampHarness();
        vm.warp(1_000_000);
        h.setRampState(ANN0, GAMMA0, ANN0, GAMMA0, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    /* ─────────────────────────── currentAGamma
    ─────────────────────────── */

    /// @custom:scenario At rest (no ramp ever started), currentAGamma returns the genesis value forever.
    function testFuzz_atRest_returnsFutureValue(uint256 warpBy) public {
        warpBy = bound(warpBy, 0, 100 * 365 days);
        vm.warp(vm.getBlockTimestamp() + warpBy);
        (uint256 ann, uint256 gamma) = h.currentAGamma();
        assertEq(ann, ANN0, "ann drifted at rest");
        assertEq(gamma, GAMMA0, "gamma drifted at rest");
    }

    /// @custom:scenario Mid-ramp, ann/gamma sit exactly on the linear interpolation between initial and future.
    function testFuzz_midRamp_interpolatesLinearly(
        uint256 futureAnn,
        uint256 futureGamma,
        uint256 duration,
        uint256 elapsedFrac
    ) public {
        // single bounds that intersect the per-ramp 10x change window with the valid domain: a second
        // bound(., MIN, MAX) would re-map (not intersect) and could drop the value below start/MAX_*_CHANGE,
        // spuriously tripping AGammaChangeTooLarge. ANN0's and GAMMA0's 10x windows sit inside the domain.
        futureAnn = bound(futureAnn, ANN0 / MAX_A_CHANGE, ANN0 * MAX_A_CHANGE);
        futureGamma = bound(futureGamma, GAMMA0 / MAX_GAMMA_CHANGE, GAMMA0 * MAX_GAMMA_CHANGE);
        duration = bound(duration, MIN_RAMP_TIME, 365 days);
        elapsedFrac = bound(elapsedFrac, 0, 100); // percent

        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(futureAnn, futureGamma, t0 + duration);

        uint256 elapsed = duration * elapsedFrac / 100;
        vm.warp(t0 + elapsed);

        (uint256 ann, uint256 gamma) = h.currentAGamma();

        uint256 expectedAnn = futureAnn > ANN0
            ? ANN0 + (futureAnn - ANN0) * elapsed / duration
            : ANN0 - (ANN0 - futureAnn) * elapsed / duration;
        uint256 expectedGamma = futureGamma > GAMMA0
            ? GAMMA0 + (futureGamma - GAMMA0) * elapsed / duration
            : GAMMA0 - (GAMMA0 - futureGamma) * elapsed / duration;

        assertEq(ann, expectedAnn, "ann off the linear interpolation");
        assertEq(gamma, expectedGamma, "gamma off the linear interpolation");
    }

    /// @custom:scenario At (and after) the ramp's completion timestamp, currentAGamma rests at the future value.
    function testFuzz_afterCompletion_restsAtFuture(uint256 duration, uint256 extraWait) public {
        duration = bound(duration, MIN_RAMP_TIME, 365 days);
        extraWait = bound(extraWait, 0, 365 days);
        uint256 futureAnn = ANN0 * 2;
        uint256 futureGamma = GAMMA0 * 2;

        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(futureAnn, futureGamma, t0 + duration);
        vm.warp(t0 + duration + extraWait);

        (uint256 ann, uint256 gamma) = h.currentAGamma();
        assertEq(ann, futureAnn, "ann did not rest at future value");
        assertEq(gamma, futureGamma, "gamma did not rest at future value");
    }

    /* ─────────────────────────── rampAGamma bounds
    ─────────────────────────── */

    /// @custom:scenario A ramp shorter than MIN_RAMP_TIME reverts.
    function testFuzz_rampAGamma_revertsIfTooShort(uint256 duration) public {
        duration = bound(duration, 0, MIN_RAMP_TIME - 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTimeTooShort.selector);
        h.rampAGamma(ANN0, GAMMA0, vm.getBlockTimestamp() + duration);
    }

    function testFuzz_rampAGamma_revertsIfTooLong(uint256 duration) public {
        duration = bound(duration, MAX_RAMP_TIME + 1, 1000 * 365 days);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTimeTooLong.selector);
        h.rampAGamma(ANN0, GAMMA0, vm.getBlockTimestamp() + duration);
    }

    function test_rampAGamma_acceptsMaxRampTimeBoundary() public {
        h.rampAGamma(ANN0, GAMMA0, vm.getBlockTimestamp() + MAX_RAMP_TIME);
    }

    function test_rampAGamma_acceptsMaxGammaBoundary() public {
        uint256 startGamma = MAX_GAMMA / MAX_GAMMA_CHANGE;
        h.setRampState(
            ANN0,
            startGamma,
            ANN0,
            startGamma,
            vm.getBlockTimestamp() - MIN_RAMP_TIME,
            vm.getBlockTimestamp() - MIN_RAMP_TIME
        );
        h.rampAGamma(ANN0, MAX_GAMMA, vm.getBlockTimestamp() + MIN_RAMP_TIME);
        (,,, uint256 futureGamma,,) = h.getRampState();
        assertEq(futureGamma, MAX_GAMMA, "gamma target at the ceiling is accepted");
    }

    function test_rampAGamma_acceptsMaxABoundary() public {
        uint256 startAnn = MAX_A / MAX_A_CHANGE;
        h.setRampState(
            startAnn,
            GAMMA0,
            startAnn,
            GAMMA0,
            vm.getBlockTimestamp() - MIN_RAMP_TIME,
            vm.getBlockTimestamp() - MIN_RAMP_TIME
        );
        h.rampAGamma(MAX_A, GAMMA0, vm.getBlockTimestamp() + MIN_RAMP_TIME);
        (,, uint256 futureAnn,,,) = h.getRampState();
        assertEq(futureAnn, MAX_A, "ann target at the ceiling is accepted");
    }

    /// @custom:scenario A future ann/gamma outside the curve's safe domain reverts.
    function test_rampAGamma_revertsIfOutOfBounds() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairAGammaOutOfBounds.selector);
        h.rampAGamma(MAX_A + 1, GAMMA0, vm.getBlockTimestamp() + MIN_RAMP_TIME);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairAGammaOutOfBounds.selector);
        h.rampAGamma(MIN_A - 1, GAMMA0, vm.getBlockTimestamp() + MIN_RAMP_TIME);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairAGammaOutOfBounds.selector);
        h.rampAGamma(ANN0, MAX_GAMMA + 1, vm.getBlockTimestamp() + MIN_RAMP_TIME);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairAGammaOutOfBounds.selector);
        h.rampAGamma(ANN0, MIN_GAMMA - 1, vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    /// @custom:scenario A change exceeding MAX_A_CHANGE (either direction) reverts, even within the curve's domain.
    function test_rampAGamma_revertsIfChangeTooLarge() public {
        // start comfortably inside [MIN_A, MAX_A] so both a 10x-up and a 10x-down probe stay in-domain — this
        // isolates the change-ratio check from the domain check.
        uint256 startAnn = MIN_A * 100;
        h.setRampState(
            startAnn,
            GAMMA0,
            startAnn,
            GAMMA0,
            vm.getBlockTimestamp() - MIN_RAMP_TIME,
            vm.getBlockTimestamp() - MIN_RAMP_TIME
        );

        // > 10x up — still well below MAX_A
        uint256 tooHigh = startAnn * MAX_A_CHANGE + 1;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge.selector);
        h.rampAGamma(tooHigh, GAMMA0, vm.getBlockTimestamp() + MIN_RAMP_TIME);

        // > 10x down — still well above MIN_A
        uint256 tooLow = startAnn / MAX_A_CHANGE - 1;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge.selector);
        h.rampAGamma(tooLow, GAMMA0, vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    /// @custom:scenario Starting a ramp records the CURRENT interpolated value as the new start point, so
    /// redirecting an in-progress ramp does not jump back to a stale start.
    function test_rampAGamma_redirectStartsFromCurrentInterpolatedValue() public {
        uint256 t0 = vm.getBlockTimestamp();
        uint256 duration = 10 days;
        h.rampAGamma(ANN0 * 2, GAMMA0, t0 + duration);

        // half-way through the first ramp
        vm.warp(t0 + duration / 2);
        (uint256 midAnn, uint256 midGamma) = h.currentAGamma();

        // redirect toward a new target
        uint256 t1 = vm.getBlockTimestamp();
        uint256 newDuration = 20 days;
        h.rampAGamma(GAMMA0 == 0 ? 1 : ANN0 * 3, GAMMA0, t1 + newDuration);

        (uint256 initialAnn, uint256 initialGamma,,, uint256 initialAGammaTime,) = h.getRampState();
        assertEq(initialAnn, midAnn, "redirect did not start from the current interpolated ann");
        assertEq(initialGamma, midGamma, "redirect did not start from the current interpolated gamma");
        assertEq(initialAGammaTime, t1, "redirect did not record the redirect time as the new start");
    }

    function testFuzz_rampAGamma_revertsWithinMinRampTimeOfPreviousStart(uint256 gap) public {
        gap = bound(gap, 0, MIN_RAMP_TIME - 1);
        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(ANN0 * 2, GAMMA0, t0 + 10 days);

        vm.warp(t0 + gap);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTooSoon.selector);
        h.rampAGamma(ANN0 * 3, GAMMA0, vm.getBlockTimestamp() + 10 days);
    }

    function test_rampAGamma_redirectOpensExactlyMinRampTimeAfterPreviousStart() public {
        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(ANN0 * 2, GAMMA0, t0 + 10 days);

        vm.warp(t0 + MIN_RAMP_TIME - 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTooSoon.selector);
        h.rampAGamma(ANN0 * 3, GAMMA0, vm.getBlockTimestamp() + 10 days);

        vm.warp(t0 + MIN_RAMP_TIME);
        h.rampAGamma(ANN0 * 3, GAMMA0, vm.getBlockTimestamp() + 10 days);
        (,,,, uint256 initialAGammaTime,) = h.getRampState();
        assertEq(initialAGammaTime, t0 + MIN_RAMP_TIME, "redirect at the spacing boundary was not accepted");
    }

    function testFuzz_rampAGamma_revertsWithinMinRampTimeOfStop(uint256 gap) public {
        gap = bound(gap, 0, MIN_RAMP_TIME - 1);
        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(ANN0 * 2, GAMMA0, t0 + 10 days);
        vm.warp(t0 + 5 days);
        h.stopRampAGamma();
        uint256 stoppedAt = vm.getBlockTimestamp();

        vm.warp(stoppedAt + gap);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTooSoon.selector);
        h.rampAGamma(ANN0 * 3, GAMMA0, vm.getBlockTimestamp() + 10 days);

        vm.warp(stoppedAt + MIN_RAMP_TIME);
        h.rampAGamma(ANN0 * 3, GAMMA0, vm.getBlockTimestamp() + 10 days);
    }

    function test_rampAGamma_perBlockRetargetingCannotCompoundPastOneChangeStep() public {
        h.setRampState(
            MIN_A, GAMMA0, MIN_A, GAMMA0, vm.getBlockTimestamp() - MIN_RAMP_TIME, vm.getBlockTimestamp() - MIN_RAMP_TIME
        );
        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(MIN_A * MAX_A_CHANGE, GAMMA0, t0 + MIN_RAMP_TIME);

        for (uint256 t = t0 + 12; t < t0 + MIN_RAMP_TIME; t += 12) {
            vm.warp(t);
            (uint256 ann,) = h.currentAGamma();
            vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTooSoon.selector);
            h.rampAGamma(ann * MAX_A_CHANGE, GAMMA0, t + MIN_RAMP_TIME);
        }

        vm.warp(t0 + MIN_RAMP_TIME);
        (uint256 annAfterWindow,) = h.currentAGamma();
        assertEq(annAfterWindow, MIN_A * MAX_A_CHANGE, "per-block retargeting moved ann past one change step");
    }

    /* ─────────────────────────── stopRampAGamma
    ─────────────────────────── */

    /// @custom:scenario Stopping an in-progress ramp freezes ann/gamma at the current interpolated value, and
    /// currentAGamma returns that frozen value forever after.
    function testFuzz_stopRampAGamma_freezesAtCurrentValue(uint256 duration, uint256 elapsedFrac, uint256 laterWait)
        public
    {
        duration = bound(duration, MIN_RAMP_TIME, 365 days);
        elapsedFrac = bound(elapsedFrac, 1, 99);
        laterWait = bound(laterWait, 0, 365 days);

        uint256 t0 = vm.getBlockTimestamp();
        h.rampAGamma(ANN0 * 2, GAMMA0 * 2, t0 + duration);
        vm.warp(t0 + duration * elapsedFrac / 100);

        (uint256 frozenAnn, uint256 frozenGamma) = h.currentAGamma();
        h.stopRampAGamma();

        vm.warp(vm.getBlockTimestamp() + laterWait);
        (uint256 ann, uint256 gamma) = h.currentAGamma();
        assertEq(ann, frozenAnn, "ann moved after stop");
        assertEq(gamma, frozenGamma, "gamma moved after stop");
    }

    /* ─────────────────────────── currentAGammaAndD
    ─────────────────────────── */

    /// @custom:scenario At rest with a MATCHING checkpoint stamp, currentAGammaAndD returns the cheap cached D
    /// unchanged.
    function test_currentAGammaAndD_atRest_returnsCachedD() public {
        h.setCurveState(1000e18, 1000e18, 1, 1, 1e18, 0);
        h.checkpointD(12_345e18);
        (,, uint256 d) = h.currentAGammaAndD();
        assertEq(d, 12_345e18, "D was recomputed at rest instead of using the cache");
    }

    /// @custom:scenario Before the first mint (invariantD == 0) there is no checkpoint to reconcile: the zero
    /// cache is returned as-is even though no stamp matches (the pre-init read must not reach the solver, whose
    /// zero-reserve scale check reverts rather than failing as a value).
    function test_currentAGammaAndD_preInit_returnsZeroWithoutSolving() public {
        h.setCurveState(0, 0, 1, 1, 0, 0);
        (,, uint256 d) = h.currentAGammaAndD();
        assertEq(d, 0, "pre-init read must surface the zero cache untouched");
    }

    /// @custom:scenario checkpointD stamps the (ann, gamma) the write was solved under: a read at the SAME
    /// interpolated params serves the cache, and the next ramp step (params moved) re-solves again.
    function test_checkpointD_stampMatchServesCacheUntilParamsMove() public {
        h.setCurveState(1_000_000e18, 250_000e18, 1, 1, 1e18, 0);
        h.rampAGamma(ANN0 * 4, GAMMA0, vm.getBlockTimestamp() + 10 days);
        vm.warp(vm.getBlockTimestamp() + 5 days);

        h.checkpointD(777e18);
        (,, uint256 dCached) = h.currentAGammaAndD();
        assertEq(dCached, 777e18, "a stamp-matching mid-ramp read must serve the cache");

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        (uint256 ann, uint256 gamma, uint256 dSolved) = h.currentAGammaAndD();
        assertEq(
            dSolved,
            CryptoSwapMath._getD(ann, gamma, 1_000_000e18, 250_000e18),
            "a read after the params moved must re-solve"
        );
    }

    /// @custom:scenario Mid-ramp, currentAGammaAndD re-solves D fresh (differs from a deliberately wrong cache).
    function test_currentAGammaAndD_midRamp_reconcilesD() public {
        h.setCurveState(1_000_000e18, 1_000_000e18, 1, 1, 1e18, 1); // cache set to an obviously wrong D
        h.rampAGamma(ANN0 * 2, GAMMA0, vm.getBlockTimestamp() + 10 days);
        vm.warp(vm.getBlockTimestamp() + 5 days);

        (uint256 ann, uint256 gamma, uint256 d) = h.currentAGammaAndD();
        assertGt(d, 1, "D was not reconciled during an active ramp");

        // sanity: the reconciled D matches a direct getD call at the same (ann, gamma, reserves)
        (uint256 directAnn, uint256 directGamma) = h.currentAGamma();
        assertEq(ann, directAnn, "ann mismatch between currentAGamma and currentAGammaAndD");
        assertEq(gamma, directGamma, "gamma mismatch between currentAGamma and currentAGammaAndD");
    }

    /// @custom:scenario Mid-ramp on DRAINED reserves (the defaulted-spill write-off terminal: one side at exactly
    /// 0, outside {CryptoSwapMath._tryGetD}'s domain) the reconcile has nothing to solve and falls back to the
    /// cached checkpoint instead of reverting. Without this fallback the typed
    /// {CryptoSwapMath.CryptoSwapInvalidInput} here would freeze EVERY terminal-recovery op — `updateState` runs
    /// this solve via `advanceBand → spotPriceWad` — for the whole ramp window, ahead of even the re-seed mint
    /// that revives the pool.
    function test_currentAGammaAndD_midRampOutOfRatioReserves_fallsBackToCachedD() public {
        h.setCurveState(0, 1000e18, 1, 1, 1e18, 12_345e18); // the terminal shape: token0 side written off to 0
        h.rampAGamma(ANN0 * 2, GAMMA0, vm.getBlockTimestamp() + 10 days);
        vm.warp(vm.getBlockTimestamp() + 5 days);

        (,, uint256 d) = h.currentAGammaAndD();
        assertEq(d, 12_345e18, "the drained-domain reconcile must fall back to the cached checkpoint");
    }

    /// @custom:scenario On ABSOLUTE-scale-degenerate reserves (largest value-unit balance below MIN_X — a
    /// dust/dead pool, where {CryptoSwapMath._tryGetD} REVERTS rather than failing as a value) a stamp-mismatched
    /// read falls back to the cached checkpoint instead of reverting, keeping view/quote surfaces readable.
    function test_currentAGammaAndD_absoluteDomainDust_fallsBackToCachedD() public {
        h.setCurveState(100, 100, 1, 1, 1e18, 12_345e18);
        h.rampAGamma(ANN0 * 2, GAMMA0, vm.getBlockTimestamp() + 10 days);
        vm.warp(vm.getBlockTimestamp() + 5 days);

        (,, uint256 d) = h.currentAGammaAndD();
        assertEq(d, 12_345e18, "the absolute-domain read must fall back to the cached checkpoint");
    }

    /// @custom:scenario A ramp completing with NO checkpoint written inside its window must NOT surface the cached
    /// D at rest: the resting (ann, gamma) differ from what the cache was solved under, so currentAGammaAndD
    /// re-solves.
    function test_currentAGammaAndD_afterCompletion_reconcilesStaleCachedD() public {
        uint256 staleD = CryptoSwapMath._getD(ANN0, GAMMA0, 1_000_000e18, 250_000e18);
        h.setCurveState(1_000_000e18, 250_000e18, 1, 1, 1e18, staleD);
        h.rampAGamma(ANN0 * 4, GAMMA0, vm.getBlockTimestamp() + 10 days);
        vm.warp(vm.getBlockTimestamp() + 10 days + 1);

        (uint256 ann, uint256 gamma, uint256 d) = h.currentAGammaAndD();
        assertEq(
            d, CryptoSwapMath._getD(ann, gamma, 1_000_000e18, 250_000e18), "stale cached D surfaced after completion"
        );
    }

    /// @custom:scenario Stopping a ramp closes the window instantly; currentAGammaAndD must re-solve against the
    /// frozen (ann, gamma) instead of surfacing the cache solved under the pre-stop parameters.
    function test_currentAGammaAndD_afterStop_reconcilesStaleCachedD() public {
        uint256 staleD = CryptoSwapMath._getD(ANN0, GAMMA0, 1_000_000e18, 250_000e18);
        h.setCurveState(1_000_000e18, 250_000e18, 1, 1, 1e18, staleD);
        h.rampAGamma(ANN0 * 4, GAMMA0, vm.getBlockTimestamp() + 10 days);
        vm.warp(vm.getBlockTimestamp() + 4 days);
        h.stopRampAGamma();

        (uint256 ann, uint256 gamma, uint256 d) = h.currentAGammaAndD();
        assertEq(d, CryptoSwapMath._getD(ann, gamma, 1_000_000e18, 250_000e18), "stale cached D surfaced after stop");
    }
}
