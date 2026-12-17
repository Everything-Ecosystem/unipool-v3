// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import {
    IWAD,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { UniPoolCapacityModelCurveFixture } from "./UniPoolCapacityModelCurveFixture.sol";

abstract contract UniPoolCapacityModelCurveWideFixture is UniPoolCapacityModelCurveFixture {
    using FixedPointMathLib for uint256;

    int256 internal constant PRODUCER_POSITION = 4e18;
    uint256 internal constant MIN_P = 1e7;
    uint256 internal constant MAX_P = 1e29;
    uint256 internal constant PRICEABLE_LN = 20e18;
    uint256 internal constant WIDE_TICK = 8e18;
    uint256 internal constant PEG_REACH = 512;

    struct Shape {
        bool isToken0;
        uint256 annSeed;
        uint256 gammaSeed;
        uint256 ratioSeed;
        uint256 scaleSeed;
        uint256 gridSeed;
        uint256 distanceSeed;
        uint256 shapeSeed;
    }

    function borrowWindow(ICapacityModel.BorrowCapacityContext memory ctx, int256 position)
        external
        pure
        returns (uint256 legs_)
    {
        legs_ = Forge.borrowWindowLegs(ctx, position);
    }

    function orderWindow(ICapacityModel.OrderCapacityContext memory ctx, int256 position)
        external
        pure
        returns (uint256 legs_)
    {
        legs_ = Forge.orderWindowLegs(ctx, position);
    }

    function borrowLegsOf(ICapacityModel.BorrowCapacityContext memory ctx)
        external
        pure
        returns (Forge.Leg[4] memory legs_)
    {
        legs_ = Forge.borrowLegs(ctx);
    }

    function orderLegsOf(ICapacityModel.OrderCapacityContext memory ctx)
        external
        pure
        returns (Forge.Leg[4] memory legs_)
    {
        legs_ = Forge.orderLegs(ctx);
    }

    function _logUniform(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        int256 lnLo = FixedPointMathLib.lnWad(SafeCastLib.toInt256(lo * WAD));
        int256 lnHi = FixedPointMathLib.lnWad(SafeCastLib.toInt256(hi * WAD));
        int256 lnV = lnLo + (lnHi - lnLo) * SafeCastLib.toInt256(seed % (WAD + 1)) / IWAD;
        v_ = FixedPointMathLib.clamp(SafeCastLib.toUint256(FixedPointMathLib.expWad(lnV)) / WAD, lo, hi);
    }

    function _grid(uint256 seed) internal pure returns (TickGrid grid_) {
        grid_ = _gridOf(seed % 6, 1 + (seed >> 8) % 255);
    }

    function _gridOf(uint256 tierIndex, uint256 rangeSize) internal pure returns (TickGrid grid_) {
        uint24[6] memory tiers = [uint24(17), 100, 1000, 10_000, 100_000, 1_000_000];
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(tiers[tierIndex % 6]), uint16(rangeSize));
    }

    function _curveParams(Shape memory z) internal pure returns (ICapacityModel.CurveSnapshot memory c_) {
        c_.ann = _logUniform(z.annSeed, MIN_A, MAX_A);
        c_.gamma = _logUniform(z.gammaSeed, MIN_GAMMA, (z.gammaSeed >> 128) % 4 == 0 ? MAX_GAMMA : MAX_GAMMA_SMALL);
        c_.priceScale = _logUniform(z.scaleSeed, 1e12, 1e24);
        c_.precision0 = 1;
        c_.precision1 = 1;
        c_.reserve0 = 1e24;
    }

    function _withRatio(ICapacityModel.CurveSnapshot memory c, uint256 ratio) internal pure returns (bool ok_) {
        c.reserve1 = SafeCastLib.toUint128(uint256(1e24).fullMulDiv(ratio, WAD).fullMulDiv(WAD, c.priceScale));
        (c.invariantD, ok_) =
            CryptoSwapMath._tryGetD(c.ann, c.gamma, 1e24, uint256(c.reserve1).fullMulDiv(c.priceScale, WAD));
    }

    function _wideCurve(Shape memory z) internal pure returns (ICapacityModel.CurveSnapshot memory c_, bool ok_) {
        c_ = _curveParams(z);
        ok_ = _withRatio(c_, _logUniform(z.ratioSeed, 1e15, 1e21));
    }

    function _solvableCurve(Shape memory z, uint256 decimalsSeed)
        internal
        pure
        returns (ICapacityModel.CurveSnapshot memory c_)
    {
        c_ = _curveParams(z);
        uint256 ratio = _logUniform(z.ratioSeed, 1e15, 1e21);
        if (_solvesAsQuoted(c_, ratio, decimalsSeed)) return c_;
        // a ratio the invariant does not solve moves toward balance, which always solves, to the last ratio it solves
        uint256 solved = WAD;
        for (uint256 i; i < 64 && (ratio > solved ? ratio - solved : solved - ratio) * 1e9 > solved; ++i) {
            uint256 mid = FixedPointMathLib.sqrt(solved * ratio);
            if (_solvesAsQuoted(c_, mid, decimalsSeed)) solved = mid;
            else ratio = mid;
        }
        assertTrue(_solvesAsQuoted(c_, solved, decimalsSeed), "a balanced curve always solves");
    }

    function _solvesAsQuoted(ICapacityModel.CurveSnapshot memory c, uint256 ratio, uint256 decimalsSeed)
        internal
        pure
        returns (bool ok_)
    {
        if (!_withRatio(c, ratio)) return false;
        // the model solves the reserves the decimals leave, whose raw rounding can step past the domain's edge
        ICapacityModel.CurveSnapshot memory quoted = abi.decode(abi.encode(c), (ICapacityModel.CurveSnapshot));
        _decimals(quoted, decimalsSeed);
        (, ok_) = CryptoSwapMath._tryGetD(
            quoted.ann,
            quoted.gamma,
            uint256(quoted.reserve0) * quoted.precision0,
            (uint256(quoted.reserve1) * quoted.precision1).fullMulDiv(quoted.priceScale, WAD)
        );
    }

    function _spot(ICapacityModel.CurveSnapshot memory c) internal pure returns (uint256 spot_) {
        uint256 x1 = uint256(c.reserve1).fullMulDiv(c.priceScale, WAD);
        spot_ = CryptoSwapMath._getP(c.ann, c.gamma, 1e24, x1, c.invariantD).fullMulDiv(c.priceScale, WAD);
    }

    function _distance(uint256 seed, int256 room, TickGrid grid, bool priceable)
        internal
        pure
        returns (int256 distance_)
    {
        uint256 most = SafeCastLib.toUint256(room);
        if (priceable) most = FixedPointMathLib.clamp(PRICEABLE_LN / TickMath._lnBase(grid), 1, most);
        distance_ = SafeCastLib.toInt256(_logUniform(seed, 1, most));
    }

    function _wideBorrowCtx(Shape memory z, bool priceable)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx_, bool ok_)
    {
        (ctx_.curve, ok_) = _wideCurve(z);
        if (!ok_) return (ctx_, false);
        ctx_.isToken0 = z.isToken0;
        ctx_.grid = _grid(z.gridSeed);
        ctx_.maxBorrowPerTickBps = 20_000;
        ctx_.maxBorrowPerTickRangeBps = 5250;
        ctx_.interestMultiplier = RAY + (z.shapeSeed >> 128) % (RAY / 10);
        uint256 spot = _spot(ctx_.curve);
        if (spot == 0) return (ctx_, false);
        uint256 loanPrice = z.isToken0 ? WAD.fullMulDiv(WAD, spot) : spot;
        int24 maxTick = TickMath._maxTick(ctx_.grid);
        if (loanPrice <= TickMath._calcPriceAtTick(TickMath._minTick(ctx_.grid), ctx_.grid) * 2) return (ctx_, false);
        ctx_.currentTick = Ticks._calcTickAtPrice(loanPrice, ctx_.interestMultiplier, RAY, false, ctx_.grid);
        if (ctx_.currentTick + 3 >= maxTick) return (ctx_, false);
        ctx_.tick = SafeCastLib.toInt24(
            ctx_.currentTick + 1
                + _distance(z.distanceSeed, int256(maxTick) - ctx_.currentTick - 2, ctx_.grid, priceable)
        );
        if (ctx_.tick + 1 >= maxTick) return (ctx_, false);
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(ctx_.tick, ctx_.grid);
        if (ctx_.currentTick + 1 > ctx_.rangeLower) ctx_.rangeLower = ctx_.currentTick + 1;
        _decimals(ctx_.curve, z.shapeSeed);
        ok_ = true;
    }

    function _wideOrderCtx(Shape memory z, bool priceable)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx_, bool ok_)
    {
        (ctx_.curve, ok_) = _wideCurve(z);
        if (!ok_) return (ctx_, false);
        ctx_.grid = _grid(z.gridSeed);
        ctx_.inputIsToken0 = z.isToken0;
        ctx_.maxLentOrderPerTickBps = 20_000;
        ctx_.maxLentOrderPerTickRangeBps = 5250;
        uint256 spot = _spot(ctx_.curve);
        int24 minTick = TickMath._minTick(ctx_.grid);
        int24 maxTick = TickMath._maxTick(ctx_.grid);
        if (spot <= TickMath._calcPriceAtTick(minTick, ctx_.grid) * 2) return (ctx_, false);
        if (spot >= TickMath._calcPriceAtTick(maxTick, ctx_.grid) / 2) return (ctx_, false);
        int24 spotTick = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, ctx_.grid);
        if (z.isToken0) {
            if (spotTick - 2 <= minTick) return (ctx_, false);
            ctx_.tick = SafeCastLib.toInt24(
                spotTick - 1 - _distance(z.distanceSeed, int256(spotTick) - 2 - minTick, ctx_.grid, priceable)
            );
        } else {
            if (spotTick + 3 >= maxTick) return (ctx_, false);
            ctx_.tick = SafeCastLib.toInt24(
                spotTick + 1 + _distance(z.distanceSeed, int256(maxTick) - spotTick - 3, ctx_.grid, priceable)
            );
        }
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(ctx_.tick, ctx_.grid);
        if (z.shapeSeed % 2 == 0) ctx_.curve.invariantD = 0;
        _decimals(ctx_.curve, z.shapeSeed >> 16);
        ok_ = true;
    }

    function _priceableBorrowCtx(Shape memory z)
        internal
        view
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_.curve = _solvableCurve(z, z.shapeSeed);
        ctx_.isToken0 = z.isToken0;
        ctx_.maxBorrowPerTickBps = 20_000;
        ctx_.maxBorrowPerTickRangeBps = 5250;
        ctx_.interestMultiplier = RAY + (z.shapeSeed >> 128) % (RAY / 10);
        _holdLoanPrice(ctx_, z.gridSeed);
        uint256 room = SafeCastLib.toUint256(int256(TickMath._maxTick(ctx_.grid)) - ctx_.currentTick - 3);
        uint256 most = _borrowReach(ctx_, FixedPointMathLib.clamp(PRICEABLE_LN / TickMath._lnBase(ctx_.grid), 1, room));
        _settleBorrow(ctx_, _logUniform(z.distanceSeed, 1, most), most);
        _decimals(ctx_.curve, z.shapeSeed);
    }

    function _settleBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 distance, uint256 most)
        internal
        view
    {
        for (uint256 step; step <= PEG_REACH; ++step) {
            if (distance + step <= most) {
                _placeBorrow(ctx, distance + step);
                if (_borrowPriceable(ctx)) return;
            }
            if (step != 0 && distance > step) {
                _placeBorrow(ctx, distance - step);
                if (_borrowPriceable(ctx)) return;
            }
        }
        revert("no priceable tick within the peg's reach of the loan");
    }

    function _holdLoanPrice(ICapacityModel.BorrowCapacityContext memory ctx, uint256 gridSeed) internal view {
        uint256 spot = _spot(ctx.curve);
        uint256 loanPrice = ctx.isToken0 ? WAD.fullMulDiv(WAD, spot) : spot;
        // the seed's tier with its range size halved until a range prices, then the next tiers
        for (uint256 k; k < 6; ++k) {
            for (uint256 size = 1 + (gridSeed >> 8) % 255; size != 0; size /= 2) {
                ctx.grid = _gridOf(gridSeed % 6 + k, size);
                if (loanPrice <= TickMath._calcPriceAtTick(TickMath._minTick(ctx.grid), ctx.grid) * 2) continue;
                ctx.currentTick = Ticks._calcTickAtPrice(loanPrice, ctx.interestMultiplier, RAY, false, ctx.grid);
                if (ctx.currentTick + 3 >= TickMath._maxTick(ctx.grid)) continue;
                _placeBorrow(ctx, 1);
                if (_inDomain(_borrowLegsOrNone(ctx))) return;
            }
        }
        revert("no tick grid prices a range past the loan");
    }

    function _placeBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 distance) internal pure {
        ctx.tick = SafeCastLib.toInt24(int256(ctx.currentTick) + 1 + SafeCastLib.toInt256(distance));
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(ctx.tick, ctx.grid);
        if (ctx.currentTick + 1 > ctx.rangeLower) ctx.rangeLower = ctx.currentTick + 1;
    }

    function _borrowReach(ICapacityModel.BorrowCapacityContext memory ctx, uint256 most)
        internal
        view
        returns (uint256 reach_)
    {
        _placeBorrow(ctx, most);
        if (_inDomain(_borrowLegsOrNone(ctx))) return most;
        uint256 hi = most;
        reach_ = 1;
        while (hi - reach_ > 1) {
            uint256 mid = (reach_ + hi) / 2;
            _placeBorrow(ctx, mid);
            if (_inDomain(_borrowLegsOrNone(ctx))) reach_ = mid;
            else hi = mid;
        }
    }

    function _borrowLegsOrNone(ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
        returns (Forge.Leg[4] memory legs_)
    {
        try this.borrowLegsOf(ctx) returns (Forge.Leg[4] memory l) {
            legs_ = l;
        } catch { }
    }

    function _borrowPriceable(ICapacityModel.BorrowCapacityContext memory ctx) internal view returns (bool ok_) {
        ok_ = _priceable(_borrowLegsOrNone(ctx), ctx.rangeLower < ctx.rangeUpper, !ctx.isToken0);
    }

    function _priceableOrderCtx(Shape memory z)
        internal
        view
        returns (ICapacityModel.OrderCapacityContext memory ctx_)
    {
        ctx_.curve = _solvableCurve(z, z.shapeSeed >> 16);
        ctx_.inputIsToken0 = z.isToken0;
        ctx_.maxLentOrderPerTickBps = 20_000;
        ctx_.maxLentOrderPerTickRangeBps = 5250;
        (int24 spotTick, uint256 room) = _holdSpot(ctx_, z.gridSeed);
        uint256 most =
            _orderReach(ctx_, spotTick, FixedPointMathLib.clamp(PRICEABLE_LN / TickMath._lnBase(ctx_.grid), 1, room));
        _settleOrder(ctx_, spotTick, _logUniform(z.distanceSeed, 1, most), most);
        if (z.shapeSeed % 2 == 0) ctx_.curve.invariantD = 0;
        _decimals(ctx_.curve, z.shapeSeed >> 16);
    }

    function _settleOrder(
        ICapacityModel.OrderCapacityContext memory ctx,
        int24 spotTick,
        uint256 distance,
        uint256 most
    ) internal view {
        for (uint256 step; step <= PEG_REACH; ++step) {
            if (distance + step <= most) {
                _placeOrder(ctx, spotTick, distance + step);
                if (_orderPriceable(ctx)) return;
            }
            if (step != 0 && distance > step) {
                _placeOrder(ctx, spotTick, distance - step);
                if (_orderPriceable(ctx)) return;
            }
        }
        revert("no priceable tick within the peg's reach of the order");
    }

    function _orderShaped(ICapacityModel.OrderCapacityContext memory ctx) internal view returns (bool shaped_) {
        shaped_ = _inDomain(_orderLegsOrNone(ctx))
            && TickMath._calcPriceAtTick(ctx.tick, ctx.grid) * TickMath._lnBase(ctx.grid) >= WIDE_TICK;
    }

    function _holdSpot(ICapacityModel.OrderCapacityContext memory ctx, uint256 gridSeed)
        internal
        view
        returns (int24 spotTick_, uint256 room_)
    {
        uint256 spot = _spot(ctx.curve);
        // the seed's tier with its range size halved until a range prices, then the next tiers
        for (uint256 k; k < 6; ++k) {
            for (uint256 size = 1 + (gridSeed >> 8) % 255; size != 0; size /= 2) {
                ctx.grid = _gridOf(gridSeed % 6 + k, size);
                (spotTick_, room_) = _spotRoom(ctx, spot);
                if (room_ == 0) continue;
                _placeOrder(ctx, spotTick_, 1);
                if (_orderShaped(ctx)) return (spotTick_, room_);
            }
        }
        revert("no tick grid prices a range past the spot");
    }

    function _spotRoom(ICapacityModel.OrderCapacityContext memory ctx, uint256 spot)
        internal
        pure
        returns (int24 spotTick_, uint256 room_)
    {
        int24 minTick = TickMath._minTick(ctx.grid);
        int24 maxTick = TickMath._maxTick(ctx.grid);
        if (spot <= TickMath._calcPriceAtTick(minTick, ctx.grid) * 2) return (0, 0);
        if (spot >= TickMath._calcPriceAtTick(maxTick, ctx.grid) / 2) return (0, 0);
        spotTick_ = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, ctx.grid);
        int256 room = ctx.inputIsToken0 ? int256(spotTick_) - 2 - minTick : int256(maxTick) - spotTick_ - 3;
        if (room > 0) room_ = SafeCastLib.toUint256(room);
    }

    function _placeOrder(ICapacityModel.OrderCapacityContext memory ctx, int24 spotTick, uint256 distance)
        internal
        pure
    {
        int256 d = SafeCastLib.toInt256(distance);
        ctx.tick = SafeCastLib.toInt24(ctx.inputIsToken0 ? int256(spotTick) - 1 - d : int256(spotTick) + 1 + d);
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(ctx.tick, ctx.grid);
    }

    function _orderReach(ICapacityModel.OrderCapacityContext memory ctx, int24 spotTick, uint256 most)
        internal
        view
        returns (uint256 reach_)
    {
        _placeOrder(ctx, spotTick, most);
        if (_orderShaped(ctx)) return most;
        uint256 hi = most;
        reach_ = 1;
        while (hi - reach_ > 1) {
            uint256 mid = (reach_ + hi) / 2;
            _placeOrder(ctx, spotTick, mid);
            if (_orderShaped(ctx)) reach_ = mid;
            else hi = mid;
        }
    }

    function _orderLegsOrNone(ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
        returns (Forge.Leg[4] memory legs_)
    {
        try this.orderLegsOf(ctx) returns (Forge.Leg[4] memory l) {
            legs_ = l;
        } catch { }
    }

    function _orderPriceable(ICapacityModel.OrderCapacityContext memory ctx) internal view returns (bool ok_) {
        ok_ = _priceable(_orderLegsOrNone(ctx), ctx.rangeLower < ctx.rangeUpper, true);
    }

    function _inDomain(Forge.Leg[4] memory legs) internal pure returns (bool in_) {
        in_ = legs[0].used;
        for (uint256 leg; leg < 4 && in_; ++leg) {
            if (legs[leg].used) in_ = legs[leg].pStar >= MIN_P && legs[leg].pStar <= MAX_P;
        }
    }

    function _decimals(ICapacityModel.CurveSnapshot memory c, uint256 seed) internal pure {
        uint256[3] memory exponents = [uint256(0), 10, 12];
        uint256 precision = 10 ** exponents[seed % 3];
        if ((seed >> 8) & 1 == 0) {
            c.precision0 = precision;
            c.reserve0 = uint128(c.reserve0 / precision);
        } else {
            c.precision1 = precision;
            c.reserve1 = uint128(c.reserve1 / precision);
        }
        if (precision != 1) c.invariantD = 0;
    }

    function _referenceBorrow(ICapacityModel.BorrowCapacityContext memory ctx, int256 position)
        internal
        view
        returns (uint256 legs_)
    {
        try this.borrowWindow(ctx, position) returns (uint256 l) {
            legs_ = l;
        } catch { }
    }

    function _referenceOrder(ICapacityModel.OrderCapacityContext memory ctx, int256 position)
        internal
        view
        returns (uint256 legs_)
    {
        try this.orderWindow(ctx, position) returns (uint256 l) {
            legs_ = l;
        } catch { }
    }

    function _ordered(uint256 lower, uint256 upper, bool ascending) internal pure returns (bool ordered_) {
        (uint256 a, uint256 b) = ascending ? (lower, upper) : (upper, lower);
        ordered_ = b > a && (b - a) * 1e6 > 4 * b;
    }

    function _priceable(Forge.Leg[4] memory legs, bool hasRange, bool ascending)
        internal
        pure
        returns (bool priceable_)
    {
        for (uint256 leg; leg < 4; ++leg) {
            if (!legs[leg].used) continue;
            uint256 pStar = legs[leg].pStar;
            uint256 diff = pStar > WAD ? pStar - WAD : WAD - pStar;
            if (pStar < MIN_P || pStar > MAX_P || diff * 1e6 <= pStar) return false;
        }
        uint256 rangeLow = legs[2].used ? legs[2].pStar : legs[0].pStar;
        uint256 rangeHigh = legs[3].used ? legs[3].pStar : legs[1].pStar;
        priceable_ = _ordered(legs[0].pStar, legs[1].pStar, ascending)
            && (!hasRange || _ordered(rangeLow, rangeHigh, ascending));
    }
}
