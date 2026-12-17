// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME
} from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairDeploy.t.sol";

/**
 * @title A/gamma ramp integration test.
 * @notice Proves a Curve V2 `A`/`gamma` ramp, started through the factory, actually moves swap pricing between
 * transactions (not just an inert storage flag), keeps the invariant/virtual-price accounting sound across the
 * transition, and rests at the target value once complete — and that repay/borrow/router-facing call sites need no
 * code changes because they all resolve through the same ramp-aware helpers.
 */
contract UniPoolPairRampTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;
    uint256 internal pairCreatedAt;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = p;
        pairCreatedAt = vm.getBlockTimestamp();
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    /// @dev Builds the array-of-one the factory's broadcast setters expect.
    function _pairs() internal view returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
    }

    /// @notice A ramp actually moves `getCurveParams()`'s ann/gamma between transactions, purely from elapsed time
    /// (no swap/mint/burn needed to "tick" it), and rests at the target once the window elapses.
    function test_rampMovesCurveParamsOverTime() public {
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();

        uint256 futureAnn = annBefore * 3;
        uint256 futureGamma = gammaBefore; // gamma held constant, ramp A only
        uint256 duration = 10 days;
        uint256 t0 = vm.getBlockTimestamp();
        factory.rampAGamma(uint64(futureAnn), uint64(futureGamma), uint64(t0 + duration), _pairs());

        // half-way through: strictly between start and target, matching the linear interpolation
        vm.warp(t0 + duration / 2);
        (uint256 annMid,,,,,) = pair.getCurveParams();
        assertGt(annMid, annBefore, "ann did not move up mid-ramp");
        assertLt(annMid, futureAnn, "ann overshot mid-ramp");
        assertApproxEqRel(annMid, (annBefore + futureAnn) / 2, 1e12, "ann off the halfway point");

        // past completion: rests exactly at the target
        vm.warp(t0 + duration + 1);
        (uint256 annAfter,,,,,) = pair.getCurveParams();
        assertEq(annAfter, futureAnn, "ann did not rest at the target after completion");
    }

    /// @notice A swap executed mid-ramp prices against the CURRENT interpolated (ann, gamma), not the stale genesis
    /// value nor the eventual target — verified by reproducing the expected output with a direct CryptoSwapMath
    /// call at the same interpolated parameters and the pre-swap reserves/fees.
    function test_swapMidRampPricesAtInterpolatedParams() public {
        (uint256 annBefore, uint256 gammaBefore, uint256 priceScale,, uint256 precision0, uint256 precision1) =
            pair.getCurveParams();
        uint256 futureAnn = annBefore * 3;
        uint256 duration = 10 days;
        uint256 t0 = vm.getBlockTimestamp();
        factory.rampAGamma(uint64(futureAnn), uint64(gammaBefore), uint64(t0 + duration), _pairs());

        uint256 elapsed = duration / 3;
        vm.warp(t0 + elapsed);
        uint256 expectedAnn = annBefore + (futureAnn - annBefore) * elapsed / duration;

        (uint256 r0Before, uint256 r1Before) = pair.getReserves();
        uint256 d = _reconcileD(expectedAnn, gammaBefore, priceScale, precision0, precision1, r0Before, r1Before);
        uint256 expectedOut =
            _expectedAmountOut(expectedAnn, gammaBefore, d, priceScale, precision0, precision1, r0Before, r1Before);

        uint128 amountIn = 1000e18;
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        uint256 outBefore = token0.balanceOf(trader);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        uint256 amountOut = token0.balanceOf(trader) - outBefore;

        assertEq(amountOut, expectedOut, "swap did not price at the interpolated (ann, gamma)");
    }

    /// @dev Re-solves `D` at the given (ramp-interpolated) `ann`/`gamma` against the pre-swap reserves — mirrors
    /// what the ramp-aware pricing path does when a ramp is active (the pool had no prior swap since the ramp
    /// started, so the cached D predates this ramp step). Split into its own frame (legacy codegen).
    function _reconcileD(
        uint256 ann,
        uint256 gamma,
        uint256 priceScale,
        uint256 precision0,
        uint256 precision1,
        uint256 reserve0,
        uint256 reserve1
    ) internal pure returns (uint256 d) {
        uint256 value0 = reserve0 * precision0;
        uint256 value1 = (reserve1 * precision1).fullMulDiv(priceScale, WAD);
        d = CryptoSwapMath._getD(ann, gamma, value0, value1);
    }

    /// @dev Reproduces {UniPoolPairFees.getAmountOut}'s math for a fixed 1_000e18 token1-in swap directly against
    /// {CryptoSwapMath}, at the given (ramp-interpolated) `ann`/`gamma`/`d` and the PRE-swap reserves. Split out of
    /// the test body so its locals don't share a stack frame with the swap-execution locals above (legacy codegen).
    function _expectedAmountOut(
        uint256 ann,
        uint256 gamma,
        uint256 d,
        uint256 priceScale,
        uint256 precision0,
        uint256 precision1,
        uint256 reserve0,
        uint256 reserve1
    ) internal view returns (uint256 expectedOut) {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pair.getFeesPips();
        uint256 netIn = uint256(1000e18) * (PIPS - lpSwapFeePips - protocolSwapFeePips) / PIPS;
        CryptoSwapMath.CurveState memory st = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
        expectedOut = CryptoSwapMath._getDy(st, 1, 0, netIn);
    }

    /// @notice The virtual-price non-decrease invariant is relaxed during an active ramp (a parameter move can
    /// legitimately dip it) but still holds once the ramp completes and a further swap runs at a fixed A/gamma.
    function test_virtualPriceInvariantHoldsAcrossAndAfterRamp() public {
        uint256 t0 = vm.getBlockTimestamp();
        (uint256 annBefore,,,,,) = pair.getCurveParams();
        factory.rampAGamma(uint64(annBefore * 5), 1e16, uint64(t0 + 10 days), _pairs());

        vm.warp(t0 + 5 days);
        _swap(100e18);

        // ramp completes; a swap here must NOT revert with UniPoolPairVirtualPriceDecreased even though the last
        // pre-completion swap's cached state was computed at an earlier interpolation step.
        vm.warp(t0 + 10 days + 1);
        _swap(100e18);

        // one more swap fully at rest — the strict non-decrease check is back in force and must not revert either.
        _swap(100e18);
    }

    function test_factoryRampAGamma_opensExactlyMinRampTimeAfterPairCreation() public {
        (uint256 ann, uint256 gamma,,,,) = pair.getCurveParams();

        vm.warp(pairCreatedAt + MIN_RAMP_TIME - 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTooSoon.selector);
        factory.rampAGamma(uint64(ann * 2), uint64(gamma), uint64(vm.getBlockTimestamp() + 10 days), _pairs());

        vm.warp(pairCreatedAt + MIN_RAMP_TIME);
        factory.rampAGamma(uint64(ann * 2), uint64(gamma), uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        (,,,, uint64 initialAGammaTime,) = pair.getAGammaRampState();
        assertEq(initialAGammaTime, pairCreatedAt + MIN_RAMP_TIME, "first ramp after the spacing window rejected");
    }

    /// @notice Only the factory may start or stop a ramp on a pair.
    function test_rampAGamma_onlyFactory() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.rampAGamma(1, 1, uint64(vm.getBlockTimestamp() + 1));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.stopRampAGamma();
    }

    /// @notice Stopping a ramp through the factory freezes pricing at the interpolated value reached so far.
    function test_stopRampAGamma_freezesCurveParams() public {
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        uint256 t0 = vm.getBlockTimestamp();
        factory.rampAGamma(uint64(annBefore * 4), uint64(gammaBefore), uint64(t0 + 10 days), _pairs());

        vm.warp(t0 + 4 days);
        factory.stopRampAGamma(_pairs());
        (uint256 annStopped,,,,,) = pair.getCurveParams();

        vm.warp(t0 + 30 days);
        (uint256 annLater,,,,,) = pair.getCurveParams();
        assertEq(annLater, annStopped, "ann moved after the ramp was stopped");
    }

    /// @notice A ramp that completes with NO transaction between the last invariant checkpoint and the ramp's end
    /// must not leave swaps pricing off the pre-ramp cached `D`: the first post-completion swap prices at the
    /// resting (futureAnn, futureGamma) with a `D` re-solved for them.
    function test_swapAfterRampCompletionPricesAtRestingParams() public {
        _swap(50_000e18);
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        uint256 futureAnn = annBefore * 3;
        uint256 t0 = vm.getBlockTimestamp();
        factory.rampAGamma(uint64(futureAnn), uint64(gammaBefore), uint64(t0 + 10 days), _pairs());

        vm.warp(t0 + 10 days + 1);
        (,, uint256 priceScale,, uint256 precision0, uint256 precision1) = pair.getCurveParams();
        (uint256 r0Before, uint256 r1Before) = pair.getReserves();
        uint256 d = _reconcileD(futureAnn, gammaBefore, priceScale, precision0, precision1, r0Before, r1Before);
        uint256 expectedOut =
            _expectedAmountOut(futureAnn, gammaBefore, d, priceScale, precision0, precision1, r0Before, r1Before);

        uint128 amountIn = 1000e18;
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        uint256 outBefore = token0.balanceOf(trader);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        uint256 amountOut = token0.balanceOf(trader) - outBefore;

        assertEq(amountOut, expectedOut, "post-ramp swap priced off a stale cached D");
    }

    /// @notice Stopping a ramp freezes (ann, gamma) instantly; the `D` every pricing path resolves must be
    /// reconciled against the frozen parameters, not the stale pre-stop checkpoint.
    function test_getCurveParamsReconcilesDAfterStopRamp() public {
        _swap(50_000e18);
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        uint256 t0 = vm.getBlockTimestamp();
        factory.rampAGamma(uint64(annBefore * 4), uint64(gammaBefore), uint64(t0 + 10 days), _pairs());

        vm.warp(t0 + 4 days);
        factory.stopRampAGamma(_pairs());

        vm.warp(t0 + 5 days);
        (uint256 annFrozen, uint256 gammaFrozen, uint256 priceScale, uint256 dReported, uint256 p0, uint256 p1) =
            pair.getCurveParams();
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint256 dExpected = _reconcileD(annFrozen, gammaFrozen, priceScale, p0, p1, r0, r1);

        assertEq(dReported, dExpected, "cached invariant D not reconciled to the frozen (ann, gamma)");
    }

    /// @notice For ANY ramp lifecycle point — mid-ramp, completed untouched, or stopped early — the `D` exposed to
    /// pricing is consistent with the CURRENT (ann, gamma) and the current in-domain reserves.
    function testFuzz_invariantDConsistentWithCurrentAGamma(
        uint256 annMul,
        uint256 elapsedFrac,
        uint256 restWait,
        bool stopEarly
    ) public {
        annMul = bound(annMul, 2, 10);
        elapsedFrac = bound(elapsedFrac, 1, 150);
        restWait = bound(restWait, 0, 30 days);

        _swap(50_000e18);
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        uint256 t0 = vm.getBlockTimestamp();
        uint256 duration = 10 days;
        factory.rampAGamma(uint64(annBefore * annMul), uint64(gammaBefore), uint64(t0 + duration), _pairs());

        vm.warp(t0 + duration * elapsedFrac / 100);
        if (stopEarly && elapsedFrac < 100) {
            factory.stopRampAGamma(_pairs());
        }
        vm.warp(vm.getBlockTimestamp() + restWait);

        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 d, uint256 p0, uint256 p1) = pair.getCurveParams();
        (uint256 r0, uint256 r1) = pair.getReserves();

        assertEq(
            d,
            _reconcileD(ann, gamma, priceScale, p0, p1, r0, r1),
            "pricing D inconsistent with the current (ann, gamma)"
        );
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_invariantDConsistentWithCurrentAGamma_afterARampOfEitherParameterEitherWay(
        uint256 annSeed,
        uint256 gammaSeed,
        uint256 elapsedFrac,
        uint256 restWait,
        bool stopEarly,
        uint8 heldParameter
    ) public {
        elapsedFrac = bound(elapsedFrac, 1, 150);
        restWait = bound(restWait, 0, 30 days);

        _swap(50_000e18);
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        (uint64 futureAnn, uint64 futureGamma) = _anyRampTarget(annBefore, gammaBefore, annSeed, gammaSeed);
        if (heldParameter % 3 == 1) futureAnn = uint64(annBefore);
        if (heldParameter % 3 == 2) futureGamma = uint64(gammaBefore);
        uint256 t0 = vm.getBlockTimestamp();
        uint256 duration = 10 days;
        factory.rampAGamma(futureAnn, futureGamma, uint64(t0 + duration), _pairs());

        vm.warp(t0 + duration * elapsedFrac / 100);
        if (stopEarly && elapsedFrac < 100) {
            factory.stopRampAGamma(_pairs());
        }
        vm.warp(vm.getBlockTimestamp() + restWait);

        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 d, uint256 p0, uint256 p1) = pair.getCurveParams();
        (uint256 r0, uint256 r1) = pair.getReserves();

        assertEq(
            d,
            _reconcileD(ann, gamma, priceScale, p0, p1, r0, r1),
            "pricing D inconsistent with the current (ann, gamma) after a ramp either way"
        );
    }

    function test_getCurveParams_dMatchesTheCurrentShapeMidwayThroughAGammaOnlyRampDown() public {
        _swap(50_000e18);
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        uint256 t0 = vm.getBlockTimestamp();
        factory.rampAGamma(uint64(annBefore), uint64(gammaBefore / 10), uint64(t0 + 10 days), _pairs());
        vm.warp(t0 + 5 days);
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 d, uint256 p0, uint256 p1) = pair.getCurveParams();
        (uint256 r0, uint256 r1) = pair.getReserves();
        assertEq(ann, annBefore, "a gamma-only ramp holds ann");
        assertLt(gamma, gammaBefore, "the gamma ramp moved gamma down");
        assertEq(d, _reconcileD(ann, gamma, priceScale, p0, p1, r0, r1), "pricing D lags a gamma-only ramp");
    }

    function test_decreasingAnnRamp_completionPassRebaselinesInsteadOfBricking() public {
        _swap(100_000e18);
        _rampAnnDown(10, 1 days);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);

        assertTrue(_rampDebtOpen(), "completion pass already discharged before any post-ramp trade");
        _swap(1e18);
        assertFalse(_rampDebtOpen(), "completion pass not discharged by the first post-ramp trade");

        _swap(1e18);
        _swap(1e18);
    }

    function test_decreasingAnnRamp_midRampSwapsDoNotConsumeTheCompletionPass() public {
        _swap(100_000e18);
        uint256 t0 = vm.getBlockTimestamp();
        _rampAnnDown(10, 1 days);

        vm.warp(t0 + 12 hours);
        _swap(1e18);
        assertTrue(_rampDebtOpen(), "a mid-ramp trade discharged the debt while the curve was still moving");

        vm.warp(t0 + 1 days - 1);
        _swap(1e18);
        assertTrue(_rampDebtOpen(), "a trade one second before completion discharged the debt");

        vm.warp(t0 + 1 days + 1);
        _swap(1e18);
        assertFalse(_rampDebtOpen(), "completion pass not discharged after the ramp closed");
    }

    function test_decreasingAnnRamp_shallowRampAtSmallImbalanceStaysLive() public {
        _swap(10_000e18);
        _rampAnnDown(2, 1 days);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        _swap(1e18);
    }

    function test_stopRampAGamma_laterBlockSwapRebaselines() public {
        _swap(100_000e18);
        uint256 t0 = vm.getBlockTimestamp();
        _rampAnnDown(10, 10 days);

        vm.warp(t0 + 4 days);
        factory.stopRampAGamma(_pairs());
        assertTrue(_rampDebtOpen(), "stopping a ramp left no re-baseline debt for the frozen parameters");

        vm.warp(t0 + 5 days);
        _swap(1e18);
        assertFalse(_rampDebtOpen(), "the post-stop trade did not discharge the debt");
        _swap(1e18);
    }

    function test_freshPair_carriesNoRampDebt() public view {
        assertFalse(_rampDebtOpen(), "a pair that never ramped starts owing a re-baseline");
    }

    function test_stopRampAGamma_revertsWithNoRampRunning() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNoRampInProgress.selector);
        factory.stopRampAGamma(_pairs());
    }

    function test_stopRampAGamma_batchRevertsWhenAnyPairHasNoRampRunning() public {
        (uint256 annBefore, uint256 gammaBefore,,,,) = pair.getCurveParams();
        uint64 rampEnd = uint64(vm.getBlockTimestamp() + 10 days);
        factory.rampAGamma(uint64(annBefore * 4), uint64(gammaBefore), rampEnd, _pairs());
        vm.warp(vm.getBlockTimestamp() + 4 days);

        IUniPoolPair[] memory pairs = new IUniPoolPair[](2);
        pairs[0] = pair;
        pairs[1] = pair;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNoRampInProgress.selector);
        factory.stopRampAGamma(pairs);

        (,,,,, uint64 futureAGammaTime) = pair.getAGammaRampState();
        assertEq(futureAGammaTime, rampEnd, "a reverted batch still stopped the ramp");
    }

    function testFuzz_decreasingAnnRamp_completionNeverBricksTheSwapSurface(
        uint256 imbalance,
        uint256 divisor,
        uint256 rampDays,
        uint256 midRampSwaps
    ) public {
        imbalance = bound(imbalance, 1e18, 400_000e18);
        divisor = bound(divisor, 2, 10);
        rampDays = bound(rampDays, 1, 60);
        midRampSwaps = bound(midRampSwaps, 0, 4);

        // the spread guard is orthogonal to the virtual-price gate and would reject the deepest imbalances before
        // the curve ever gets to price them; the max-bps sentinel disables it
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());

        _swap(uint128(imbalance));
        uint256 t0 = vm.getBlockTimestamp();
        _rampAnnDown(divisor, rampDays * 1 days);

        for (uint256 i; i < midRampSwaps; ++i) {
            vm.warp(t0 + rampDays * 1 days * (i + 1) / (midRampSwaps + 1));
            _swap(1e18);
        }

        vm.warp(t0 + rampDays * 1 days + 1);
        _swap(1e18);
        _swap(1e18);
    }

    /// @notice A ramp start settles the pending band window at the PRE-ramp shape, as a keeper's `updateState` right
    /// before it would: after two idle windows the first post-ramp update decays only the half window since the start
    /// toward the ramp-moved spot, instead of snapping the band onto it (a 0.94% lower-anchor shift unsettled).
    function test_rampAGamma_settlesPendingBandWindowAtPreRampShape() public {
        (uint256 buy, uint256 sell, uint256 buyRef, uint256 sellRef) = _rampBandVsKeeperSettle(2 hours, 30 minutes);

        // half a window into the ramp the settled band still lags the shape's drift; an unsettled one has closed on it
        assertGt(buyRef, sellRef, "the ramp moved no spot: nothing for the settle to prove");
        assertEq(buy, buyRef, "priceBuy priced the pre-ramp window at the ramp-moved shape");
        assertEq(sell, sellRef, "priceSell priced the pre-ramp window at the ramp-moved shape");
    }

    /// @notice For any idle gap before the ramp and any update offset into it, the band a ramp leaves equals the one a
    /// keeper's `updateState` followed by the same ramp leaves.
    function testFuzz_rampAGamma_bandMatchesKeeperSettleThenRamp(uint256 idle, uint256 offset) public {
        idle = bound(idle, 1, 3 hours);
        offset = bound(offset, 1, 2 hours);

        (uint256 buy, uint256 sell, uint256 buyRef, uint256 sellRef) = _rampBandVsKeeperSettle(idle, offset);

        assertEq(buy, buyRef, "priceBuy diverged from the keeper-settled ramp");
        assertEq(sell, sellRef, "priceSell diverged from the keeper-settled ramp");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_rampAGamma_bandMatchesKeeperSettleThenARampOfEitherParameterEitherWay(
        uint256 idle,
        uint256 offset,
        uint256 annSeed,
        uint256 gammaSeed
    ) public {
        idle = bound(idle, 1, 3 hours);
        offset = bound(offset, 1, 2 hours);
        (uint256 ann, uint256 gamma,,,,) = pair.getCurveParams();
        (uint64 futureAnn, uint64 futureGamma) = _anyRampTarget(ann, gamma, annSeed, gammaSeed);

        (uint256 buy, uint256 sell, uint256 buyRef, uint256 sellRef) =
            _rampBandVsKeeperSettle(idle, offset, futureAnn, futureGamma);

        assertEq(buy, buyRef, "priceBuy diverged from the keeper-settled ramp either way");
        assertEq(sell, sellRef, "priceSell diverged from the keeper-settled ramp either way");
    }

    function test_rampAGamma_aGammaRampUpSettlesPendingBandWindowAtPreRampShape() public {
        (uint256 ann, uint256 gamma,,,,) = pair.getCurveParams();
        (uint256 buy, uint256 sell, uint256 buyRef, uint256 sellRef) =
            _rampBandVsKeeperSettle(2 hours, 30 minutes, uint64(ann), uint64(gamma * 10));
        assertEq(buy, buyRef, "priceBuy priced the pre-ramp window at the gamma-ramped shape");
        assertEq(sell, sellRef, "priceSell priced the pre-ramp window at the gamma-ramped shape");
    }

    function test_rampAGamma_anAnnRampDownSettlesPendingBandWindowAtPreRampShape() public {
        (uint256 ann, uint256 gamma,,,,) = pair.getCurveParams();
        (uint256 buy, uint256 sell, uint256 buyRef, uint256 sellRef) =
            _rampBandVsKeeperSettle(2 hours, 30 minutes, uint64(ann / 10), uint64(gamma));
        assertGt(buyRef, sellRef, "the ramp down moved no spot: nothing for the settle to prove");
        assertEq(buy, buyRef, "priceBuy priced the pre-ramp window at the ramped-down shape");
        assertEq(sell, sellRef, "priceSell priced the pre-ramp window at the ramped-down shape");
    }

    function _anyRampTarget(uint256 ann, uint256 gamma, uint256 annSeed, uint256 gammaSeed)
        internal
        pure
        returns (uint64 futureAnn_, uint64 futureGamma_)
    {
        futureAnn_ = uint64(
            bound(
                annSeed,
                FixedPointMathLib.max(MIN_A, ann.divUp(MAX_A_CHANGE)),
                FixedPointMathLib.min(MAX_A, ann * MAX_A_CHANGE)
            )
        );
        futureGamma_ = uint64(
            bound(
                gammaSeed,
                FixedPointMathLib.max(MIN_GAMMA, gamma.divUp(MAX_GAMMA_CHANGE)),
                FixedPointMathLib.min(MAX_GAMMA, gamma * MAX_GAMMA_CHANGE)
            )
        );
    }

    /// @dev A 500k token1 sell on a one-hour `priceDecay`, `idle` seconds with no update, an ann x10 ramp, and one
    /// update `offset` seconds into it: first with a keeper's `updateState` before the ramp (the reference band),
    /// then with the ramp alone.
    function _rampBandVsKeeperSettle(uint256 idle, uint256 offset)
        internal
        returns (uint256 buy_, uint256 sell_, uint256 buyRef_, uint256 sellRef_)
    {
        (uint256 ann, uint256 gamma,,,,) = pair.getCurveParams();
        (buy_, sell_, buyRef_, sellRef_) = _rampBandVsKeeperSettle(idle, offset, uint64(ann * 10), uint64(gamma));
    }

    function _rampBandVsKeeperSettle(uint256 idle, uint256 offset, uint64 futureAnn, uint64 futureGamma)
        internal
        returns (uint256 buy_, uint256 sell_, uint256 buyRef_, uint256 sellRef_)
    {
        factory.setPriceDecay(1 hours, _pairs());
        // the spread guard would reject this imbalance; the max-bps sentinel disables it
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        _swap(500_000e18);
        vm.warp(vm.getBlockTimestamp() + idle);
        uint256 rampAt = vm.getBlockTimestamp();

        uint256 snapshot = vm.snapshotState();
        pair.updateState();
        (buyRef_, sellRef_) = _rampThenUpdate(rampAt, offset, futureAnn, futureGamma);
        vm.revertToState(snapshot);

        vm.warp(rampAt);
        (buy_, sell_) = _rampThenUpdate(rampAt, offset, futureAnn, futureGamma);
    }

    function _rampThenUpdate(uint256 rampAt, uint256 offset, uint64 futureAnn, uint64 futureGamma)
        internal
        returns (uint256 buy_, uint256 sell_)
    {
        factory.rampAGamma(futureAnn, futureGamma, uint64(rampAt + MIN_RAMP_TIME), _pairs());
        assertEq(pair.getLastUpdateTimestamp(), rampAt, "the ramp left the pending band window unsettled");
        vm.warp(rampAt + offset);
        pair.updateState();
        (buy_, sell_) = pair.getPriceBand();
    }

    function _swap(uint128 amountIn) internal {
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    function _rampDebtOpen() internal view returns (bool open_) {
        (,,,,, uint64 futureAGammaTime) = pair.getAGammaRampState();
        open_ = futureAGammaTime != 0;
    }

    function _rampAnnDown(uint256 divisor, uint256 duration) internal {
        (uint256 ann, uint256 gamma,,,,) = pair.getCurveParams();
        factory.rampAGamma(uint64(ann / divisor), uint64(gamma), uint64(vm.getBlockTimestamp() + duration), _pairs());
    }
}
