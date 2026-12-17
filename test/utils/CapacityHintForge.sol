// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { A_MULTIPLIER } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";

library CapacityHintForge {
    using FixedPointMathLib for uint256;

    uint256 internal constant WINDOW_DEN = 1e9;
    uint256 internal constant TOLERANCE_DEN = 1e6;
    uint256 internal constant TARGET_SHIFT = 2;
    int256 internal constant OUTER_EDGE = -1e18;
    int256 internal constant CENTRE = 0;
    int256 internal constant INNER_EDGE = 1e18;
    uint256 internal constant K0_FLOOR = 1e6;

    struct Leg {
        uint256 pStar;
        bool inwardUp;
        bool used;
    }

    function lane(uint256 legs, uint256 leg) internal pure returns (uint256 k0_) {
        k0_ = uint64(legs >> (64 * leg));
    }

    function withLane(uint256 legs, uint256 leg, uint256 k0) internal pure returns (uint256 legs_) {
        legs_ = (legs & ~(uint256(type(uint64).max) << (64 * leg))) | (k0 << (64 * leg));
    }

    function borrowWindowLegs(ICapacityModel.BorrowCapacityContext memory ctx, int256 position)
        internal
        pure
        returns (uint256 legs_)
    {
        Leg[4] memory l = borrowLegs(ctx);
        uint256 d = ctx.curve.invariantD == 0 ? _solveD(ctx.curve) : ctx.curve.invariantD;
        legs_ = _place(ctx.curve, d, l, position);
    }

    function orderWindowLegs(ICapacityModel.OrderCapacityContext memory ctx, int256 position)
        internal
        pure
        returns (uint256 legs_)
    {
        legs_ = _place(ctx.curve, _solveD(ctx.curve), orderLegs(ctx), position);
    }

    function borrowLegs(ICapacityModel.BorrowCapacityContext memory ctx) internal pure returns (Leg[4] memory l_) {
        uint256 m = ctx.interestMultiplier;
        l_[0] = Leg({
            pStar: _borrowTarget(ctx, _up(Ticks._calcPriceAtTick(ctx.tick, m, RAY, true, ctx.grid))),
            inwardUp: !ctx.isToken0,
            used: true
        });
        l_[1] = Leg({
            pStar: _borrowTarget(ctx, _down(Ticks._calcPriceAtTick(ctx.tick + 1, m, RAY, false, ctx.grid))),
            inwardUp: ctx.isToken0,
            used: true
        });
        if (ctx.rangeLower < ctx.rangeUpper && ctx.rangeLower != ctx.tick) {
            l_[2] = Leg({
                pStar: _borrowTarget(ctx, _up(Ticks._calcPriceAtTick(ctx.rangeLower, m, RAY, true, ctx.grid))),
                inwardUp: !ctx.isToken0,
                used: true
            });
        }
        if (ctx.rangeLower < ctx.rangeUpper && ctx.rangeUpper != ctx.tick + 1) {
            l_[3] = Leg({
                pStar: _borrowTarget(ctx, _down(Ticks._calcPriceAtTick(ctx.rangeUpper, m, RAY, false, ctx.grid))),
                inwardUp: ctx.isToken0,
                used: true
            });
        }
    }

    function orderLegs(ICapacityModel.OrderCapacityContext memory ctx) internal pure returns (Leg[4] memory l_) {
        uint256 scale = ctx.curve.priceScale;
        l_[0] = Leg({
            pStar: _up(TickMath._calcPriceAtTick(ctx.tick, ctx.grid)).fullMulDiv(WAD, scale), inwardUp: true, used: true
        });
        l_[1] = Leg({
            pStar: _down(TickMath._calcPriceAtTick(ctx.tick + 1, ctx.grid)).fullMulDiv(WAD, scale),
            inwardUp: false,
            used: true
        });
        if (ctx.rangeLower < ctx.rangeUpper && ctx.rangeLower != ctx.tick) {
            l_[2] = Leg({
                pStar: _up(TickMath._calcPriceAtTick(ctx.rangeLower, ctx.grid)).fullMulDiv(WAD, scale),
                inwardUp: true,
                used: true
            });
        }
        if (ctx.rangeLower < ctx.rangeUpper && ctx.rangeUpper != ctx.tick + 1) {
            l_[3] = Leg({
                pStar: _down(TickMath._calcPriceAtTick(ctx.rangeUpper, ctx.grid)).fullMulDiv(WAD, scale),
                inwardUp: false,
                used: true
            });
        }
    }

    function _place(ICapacityModel.CurveSnapshot memory c, uint256 d, Leg[4] memory l, int256 position)
        private
        pure
        returns (uint256 legs_)
    {
        for (uint256 leg; leg < 4; ++leg) {
            if (!l[leg].used || _atPeg(l[leg].pStar)) continue;
            uint256 w = l[leg].pStar / WINDOW_DEN;
            uint256 off = w.mulDiv(FixedPointMathLib.abs(position), WAD);
            bool up = (position >= 0) == l[leg].inwardUp;
            uint256 p = up ? l[leg].pStar + off : l[leg].pStar - off;
            legs_ = withLane(legs_, leg, k0At(c, d, p, l[leg].pStar < WAD));
        }
    }

    function k0At(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 p, bool lowerX0)
        internal
        pure
        returns (uint256 k0_)
    {
        uint256 lo = K0_FLOOR - 1;
        uint256 hi = WAD;
        for (uint256 i; i < 72; ++i) {
            uint256 mid = (lo + hi) / 2;
            if (_needsLarger(c, d, mid, p, lowerX0)) lo = mid;
            else hi = mid;
        }
        k0_ = (lo + hi) / 2;
    }

    function _needsLarger(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 k0, uint256 p, bool lowerX0)
        private
        pure
        returns (bool larger_)
    {
        (uint256 x0, uint256 x1) = _point(c, d, k0, lowerX0);
        larger_ = x0 == 0 || x1 == 0 || (CryptoSwapMath._getP(c.ann, c.gamma, x0, x1, d) < p) == lowerX0;
    }

    function _point(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 k0, bool lowerX0)
        private
        pure
        returns (uint256 x0_, uint256 x1_)
    {
        uint256 g1k0 = c.gamma + WAD - k0;
        uint256 excess = (WAD - k0).fullMulDiv(g1k0, c.gamma).fullMulDiv(g1k0, c.gamma);
        uint256 sigma = WAD + excess.fullMulDiv(A_MULTIPLIER * WAD, c.ann * k0);
        uint256 root = FixedPointMathLib.sqrtWad(sigma.fullMulDiv(sigma, WAD) - k0);
        uint256 high = (d / 2).fullMulDiv(sigma + root, WAD);
        uint256 low = k0.fullMulDiv(d, WAD).fullMulDiv(d, 4 * high);
        (x0_, x1_) = lowerX0 ? (low, high) : (high, low);
    }

    function _solveD(ICapacityModel.CurveSnapshot memory c) private pure returns (uint256 d_) {
        uint256 x0 = uint256(c.reserve0) * c.precision0;
        uint256 x1 = (uint256(c.reserve1) * c.precision1).fullMulDiv(c.priceScale, WAD);
        (d_,) = CryptoSwapMath._tryGetDSeeded(c.ann, c.gamma, x0, x1, c.invariantD);
    }

    function _borrowTarget(ICapacityModel.BorrowCapacityContext memory ctx, uint256 priceLoan)
        private
        pure
        returns (uint256 target_)
    {
        target_ = ctx.isToken0
            ? WAD.fullMulDiv(WAD, priceLoan.fullMulDiv(ctx.curve.priceScale, WAD))
            : priceLoan.fullMulDiv(WAD, ctx.curve.priceScale);
    }

    function _atPeg(uint256 pStar) private pure returns (bool atPeg_) {
        uint256 diff = pStar > WAD ? pStar - WAD : WAD - pStar;
        atPeg_ = diff * TOLERANCE_DEN <= pStar;
    }

    function _up(uint256 price) private pure returns (uint256 shifted_) {
        shifted_ = price + price.mulDivUp(TARGET_SHIFT, TOLERANCE_DEN);
    }

    function _down(uint256 price) private pure returns (uint256 shifted_) {
        shifted_ = price - price.mulDivUp(TARGET_SHIFT, TOLERANCE_DEN);
    }

    function forgedBorrowLegs(
        IUniPoolCapacityModelCurve model,
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 legs
    ) internal view returns (uint256 forged_) {
        forged_ = _forge(model, false, abi.encode(ctx), legs);
    }

    function forgedOrderLegs(
        IUniPoolCapacityModelCurve model,
        ICapacityModel.OrderCapacityContext memory ctx,
        uint256 legs
    ) internal view returns (uint256 forged_) {
        forged_ = _forge(model, true, abi.encode(ctx), legs);
    }

    function certifies(IUniPoolCapacityModelCurve model, bool isOrder, bytes memory ctx, uint256 legs)
        internal
        view
        returns (bool ok_, uint256 sum_)
    {
        if (isOrder) {
            try model.curveOrderCapacitiesHinted(abi.decode(ctx, (ICapacityModel.OrderCapacityContext)), legs) returns (
                uint256 t, uint256 r
            ) {
                (ok_, sum_) = (true, t + r);
            } catch { }
        } else {
            try model.curveBorrowCapacitiesHinted(
                abi.decode(ctx, (ICapacityModel.BorrowCapacityContext)), legs
            ) returns (
                uint256 t, uint256 r
            ) {
                (ok_, sum_) = (true, t + r);
            } catch { }
        }
    }

    function _forge(IUniPoolCapacityModelCurve model, bool isOrder, bytes memory ctx, uint256 legs)
        private
        view
        returns (uint256 forged_)
    {
        forged_ = legs;
        (bool ok,) = certifies(model, isOrder, ctx, legs);
        if (!ok) return legs;
        for (uint256 leg; leg < 4; ++leg) {
            if (lane(legs, leg) == 0) continue;
            uint256 kUp = _edge(model, isOrder, ctx, forged_, leg, true);
            uint256 kDown = _edge(model, isOrder, ctx, forged_, leg, false);
            (, uint256 sUp) = certifies(model, isOrder, ctx, withLane(forged_, leg, kUp));
            (, uint256 sDown) = certifies(model, isOrder, ctx, withLane(forged_, leg, kDown));
            forged_ = withLane(forged_, leg, sUp >= sDown ? kUp : kDown);
        }
    }

    function _edge(IUniPoolCapacityModelCurve model, bool isOrder, bytes memory ctx, uint256 legs, uint256 leg, bool up)
        private
        view
        returns (uint256 k_)
    {
        uint256 lo;
        uint256 hi = 1;
        while (hi < (1 << 62) && _acceptsAt(model, isOrder, ctx, legs, leg, _moved(legs, leg, up, hi))) {
            lo = hi;
            hi <<= 1;
        }
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_acceptsAt(model, isOrder, ctx, legs, leg, _moved(legs, leg, up, mid))) lo = mid;
            else hi = mid;
        }
        k_ = _moved(legs, leg, up, lo);
    }

    function _acceptsAt(
        IUniPoolCapacityModelCurve model,
        bool isOrder,
        bytes memory ctx,
        uint256 legs,
        uint256 leg,
        uint256 k
    ) private view returns (bool ok_) {
        if (k == 0) return false;
        (ok_,) = certifies(model, isOrder, ctx, withLane(legs, leg, k));
    }

    function _moved(uint256 legs, uint256 leg, bool up, uint256 off) private pure returns (uint256 k_) {
        uint256 k0 = lane(legs, leg);
        k_ = up ? k0 + off : (k0 > off ? k0 - off : 0);
        if (k_ >= (1 << 63)) k_ = 0;
    }
}
