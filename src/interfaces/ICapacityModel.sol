// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { TickGrid } from "../UniPoolTypes.sol";

/**
 * @title Capacity Model Interface
 * @notice The single interface every pluggable capacity model implements: one contract, one storage slot
 * ({IUniPoolPair.setCapacityModel}), one factory default — pricing the per-tick BORROW shape and the per-tick
 * LENT-ORDER shape. One slot means a model swap re-prices both domains ATOMICALLY: the coherence guarantee
 * (borrow gating and order admission can never disagree about tick depth) is bought with the loss of independent
 * per-domain swappability.
 * @dev The two domains keep SEPARATE trust envelopes and SEPARATE contexts: the tick ladders differ — a borrow
 * tick is a liquidation price `e^(tick·lnBase)·RAY/M` that drifts with accrued interest, an order tick is the static
 * `B = e^(tick·lnBase)` a fill executes at — so the same `int24` denotes different prices and the contexts must not
 * be merged. What they DO share is the {CurveSnapshot} substrate and the pair's tick grid (`lnBase`, the domain and
 * the range size), which is why one contract serves both without either domain borrowing the other's semantics.
 *
 * BORROW TRUST ENVELOPE — the model shapes the DISTRIBUTION of capacity across ticks, never the solvency
 * envelope: the pair's global `sideCap` gate runs on every borrow regardless of the model's output, the pair
 * subtracts the already-borrowed tick amounts itself, and repay/liquidation/cancel never consult the model. A
 * faulty or malicious model can therefore only misprice NEW borrows within the global cap and the destinations of
 * {IUniPoolPair.moveLoanTick} in both directions (or revert and pause them, curable via
 * {IUniPoolPair.setCapacityModel}) — it can neither mint capacity beyond `sideCap` nor block any other exit.
 * A model sizes on `curve`, the grid, the ticks, the multiplier and the bps, and on ONE escrow term: it scales both
 * gross borrow caps by `sideCap` over the reserve-only bucket `reserve · borrowLimitBps / BPS`
 * ({UniPoolCapacityScale}), so the lent escrow widens every tick and range in proportion to the capacity it adds.
 * The pair holds the curve, and the borrowed token's lent escrow, for the rest of a transaction that booked debt (a
 * later burn or lent exit is refused); an unlend or an order exit in a later one is gated by the side cap alone and can
 * take back part of the escrow that scale was sized on.
 *
 * ORDER TRUST ENVELOPE — the model shapes the DISTRIBUTION of the lend budget across ticks, never its size: the
 * pair's global lend budget (`lendFactorBps·pricingReserve/BPS`, shared with loan collateral and standalone
 * supply) is enforced on every placement INDEPENDENTLY of the model's output, the pair subtracts the
 * already-resting lent principal itself, and the model is consulted at PLACEMENT ONLY. Fills, cancels and
 * collects MUST NEVER consult it — a tick's capacity legitimately shrinks under the maker after placement
 * (reserves and spot both move), so re-validating a resting order would let a shrinking curve brick maker exits.
 * NON-LENT placement never consults it either (it earns no yield and adds no borrow capacity). A faulty or
 * malicious model can therefore only misprice NEW lent placements within the global budget — it can neither mint
 * budget nor block any exit.
 *
 * The core only ever calls through this interface; a model exposing EXTRA externals is fine and deliberate (see
 * {IUniPoolCapacityModelCurve}) — the discipline is on the core's side, not a ban on the model's.
 */
interface ICapacityModel {
    /**
     * @notice The pair's live Curve V2 state, threaded verbatim into every capacity domain's context.
     * @dev CANONICAL 0/1 orientation throughout: `priceScale` and the precisions are coin-indexed, so the reserves are
     * too. Resolving "the side being priced vs the other side" is DOMAIN policy (borrowed/collateral for a loan,
     * input/output for an order) and lives in the per-domain context, never here. Every field is committed pair state
     * or the pair's own solve of it, so a model stays `pure` and an off-chain caller can price a synthetic snapshot
     * (with `invariantD` zero).
     * @param reserve0 The token0 pricing reserve (raw token0 units).
     * @param reserve1 The token1 pricing reserve (raw token1 units).
     * @param ann The Curve V2 pre-scaled amplification `A·N^N·A_MULTIPLIER`, RAMP-INTERPOLATED at call time
     * ({UniPoolPairRamp._currentAGamma}) so a capacity model tracks an in-flight ramp continuously.
     * @param gamma The Curve V2 gamma (WAD), ramp-interpolated at call time.
     * @param priceScale The Curve V2 price scale (WAD, coin0 per coin1).
     * @param precision0 The token0 precision multiplier to 18 decimals (`10^(18 − decimals0)`).
     * @param precision1 The token1 precision multiplier to 18 decimals (`10^(18 − decimals1)`).
     * @param invariantD The invariant `D` (WAD value units). In a {BorrowCapacityContext}: the pair's own solve of
     * these reserves under `(ann, gamma)`, the same for the borrow gate and its preview, which a model may price on
     * as-is; zero when none is supplied. In an {OrderCapacityContext}: the pair's checkpoint, a Newton warm start
     * ONLY — a model re-solves `D` from the reserves and never trusts it.
     */
    struct CurveSnapshot {
        uint128 reserve0;
        uint128 reserve1;
        uint256 ann;
        uint256 gamma;
        uint256 priceScale;
        uint256 precision0;
        uint256 precision1;
        uint256 invariantD;
    }

    /**
     * @notice The pair-provided pricing context for one capacity query (one side, one liquidation tick).
     * @param curve The pair's live Curve V2 state ({CurveSnapshot}, canonical 0/1 orientation).
     * @param isToken0 Whether token0 is being borrowed — resolves `curve`'s canonical reserves into
     * borrowed/collateral for this query.
     * @param grid The pair's tick grid ({TickMath}), on which every tick of this context prices.
     * @param tick The requested liquidation tick.
     * @param rangeLower The lower bound (inclusive) of the tick range containing `tick`, already truncated by the
     * pair to the first non-liquidatable tick.
     * @param rangeUpper The upper bound (exclusive) of the tick range; `rangeLower >= rangeUpper` means the range is
     * EMPTY (no valid tick to borrow on) and the model MUST return `rangeCap == 0`.
     * @param currentTick The current tick of the side's lending price (band-priced, borrower-favored).
     * @param borrowLimitBps The pair's borrow limit on the reserve bucket (bps): with the borrowed side's reserve, the
     * lent-escrow scale's denominator `reserve · borrowLimitBps / BPS` ({UniPoolPairAvailability._calcMaxBorrowable}).
     * @param maxBorrowPerTickBps The pair's maximum borrow ratio per tick, relative to the tick's liquidity.
     * @param maxBorrowPerTickRangeBps The pair's maximum borrow ratio per tick range.
     * @param interestMultiplier The borrowed side's interest multiplier (RAY) — pins the LIQUIDATION price map
     * `e^(tick·lnBase)·RAY/M`; the order domain's static `B` has no such term, which is why the two contexts differ.
     * @param sideCap The side's TOTAL global borrow capacity ({UniPoolPairAvailability._calcSideCap}, floored: the
     * lent principal counted up to the lend budget) — the hard envelope the pair enforces independently of this
     * model, and the lent-escrow scale's numerator.
     */
    struct BorrowCapacityContext {
        CurveSnapshot curve;
        bool isToken0;
        TickGrid grid;
        int24 tick;
        int24 rangeLower;
        int24 rangeUpper;
        int24 currentTick;
        uint16 borrowLimitBps;
        uint32 maxBorrowPerTickBps;
        uint32 maxBorrowPerTickRangeBps;
        uint256 interestMultiplier;
        uint256 sideCap;
    }

    /**
     * @notice Computes the gross borrow capacity for a liquidation tick and for its containing tick range — the
     * curve's depth times the per-tick ratio, scaled by the lent-escrow factor ({UniPoolCapacityScale}) — BEFORE
     * existing borrows are subtracted (the pair nets `TickData.amount` itself).
     * @dev Round DOWN; prices are interest-only (`Y ≡ RAY`). The pair's previews read it, its gates the For door.
     * @param ctx The pricing context provided by the pair.
     * @return tickCap_ The gross capacity at `ctx.tick`.
     * @return rangeCap_ The gross capacity over `[ctx.rangeLower, ctx.rangeUpper)`; 0 when the range is empty.
     */
    function grossBorrowCapacity(BorrowCapacityContext calldata ctx)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice {grossBorrowCapacity} for a gate, or a lower bound of it when that bound already admits both needs.
     * @dev A revert blocks the borrow or the loan-tick move it gates (never a repay or a liquidation).
     * @param ctx The pricing context provided by the pair.
     * @param needOnTick The tick capacity the gate needs: the request plus the tick's outstanding principal.
     * @param needInRange The range capacity the gate needs: the request plus the range's outstanding principal.
     * @return tickCap_ The gross capacity at `ctx.tick`, or a lower bound of it.
     * @return rangeCap_ The gross capacity over the range, or a lower bound of it.
     */
    function grossBorrowCapacityFor(BorrowCapacityContext calldata ctx, uint256 needOnTick, uint256 needInRange)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice The pair-provided pricing context for one order-capacity query (one side, one execution tick).
     * @param curve The pair's live Curve V2 state ({CurveSnapshot}, canonical 0/1 orientation).
     * @param inputIsToken0 Whether the maker's INPUT (sold) token is token0 — resolves `curve`'s canonical reserves
     * into input/output AND picks the resting side: a token0-sell rests BELOW spot and fills on a FALLING spot, a
     * token1-sell rests ABOVE and fills on a rising spot.
     * @param grid The pair's tick grid ({TickMath}), on which every tick of this context prices.
     * @param tick The requested execution tick, whose STATIC price `B = e^(tick·lnBase)` is the fill price.
     * @param rangeLower The lower bound (inclusive) of the tick range containing `tick`.
     * @param rangeUpper The upper bound (exclusive) of the tick range; `rangeLower >= rangeUpper` means the range is
     * EMPTY and the model MUST return `rangeCap == 0`. The pair does NOT truncate this range at the spot frontier
     * (unlike the borrow gate's liquidation truncation) — the anti-crossed gate already rejects a traversed tick at
     * placement, and leaving the range whole keeps it aligned with the resting principal the pair nets off it.
     * @param maxLentOrderPerTickBps The pair's EFFECTIVE maximum lent-order ratio per tick, relative to the
     * tick's depth (`lentOrderFactorBps·maxBorrowPerTickBps/BPS` — the borrow gate's tick shape scaled by the
     * pair's lent-order factor).
     * @param maxLentOrderPerTickRangeBps The pair's effective maximum lent-order ratio per tick range
     * (`lentOrderFactorBps·maxBorrowPerTickRangeBps/BPS`).
     */
    struct OrderCapacityContext {
        CurveSnapshot curve;
        bool inputIsToken0;
        TickGrid grid;
        int24 tick;
        int24 rangeLower;
        int24 rangeUpper;
        uint32 maxLentOrderPerTickBps;
        uint32 maxLentOrderPerTickRangeBps;
    }

    /**
     * @notice Computes the gross LENT-order capacity for an execution tick and for its containing tick range, BEFORE
     * the already-resting lent principal is subtracted (the pair nets the exec buckets itself), in the maker's raw
     * INPUT-token units.
     * @dev Round DOWN; prices are the static `B` (no multiplier). The pair's previews read it, its gate the For door.
     * @param ctx The pricing context provided by the pair.
     * @return tickCap_ The gross lent capacity at `ctx.tick`.
     * @return rangeCap_ The gross lent capacity over `[ctx.rangeLower, ctx.rangeUpper)`; 0 when the range is empty.
     */
    function grossOrderCapacity(OrderCapacityContext calldata ctx)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_);

    /**
     * @notice {grossOrderCapacity} for a gate, or a lower bound of it when that bound already admits both needs.
     * @dev A revert blocks the lent placement it gates (never a fill, a cancel, a collect or a non-lent placement).
     * @param ctx The pricing context provided by the pair.
     * @param needOnTick The tick capacity the gate needs: the request plus the tick's resting lent principal.
     * @param needInRange The range capacity the gate needs: the request plus the range's resting lent principal.
     * @return tickCap_ The gross lent capacity at `ctx.tick`, or a lower bound of it.
     * @return rangeCap_ The gross lent capacity over the range, or a lower bound of it.
     */
    function grossOrderCapacityFor(OrderCapacityContext calldata ctx, uint256 needOnTick, uint256 needInRange)
        external
        view
        returns (uint256 tickCap_, uint256 rangeCap_);
}
