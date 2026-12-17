// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { TickGrid } from "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../interfaces/IUniPoolCapacityModelCurve.sol";
import { A_MULTIPLIER, IWAD, MAX_D, MAX_GAMMA_SMALL, MIN_D } from "../libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../libraries/CryptoSwapMath.sol";
import { TickMath } from "../libraries/TickMath.sol";
import { UniPoolCapacityScale as CapacityScale } from "../libraries/UniPoolCapacityScale.sol";
import { BPS, RAY, WAD } from "../libraries/UniPoolConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "../libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairTicks as Ticks } from "../libraries/UniPoolPairTicks.sol";

/**
 * @title Curve Capacity Model
 * @notice Prices per-tick capacity on the LIVE Curve V2 invariant in both domains: a leg's depth is the borrowed
 * (or maker-input) side's balance difference between the leg's two tick prices, on the invariant of the context's
 * reserves (the pair's own solve for a borrow, re-solved for an order). No constant-product approximation enters
 * anywhere. The factory default.
 * @dev Every point of the fixed-`D` invariant is closed-form in `K0 = 4·x0·x1/D²`: the balance sum follows from
 * `K0` through a rational, non-linear `sigma` and the two balances are the roots of `t² − S·t + K0·D²/4`. A
 * balance-at-price solve is a secant search on the chart `(w, v) = (ln|s|, ln|ln p|)`, where
 * `s = ±ln(1 − √(1 − K0))` is zero at the peg: `ln p` is flat near the peg, turns sharply, then grows like
 * `3·|s|`,
 * and this log-log chart straightens both ends of that curve. Each solve starts from the two latest exact points
 * (the live point, then the previous solves) and falls back to bisection inside its bracket, then to a bisection of
 * the chart's integer `w`, which always ends ({_bisect}). Every probe costs one {CryptoSwapMath._getP} — no Newton.
 * Any domain or solver failure prices the leg at ZERO (fail closed): a
 * borrow, loan-tick move or lent placement on an unpriceable state is refused by the pair's typed gate, while repay,
 * liquidation, cancel and collect never consult a model.
 *
 * HINTS — a gate's query may price one stored point per leg ({setCapacityHints}): certified only strictly inward of
 * every point the search can land on, so the hinted caps are a lower bound, served only when they admit the need.
 */
contract UniPoolCapacityModelCurve is IUniPoolCapacityModelCurve {
    using FixedPointMathLib for uint256;

    /// @dev A target within `p*/TOLERANCE_DEN` of the peg prices as the peg itself.
    uint256 private constant TOLERANCE_DEN = 1e6;
    /// @dev The search accepts a probe whose price is within `p*/SEARCH_DEN` of the target.
    uint256 private constant SEARCH_DEN = 1e9;
    /// @dev Each leg's price interval shrinks inward by `SHIFT_NUM/TOLERANCE_DEN` on both ends — twice the peg's
    /// window — so the solved endpoints sit strictly on the depth-shrinking side of the true ones.
    uint256 private constant SHIFT_NUM = 2;
    /// @dev Secant steps before a solve hands over to the bisection of `w` ({_bisect}).
    uint256 private constant MAX_STEPS = 40;
    /// @dev `ln 3` (WAD): far from the peg the invariant tends to `x·y² = const` and `ln p ≈ 3·|s|`, the first
    /// guess
    /// when no exact point is known.
    int256 private constant LN3 = 1_098_612_288_668_109_691;
    /// @dev The chart's slope never falls below one far from the peg; a secant flatter than this is noise and the
    /// solve's base slope is used instead.
    int256 private constant MIN_SLOPE = 2e17;
    /// @dev The base secant slope (WAD) when the seeds give none: the chart's slope through the bend, where near-spot
    /// targets sit (one near the peg and far from it).
    int256 private constant BASE_SLOPE = 3e18;
    /// @dev `ln 40` (WAD): the largest `w` probed; past `|s| = 40` no point is representable in WAD.
    int256 private constant W_MAX = 3_688_879_454_113_936_056;
    /// @dev A `w` (WAD) whose `s = e^w` rounds to zero in WAD: the peg, the bisection's short end.
    int256 private constant W_PEG = -42e18;
    /// @dev Largest `w` step (WAD), a factor `e³` in `|s|`.
    int256 private constant STEP_MAX = 3e18;
    /// @dev Stand-in for `ln|ln p|` when a probe lands on the peg (`ln p = 0`): far below any target.
    int256 private constant V_FLOOR = -100e18;
    /// @dev Stand-in for `ln|ln p|` when a probe's smaller balance rounds to zero: far above any target.
    int256 private constant V_CEIL = 100e18;
    /// @dev The lowest priceable target (WAD, `1e-11`): a wei of spot there is `1e-7` of it, far under the `2e-6`
    /// shift; below it that grain nears the shift, so a leg reaching it fails closed rather than overstate depth.
    uint256 private constant MIN_P = 1e7;
    /// @dev The highest priceable target (WAD, `1e11`): the mirror of {MIN_P} across the peg.
    uint256 private constant MAX_P = 1e29;
    /// @dev The smallest `K0` (WAD) a point is evaluated at: below it every admitted curve's smaller balance rounds to
    /// zero and the arithmetic can overflow, so a probe there reads beyond every target and a hint there is rejected.
    uint256 private constant K0_MIN = 1e6;
    /// @dev The smallest balance per unit of `D` (WAD) of a certified point, defence in depth for the spot's rounding:
    /// near the price bounds it refuses some legitimate hints, which the search then answers.
    uint256 private constant HINT_U_MIN = 1 << 40;
    /// @dev A certified spot clears the search's acceptance window by `pStar >> HINT_MARGIN_SHIFT` more.
    uint256 private constant HINT_MARGIN_SHIFT = 30;
    /// @dev The certified spot's margin past the window, absolute part (WAD units of spot).
    uint256 private constant HINT_MARGIN_ABS = 64;
    /// @dev The hint views move each leg's target inward by `p*·PRODUCE_SHIFT_NUM/SEARCH_DEN + HINT_MARGIN_ABS`.
    uint256 private constant PRODUCE_SHIFT_NUM = 4;
    /// @dev keccak256("unipool-v3.transient.capacity-hints") — the namespace of the transient hint slots: the pair's
    /// armed flag at `HINTS_TSLOT ^ pair`, one leg word per (pair, domain, side, tick) under its hash. EIP-1153:
    /// cleared with the transaction, rolled back with a reverting entry.
    bytes32 private constant HINTS_TSLOT = 0xabdbcd4938882f5629b0324394aa0448de6bfbc86cad440589d3ec3c82b73d70;

    /// @dev Any curve-domain or solver failure; only ever observed through the failure-as-value catch.
    error UniPoolCapacityModelCurveDomain();
    /// @dev A leg's hint is missing, wrong or stale; only ever observed through the unhinted rerun.
    error UniPoolCapacityModelCurveHintRejected();

    /// @inheritdoc ICapacityModel
    function grossBorrowCapacity(BorrowCapacityContext calldata ctx)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        (tickCap_, rangeCap_) = _grossBorrowCapacity(ctx);
    }

    /// @inheritdoc ICapacityModel
    function grossBorrowCapacityFor(BorrowCapacityContext calldata ctx, uint256 needOnTick, uint256 needInRange)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        // one transient read on an unhinted query: the pair's armed flag, then its word only once armed
        bytes32 armed = _armedSlot(msg.sender);
        uint256 hints;
        assembly ("memory-safe") {
            hints := tload(armed)
        }
        if (hints != 0) hints = _hints(msg.sender, false, ctx.isToken0, ctx.tick);
        if (hints != 0) {
            // a certified lower bound that admits the need: the unhinted caps, at or above it, admit it too. Else
            // the unhinted answer, never seeded from the hint
            try this.curveBorrowCapacitiesHinted(ctx, hints) returns (uint256 tickCap, uint256 rangeCap) {
                if (tickCap >= needOnTick && rangeCap >= needInRange) return (tickCap, rangeCap);
            } catch { }
        }
        (tickCap_, rangeCap_) = _grossBorrowCapacity(ctx);
    }

    /// @inheritdoc ICapacityModel
    function grossOrderCapacity(OrderCapacityContext calldata ctx)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        (tickCap_, rangeCap_) = _grossOrderCapacity(ctx);
    }

    /// @inheritdoc ICapacityModel
    function grossOrderCapacityFor(OrderCapacityContext calldata ctx, uint256 needOnTick, uint256 needInRange)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        // one transient read on an unhinted query: the pair's armed flag, then its word only once armed
        bytes32 armed = _armedSlot(msg.sender);
        uint256 hints;
        assembly ("memory-safe") {
            hints := tload(armed)
        }
        if (hints != 0) hints = _hints(msg.sender, true, ctx.inputIsToken0, ctx.tick);
        if (hints != 0) {
            // as {grossBorrowCapacityFor}: a certified lower bound that admits the need, else the unhinted answer
            try this.curveOrderCapacitiesHinted(ctx, hints) returns (uint256 tickCap, uint256 rangeCap) {
                if (tickCap >= needOnTick && rangeCap >= needInRange) return (tickCap, rangeCap);
            } catch { }
        }
        (tickCap_, rangeCap_) = _grossOrderCapacity(ctx);
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function setCapacityHints(address pair, CapacityHint[] calldata hints) external {
        bytes32 armed = _armedSlot(pair);
        assembly ("memory-safe") {
            tstore(armed, 1)
        }
        for (uint256 i; i < hints.length; ++i) {
            CapacityHint calldata hint = hints[i];
            bytes32 slot = _hintSlot(pair, hint.isOrder, hint.isToken0, hint.tick);
            uint256 legs = hint.legs;
            assembly ("memory-safe") {
                tstore(slot, legs)
            }
        }
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function curveBorrowCapacities(BorrowCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        Curve memory curve = _curve(ctx.curve, true, true);
        TickGrid grid = ctx.grid;
        // round toward less depth: each leg's lower price rounds up and its upper down, then both shift inward
        Point memory lower = _solve(
            curve,
            _targetP(ctx, _shiftUp(Ticks._calcPriceAtTick(ctx.tick, ctx.interestMultiplier, RAY, true, grid))),
            !ctx.isToken0
        );
        Point memory upper = _solve(
            curve,
            _targetP(ctx, _shiftDown(Ticks._calcPriceAtTick(ctx.tick + 1, ctx.interestMultiplier, RAY, false, grid))),
            ctx.isToken0
        );
        tickCap_ = _borrowDepth(ctx, lower, upper).mulDiv(ctx.maxBorrowPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            // a range edge on the tick's own edge has the same shifted target, so it keeps the tick leg's point
            if (ctx.rangeLower != ctx.tick) {
                lower = _solve(
                    curve,
                    _targetP(
                        ctx, _shiftUp(Ticks._calcPriceAtTick(ctx.rangeLower, ctx.interestMultiplier, RAY, true, grid))
                    ),
                    !ctx.isToken0
                );
            }
            if (ctx.rangeUpper != ctx.tick + 1) {
                upper = _solve(
                    curve,
                    _targetP(
                        ctx,
                        _shiftDown(Ticks._calcPriceAtTick(ctx.rangeUpper, ctx.interestMultiplier, RAY, false, grid))
                    ),
                    ctx.isToken0
                );
            }
            rangeCap_ = _borrowDepth(ctx, lower, upper).mulDiv(ctx.maxBorrowPerTickRangeBps, BPS);
        }
        (tickCap_, rangeCap_) = CapacityScale._scaleBorrowCaps(ctx, tickCap_, rangeCap_);
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function curveBorrowCapacitiesHinted(BorrowCapacityContext calldata ctx, uint256 hints)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        HintRun memory run;
        run.legs = hints;
        (tickCap_, rangeCap_) = _borrowCapsHinted(ctx, run);
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function curveBorrowHints(BorrowCapacityContext calldata ctx) external pure returns (uint256 hints_) {
        HintRun memory run;
        _borrowCapsHinted(ctx, run);
        hints_ = run.recorded;
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function curveOrderCapacities(OrderCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        Curve memory curve = _curve(ctx.curve, false, true);
        TickGrid grid = ctx.grid;
        // round toward less depth: the leg's price interval shrinks inward on both ends
        Point memory lower =
            _solve(curve, _targetPStatic(ctx.curve, _shiftUp(TickMath._calcPriceAtTick(ctx.tick, grid))), true);
        Point memory upper =
            _solve(curve, _targetPStatic(ctx.curve, _shiftDown(TickMath._calcPriceAtTick(ctx.tick + 1, grid))), false);
        tickCap_ = _orderDepth(ctx, lower, upper).mulDiv(ctx.maxLentOrderPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            // a range edge on the tick's own edge has the same shifted target, so it keeps the tick leg's point
            if (ctx.rangeLower != ctx.tick) {
                lower = _solve(
                    curve, _targetPStatic(ctx.curve, _shiftUp(TickMath._calcPriceAtTick(ctx.rangeLower, grid))), true
                );
            }
            if (ctx.rangeUpper != ctx.tick + 1) {
                upper = _solve(
                    curve, _targetPStatic(ctx.curve, _shiftDown(TickMath._calcPriceAtTick(ctx.rangeUpper, grid))), false
                );
            }
            rangeCap_ = _orderDepth(ctx, lower, upper).mulDiv(ctx.maxLentOrderPerTickRangeBps, BPS);
        }
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function curveOrderCapacitiesHinted(OrderCapacityContext calldata ctx, uint256 hints)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        HintRun memory run;
        run.legs = hints;
        (tickCap_, rangeCap_) = _orderCapsHinted(ctx, run);
    }

    /// @inheritdoc IUniPoolCapacityModelCurve
    function curveOrderHints(OrderCapacityContext calldata ctx) external pure returns (uint256 hints_) {
        HintRun memory run;
        _orderCapsHinted(ctx, run);
        hints_ = run.recorded;
    }

    /// @param ctx The borrow context.
    /// @return tickCap_ The gross capacity at `ctx.tick`; zero on an unpriceable state.
    /// @return rangeCap_ The gross capacity over the range; zero on an unpriceable state.
    function _grossBorrowCapacity(BorrowCapacityContext calldata ctx)
        private
        view
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        // failure-as-value: an unpriceable state prices at zero, it never reverts the borrow
        try this.curveBorrowCapacities(ctx) returns (uint256 tickCap, uint256 rangeCap) {
            (tickCap_, rangeCap_) = (tickCap, rangeCap);
        } catch { }
    }

    /// @param ctx The order context.
    /// @return tickCap_ The gross lent capacity at `ctx.tick`; zero on an unpriceable state.
    /// @return rangeCap_ The gross lent capacity over the range; zero on an unpriceable state.
    function _grossOrderCapacity(OrderCapacityContext calldata ctx)
        private
        view
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        // failure-as-value: an unpriceable state prices at zero, it never reverts the placement
        try this.curveOrderCapacities(ctx) returns (uint256 tickCap, uint256 rangeCap) {
            (tickCap_, rangeCap_) = (tickCap, rangeCap);
        } catch { }
    }

    /// @notice {curveBorrowCapacities}' legs on hinted or recorded points — its mirror, leg for leg, so a hinted
    /// query prices the targets the unhinted one prices (the parity fuzz holds the two together).
    /// @param ctx The borrow context.
    /// @param run The query's hint traffic.
    /// @return tickCap_ The gross capacity at `ctx.tick`.
    /// @return rangeCap_ The gross capacity over the range; 0 when the range is empty.
    function _borrowCapsHinted(BorrowCapacityContext calldata ctx, HintRun memory run)
        private
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        Curve memory curve = _curve(ctx.curve, true, run.legs == 0);
        TickGrid grid = ctx.grid;
        // round toward less depth: each leg's lower price rounds up and its upper down, then both shift inward. A
        // hint is certified on the depth-shrinking side of its leg: a token0 loan prices on the reciprocal of `getP`
        Point memory lower = _solveHinted(
            curve,
            _targetP(ctx, _shiftUp(Ticks._calcPriceAtTick(ctx.tick, ctx.interestMultiplier, RAY, true, grid))),
            run,
            0,
            !ctx.isToken0
        );
        Point memory upper = _solveHinted(
            curve,
            _targetP(ctx, _shiftDown(Ticks._calcPriceAtTick(ctx.tick + 1, ctx.interestMultiplier, RAY, false, grid))),
            run,
            1,
            ctx.isToken0
        );
        tickCap_ = _borrowDepth(ctx, lower, upper).mulDiv(ctx.maxBorrowPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            // a range edge on the tick's own edge has the same shifted target, so it keeps the tick leg's point
            if (ctx.rangeLower != ctx.tick) {
                lower = _solveHinted(
                    curve,
                    _targetP(
                        ctx, _shiftUp(Ticks._calcPriceAtTick(ctx.rangeLower, ctx.interestMultiplier, RAY, true, grid))
                    ),
                    run,
                    2,
                    !ctx.isToken0
                );
            }
            if (ctx.rangeUpper != ctx.tick + 1) {
                upper = _solveHinted(
                    curve,
                    _targetP(
                        ctx,
                        _shiftDown(Ticks._calcPriceAtTick(ctx.rangeUpper, ctx.interestMultiplier, RAY, false, grid))
                    ),
                    run,
                    3,
                    ctx.isToken0
                );
            }
            rangeCap_ = _borrowDepth(ctx, lower, upper).mulDiv(ctx.maxBorrowPerTickRangeBps, BPS);
        }
        (tickCap_, rangeCap_) = CapacityScale._scaleBorrowCaps(ctx, tickCap_, rangeCap_);
    }

    /// @notice {curveOrderCapacities}' legs on hinted or recorded points — its mirror, leg for leg.
    /// @param ctx The order context.
    /// @param run The query's hint traffic.
    /// @return tickCap_ The gross lent capacity at `ctx.tick`.
    /// @return rangeCap_ The gross lent capacity over the range; 0 when the range is empty.
    function _orderCapsHinted(OrderCapacityContext calldata ctx, HintRun memory run)
        private
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        Curve memory curve = _curve(ctx.curve, false, run.legs == 0);
        TickGrid grid = ctx.grid;
        // round toward less depth: the leg's price interval shrinks inward on both ends
        Point memory lower = _solveHinted(
            curve, _targetPStatic(ctx.curve, _shiftUp(TickMath._calcPriceAtTick(ctx.tick, grid))), run, 0, true
        );
        Point memory upper = _solveHinted(
            curve, _targetPStatic(ctx.curve, _shiftDown(TickMath._calcPriceAtTick(ctx.tick + 1, grid))), run, 1, false
        );
        tickCap_ = _orderDepth(ctx, lower, upper).mulDiv(ctx.maxLentOrderPerTickBps, BPS);
        if (ctx.rangeLower < ctx.rangeUpper) {
            // a range edge on the tick's own edge has the same shifted target, so it keeps the tick leg's point
            if (ctx.rangeLower != ctx.tick) {
                lower = _solveHinted(
                    curve,
                    _targetPStatic(ctx.curve, _shiftUp(TickMath._calcPriceAtTick(ctx.rangeLower, grid))),
                    run,
                    2,
                    true
                );
            }
            if (ctx.rangeUpper != ctx.tick + 1) {
                upper = _solveHinted(
                    curve,
                    _targetPStatic(ctx.curve, _shiftDown(TickMath._calcPriceAtTick(ctx.rangeUpper, grid))),
                    run,
                    3,
                    false
                );
            }
            rangeCap_ = _orderDepth(ctx, lower, upper).mulDiv(ctx.maxLentOrderPerTickRangeBps, BPS);
        }
    }

    /// @param snapshot The pair's live curve state.
    /// @param solved Whether a nonzero `snapshot.invariantD` is the pair's solve of these reserves (the borrow
    /// domain) rather than a warm start (the order domain).
    /// @param seed Whether to chart the live point as the first search's seed (a hinted query never searches).
    /// @return curve_ The invariant (the pair's solve, or re-solved from the snapshot), seeded with its live point and
    /// the peg.
    function _curve(CurveSnapshot calldata snapshot, bool solved, bool seed)
        private
        pure
        returns (Curve memory curve_)
    {
        curve_.ann = snapshot.ann;
        curve_.gamma = snapshot.gamma;
        // canonical value-unit balances (the {UniPoolPairPriceEma._trySolveDAndSpot} transform: token1 carries the
        // price scale)
        uint256 x0 = uint256(snapshot.reserve0) * snapshot.precision0;
        uint256 x1 = (uint256(snapshot.reserve1) * snapshot.precision1).fullMulDiv(snapshot.priceScale, WAD);
        // the pair's solve is the cold `D` of exactly these balances, so a gate and its preview price on one `D`;
        // anything else only warm-starts a fresh solve. Same domain gates as {UniPoolPairPriceEma._trySolveDAndSpot}
        uint256 d = snapshot.invariantD;
        bool ok = true;
        if (!solved || d == 0) (d, ok) = CryptoSwapMath._tryGetDSeeded(curve_.ann, curve_.gamma, x0, x1, d);
        require(ok && d >= MIN_D && d <= MAX_D, UniPoolCapacityModelCurveDomain());
        curve_.d = d;
        curve_.nnag2 = curve_.ann.fullMulDiv(curve_.gamma * curve_.gamma, A_MULTIPLIER);
        if (!seed) return curve_;
        uint256 p = CryptoSwapMath._getP(curve_.ann, curve_.gamma, x0, x1, d);
        // the live point is an exact point of the curve: it seeds the first solve unless it sits on the peg
        int256 sLive = _coordinate((4 * x0).fullMulDiv(x1, d).fullMulDiv(WAD, d), p < WAD);
        int256 lLive = FixedPointMathLib.lnWad(SafeCastLib.toInt256(p));
        if (sLive != 0 && lLive != 0) {
            curve_.wNear = FixedPointMathLib.lnWad(_abs(sLive));
            curve_.vNear = FixedPointMathLib.lnWad(_abs(lLive));
            curve_.seeds = 1;
        }
    }

    /// @param ctx The borrow context (orientation, scaling).
    /// @param first The point at the leg's lower loan-axis price.
    /// @param last The point at the leg's upper loan-axis price.
    /// @return depth_ The borrowed-side raw-token depth over the leg.
    function _borrowDepth(BorrowCapacityContext calldata ctx, Point memory first, Point memory last)
        private
        pure
        returns (uint256 depth_)
    {
        // the borrowed balance shrinks toward the higher loan-axis price
        (uint256 balanceA, uint256 balanceB) = ctx.isToken0 ? (first.x0, last.x0) : (first.x1, last.x1);
        depth_ = _rawDepth(ctx.curve, ctx.isToken0, balanceA, balanceB);
    }

    /// @param ctx The order context (input side, scaling).
    /// @param first The point at the leg's lower static price.
    /// @param last The point at the leg's upper static price.
    /// @return depth_ The input-side raw-token depth over the leg.
    function _orderDepth(OrderCapacityContext calldata ctx, Point memory first, Point memory last)
        private
        pure
        returns (uint256 depth_)
    {
        // a token0-sell rests below spot and the pool's coin0 balance GROWS across the leg; a token1-sell mirrors
        (uint256 balanceA, uint256 balanceB) = ctx.inputIsToken0 ? (last.x0, first.x0) : (first.x1, last.x1);
        depth_ = _rawDepth(ctx.curve, ctx.inputIsToken0, balanceA, balanceB);
    }

    /// @param snapshot The pair's live curve state (scaling).
    /// @param isToken0 Whether the depth is measured in coin0.
    /// @param balanceA The larger value-unit balance of the leg.
    /// @param balanceB The smaller value-unit balance of the leg.
    /// @return depth_ The balance difference in raw token units, floored.
    function _rawDepth(CurveSnapshot calldata snapshot, bool isToken0, uint256 balanceA, uint256 balanceB)
        private
        pure
        returns (uint256 depth_)
    {
        require(balanceA > balanceB, UniPoolCapacityModelCurveDomain());
        // out of value units, floored: coin0 divides its precision back out; coin1 also unwinds the price scale
        depth_ = isToken0
            ? (balanceA - balanceB) / snapshot.precision0
            : (balanceA - balanceB).fullMulDiv(WAD, snapshot.priceScale * snapshot.precision1);
    }

    /// @param price A tick price (WAD).
    /// @return shifted_ The price raised by `SHIFT_NUM/TOLERANCE_DEN`, rounded up.
    function _shiftUp(uint256 price) private pure returns (uint256 shifted_) {
        shifted_ = price + price.mulDivUp(SHIFT_NUM, TOLERANCE_DEN);
    }

    /// @param price A tick price (WAD).
    /// @return shifted_ The price lowered by `SHIFT_NUM/TOLERANCE_DEN`, rounded down.
    function _shiftDown(uint256 price) private pure returns (uint256 shifted_) {
        shifted_ = price - price.mulDivUp(SHIFT_NUM, TOLERANCE_DEN);
    }

    /// @notice Converts a loan-axis tick price into the equivalent `getP`-space marginal spot target.
    /// @dev The loan axis is {UniPoolPairPriceEma.spotWad}'s band axis `B` for a token1 loan and its WAD reciprocal
    /// for a token0 one. `getP` prices the value-unit balances {_curve} builds, so the inverse carries no precision
    /// term: `getP = B·WAD/priceScale`, the exact inverse of {UniPoolPairPriceEma._spotFromGetP}.
    /// @param ctx The borrow context (orientation and scaling).
    /// @param priceLoan The normalized loan-axis tick price (WAD).
    /// @return targetP_ The equivalent `getP`-space marginal spot target (WAD).
    function _targetP(BorrowCapacityContext calldata ctx, uint256 priceLoan) private pure returns (uint256 targetP_) {
        // no reciprocal of the tick price is ever floored: far from the peg it keeps a few digits or none. A token0
        // loan's intermediate `priceLoan·priceScale/WAD = WAD²/getP` stays in [MIN_P, MAX_P] wherever the target does
        targetP_ = ctx.isToken0
            ? WAD.fullMulDiv(WAD, priceLoan.fullMulDiv(ctx.curve.priceScale, WAD))
            : priceLoan.fullMulDiv(WAD, ctx.curve.priceScale);
    }

    /// @notice Converts a static tick price `B` (coin0 per coin1 on the normalized value axis — the axis the
    /// anti-crossed gate compares it on) into the `getP`-space target: `getP = B·WAD/priceScale`, no precision term.
    /// @param snapshot The pair's live curve state (scaling).
    /// @param price The static tick price (WAD).
    /// @return targetP_ The equivalent `getP`-space marginal spot target (WAD).
    function _targetPStatic(CurveSnapshot calldata snapshot, uint256 price) private pure returns (uint256 targetP_) {
        targetP_ = price.fullMulDiv(WAD, snapshot.priceScale);
    }

    /// @notice Solves the point whose marginal spot equals `pStar`, seeded by the curve's latest exact points.
    /// @param curve The re-solved invariant; its seeds advance to the solution and the probe before it.
    /// @param pStar The target marginal spot (`getP` space, WAD).
    /// @param inwardUp Whether the leg's depth-shrinking side is the higher `getP`.
    /// @return point_ The solved point.
    function _solve(Curve memory curve, uint256 pStar, bool inwardUp) private pure returns (Point memory point_) {
        require(pStar >= MIN_P && pStar <= MAX_P, UniPoolCapacityModelCurveDomain());
        // a target within tolerance of the peg is the peg itself (x0 = x1 = D/2), which the log-log chart cannot reach
        (uint256 u0, uint256 u1) = _within(WAD, pStar) ? (WAD / 2, WAD / 2) : _root(curve, pStar, inwardUp);
        // above the knee the solve floor rises with gamma and the curve's reach collapses toward the peg (at or below
        // it the reach is >= 176x at every admitted A): a point whose smaller balance is under the reconstruction
        // bracket's floor lies past the price any swap can move the spot to, so the leg fails closed
        if (curve.gamma > MAX_GAMMA_SMALL) {
            require(
                FixedPointMathLib.min(u0, u1) >= EffState._bracketFloor(curve.gamma, WAD),
                UniPoolCapacityModelCurveDomain()
            );
        }
        point_.x0 = u0.fullMulDiv(curve.d, WAD);
        point_.x1 = u1.fullMulDiv(curve.d, WAD);
    }

    /// @notice {_solve} on the leg's certified hint, or (recording) on its target moved inward, whose point is kept.
    /// @param curve The re-solved invariant; its seeds advance to a searched solution and the probe before it.
    /// @param pStar The target marginal spot (`getP` space, WAD).
    /// @param run The query's hint traffic.
    /// @param leg The leg's hint index.
    /// @param inwardUp Whether the leg's depth-shrinking side is the higher `getP`.
    /// @return point_ The solved point.
    function _solveHinted(Curve memory curve, uint256 pStar, HintRun memory run, uint256 leg, bool inwardUp)
        private
        pure
        returns (Point memory point_)
    {
        require(pStar >= MIN_P && pStar <= MAX_P, UniPoolCapacityModelCurveDomain());
        uint256 u0;
        uint256 u1;
        // a target within tolerance of the peg is the peg itself (x0 = x1 = D/2), which the log-log chart cannot reach
        if (_within(WAD, pStar)) {
            (u0, u1) = (WAD / 2, WAD / 2);
        } else if (run.legs == 0) {
            // the recorded point clears the verifier's edge, its absolute margin included; a moved target at the peg
            // records none
            uint256 shift = pStar.mulDivUp(PRODUCE_SHIFT_NUM, SEARCH_DEN) + HINT_MARGIN_ABS;
            uint256 pInward = inwardUp ? pStar + shift : pStar - shift;
            if (!_within(WAD, pInward) && (pInward < WAD) == (pStar < WAD)) {
                (u0, u1) = _root(curve, pInward, inwardUp);
                int256 s = FixedPointMathLib.expWad(curve.wNear);
                run.recorded |= _k0At(pStar < WAD ? -s : s) << (64 * leg);
            } else {
                (u0, u1) = (WAD / 2, WAD / 2);
            }
        } else {
            // SAFETY: the leg's 64-bit lane, `leg` is at most 3
            // forge-lint: disable-next-line(unsafe-typecast)
            (bool certified, uint256 c0, uint256 c1) = _verify(curve, pStar, uint64(run.legs >> (64 * leg)), inwardUp);
            require(certified, UniPoolCapacityModelCurveHintRejected());
            (u0, u1) = (c0, c1);
        }
        // above the knee the solve floor rises with gamma and the curve's reach collapses toward the peg (at or below
        // it the reach is >= 176x at every admitted A): a point whose smaller balance is under the reconstruction
        // bracket's floor lies past the price any swap can move the spot to, so the leg fails closed
        if (curve.gamma > MAX_GAMMA_SMALL) {
            require(
                FixedPointMathLib.min(u0, u1) >= EffState._bracketFloor(curve.gamma, WAD),
                UniPoolCapacityModelCurveDomain()
            );
        }
        point_.x0 = u0.fullMulDiv(curve.d, WAD);
        point_.x1 = u1.fullMulDiv(curve.d, WAD);
    }

    /// @notice One probe at the hinted `K0` on the target's side of the peg, certified strictly inward of the search.
    /// @param curve The re-solved invariant.
    /// @param pStar The target marginal spot (`getP` space, WAD), off the peg.
    /// @param k0 The hinted `K0` (WAD).
    /// @param inwardUp Whether the leg's depth-shrinking side is the higher `getP`.
    /// @return certified_ Whether the hinted point is accepted.
    /// @return u0_ Its coin0 balance over `D` (WAD).
    /// @return u1_ Its coin1 balance over `D` (WAD).
    function _verify(Curve memory curve, uint256 pStar, uint256 k0, bool inwardUp)
        private
        pure
        returns (bool certified_, uint256 u0_, uint256 u1_)
    {
        // above the knee the search's landing must also clear the bracket floor, which no inward point vouches for
        if (curve.gamma > MAX_GAMMA_SMALL || k0 < K0_MIN || k0 >= WAD) return (false, 0, 0);
        (uint256 u0, uint256 u1) = _unitPointAt(curve, k0, pStar < WAD);
        if (FixedPointMathLib.min(u0, u1) < HINT_U_MIN) return (false, 0, 0);
        uint256 p = CryptoSwapMath._getPUnit(curve.gamma, curve.nnag2, k0, u0, u1);
        // the search lands within `pStar/SEARCH_DEN` of the target (floored): the hint clears that window and more
        uint256 edge = pStar / SEARCH_DEN + (pStar >> HINT_MARGIN_SHIFT) + HINT_MARGIN_ABS;
        if (inwardUp ? p <= pStar + edge : p + edge >= pStar) return (false, 0, 0);
        (certified_, u0_, u1_) = (true, u0, u1);
    }

    /// @notice The secant search on the `(ln|s|, ln|ln p|)` chart, on the target's side of the peg, then {_bisect}.
    /// @param curve The re-solved invariant; its seeds advance to the solution and the probe before it.
    /// @param pStar The target marginal spot (`getP` space, WAD), off the peg.
    /// @param inwardUp Whether the leg's depth-shrinking side is the higher `getP`.
    /// @return u0_ The solved point's coin0 balance over `D` (WAD).
    /// @return u1_ The solved point's coin1 balance over `D` (WAD).
    function _root(Curve memory curve, uint256 pStar, bool inwardUp) private pure returns (uint256 u0_, uint256 u1_) {
        Solve memory solve = _start(curve, pStar);
        for (uint256 i; i < _secantSteps(); ++i) {
            if (_step(curve, solve)) {
                (curve.wNear, curve.vNear) = (solve.w, solve.vStar);
                if (solve.hasPrev) {
                    (curve.wFar, curve.vFar, curve.seeds) = (solve.wPrev, solve.vPrev, 2);
                } else if (curve.seeds == 0) {
                    curve.seeds = 1;
                }
                return (solve.u0, solve.u1);
            }
        }
        (u0_, u1_) = _bisect(curve, solve, inwardUp);
    }

    /// @return steps_ The secant steps a solve takes before {_bisect} ({MAX_STEPS}).
    function _secantSteps() internal pure virtual returns (uint256 steps_) {
        steps_ = MAX_STEPS;
    }

    /// @notice Bisects the integer `w` between the peg and {W_MAX} on the target's side, once the steps are spent.
    /// @param curve The re-solved invariant; its nearer seed advances to the point returned.
    /// @param solve The spent search state (its target and side).
    /// @param inwardUp Whether the leg's depth-shrinking side is the higher `getP`.
    /// @return u0_ The coin0 balance over `D` (WAD) of a point within the window, else of the bracket's inward end.
    /// @return u1_ The coin1 balance over `D` (WAD) of the same point.
    function _bisect(Curve memory curve, Solve memory solve, bool inwardUp)
        private
        pure
        returns (uint256 u0_, uint256 u1_)
    {
        // the peg is short of every off-peg target and W_MAX reads beyond every one (its `K0` is under K0_MIN): the
        // bracket is under 2^66 wide and halves per probe, so the search always ends. Two adjacent `w` that both miss
        // the window straddle the target and the inward one prices less depth than it; a beyond one fails closed
        int256 wShort = W_PEG;
        int256 wPast = W_MAX;
        bool pastBeyond = true;
        while (wPast - wShort > 1) {
            int256 w = (wShort + wPast) / 2;
            (bool beyond, uint256 p, uint256 u0, uint256 u1) =
                _probe(curve, _k0At(FixedPointMathLib.expWad(w)), !solve.upper);
            if (!beyond && _withinSearch(p, solve.pStar)) {
                (curve.wNear, curve.vNear) = (w, solve.vStar);
                if (curve.seeds == 0) curve.seeds = 1;
                return (u0, u1);
            }
            if (beyond || (p > solve.pStar) == solve.upper) (wPast, pastBeyond) = (w, beyond);
            else wShort = w;
        }
        int256 wInward = inwardUp == solve.upper ? wPast : wShort;
        require(wInward == wShort || !pastBeyond, UniPoolCapacityModelCurveDomain());
        (,, u0_, u1_) = _probe(curve, _k0At(FixedPointMathLib.expWad(wInward)), !solve.upper);
        (curve.wNear, curve.vNear) = (wInward, solve.vStar);
        if (curve.seeds == 0) curve.seeds = 1;
    }

    /// @notice The search's first guess: from the seed nearer the target along the seeds' secant, or the far-field
    /// line `|s| = |ln p|/3` when no exact point is known.
    /// @param curve The re-solved invariant.
    /// @param pStar The target marginal spot (`getP` space, WAD), off the peg.
    /// @return solve_ The search state, positioned on its first guess.
    function _start(Curve memory curve, uint256 pStar) private pure returns (Solve memory solve_) {
        solve_.pStar = pStar;
        int256 lStar = FixedPointMathLib.lnWad(SafeCastLib.toInt256(pStar));
        solve_.upper = lStar > 0;
        solve_.vStar = FixedPointMathLib.lnWad(_abs(lStar));
        solve_.slope = BASE_SLOPE;
        if (curve.seeds == 0) {
            solve_.w = solve_.vStar - LN3;
            return solve_;
        }
        (int256 wA, int256 vA) = (curve.wNear, curve.vNear);
        if (curve.seeds == 2) {
            (int256 wB, int256 vB) = (curve.wFar, curve.vFar);
            if (_absDiff(vB, solve_.vStar) < _absDiff(vA, solve_.vStar)) (wA, vA, wB, vB) = (wB, vB, wA, vA);
            if (wA != wB) {
                int256 slope = (vA - vB) * IWAD / (wA - wB);
                if (slope > MIN_SLOPE) solve_.slope = slope;
            }
        }
        int256 step = (solve_.vStar - vA) * IWAD / solve_.slope;
        if (step > STEP_MAX) step = STEP_MAX;
        else if (step < -STEP_MAX) step = -STEP_MAX;
        solve_.w = wA + step;
        (solve_.wPrev, solve_.vPrev, solve_.hasPrev) = (wA, vA, true);
    }

    /// @notice Probes the search's current guess and, unless it lands within the window, moves to the next one.
    /// @param curve The re-solved invariant.
    /// @param solve The search state.
    /// @return solved_ Whether the probe landed within the window (`solve.w`, `solve.u0`, `solve.u1` hold it).
    function _step(Curve memory curve, Solve memory solve) private pure returns (bool solved_) {
        int256 w = solve.w < W_MAX ? solve.w : W_MAX;
        int256 v;
        {
            (bool beyond, uint256 p, uint256 u0, uint256 u1) =
                _probe(curve, _k0At(FixedPointMathLib.expWad(w)), !solve.upper);
            if (!beyond && _withinSearch(p, solve.pStar)) {
                (solve.w, solve.u0, solve.u1) = (w, u0, u1);
                return true;
            }
            // a point whose smaller balance rounds away sits past every priceable target
            v = beyond ? V_CEIL : _chartV(p);
        }
        _advance(solve, w, v);
    }

    /// @notice Moves the search past a missed probe: the secant through the last two points, capped at {STEP_MAX}
    /// and kept inside the bracket once there is one.
    /// @param solve The search state.
    /// @param w The missed probe's `w` (WAD).
    /// @param v The missed probe's `v` (WAD).
    function _advance(Solve memory solve, int256 w, int256 v) private pure {
        if (v < solve.vStar) {
            if (!solve.hasLo || w > solve.wLo) (solve.wLo, solve.hasLo) = (w, true);
        } else if (!solve.hasHi || w < solve.wHi) {
            (solve.wHi, solve.hasHi) = (w, true);
        }
        int256 slope = solve.slope;
        int256 next;
        unchecked {
            // SAFETY: |w| < 130e18 (at most MAX_STEPS moves of STEP_MAX from a seed), |v| <= 100e18 and
            // slope >= MIN_SLOPE: every product stays below 1e41
            if (solve.hasPrev && w != solve.wPrev) {
                int256 secant = (v - solve.vPrev) * IWAD / (w - solve.wPrev);
                if (secant > MIN_SLOPE) slope = secant;
            }
            next = w + (solve.vStar - v) * IWAD / slope;
        }
        if (next > w + STEP_MAX) next = w + STEP_MAX;
        else if (next < w - STEP_MAX) next = w - STEP_MAX;
        if (solve.hasLo && solve.hasHi && (next <= solve.wLo || next >= solve.wHi)) {
            next = (solve.wLo + solve.wHi) / 2;
        }
        (solve.wPrev, solve.vPrev, solve.hasPrev, solve.w) = (w, v, true, next);
    }

    /// @param curve The re-solved invariant.
    /// @param k0 The probed point's `K0` (WAD).
    /// @param lowerX0 Whether the point sits on the `x0 < x1` side of the peg.
    /// @return beyond_ Whether the point's smaller balance rounds to zero per unit of `D` (no spot is computable).
    /// @return p_ The marginal spot at the point (`getP` space, WAD); zero when `beyond_`.
    /// @return u0_ The point's coin0 balance over `D` (WAD).
    /// @return u1_ The point's coin1 balance over `D` (WAD).
    function _probe(Curve memory curve, uint256 k0, bool lowerX0)
        private
        pure
        returns (bool beyond_, uint256 p_, uint256 u0_, uint256 u1_)
    {
        if (k0 < K0_MIN) return (true, 0, 0, 0);
        (u0_, u1_) = _unitPointAt(curve, k0, lowerX0);
        if (u0_ == 0 || u1_ == 0) return (true, 0, u0_, u1_);
        p_ = CryptoSwapMath._getPUnit(curve.gamma, curve.nnag2, k0, u0_, u1_);
    }

    /// @param p A probed marginal spot (WAD).
    /// @return v_ Its chart coordinate `ln|ln p|` (WAD): {V_FLOOR} on the peg, {V_CEIL} for a spot below one wei,
    /// which only a probe past a `p < 1` target can reach.
    function _chartV(uint256 p) private pure returns (int256 v_) {
        if (p == 0) return V_CEIL;
        int256 l = FixedPointMathLib.lnWad(SafeCastLib.toInt256(p));
        v_ = l == 0 ? V_FLOOR : FixedPointMathLib.lnWad(_abs(l));
    }

    /// @notice The invariant's point at a `K0` per unit of `D`, closed-form.
    /// @param curve The re-solved invariant.
    /// @param k0 The point's `K0` (WAD, `0 < k0 <= WAD`).
    /// @param lowerX0 Whether to take the `x0 < x1` root.
    /// @return u0_ The coin0 balance over `D` (WAD).
    /// @return u1_ The coin1 balance over `D` (WAD).
    function _unitPointAt(Curve memory curve, uint256 k0, bool lowerX0)
        private
        pure
        returns (uint256 u0_, uint256 u1_)
    {
        (uint256 sigma, uint256 root) = _sigmaRoot(curve, k0);
        uint256 high = (sigma + root) / 2;
        // the small root from u0·u1 = K0/4, not (sigma − root)/2, which cancels far from the peg
        uint256 low = k0.fullMulDiv(WAD, 4 * high);
        (u0_, u1_) = lowerX0 ? (low, high) : (high, low);
    }

    /// @param curve The re-solved invariant.
    /// @param k0 The point's `K0` (WAD, `0 < k0 <= WAD`).
    /// @return sigma_ The balance sum over `D` (WAD).
    /// @return root_ `√(sigma² − K0)` (WAD): the balances over `D` are `(sigma ± root)/2`.
    function _sigmaRoot(Curve memory curve, uint256 k0) private pure returns (uint256 sigma_, uint256 root_) {
        // for Curve V2 with N = 2 at fixed D: K = A·K0·γ²/(γ+1−K0)² with A = ann/(4·A_MULTIPLIER), and
        // S/D = 1 + (1−K0)/(4K) = 1 + (1−K0)·(γ+1−K0)²·A_MULTIPLIER/(ann·K0·γ²)
        uint256 g1k0 = curve.gamma + WAD - k0;
        uint256 excess = (WAD - k0).fullMulDiv(g1k0, curve.gamma).fullMulDiv(g1k0, curve.gamma);
        sigma_ = WAD + excess.fullMulDiv(A_MULTIPLIER * WAD, curve.ann * k0);
        // σ ≥ 1 ≥ √K0 keeps the radicand non-negative
        root_ = FixedPointMathLib.sqrtWad(sigma_.fullMulDiv(sigma_, WAD) - k0);
    }

    /// @param s A signed curve coordinate (WAD).
    /// @return k0_ The `K0` at `s` (WAD): `a·(2 − a)` with `a = e^−|s|`, so the peg (`s = 0`) sits at `K0 = 1`.
    function _k0At(int256 s) private pure returns (uint256 k0_) {
        uint256 a = SafeCastLib.toUint256(FixedPointMathLib.expWad(s < 0 ? s : -s));
        k0_ = a * (2 * WAD - a) / WAD;
        require(k0_ != 0, UniPoolCapacityModelCurveDomain());
    }

    /// @param k0 A point's `K0` (WAD).
    /// @param lowerX0 Whether the point sits on the `x0 < x1` side of the peg.
    /// @return s_ The point's signed curve coordinate `±ln(1 − √(1 − K0))` (WAD), the inverse of {_k0At}.
    function _coordinate(uint256 k0, bool lowerX0) private pure returns (int256 s_) {
        if (k0 >= WAD) return 0;
        int256 lnA = FixedPointMathLib.lnWad(SafeCastLib.toInt256(WAD - FixedPointMathLib.sqrtWad(WAD - k0)));
        s_ = lowerX0 ? lnA : -lnA;
    }

    /// @param pair The querying pair.
    /// @param isOrder Whether the query is in the order domain.
    /// @param isToken0 The query's side.
    /// @param tick The query's tick.
    /// @return hints_ The packed leg hints stored for the query this transaction (0 = none).
    function _hints(address pair, bool isOrder, bool isToken0, int24 tick) private view returns (uint256 hints_) {
        bytes32 slot = _hintSlot(pair, isOrder, isToken0, tick);
        assembly ("memory-safe") {
            hints_ := tload(slot)
        }
    }

    /// @param pair A pair.
    /// @return slot_ The pair's transient armed flag: set once hints were stored for it this transaction.
    function _armedSlot(address pair) private pure returns (bytes32 slot_) {
        slot_ = HINTS_TSLOT ^ bytes32(uint256(uint160(pair)));
    }

    /// @param pair The querying pair.
    /// @param isOrder Whether the query is in the order domain.
    /// @param isToken0 The query's side.
    /// @param tick The query's tick.
    /// @return slot_ The query's transient hint slot.
    function _hintSlot(address pair, bool isOrder, bool isToken0, int24 tick) private pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(HINTS_TSLOT, pair, isOrder, isToken0, tick));
    }

    /// @param p A probed marginal spot (WAD).
    /// @param pStar The target marginal spot (WAD).
    /// @return within_ Whether `p` is within `pStar/TOLERANCE_DEN` of the target.
    function _within(uint256 p, uint256 pStar) private pure returns (bool within_) {
        within_ = _absDiff(p, pStar) * TOLERANCE_DEN <= pStar;
    }

    /// @param p A probed marginal spot (WAD).
    /// @param pStar The target marginal spot (WAD).
    /// @return within_ Whether `p` is within `pStar/SEARCH_DEN` of the target.
    function _withinSearch(uint256 p, uint256 pStar) private pure returns (bool within_) {
        within_ = _absDiff(p, pStar) * SEARCH_DEN <= pStar;
    }

    /// @param a One value.
    /// @param b The other value.
    /// @return diff_ The absolute difference.
    function _absDiff(uint256 a, uint256 b) private pure returns (uint256 diff_) {
        diff_ = a > b ? a - b : b - a;
    }

    /// @param a One value.
    /// @param b The other value.
    /// @return diff_ The absolute difference.
    function _absDiff(int256 a, int256 b) private pure returns (uint256 diff_) {
        diff_ = SafeCastLib.toUint256(a > b ? a - b : b - a);
    }

    /// @param a A value.
    /// @return abs_ Its absolute value.
    function _abs(int256 a) private pure returns (int256 abs_) {
        abs_ = a < 0 ? -a : a;
    }
}
