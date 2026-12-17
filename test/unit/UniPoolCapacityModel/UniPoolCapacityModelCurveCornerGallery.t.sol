// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { UniPoolCapacityModelCurveWideFixture } from "./UniPoolCapacityModelCurveWideFixture.sol";

contract UniPoolCapacityModelCurveCornerGalleryTest is UniPoolCapacityModelCurveWideFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant CURVES = 6;
    uint256 internal constant POSITIONS = 3;
    uint256 internal constant GALLERY = CURVES * POSITIONS * POSITIONS * 2;
    uint256 internal constant FLAT_TWIN_TOLERANCE = 1e15;

    struct Tally {
        uint256 built;
        uint256 priceableUpToTheKnee;
        uint256 priced;
        uint256 underTheExactDepth;
        uint256 hintedUnderTheSearch;
    }

    function priceableBorrow(Shape memory z) external view returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        ctx_ = _priceableBorrowCtx(z);
    }

    function priceableOrder(Shape memory z) external view returns (ICapacityModel.OrderCapacityContext memory ctx_) {
        ctx_ = _priceableOrderCtx(z);
    }

    function referenceBorrowCaps(ICapacityModel.BorrowCapacityContext memory ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        uint256 d = ctx.curve.invariantD == 0 ? _dOf(ctx.curve) : ctx.curve.invariantD;
        tickCap_ = _exactBorrowDepth(ctx, d, ctx.tick, ctx.tick + 1).mulDiv(ctx.maxBorrowPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            rangeCap_ =
                _exactBorrowDepth(ctx, d, ctx.rangeLower, ctx.rangeUpper).mulDiv(ctx.maxBorrowPerTickRangeBps, BPS);
        }
    }

    function referenceOrderCaps(ICapacityModel.OrderCapacityContext memory ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        uint256 d = _dOf(ctx.curve);
        tickCap_ = _exactOrderDepth(ctx, d, ctx.tick, ctx.tick + 1).mulDiv(ctx.maxLentOrderPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            rangeCap_ =
                _exactOrderDepth(ctx, d, ctx.rangeLower, ctx.rangeUpper).mulDiv(ctx.maxLentOrderPerTickRangeBps, BPS);
        }
    }

    function _dOf(ICapacityModel.CurveSnapshot memory c) internal pure returns (uint256 d_) {
        uint256 x0 = uint256(c.reserve0) * c.precision0;
        uint256 x1 = (uint256(c.reserve1) * c.precision1).fullMulDiv(c.priceScale, WAD);
        (d_,) = CryptoSwapMath._tryGetD(c.ann, c.gamma, x0, x1);
    }

    function _exactBalanceAt(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 pStar, bool coin0)
        internal
        pure
        returns (uint256 balance_)
    {
        uint256 lo = 1;
        uint256 hi = WAD;
        for (uint256 i; i < 72; ++i) {
            uint256 mid = (lo + hi) / 2;
            if (_referenceNeedsLargerK0(c, d, mid, pStar)) lo = mid;
            else hi = mid;
        }
        (uint256 x0, uint256 x1) = _referencePoint(c, d, (lo + hi) / 2, pStar < WAD);
        balance_ = coin0 ? x0 : x1;
    }

    function _loanTarget(ICapacityModel.BorrowCapacityContext memory ctx, int24 tick, bool roundUp)
        internal
        pure
        returns (uint256 target_)
    {
        uint256 priceLoan = Ticks._calcPriceAtTick(tick, ctx.interestMultiplier, RAY, roundUp, ctx.grid);
        target_ = ctx.isToken0
            ? WAD.fullMulDiv(WAD, priceLoan.fullMulDiv(ctx.curve.priceScale, WAD))
            : priceLoan.fullMulDiv(WAD, ctx.curve.priceScale);
    }

    function _exactBorrowDepth(ICapacityModel.BorrowCapacityContext memory ctx, uint256 d, int24 lower, int24 upper)
        internal
        pure
        returns (uint256 depth_)
    {
        uint256 first = _exactBalanceAt(ctx.curve, d, _loanTarget(ctx, lower, true), ctx.isToken0);
        uint256 last = _exactBalanceAt(ctx.curve, d, _loanTarget(ctx, upper, false), ctx.isToken0);
        if (first <= last) return 0;
        depth_ = ctx.isToken0
            ? (first - last) / ctx.curve.precision0
            : (first - last).fullMulDiv(WAD, ctx.curve.priceScale * ctx.curve.precision1);
    }

    function _exactOrderDepth(ICapacityModel.OrderCapacityContext memory ctx, uint256 d, int24 lower, int24 upper)
        internal
        pure
        returns (uint256 depth_)
    {
        uint256 scale = ctx.curve.priceScale;
        uint256 first = _exactBalanceAt(
            ctx.curve, d, TickMath._calcPriceAtTick(lower, ctx.grid).fullMulDiv(WAD, scale), ctx.inputIsToken0
        );
        uint256 last = _exactBalanceAt(
            ctx.curve, d, TickMath._calcPriceAtTick(upper, ctx.grid).fullMulDiv(WAD, scale), ctx.inputIsToken0
        );
        if (ctx.inputIsToken0) {
            if (last <= first) return 0;
            depth_ = (last - first) / ctx.curve.precision0;
        } else {
            if (first <= last) return 0;
            depth_ = (first - last).fullMulDiv(WAD, scale * ctx.curve.precision1);
        }
    }

    function _upToTheKnee(uint256 position) internal pure returns (uint256 seed_) {
        uint256 high = 1 << 128;
        seed_ = high + (position + (WAD + 1) - high % (WAD + 1)) % (WAD + 1);
    }

    function _shape(uint256 index) internal pure returns (Shape memory z_, bool upToTheKnee_) {
        uint256 curve = index % CURVES;
        uint256 ratio = (index / CURVES) % POSITIONS;
        uint256 scale = (index / (CURVES * POSITIONS)) % POSITIONS;
        z_.isToken0 = index / (CURVES * POSITIONS * POSITIONS) == 0;
        z_.annSeed = curve % 2 == 0 ? 0 : WAD;
        upToTheKnee_ = curve < 4;
        z_.gammaSeed = upToTheKnee_ ? _upToTheKnee(curve < 2 ? 0 : WAD) : WAD;
        z_.ratioSeed = ratio * WAD / 2;
        z_.scaleSeed = scale * WAD / 2;
        z_.gridSeed = index % 6 + ((index * 41) % 255 << 8);
        z_.distanceSeed = (index * 271_828_182_845_904_523) % WAD;
        uint256 decimals = index % 3 + ((index / 3) % 2 << 8);
        z_.shapeSeed = decimals + (decimals << 16) + ((index * 7 % 10) * (RAY / 100) << 128);
    }

    function _galleryBorrow(uint256 index, Tally memory tally) internal view {
        (Shape memory z, bool upToTheKnee) = _shape(index);
        ICapacityModel.BorrowCapacityContext memory ctx;
        try this.priceableBorrow(z) returns (ICapacityModel.BorrowCapacityContext memory built) {
            ctx = built;
        } catch {
            return;
        }
        ++tally.built;
        bool priceable = upToTheKnee && _borrowPriceable(ctx);
        if (priceable) ++tally.priceableUpToTheKnee;
        (uint256 grossTick, uint256 grossRange) = model.grossBorrowCapacity(ctx);
        try model.curveBorrowCapacities(ctx) returns (uint256 tickCap, uint256 rangeCap) {
            ++tally.priced;
            assertEq(grossTick, tickCap, "the preview is the search");
            assertEq(grossRange, rangeCap);
            _assertBorrowUnderTheExactDepth(ctx, tickCap, rangeCap, tally);
            _assertBorrowHintUnderTheSearch(ctx, tickCap, rangeCap, tally);
        } catch {
            assertFalse(priceable, "the search fails closed on a leg it can price");
            assertEq(grossTick + grossRange, 0, "a leg the search cannot price reads zero");
        }
    }

    function _assertBorrowUnderTheExactDepth(
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 tickCap,
        uint256 rangeCap,
        Tally memory tally
    ) internal view {
        try this.referenceBorrowCaps(ctx) returns (uint256 exactTick, uint256 exactRange) {
            assertLe(tickCap, exactTick, "a tick cap never above the exact depth");
            assertLe(rangeCap, exactRange, "a range cap never above the exact depth");
            ++tally.underTheExactDepth;
        } catch { }
    }

    function _assertBorrowHintUnderTheSearch(
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 tickCap,
        uint256 rangeCap,
        Tally memory tally
    ) internal view {
        uint256 produced = model.curveBorrowHints(ctx);
        try model.curveBorrowCapacitiesHinted(ctx, produced) returns (uint256 hintedTick, uint256 hintedRange) {
            assertLe(hintedTick, tickCap, "the produced hint never prices above the search");
            assertLe(hintedRange, rangeCap);
            ++tally.hintedUnderTheSearch;
        } catch { }
    }

    function _galleryOrder(uint256 index, Tally memory tally) internal view {
        (Shape memory z, bool upToTheKnee) = _shape(index);
        ICapacityModel.OrderCapacityContext memory ctx;
        try this.priceableOrder(z) returns (ICapacityModel.OrderCapacityContext memory built) {
            ctx = built;
        } catch {
            return;
        }
        ++tally.built;
        bool priceable = upToTheKnee && _orderPriceable(ctx);
        if (priceable) ++tally.priceableUpToTheKnee;
        (uint256 grossTick, uint256 grossRange) = model.grossOrderCapacity(ctx);
        try model.curveOrderCapacities(ctx) returns (uint256 tickCap, uint256 rangeCap) {
            ++tally.priced;
            assertEq(grossTick, tickCap, "the preview is the search");
            assertEq(grossRange, rangeCap);
            _assertOrderUnderTheExactDepth(ctx, tickCap, rangeCap, tally);
            _assertOrderHintUnderTheSearch(ctx, tickCap, rangeCap, tally);
        } catch {
            assertFalse(priceable, "the search fails closed on a leg it can price");
            assertEq(grossTick + grossRange, 0, "a leg the search cannot price reads zero");
        }
    }

    function _assertOrderUnderTheExactDepth(
        ICapacityModel.OrderCapacityContext memory ctx,
        uint256 tickCap,
        uint256 rangeCap,
        Tally memory tally
    ) internal view {
        try this.referenceOrderCaps(ctx) returns (uint256 exactTick, uint256 exactRange) {
            assertLe(tickCap, exactTick, "a tick cap never above the exact depth");
            assertLe(rangeCap, exactRange, "a range cap never above the exact depth");
            ++tally.underTheExactDepth;
        } catch { }
    }

    function _assertOrderHintUnderTheSearch(
        ICapacityModel.OrderCapacityContext memory ctx,
        uint256 tickCap,
        uint256 rangeCap,
        Tally memory tally
    ) internal view {
        uint256 produced = model.curveOrderHints(ctx);
        try model.curveOrderCapacitiesHinted(ctx, produced) returns (uint256 hintedTick, uint256 hintedRange) {
            assertLe(hintedTick, tickCap, "the produced hint never prices above the search");
            assertLe(hintedRange, rangeCap);
            ++tally.hintedUnderTheSearch;
        } catch { }
    }

    function _assertTheGalleryWasWalked(Tally memory tally) internal pure {
        assertEq(tally.built, GALLERY, "every corner builds a context");
        assertEq(tally.priceableUpToTheKnee, GALLERY * 2 / 3, "and every corner up to the knee is priceable");
        assertGe(tally.priced, tally.priceableUpToTheKnee, "every priceable corner priced");
        assertEq(tally.underTheExactDepth, tally.priced, "each priced corner was held under the exact depth");
        assertGe(tally.hintedUnderTheSearch, GALLERY / 2, "and a produced hint certified under the search");
    }

    function test_curveBorrowCapacities_cornerGallery_neverAboveTheExactDepthAndNeverFailsClosed() public view {
        Tally memory tally;
        for (uint256 index; index < GALLERY; ++index) {
            _galleryBorrow(index, tally);
        }
        _assertTheGalleryWasWalked(tally);
    }

    function test_curveOrderCapacities_cornerGallery_neverAboveTheExactDepthAndNeverFailsClosed() public view {
        Tally memory tally;
        for (uint256 index; index < GALLERY; ++index) {
            _galleryOrder(index, tally);
        }
        _assertTheGalleryWasWalked(tally);
    }

    function _snapshot(uint256 exp0, uint256 exp1) internal pure returns (ICapacityModel.CurveSnapshot memory curve_) {
        curve_.ann = 100 * 4 * 10_000;
        curve_.gamma = 1e16;
        curve_.priceScale = 2e18;
        curve_.precision0 = 10 ** exp0;
        curve_.precision1 = 10 ** exp1;
        curve_.reserve0 = uint128(2_000_000e18 / 10 ** exp0);
        curve_.reserve1 = uint128(1_000_000e18 / 10 ** exp1);
    }

    function _token1Loan(uint256 exp0, uint256 exp1)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_.isToken0 = false;
        ctx_.grid = OnePercentGrid.GRID;
        ctx_.tick = 80;
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(80, OnePercentGrid.GRID);
        ctx_.currentTick = 69;
        ctx_.maxBorrowPerTickBps = 20_000;
        ctx_.maxBorrowPerTickRangeBps = 5250;
        ctx_.interestMultiplier = RAY;
        ctx_.curve = _snapshot(exp0, exp1);
    }

    function _token1Sell(uint256 exp0, uint256 exp1)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx_)
    {
        ctx_.inputIsToken0 = false;
        ctx_.grid = OnePercentGrid.GRID;
        ctx_.tick = 80;
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(80, OnePercentGrid.GRID);
        ctx_.maxLentOrderPerTickBps = 20_000;
        ctx_.maxLentOrderPerTickRangeBps = 5250;
        ctx_.curve = _snapshot(exp0, exp1);
    }

    function test_curve_mixedDecimalsReadTheSameBorrowDepthAsTheFlatTwinOnTheToken1Side() public view {
        (uint256 flatTick, uint256 flatRange) = model.grossBorrowCapacity(_token1Loan(0, 0));
        (uint256 tick6, uint256 range6) = model.grossBorrowCapacity(_token1Loan(0, 12));
        (uint256 tick8, uint256 range8) = model.grossBorrowCapacity(_token1Loan(0, 10));
        (uint256 tick18, uint256 range18) = model.grossBorrowCapacity(_token1Loan(12, 0));
        assertGt(flatTick, 0);
        assertGt(flatRange, flatTick);
        assertApproxEqRel(tick6 * 1e12, flatTick, FLAT_TWIN_TOLERANCE, "18/6 tick");
        assertApproxEqRel(range6 * 1e12, flatRange, FLAT_TWIN_TOLERANCE, "18/6 range");
        assertApproxEqRel(tick8 * 1e10, flatTick, FLAT_TWIN_TOLERANCE, "18/8 tick");
        assertApproxEqRel(range8 * 1e10, flatRange, FLAT_TWIN_TOLERANCE, "18/8 range");
        assertApproxEqRel(tick18, flatTick, FLAT_TWIN_TOLERANCE, "6/18 tick");
        assertApproxEqRel(range18, flatRange, FLAT_TWIN_TOLERANCE, "6/18 range");
    }

    function test_curve_mixedDecimalsReadTheSameOrderDepthAsTheFlatTwinOnTheToken1Side() public view {
        (uint256 flatTick, uint256 flatRange) = model.grossOrderCapacity(_token1Sell(0, 0));
        (uint256 tick6, uint256 range6) = model.grossOrderCapacity(_token1Sell(0, 12));
        (uint256 tick8, uint256 range8) = model.grossOrderCapacity(_token1Sell(0, 10));
        (uint256 tick18, uint256 range18) = model.grossOrderCapacity(_token1Sell(12, 0));
        assertGt(flatTick, 0);
        assertGt(flatRange, flatTick);
        assertApproxEqRel(tick6 * 1e12, flatTick, FLAT_TWIN_TOLERANCE, "18/6 order tick");
        assertApproxEqRel(range6 * 1e12, flatRange, FLAT_TWIN_TOLERANCE, "18/6 order range");
        assertApproxEqRel(tick8 * 1e10, flatTick, FLAT_TWIN_TOLERANCE, "18/8 order tick");
        assertApproxEqRel(range8 * 1e10, flatRange, FLAT_TWIN_TOLERANCE, "18/8 order range");
        assertApproxEqRel(tick18, flatTick, FLAT_TWIN_TOLERANCE, "6/18 order tick");
        assertApproxEqRel(range18, flatRange, FLAT_TWIN_TOLERANCE, "6/18 order range");
    }
}
