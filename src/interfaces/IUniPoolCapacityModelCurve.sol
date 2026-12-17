// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { ICapacityModel } from "./ICapacityModel.sol";

/**
 * @title Curve Capacity Model Interface
 * @notice The {UniPoolCapacityModelCurve} surface beyond {ICapacityModel}: both legs in their REVERTING form —
 * external only so the {ICapacityModel} legs can wrap them in a failure-as-value self-staticcall, and so a caller
 * can observe why a state prices at zero.
 */
interface IUniPoolCapacityModelCurve is ICapacityModel {
    /**
     * @notice The borrow capacities solved on the live invariant, scaled by the lent-escrow factor
     * ({UniPoolCapacityScale}); reverts on ANY curve-domain or solver failure.
     * @param ctx The pricing context provided by the pair.
     * @return tickCap_ The gross capacity at `ctx.tick`.
     * @return rangeCap_ The gross capacity over the range; 0 when the range is empty.
     */
    function curveBorrowCapacities(BorrowCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice The lent-order capacities solved on the live invariant at the orders' static ladder; reverts on ANY
     * curve-domain or solver failure.
     * @param ctx The pricing context provided by the pair.
     * @return tickCap_ The gross lent capacity at `ctx.tick`.
     * @return rangeCap_ The gross lent capacity over the range; 0 when the range is empty.
     */
    function curveOrderCapacities(OrderCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice One capacity hint: the four legs' `K0` (WAD, 64 bits each, 0 = no point) of one query, as
     * {curveBorrowHints} / {curveOrderHints} record them on the state the query will price.
     * @param isOrder Whether the hint serves the order domain (else the borrow domain).
     * @param isToken0 The query's side (`isToken0` for a borrow, `inputIsToken0` for an order).
     * @param tick The query's tick.
     * @param legs Leg 0 = tick lower, 1 = tick upper, 2 = range lower, 3 = range upper.
     */
    struct CapacityHint {
        bool isOrder;
        bool isToken0;
        int24 tick;
        uint256 legs;
    }

    /**
     * @notice Stores hints for `pair`'s capacity queries for the rest of the transaction (transient, untrusted).
     * @dev Read by the pair's gates only; transaction-scoped, keyed by pair, domain, side and tick.
     * @param pair The pair whose queries the hints serve.
     * @param hints The hints.
     */
    function setCapacityHints(address pair, CapacityHint[] calldata hints) external;

    /**
     * @notice {curveBorrowCapacities} priced at the hinted points; reverts unless EVERY leg's hint is certified.
     * @dev A zero `hints`, which the gate never sends, rejects nothing: it runs {curveBorrowHints}' recording solve
     * and prices each leg at its target moved inward.
     * @param ctx The pricing context provided by the pair.
     * @param hints The packed leg hints ({CapacityHint.legs}).
     * @return tickCap_ The gross capacity at `ctx.tick`.
     * @return rangeCap_ The gross capacity over the range; 0 when the range is empty.
     */
    function curveBorrowCapacitiesHinted(BorrowCapacityContext calldata ctx, uint256 hints)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice {curveOrderCapacities} priced at the hinted points; reverts unless EVERY leg's hint is certified.
     * @dev A zero `hints` runs {curveOrderHints}' recording solve instead, as {curveBorrowCapacitiesHinted}.
     * @param ctx The pricing context provided by the pair.
     * @param hints The packed leg hints ({CapacityHint.legs}).
     * @return tickCap_ The gross lent capacity at `ctx.tick`.
     * @return rangeCap_ The gross lent capacity over the range; 0 when the range is empty.
     */
    function curveOrderCapacitiesHinted(OrderCapacityContext calldata ctx, uint256 hints)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice Hints {curveBorrowCapacitiesHinted} certifies for `ctx`: each leg solved at a target moved inward.
     * @dev A leg whose moved target reaches the peg's window or crosses the peg records 0, and the hinted query
     * rejects a zero lane: that hint costs the gate its rejected attempt, then the unhinted search answers (gas only).
     * @param ctx The pricing context the pair will build.
     * @return hints_ The packed leg hints ({CapacityHint.legs}).
     */
    function curveBorrowHints(BorrowCapacityContext calldata ctx) external pure returns (uint256 hints_);

    /**
     * @notice Hints {curveOrderCapacitiesHinted} certifies for `ctx`: each leg solved at a target moved inward.
     * @dev A near-peg leg records 0 and its hint falls back to the unhinted search, as in {curveBorrowHints}.
     * @param ctx The pricing context the pair will build.
     * @return hints_ The packed leg hints ({CapacityHint.legs}).
     */
    function curveOrderHints(OrderCapacityContext calldata ctx) external pure returns (uint256 hints_);

    /**
     * @notice The context's invariant (the pair's solve, or re-solved from the reserves), carrying up to two exact
     * points that seed the next solve, on the `(w, v) = (ln|s|, ln|ln p|)` chart.
     * @param ann The pre-scaled amplification.
     * @param gamma The gamma (WAD).
     * @param d The invariant `D` (WAD value units).
     * @param nnag2 `4·A·gamma²` (1e36 precision), hoisted out of every probe's spot.
     * @param wNear The latest exact point's `w` (WAD): the live point before any solve.
     * @param vNear That point's `v` (WAD).
     * @param wFar The previous exact point's `w` (WAD).
     * @param vFar That point's `v` (WAD).
     * @param seeds How many of the two points are set (0, 1 or 2).
     */
    struct Curve {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 nnag2;
        int256 wNear;
        int256 vNear;
        int256 wFar;
        int256 vFar;
        uint256 seeds;
    }

    /**
     * @notice One balance-at-price search on the `(w, v)` chart.
     * @param pStar The target marginal spot (`getP` space, WAD).
     * @param vStar The target's `v = ln|ln pStar|` (WAD).
     * @param upper Whether the target sits on the `x0 > x1` side of the peg (`pStar > 1`).
     * @param slope The base secant slope (WAD): the seeds' slope, else the chart's slope through the bend.
     * @param w The current guess (WAD).
     * @param wPrev The previous point's `w` (WAD).
     * @param vPrev The previous point's `v` (WAD).
     * @param hasPrev Whether a previous point exists.
     * @param wLo The largest probed `w` short of the target (WAD).
     * @param hasLo Whether `wLo` is set.
     * @param wHi The smallest probed `w` past the target (WAD).
     * @param hasHi Whether `wHi` is set.
     * @param u0 The accepted point's coin0 balance over `D` (WAD).
     * @param u1 The accepted point's coin1 balance over `D` (WAD).
     */
    struct Solve {
        uint256 pStar;
        int256 vStar;
        bool upper;
        int256 slope;
        int256 w;
        int256 wPrev;
        int256 vPrev;
        bool hasPrev;
        int256 wLo;
        bool hasLo;
        int256 wHi;
        bool hasHi;
        uint256 u0;
        uint256 u1;
    }

    /**
     * @notice One hinted or recording query's hint traffic.
     * @param legs The packed leg hints to certify (0 = a recording query: the searched points are recorded).
     * @param recorded The recorded leg hints.
     */
    struct HintRun {
        uint256 legs;
        uint256 recorded;
    }

    /**
     * @notice A solved point on the invariant.
     * @param x0 The coin0 value-unit balance.
     * @param x1 The coin1 value-unit balance.
     */
    struct Point {
        uint256 x0;
        uint256 x1;
    }
}
