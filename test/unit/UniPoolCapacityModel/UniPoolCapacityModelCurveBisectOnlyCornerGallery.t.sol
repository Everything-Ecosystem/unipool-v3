// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { MAX_GAMMA_SMALL } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import {
    UniPoolCapacityModelCurveBisectOnly,
    deployUniPoolCapacityModelCurveBisectOnly
} from "../../harness/UniPoolCapacityModelCurveBisectOnly.t.sol";
import { UniPoolCapacityModelCurveWideFixture } from "./UniPoolCapacityModelCurveWideFixture.sol";

contract UniPoolCapacityModelCurveBisectOnlyCornerGalleryTest is UniPoolCapacityModelCurveWideFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant CURVES = 6;
    uint256 internal constant POSITIONS = 3;
    uint256 internal constant GALLERY = CURVES * POSITIONS * POSITIONS * 2;

    UniPoolCapacityModelCurveBisectOnly internal bisectOnly = deployUniPoolCapacityModelCurveBisectOnly();

    struct Caps {
        bool ok;
        uint256 tickCap;
        uint256 rangeCap;
    }

    struct Tally {
        uint256 built;
        uint256 searched;
        uint256 bisected;
        uint256 underTheExactDepth;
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

    function _shape(uint256 index) internal pure returns (Shape memory z_) {
        uint256 curve = index % CURVES;
        uint256 ratio = (index / CURVES) % POSITIONS;
        uint256 scale = (index / (CURVES * POSITIONS)) % POSITIONS;
        z_.isToken0 = index / (CURVES * POSITIONS * POSITIONS) == 0;
        z_.annSeed = curve % 2 == 0 ? 0 : WAD;
        z_.gammaSeed = curve < 4 ? _upToTheKnee(curve < 2 ? 0 : WAD) : WAD;
        z_.ratioSeed = ratio * WAD / 2;
        z_.scaleSeed = scale * WAD / 2;
        z_.gridSeed = index % 6 + ((index * 41) % 255 << 8);
        z_.distanceSeed = (index * 271_828_182_845_904_523) % WAD;
        uint256 decimals = index % 3 + ((index / 3) % 2 << 8);
        z_.shapeSeed = decimals + (decimals << 16) + ((index * 7 % 10) * (RAY / 100) << 128);
    }

    function _borrowCaps(IUniPoolCapacityModelCurve m, ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
        returns (Caps memory caps_)
    {
        try m.curveBorrowCapacities(ctx) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), UniPoolCapacityModelCurve.UniPoolCapacityModelCurveDomain.selector);
        }
    }

    function _orderCaps(IUniPoolCapacityModelCurve m, ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
        returns (Caps memory caps_)
    {
        try m.curveOrderCapacities(ctx) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), UniPoolCapacityModelCurve.UniPoolCapacityModelCurveDomain.selector);
        }
    }

    function _galleryBorrow(uint256 index, Tally memory tally) internal view {
        ICapacityModel.BorrowCapacityContext memory ctx;
        try this.priceableBorrow(_shape(index)) returns (ICapacityModel.BorrowCapacityContext memory built) {
            ctx = built;
        } catch {
            return;
        }
        ++tally.built;
        Caps memory searched = _borrowCaps(IUniPoolCapacityModelCurve(address(model)), ctx);
        Caps memory bisected = _borrowCaps(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        Caps memory exact = _exactBorrowCaps(ctx);
        if (ctx.curve.gamma <= MAX_GAMMA_SMALL && exact.ok && _borrowPriceable(ctx)) {
            assertTrue(searched.ok, "up to the knee the search never fails closed on a priceable leg off the peg");
        }
        if (searched.ok) {
            ++tally.searched;
            assertTrue(bisected.ok, "the bisection ends wherever the secant steps end");
        }
        if (!bisected.ok) return;
        ++tally.bisected;
        if (!exact.ok) return;
        assertLe(bisected.tickCap, exact.tickCap, "the bisection never prices more tick capacity than the exact depth");
        assertLe(bisected.rangeCap, exact.rangeCap, "the bisection never prices more range capacity than it");
        ++tally.underTheExactDepth;
    }

    function _galleryOrder(uint256 index, Tally memory tally) internal view {
        ICapacityModel.OrderCapacityContext memory ctx;
        try this.priceableOrder(_shape(index)) returns (ICapacityModel.OrderCapacityContext memory built) {
            ctx = built;
        } catch {
            return;
        }
        ++tally.built;
        Caps memory searched = _orderCaps(IUniPoolCapacityModelCurve(address(model)), ctx);
        Caps memory bisected = _orderCaps(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        Caps memory exact = _exactOrderCaps(ctx);
        if (ctx.curve.gamma <= MAX_GAMMA_SMALL && exact.ok && _orderPriceable(ctx)) {
            assertTrue(searched.ok, "up to the knee the search never fails closed on a priceable leg off the peg");
        }
        if (searched.ok) {
            ++tally.searched;
            assertTrue(bisected.ok, "the bisection ends wherever the secant steps end");
        }
        if (!bisected.ok) return;
        ++tally.bisected;
        if (!exact.ok) return;
        assertLe(bisected.tickCap, exact.tickCap, "the bisection never prices more tick capacity than the exact depth");
        assertLe(bisected.rangeCap, exact.rangeCap, "the bisection never prices more range capacity than it");
        ++tally.underTheExactDepth;
    }

    function _exactBorrowCaps(ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
        returns (Caps memory caps_)
    {
        try this.referenceBorrowCaps(ctx) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch { }
    }

    function _exactOrderCaps(ICapacityModel.OrderCapacityContext memory ctx) internal view returns (Caps memory caps_) {
        try this.referenceOrderCaps(ctx) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch { }
    }

    function _assertTheGalleryWasWalked(Tally memory tally) internal pure {
        assertEq(tally.built, GALLERY, "every corner builds a context");
        assertGe(tally.searched, GALLERY * 2 / 3, "the secant search prices every corner up to the knee");
        assertGe(tally.bisected, tally.searched, "the bisection prices at least every corner the search prices");
        assertEq(tally.underTheExactDepth, tally.bisected, "each bisected corner was held under the exact depth");
    }

    function test_bisectOnly_curveBorrowCapacities_cornerGallery_endsWhereTheSearchEndsUnderTheExactDepth()
        public
        view
    {
        Tally memory tally;
        for (uint256 index; index < GALLERY; ++index) {
            _galleryBorrow(index, tally);
        }
        _assertTheGalleryWasWalked(tally);
    }

    function test_bisectOnly_curveOrderCapacities_cornerGallery_endsWhereTheSearchEndsUnderTheExactDepth() public view {
        Tally memory tally;
        for (uint256 index; index < GALLERY; ++index) {
            _galleryOrder(index, tally);
        }
        _assertTheGalleryWasWalked(tally);
    }
}
