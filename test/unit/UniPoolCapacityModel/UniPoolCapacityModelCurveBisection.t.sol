// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { MAX_A, MAX_GAMMA_SMALL, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import {
    UniPoolCapacityModelCurveBisectOnly,
    deployUniPoolCapacityModelCurveBisectOnly
} from "../../harness/UniPoolCapacityModelCurveBisectOnly.t.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { UniPoolCapacityModelCurveWideFixture } from "./UniPoolCapacityModelCurveWideFixture.sol";

contract UniPoolCapacityModelCurveBisectionTest is UniPoolCapacityModelCurveWideFixture {
    using FixedPointMathLib for uint256;

    UniPoolCapacityModelCurveBisectOnly internal bisectOnly = deployUniPoolCapacityModelCurveBisectOnly();

    struct Caps {
        bool ok;
        uint256 tickCap;
        uint256 rangeCap;
    }

    function referenceBorrowCaps(ICapacityModel.BorrowCapacityContext memory ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        uint256 d = ctx.curve.invariantD == 0 ? _dOf(ctx.curve) : ctx.curve.invariantD;
        tickCap_ = _referenceBorrowDepth(ctx, d, ctx.tick, ctx.tick + 1).mulDiv(ctx.maxBorrowPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            rangeCap_ =
                _referenceBorrowDepth(ctx, d, ctx.rangeLower, ctx.rangeUpper).mulDiv(ctx.maxBorrowPerTickRangeBps, BPS);
        }
    }

    function referenceOrderCaps(ICapacityModel.OrderCapacityContext memory ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        uint256 d = _dOf(ctx.curve);
        tickCap_ = _referenceOrderDepth(ctx, d, ctx.tick, ctx.tick + 1).mulDiv(ctx.maxLentOrderPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            rangeCap_ = _referenceOrderDepth(ctx, d, ctx.rangeLower, ctx.rangeUpper)
                .mulDiv(ctx.maxLentOrderPerTickRangeBps, BPS);
        }
    }

    function _dOf(ICapacityModel.CurveSnapshot memory c) internal pure returns (uint256 d_) {
        uint256 x0 = uint256(c.reserve0) * c.precision0;
        uint256 x1 = (uint256(c.reserve1) * c.precision1).fullMulDiv(c.priceScale, WAD);
        (d_,) = CryptoSwapMath._tryGetDSeeded(c.ann, c.gamma, x0, x1, c.invariantD);
    }

    function _referenceBalanceAt(ICapacityModel.CurveSnapshot memory c, uint256 d, uint256 pStar, bool coin0)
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

    function _referenceBorrowDepth(ICapacityModel.BorrowCapacityContext memory ctx, uint256 d, int24 lo, int24 hi)
        internal
        pure
        returns (uint256 depth_)
    {
        uint256 a = _referenceBalanceAt(ctx.curve, d, _borrowEdgeTarget(ctx, lo, true), ctx.isToken0);
        uint256 b = _referenceBalanceAt(ctx.curve, d, _borrowEdgeTarget(ctx, hi, false), ctx.isToken0);
        if (a <= b) return 0;
        depth_ = ctx.isToken0
            ? (a - b) / ctx.curve.precision0
            : (a - b).fullMulDiv(WAD, ctx.curve.priceScale * ctx.curve.precision1);
    }

    function _referenceOrderDepth(ICapacityModel.OrderCapacityContext memory ctx, uint256 d, int24 lo, int24 hi)
        internal
        pure
        returns (uint256 depth_)
    {
        uint256 scale = ctx.curve.priceScale;
        uint256 a = _referenceBalanceAt(
            ctx.curve, d, TickMath._calcPriceAtTick(lo, ctx.grid).fullMulDiv(WAD, scale), ctx.inputIsToken0
        );
        uint256 b = _referenceBalanceAt(
            ctx.curve, d, TickMath._calcPriceAtTick(hi, ctx.grid).fullMulDiv(WAD, scale), ctx.inputIsToken0
        );
        if (ctx.inputIsToken0) {
            if (b <= a) return 0;
            depth_ = (b - a) / ctx.curve.precision0;
        } else {
            if (a <= b) return 0;
            depth_ = (a - b).fullMulDiv(WAD, scale * ctx.curve.precision1);
        }
    }

    function _borrowEdgeTarget(ICapacityModel.BorrowCapacityContext memory ctx, int24 tick, bool roundUp)
        internal
        pure
        returns (uint256 target_)
    {
        target_ = _borrowTarget(ctx, Ticks._calcPriceAtTick(tick, ctx.interestMultiplier, RAY, roundUp, ctx.grid));
    }

    function _borrowTarget(ICapacityModel.BorrowCapacityContext memory ctx, uint256 priceLoan)
        internal
        pure
        returns (uint256 target_)
    {
        target_ = ctx.isToken0
            ? WAD.fullMulDiv(WAD, priceLoan.fullMulDiv(ctx.curve.priceScale, WAD))
            : priceLoan.fullMulDiv(WAD, ctx.curve.priceScale);
    }

    function _borrowCaps(IUniPoolCapacityModelCurve m, ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
        returns (Caps memory caps_)
    {
        try m.curveBorrowCapacities(ctx) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch { }
    }

    function _borrowHinted(IUniPoolCapacityModelCurve m, ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (Caps memory caps_)
    {
        try m.curveBorrowCapacitiesHinted(ctx, legs) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch { }
    }

    function _orderCaps(IUniPoolCapacityModelCurve m, ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
        returns (Caps memory caps_)
    {
        try m.curveOrderCapacities(ctx) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch { }
    }

    function _orderHinted(IUniPoolCapacityModelCurve m, ICapacityModel.OrderCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (Caps memory caps_)
    {
        try m.curveOrderCapacitiesHinted(ctx, legs) returns (uint256 t, uint256 r) {
            caps_ = Caps({ ok: true, tickCap: t, rangeCap: r });
        } catch { }
    }

    function _assertUnderTheBisection(Caps memory hinted, Caps memory bisected) internal pure {
        if (!hinted.ok) return;
        if (!bisected.ok) {
            assertEq(hinted.tickCap + hinted.rangeCap, 0, "a hint certifies capacity where the bisection fails closed");
            return;
        }
        assertLe(
            hinted.tickCap, bisected.tickCap, "a certified hint never prices more tick capacity than the bisection"
        );
        assertLe(hinted.rangeCap, bisected.rangeCap, "a certified hint never prices more range capacity than it");
    }

    function _assertProducerExact(IUniPoolCapacityModelCurve m, ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
    {
        uint256 legs;
        try m.curveBorrowHints(ctx) returns (uint256 l) {
            legs = l;
        } catch {
            return;
        }
        Caps memory certified = _borrowHinted(m, ctx, legs);
        if (legs == 0 || !certified.ok) return;
        Caps memory recorded = _borrowHinted(m, ctx, 0);
        assertEq(certified.tickCap, recorded.tickCap, "the producer records the very points it prices (tick)");
        assertEq(certified.rangeCap, recorded.rangeCap, "the producer records the very points it prices (range)");
    }

    function _assertOrderProducerExact(IUniPoolCapacityModelCurve m, ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
    {
        uint256 legs;
        try m.curveOrderHints(ctx) returns (uint256 l) {
            legs = l;
        } catch {
            return;
        }
        Caps memory certified = _orderHinted(m, ctx, legs);
        if (legs == 0 || !certified.ok) return;
        Caps memory recorded = _orderHinted(m, ctx, 0);
        assertEq(certified.tickCap, recorded.tickCap, "the producer records the very points it prices (tick)");
        assertEq(certified.rangeCap, recorded.rangeCap, "the producer records the very points it prices (range)");
    }

    function _borrowHintsUnderTheBisection(ICapacityModel.BorrowCapacityContext memory ctx, Caps memory bisected)
        internal
        view
    {
        IUniPoolCapacityModelCurve searching = IUniPoolCapacityModelCurve(address(model));
        IUniPoolCapacityModelCurve bisecting = IUniPoolCapacityModelCurve(address(bisectOnly));
        try searching.curveBorrowHints(ctx) returns (uint256 produced) {
            if (produced != 0) {
                _assertUnderTheBisection(_borrowHinted(searching, ctx, produced), bisected);
                uint256 forged = Forge.forgedBorrowLegs(searching, ctx, produced);
                _assertUnderTheBisection(_borrowHinted(searching, ctx, forged), bisected);
            }
        } catch { }
        uint256 referenceLegs = _referenceBorrow(ctx, 2.1e18);
        if (referenceLegs != 0) _assertUnderTheBisection(_borrowHinted(searching, ctx, referenceLegs), bisected);
        try bisecting.curveBorrowHints(ctx) returns (uint256 own) {
            if (own != 0) _assertUnderTheBisection(_borrowHinted(searching, ctx, own), _borrowCaps(searching, ctx));
        } catch { }
    }

    function _orderHintsUnderTheBisection(ICapacityModel.OrderCapacityContext memory ctx, Caps memory bisected)
        internal
        view
    {
        IUniPoolCapacityModelCurve searching = IUniPoolCapacityModelCurve(address(model));
        IUniPoolCapacityModelCurve bisecting = IUniPoolCapacityModelCurve(address(bisectOnly));
        try searching.curveOrderHints(ctx) returns (uint256 produced) {
            if (produced != 0) {
                _assertUnderTheBisection(_orderHinted(searching, ctx, produced), bisected);
                uint256 forged = Forge.forgedOrderLegs(searching, ctx, produced);
                _assertUnderTheBisection(_orderHinted(searching, ctx, forged), bisected);
            }
        } catch { }
        uint256 referenceLegs = _referenceOrder(ctx, 2.1e18);
        if (referenceLegs != 0) _assertUnderTheBisection(_orderHinted(searching, ctx, referenceLegs), bisected);
        try bisecting.curveOrderHints(ctx) returns (uint256 own) {
            if (own != 0) _assertUnderTheBisection(_orderHinted(searching, ctx, own), _orderCaps(searching, ctx));
        } catch { }
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_bisectOnly_curveBorrowCapacities_endsWhereTheSearchEndsUnderTheExactDepthAndOverEveryHint(Shape memory z)
        public
        view
    {
        (ICapacityModel.BorrowCapacityContext memory ctx, bool built) = _wideBorrowCtx(z, z.distanceSeed & 1 == 0);
        vm.assume(built);
        Caps memory searched = _borrowCaps(IUniPoolCapacityModelCurve(address(model)), ctx);
        Caps memory bisected = _borrowCaps(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        if (searched.ok) assertTrue(bisected.ok, "the bisection ends wherever the secant steps end");
        if (bisected.ok) {
            try this.referenceBorrowCaps(ctx) returns (uint256 t, uint256 r) {
                assertLe(bisected.tickCap, t, "the bisection never prices more tick capacity than the exact depth");
                assertLe(bisected.rangeCap, r, "the bisection never prices more range capacity than the exact depth");
            } catch { }
        }
        _borrowHintsUnderTheBisection(ctx, bisected);
        _assertProducerExact(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        _assertProducerExact(IUniPoolCapacityModelCurve(address(model)), ctx);
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_bisectOnly_curveOrderCapacities_endsWhereTheSearchEndsUnderTheExactDepthAndOverEveryHint(Shape memory z)
        public
        view
    {
        (ICapacityModel.OrderCapacityContext memory ctx, bool built) = _wideOrderCtx(z, z.distanceSeed & 1 == 0);
        vm.assume(built);
        Caps memory searched = _orderCaps(IUniPoolCapacityModelCurve(address(model)), ctx);
        Caps memory bisected = _orderCaps(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        if (searched.ok) assertTrue(bisected.ok, "the bisection ends wherever the secant steps end");
        if (bisected.ok) {
            try this.referenceOrderCaps(ctx) returns (uint256 t, uint256 r) {
                assertLe(bisected.tickCap, t, "the bisection never prices more tick capacity than the exact depth");
                assertLe(bisected.rangeCap, r, "the bisection never prices more range capacity than the exact depth");
            } catch { }
        }
        _orderHintsUnderTheBisection(ctx, bisected);
        _assertOrderProducerExact(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        _assertOrderProducerExact(IUniPoolCapacityModelCurve(address(model)), ctx);
    }

    function test_bisectOnly_curveBorrowCapacities_pricesALegPastTheK0FloorToTheFloorOrFailsClosed() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _pastTheFloorCtx(11);
        uint256 lowerTarget = Ticks._calcPriceAtTick(11, RAY, RAY, true, ctx.grid);
        lowerTarget += FixedPointMathLib.mulDivUp(lowerTarget, 2, 1e6);
        (, uint256 floor1) = _referencePoint(ctx.curve, 2e24, 1e6, false);
        (uint256 lowerBalance,) = _referenceBalance(ctx, 2e24, lowerTarget);
        (uint256 tickCap,) = bisectOnly.grossBorrowCapacity(ctx);
        assertApproxEqRel(tickCap, (lowerBalance - floor1) * 2, 1e14, "the bisection prices the leg to the floor");
        (tickCap,) = bisectOnly.grossBorrowCapacity(_pastTheFloorCtx(12));
        assertEq(tickCap, 0, "a leg whose inward side lies under the floor fails closed");
    }

    function test_curveBorrowHints_recordsTheStraddlesInwardPointPastTheK0Floor() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _pastTheFloorCtx(11);
        (uint256 floor0, uint256 floor1) = _referencePoint(ctx.curve, 2e24, 1e6, false);
        uint256 floorPrice = CryptoSwapMath._getP(ctx.curve.ann, ctx.curve.gamma, floor0, floor1, 2e24);
        IUniPoolCapacityModelCurve[2] memory models =
            [IUniPoolCapacityModelCurve(address(model)), IUniPoolCapacityModelCurve(address(bisectOnly))];
        for (uint256 i; i < 2; ++i) {
            uint256 legs = models[i].curveBorrowHints(ctx);
            uint256 upper = Forge.lane(legs, 1);
            assertGt(Forge.lane(legs, 0), upper, "the upper edge records its own point, past the lower edge's");
            assertGe(upper, 1e6, "at or above the floor");
            (uint256 x0, uint256 x1) = _referencePoint(ctx.curve, 2e24, upper, false);
            assertApproxEqRel(
                CryptoSwapMath._getP(ctx.curve.ann, ctx.curve.gamma, x0, x1, 2e24),
                floorPrice,
                1e15,
                "the straddle's inward point: the last one before the floor"
            );
        }
    }

    function _nearPegCurve(uint256 ann, uint256 gamma, uint128 reserve1, uint256 priceScale)
        internal
        pure
        returns (ICapacityModel.CurveSnapshot memory c_)
    {
        c_.ann = ann;
        c_.gamma = gamma;
        c_.reserve0 = 1e24;
        c_.reserve1 = reserve1;
        c_.priceScale = priceScale;
        c_.precision0 = 1;
        c_.precision1 = 1;
    }

    function _nearPegBorrowCtx(ICapacityModel.CurveSnapshot memory c, TickGrid grid, int24 tick, bool isToken0)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_.curve = c;
        ctx_.isToken0 = isToken0;
        ctx_.grid = grid;
        ctx_.tick = tick;
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(tick, grid);
        ctx_.currentTick = tick - 1;
        ctx_.maxBorrowPerTickBps = uint32(BPS);
        ctx_.maxBorrowPerTickRangeBps = uint32(BPS);
        ctx_.interestMultiplier = RAY;
    }

    function _nearPegOrderCtx(ICapacityModel.CurveSnapshot memory c, TickGrid grid, int24 tick, bool inputIsToken0)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx_)
    {
        ctx_.curve = c;
        ctx_.inputIsToken0 = inputIsToken0;
        ctx_.grid = grid;
        ctx_.tick = tick;
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(tick, grid);
        ctx_.maxLentOrderPerTickBps = uint32(BPS);
        ctx_.maxLentOrderPerTickRangeBps = uint32(BPS);
    }

    function _assertUnderTheSearchAndTheBisection(Caps memory hinted, Caps memory searched, Caps memory bisected)
        internal
        pure
    {
        if (!hinted.ok) return;
        assertTrue(searched.ok, "the search never fails closed where a hint certifies");
        assertLe(hinted.tickCap, searched.tickCap, "a certified hint never prices more tick capacity than the search");
        assertLe(hinted.rangeCap, searched.rangeCap, "a certified hint never prices more range capacity than it");
        _assertUnderTheBisection(hinted, bisected);
    }

    function borrowHintsAroundThePeg(ICapacityModel.BorrowCapacityContext memory ctx) external view {
        Caps memory searched = _borrowCaps(IUniPoolCapacityModelCurve(address(model)), ctx);
        Caps memory bisected = _borrowCaps(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        uint256[5] memory legs;
        try model.curveBorrowHints(ctx) returns (uint256 produced) {
            legs[0] = produced;
        } catch { }
        int256[4] memory positions = [int256(2.1e18), 1.94e18, 1.9e18, 1e18];
        for (uint256 i; i < positions.length; ++i) {
            legs[i + 1] = _referenceBorrow(ctx, positions[i]);
        }
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i] == 0) continue;
            _assertUnderTheSearchAndTheBisection(
                _borrowHinted(IUniPoolCapacityModelCurve(address(model)), ctx, legs[i]), searched, bisected
            );
        }
    }

    function orderHintsAroundThePeg(ICapacityModel.OrderCapacityContext memory ctx) external view {
        Caps memory searched = _orderCaps(IUniPoolCapacityModelCurve(address(model)), ctx);
        Caps memory bisected = _orderCaps(IUniPoolCapacityModelCurve(address(bisectOnly)), ctx);
        uint256[3] memory legs;
        try model.curveOrderHints(ctx) returns (uint256 produced) {
            legs[0] = produced;
        } catch { }
        legs[1] = _referenceOrder(ctx, 1.94e18);
        legs[2] = _referenceOrder(ctx, 1e18);
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i] == 0) continue;
            _assertUnderTheSearchAndTheBisection(
                _orderHinted(IUniPoolCapacityModelCurve(address(model)), ctx, legs[i]), searched, bisected
            );
        }
    }

    function test_curveBorrowCapacitiesHinted_noHintPricesAboveTheSearchOrTheBisectionOnTicksAroundThePeg()
        public
        view
    {
        uint256[2] memory anns = [MIN_A, MAX_A];
        uint256[7] memory scales = [WAD, WAD - 1e12, WAD + 1e12, WAD - 5e11, WAD + 25e11, WAD + 15e11, WAD - 15e11];
        TickGrid grid = TickMath._buildGrid(TickMath._calcLnBase(17), 10);
        for (uint256 k; k < anns.length * scales.length; ++k) {
            ICapacityModel.CurveSnapshot memory c = _nearPegCurve(anns[k % 2], 1e16, 1e24, scales[k / 2]);
            for (int24 tick = -3; tick < 3; ++tick) {
                this.borrowHintsAroundThePeg(_nearPegBorrowCtx(c, grid, tick, true));
                this.borrowHintsAroundThePeg(_nearPegBorrowCtx(c, grid, tick, false));
                this.orderHintsAroundThePeg(_nearPegOrderCtx(c, grid, tick, true));
                this.orderHintsAroundThePeg(_nearPegOrderCtx(c, grid, tick, false));
            }
        }
    }

    function capsUnderTheExactDepthAroundThePeg(ICapacityModel.CurveSnapshot memory c, TickGrid grid, int24 tick)
        external
        view
        returns (uint256 priced_)
    {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory b = _nearPegBorrowCtx(c, grid, tick, side == 0);
            Caps memory caps = _borrowCaps(IUniPoolCapacityModelCurve(address(model)), b);
            if (caps.ok) {
                try this.referenceBorrowCaps(b) returns (uint256 t, uint256 r) {
                    assertLe(caps.tickCap, t, "a borrow tick cap near the peg never above the exact depth");
                    assertLe(caps.rangeCap, r, "a borrow range cap near the peg never above the exact depth");
                    ++priced_;
                } catch { }
            }
            ICapacityModel.OrderCapacityContext memory o = _nearPegOrderCtx(c, grid, tick, side == 0);
            caps = _orderCaps(IUniPoolCapacityModelCurve(address(model)), o);
            if (caps.ok) {
                try this.referenceOrderCaps(o) returns (uint256 t, uint256 r) {
                    assertLe(caps.tickCap, t, "an order tick cap near the peg never above the exact depth");
                    assertLe(caps.rangeCap, r, "an order range cap near the peg never above the exact depth");
                    ++priced_;
                } catch { }
            }
        }
    }

    function test_curveBorrowCapacities_neverAboveTheExactDepthOnTheFinestGridAroundThePeg() public view {
        uint256[3] memory anns = [MIN_A, 400_000, MAX_A];
        uint256[3] memory gammas = [MIN_GAMMA, 1e16, MAX_GAMMA_SMALL];
        uint128[2] memory reserves1 = [uint128(1e24), 1.00001e24];
        uint256[4] memory scales = [WAD - 1e12, WAD + 1e12, WAD - 5e11, WAD + 25e11];
        TickGrid grid = TickMath._buildGrid(TickMath._calcLnBase(17), 10);
        uint256 priced;
        for (uint256 k; k < anns.length * gammas.length * (reserves1.length + scales.length); ++k) {
            uint256 shape = k / (anns.length * gammas.length);
            ICapacityModel.CurveSnapshot memory c = _nearPegCurve(
                anns[k % anns.length],
                gammas[(k / anns.length) % gammas.length],
                shape < reserves1.length ? reserves1[shape] : 1e24,
                shape < reserves1.length ? WAD : scales[shape - reserves1.length]
            );
            for (int24 tick = -6; tick < 6; ++tick) {
                priced += this.capsUnderTheExactDepthAroundThePeg(c, grid, tick);
            }
        }
        assertGt(priced, 2000, "the sweep prices the ticks around the peg");
    }
}
