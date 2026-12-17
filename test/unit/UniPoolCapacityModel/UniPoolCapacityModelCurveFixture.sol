// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { A_MULTIPLIER, MAX_A, MAX_GAMMA, MAX_GAMMA_SMALL, MIN_A } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { deployUniPoolCapacityModelCurve } from "../../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

abstract contract UniPoolCapacityModelCurveFixture is Test {
    using FixedPointMathLib for uint256;

    uint256 constant ORACLE_TOLERANCE = 1e15;
    uint256 constant GAS_BUDGET = 170_000;
    uint256 constant MIN_SPOT_DISTANCE = 5;

    UniPoolCapacityModelCurve internal model;

    function setUp() public {
        model = deployUniPoolCapacityModelCurve();
    }

    function _ctx() internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        ctx.isToken0 = true;
        ctx.grid = OnePercentGrid.GRID;
        ctx.tick = -60;
        ctx.rangeLower = -60;
        ctx.rangeUpper = -50;
        ctx.currentTick = -70;
        ctx.maxBorrowPerTickBps = 20_000;
        ctx.maxBorrowPerTickRangeBps = 5250;
        ctx.curve.reserve0 = 2_000_000e18;
        ctx.curve.reserve1 = 1_000_000e18;
        ctx.interestMultiplier = RAY;
        ctx.curve.ann = 100 * 4 * 10_000;
        ctx.curve.gamma = 1e16;
        ctx.curve.priceScale = 2e18;
        ctx.curve.precision0 = 1;
        ctx.curve.precision1 = 1;
    }

    function _pastTheFloorCtx(int24 tick) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        ctx = _ctx();
        ctx.isToken0 = false;
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(1_000_000), 1);
        ctx.curve.ann = MAX_A * 1e20;
        ctx.curve.gamma = MAX_GAMMA_SMALL;
        ctx.curve.priceScale = WAD;
        ctx.curve.reserve0 = 1e24;
        ctx.curve.reserve1 = 1e24;
        ctx.curve.invariantD = 2e24;
        ctx.tick = tick;
        ctx.rangeLower = tick;
        ctx.rangeUpper = tick;
    }

    function _assertOracle(
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 oracleTick,
        uint256 oracleRange,
        string memory label
    ) internal view {
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertLe(tickCap, oracleTick, string.concat(label, ": tick never overstated vs the bisection oracle"));
        assertLe(rangeCap, oracleRange, string.concat(label, ": range never overstated vs the bisection oracle"));
        assertApproxEqRel(tickCap, oracleTick, ORACLE_TOLERANCE, string.concat(label, ": tick within tolerance"));
        assertApproxEqRel(rangeCap, oracleRange, ORACLE_TOLERANCE, string.concat(label, ": range within tolerance"));
    }

    function _priceScale(uint256 exponentSeed, uint256 mantissaSeed) internal pure returns (uint256 priceScale) {
        uint256 decade = 10 ** bound(exponentSeed, 4, 35);
        priceScale =
            FixedPointMathLib.max(bound(mantissaSeed, decade, 10 * decade), UniPoolPairConstants.MIN_PRICE_SCALE);
    }

    function _balancedContext(bool isToken0, uint256 priceScale, uint256 distance)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx, uint256 d)
    {
        ctx = _ctx();
        ctx.isToken0 = isToken0;
        uint256 value = priceScale < WAD ? 1e24 : 2e32;
        ctx.curve.priceScale = priceScale;
        ctx.curve.reserve0 = uint128(value);
        ctx.curve.reserve1 = uint128(value.fullMulDiv(WAD, priceScale));
        uint256 x1 = uint256(ctx.curve.reserve1).fullMulDiv(priceScale, WAD);
        bool ok;
        (d, ok) = CryptoSwapMath._tryGetD(ctx.curve.ann, ctx.curve.gamma, value, x1);
        vm.assume(ok);
        uint256 spot = CryptoSwapMath._getP(ctx.curve.ann, ctx.curve.gamma, value, x1, d).fullMulDiv(priceScale, WAD);
        ctx.currentTick =
            Ticks._calcTickAtPrice(isToken0 ? WAD.fullMulDiv(WAD, spot) : spot, RAY, RAY, false, OnePercentGrid.GRID);
        ctx.tick = ctx.currentTick + int24(int256(distance));
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(ctx.tick, OnePercentGrid.GRID);
        int24 firstClearTick = ctx.currentTick + int24(int256(MIN_SPOT_DISTANCE));
        if (firstClearTick > ctx.rangeLower) ctx.rangeLower = firstClearTick;
    }

    function _referenceCaps(ICapacityModel.BorrowCapacityContext memory ctx, uint256 d)
        internal
        pure
        returns (uint256 refTick, uint256 refRange)
    {
        refTick = _referenceDepth(ctx, d, ctx.tick, ctx.tick + 1).mulDiv(ctx.maxBorrowPerTickBps, BPS);
        refRange = _referenceDepth(ctx, d, ctx.rangeLower, ctx.rangeUpper).mulDiv(ctx.maxBorrowPerTickRangeBps, BPS);
        if (refTick == 0 || (ctx.rangeLower < ctx.rangeUpper && refRange == 0)) (refTick, refRange) = (0, 0);
    }

    function _assertWithinReference(ICapacityModel.BorrowCapacityContext memory ctx, uint256 refTick, uint256 refRange)
        internal
        view
    {
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertLe(tickCap, refTick, "tick never above the exact depth");
        assertLe(rangeCap, refRange, "range never above the exact depth");
        assertApproxEqRel(tickCap, refTick, 1e15, "tick within 0.1% of the exact depth");
        assertApproxEqRel(rangeCap, refRange, 1e15, "range within 0.1% of the exact depth");
    }

    function _fuzzContext(
        bool isToken0,
        uint256 annSeed,
        uint256 gammaSeed,
        uint256 displacementSeed,
        uint256 distanceSeed
    ) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx, uint256 d) {
        ctx = _ctx();
        ctx.isToken0 = isToken0;
        ctx.curve.ann = bound(annSeed, MIN_A, MAX_A);
        ctx.curve.gamma = bound(gammaSeed, 1e12, MAX_GAMMA);
        ctx.curve.reserve1 = uint128(bound(displacementSeed, 500_000e18, 2_000_000e18));
        uint256 x1 = uint256(ctx.curve.reserve1) * 2;
        bool ok;
        (d, ok) = CryptoSwapMath._tryGetD(ctx.curve.ann, ctx.curve.gamma, ctx.curve.reserve0, x1);
        vm.assume(ok);
        uint256 spot = CryptoSwapMath._getP(ctx.curve.ann, ctx.curve.gamma, ctx.curve.reserve0, x1, d) * 2;
        ctx.currentTick =
            Ticks._calcTickAtPrice(isToken0 ? WAD.fullMulDiv(WAD, spot) : spot, RAY, RAY, false, OnePercentGrid.GRID);
        ctx.tick = ctx.currentTick + int16(int256(bound(distanceSeed, 5, 600)));
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(ctx.tick, OnePercentGrid.GRID);
        if (ctx.currentTick + 1 > ctx.rangeLower) ctx.rangeLower = ctx.currentTick + 1;
    }

    function _referenceDepth(
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 d,
        int24 lowerTick,
        int24 upperTick
    ) internal pure returns (uint256 depth) {
        (uint256 a, bool aTradeable) = _referenceBalance(
            ctx,
            d,
            _referenceTarget(
                ctx, Ticks._calcPriceAtTick(lowerTick, ctx.interestMultiplier, RAY, true, OnePercentGrid.GRID)
            )
        );
        (uint256 b, bool bTradeable) = _referenceBalance(
            ctx,
            d,
            _referenceTarget(
                ctx, Ticks._calcPriceAtTick(upperTick, ctx.interestMultiplier, RAY, false, OnePercentGrid.GRID)
            )
        );
        if (!aTradeable || !bTradeable) return 0;
        depth = ctx.isToken0 ? a - b : (a - b).fullMulDiv(WAD, ctx.curve.priceScale);
    }

    function _referenceTarget(ICapacityModel.BorrowCapacityContext memory ctx, uint256 priceLoan)
        internal
        pure
        returns (uint256 target)
    {
        target = ctx.isToken0
            ? (WAD * WAD).fullMulDiv(WAD, priceLoan) / ctx.curve.priceScale
            : priceLoan.fullMulDiv(WAD, ctx.curve.priceScale);
    }

    function _referenceBalance(ICapacityModel.BorrowCapacityContext memory ctx, uint256 d, uint256 pStar)
        internal
        pure
        returns (uint256 balance, bool tradeable)
    {
        bool lowerX0 = pStar < WAD;
        uint256 lo = 1;
        uint256 hi = WAD;
        for (uint256 i; i < 72; ++i) {
            uint256 mid = (lo + hi) / 2;
            if (_referenceNeedsLargerK0(ctx.curve, d, mid, pStar)) lo = mid;
            else hi = mid;
        }
        (uint256 x0, uint256 x1) = _referencePoint(ctx.curve, d, (lo + hi) / 2, lowerX0);
        balance = ctx.isToken0 ? x0 : x1;
        tradeable = ctx.curve.gamma <= MAX_GAMMA_SMALL
            || FixedPointMathLib.min(x0, x1) >= EffState._bracketFloor(ctx.curve.gamma, d);
    }

    function _referenceNeedsLargerK0(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 k0, uint256 pStar)
        internal
        pure
        returns (bool larger)
    {
        bool lowerX0 = pStar < WAD;
        (uint256 x0, uint256 x1) = _referencePoint(c, d, k0, lowerX0);
        larger = x0 == 0 || x1 == 0 || (CryptoSwapMath._getP(c.ann, c.gamma, x0, x1, d) < pStar) == lowerX0;
    }

    function _referencePoint(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 k0, bool lowerX0)
        internal
        pure
        returns (uint256 x0, uint256 x1)
    {
        (uint256 sigma, uint256 root) = _referenceSigmaRoot(c, k0);
        uint256 high = (d / 2).fullMulDiv(sigma + root, WAD);
        uint256 low = k0.fullMulDiv(d, WAD).fullMulDiv(d, 4 * high);
        (x0, x1) = lowerX0 ? (low, high) : (high, low);
    }

    function _referenceSigmaRoot(ICapacityModel.CurveSnapshot memory c, uint256 k0)
        internal
        pure
        returns (uint256 sigma, uint256 root)
    {
        uint256 g1k0 = c.gamma + WAD - k0;
        uint256 excess = (WAD - k0).fullMulDiv(g1k0, c.gamma).fullMulDiv(g1k0, c.gamma);
        sigma = WAD + excess.fullMulDiv(A_MULTIPLIER * WAD, c.ann * k0);
        root = FixedPointMathLib.sqrtWad(sigma.fullMulDiv(sigma, WAD) - k0);
    }
}
