// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { TickMath } from "./TickMath.sol";
import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { BPS, PIPS, RAY, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairEffectiveState as EffState } from "./UniPoolPairEffectiveState.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairFlip as Flip } from "./UniPoolPairFlip.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "./UniPoolPairSweepPlan.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Swap-hook limit-order fill sweep for `UniPoolPair` (v3 execution layer).
/// @notice Fills the resting limit orders a taker swap crosses at each tick's exact static price `B`, fee-free on the
/// caller's pre-skimmed net budget, routing only the residual to the Curve V2 AMM. Invariant
/// (stale-priority): no opposing flow reaches the AMM before all better-priced resting walls, best price first,
/// within the gas cap — traversed-without-fill walls stay resting and are harvested first by the next opposing swap.
/// @dev Prices (`B`, spot, bounds) are WAD coin0/coin1; spot RISES as the token0 pricing reserve grows. Wall fills
/// are wedge-neutral — never `pricingReserve`/`reserveShares`.
library UniPoolPairSweep {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /// @notice Result of one forward-pass sweep, consumed by {UniPoolPairSwap.swap} to apply the residual + output.
    /// @param takerOut Total OUT-token the taker receives = Σ wall `filledInput` (at `B`) + curve residual output.
    /// @param residualNetIn The NET IN-token that moved the curve; `net = Σ flowUsed + residualNetIn`.
    /// @param residualOut The OUT-token the curve paid for the residual (`getDy` on the moving reserve).
    /// @param makerFeeReserved The LP-fee share redirected to the filled makers (`Σ` per-fill maker fee, reserved
    /// into `fillClaimsOwed`, or carried with a flipped tranche's proceeds into the flip cell); the caller grows the
    /// in-side reserve by `lpFee − makerFeeReserved` instead of `lpFee`.
    /// @param custodyDebit The maker-input custody the fills consume (`Σ` per-fill `orderBalance` debit). QUOTE-ONLY:
    /// the mutating pass commits it through {UniPoolPairClaim._applyFillCustody} and leaves this zero.
    /// @param lentPrincipalFilled The admitted-lent order principal the fills consume (`Σ` per-fill `lentOrderTotal`
    /// debit). Quote-only, as above.
    /// @param growthBooked The growth the fills book onto `frontedYield` (`Σ` per-fill booked leg). Quote-only.
    /// @param plan The in-path walls the split plan filled (`kStar`, 0 when none): {UniPoolPairSwap.swapWithHint}'s.
    /// @param walkEnd The spot where an anchored curve leg stopped (WAD, {UniPoolPairPriceEma._walkEndSpot}); 0 when
    /// the leg priced raw or did not run.
    struct SweepResult {
        uint256 takerOut;
        uint256 residualNetIn;
        uint256 residualOut;
        uint256 makerFeeReserved;
        uint256 custodyDebit;
        uint256 lentPrincipalFilled;
        uint256 growthBooked;
        uint256 plan;
        uint256 walkEnd;
    }

    /// @notice The single mutable pass state, threaded as one memory pointer (shallow frames, legacy codegen).
    /// @param inRemaining The taker's remaining NET IN budget (fee pre-skimmed; consumed by walls' flow + curve).
    /// @param deadBudget NON-LENT delivery sub-budget: the non-lent order floor the side can deliver; no lent fill.
    /// @param lentBudget LENT delivery sub-budget: the physical collective a lent cash cancel may draw.
    /// @param surplusBudget Surplus sub-budget: the backing surplus funding the lent fills' delivered growth.
    /// @param frontBudget Advance sub-budget ({UniPoolPairClaim.frontableCeiling}): fronts growth past the surplus.
    /// @param capacityBudget The principal-unit room the side cap leaves lent exits ({_lentExitRoom}).
    /// @param uncountedBudget The lent principal past the lend budget, which the side cap does not count.
    /// @param countedLent The lent total the side cap counts, less the counted principal the fills took (bound pass).
    /// @param headroom The side cap less the gross debt, in tokens, after the fills so far (capacity-bound pass only).
    /// @param unbookedBudget The backing surplus the growth no front books may still draw (capacity-bound pass only).
    /// @param receivableRoom The supplier-net receivable less the positive front (capacity-bound pass only).
    /// @param frontCredit The prepaid credit a booking absorbs first, `max(−frontedYield, 0)` (bound pass only).
    /// @param lendBorrowBps The pair's lent-escrow borrow fraction, hoisted once per pass.
    /// @param curve The moving Curve V2 MEMORY reserves (the caller applies the aggregate; stale fills never touch it).
    /// @param reserveD The invariant solved from `curve`'s CURRENT reserves ({UniPoolPairPriceEma.sweepBasis}), never
    /// the cached `curve.d`; zero once they move or when none is held — the residual then solves its own.
    /// @param res The accumulating {SweepResult}.
    /// @param frontBooked The fills' ledger increases on `frontedYield`, summed for the call's one `FILL` event.
    /// @param underFilled Whether a quoted sub-bucket filled short of its whole resting since the flag was cleared.
    struct Pass {
        uint256 inRemaining;
        uint256 deadBudget;
        uint256 lentBudget;
        uint256 surplusBudget;
        uint256 frontBudget;
        uint256 capacityBudget;
        uint256 uncountedBudget;
        uint256 countedLent;
        uint256 headroom;
        uint256 unbookedBudget;
        uint256 receivableRoom;
        uint256 frontCredit;
        uint256 lendBorrowBps;
        CryptoSwapMath.CurveState curve;
        uint256 reserveD;
        SweepResult res;
        uint256 frontBooked;
        bool underFilled;
    }

    /// @notice The immutable per-sweep context, packed once; `inCoin`/`outCoin` are Curve coin indices (0/1).
    /// @param isToken0Out Whether token0 is the taker OUT token (⇒ spot falls, fill the token0 grid).
    /// @param inCoin The taker IN token's Curve coin index (== maker OUTPUT side).
    /// @param outCoin The taker OUT token's Curve coin index (== maker INPUT side == the crossed exec grid).
    /// @param spot0 The RAW WAD spot captured once pre-pass — the stale classifier (stale iff `B` at-or-past `spot0`
    /// against the direction, INCLUSIVE); never a rounded spot tick, and stale fills keep it exact (off-curve).
    /// @param boundPrice The planning cutoff (WAD spot): an in-path wall priced past it is never a split-plan
    /// candidate. It does not bound the final curve residual or stale fills; live callers pass an unreachable one.
    /// @param bracketLo The reconstruction bracket's `x0` floor, solved on demand ({UniPoolPairSweepPlan._inBracket}).
    /// @param bracketHi The bracket's `x0` ceiling.
    /// @param pLoPwad The bracket's price floor (`get_p` at `bracketLo`, WAD pre-scale).
    /// @param pHiPwad The bracket's price ceiling (`get_p` at `bracketHi`, WAD pre-scale).
    /// @param precision0 The token0 raw→18-dec-value multiplier (`10^(18 − decimals0)`); the WAD tick price `B`
    /// lives on the value axis, so raw wall conversions rescale by `precision1/precision0`.
    /// @param precision1 The token1 raw→18-dec-value multiplier (`10^(18 − decimals1)`).
    /// @param lpSwapFeePipsResolved The STATIC MID LP rate `s.lpSwapFeePips` (the dynamic-fee band floor) driving the
    /// maker-fee split (0 skips it — a maker fee is a fraction of this rate on the fill's `makerOutput`). Using the
    /// mid, not the offered/charged rate, keeps `Σ makerFee ≤ lpFee` on every path (the retained lpFee is always
    /// `>= mid`).
    /// @param makerFeeLentPips The share of a lent fill's mid-rate LP fee redirected to the maker (reserve keeps rest).
    /// @param makerFeeNonLentPips The share of a non-lent fill's mid-rate LP fee redirected to the maker.
    /// @param minResidual The maker-INPUT side's placement minimum (`minTokenAmount0/1`, raw units) — the
    /// {_computeWallFill} clamp's AMOUNT-domain floor on any surviving bucket residual (the factor-domain twin
    /// is {UniPoolPairExecMath._residualKeep} at {UniPoolPairExecMath.MIN_ENTRY_FACTOR}, threaded per bucket).
    /// @param grid The pair's tick grid pricing every collected tick's `B`, read once per pass by {_preparePass}.
    /// @param planHint The caller's `kStar + 1` (0 ⇒ unhinted): where the boundary locator starts
    /// ({UniPoolPairSweepPlan.planSplit}).
    /// @param certAbove A `get_p` target at or above it is at or above `pLoPwad` (a solved curve point; 0 when none).
    /// @param certBelow A `get_p` target at or below it is at or below `pHiPwad` (a solved curve point; 0 when none).
    /// @param anchored Whether the pass's curve leg prices on the consumed band anchor's effective reserves.
    struct Ctx {
        bool isToken0Out;
        uint256 inCoin;
        uint256 outCoin;
        uint256 spot0;
        uint256 boundPrice;
        uint256 bracketLo;
        uint256 bracketHi;
        uint256 pLoPwad;
        uint256 pHiPwad;
        uint256 precision0;
        uint256 precision1;
        uint256 lpSwapFeePipsResolved;
        uint256 makerFeeLentPips;
        uint256 makerFeeNonLentPips;
        uint256 minResidual;
        TickGrid grid;
        uint256 planHint;
        uint256 certAbove;
        uint256 certBelow;
        bool anchored;
    }

    /// @notice Fills the better-priced resting exec walls at their static `B` (stale first, then in-path via the
    /// split plan) and returns the residual for the caller to apply to the pricing curve via `_mirrorSwapShares`.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param netAmountIn The taker's PRE-SKIMMED NET IN-token budget
    /// (`amountIn·(PIPS − lpFee − protocolFee)/PIPS`), fully consumed by walls + curve residual (the
    /// caller handles the fee on the whole `amountIn`).
    /// @param boundPrice The planning cutoff (WAD spot, {Ctx}); it does not bound the final curve residual (pass
    /// wide/unreachable for 2b). Stale fills are off-curve and unconstrained by it, by design.
    /// @param maxFillTicks The per-call cap on order-bearing ticks filled (already clamped to the pair's band).
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` (dynamic-fee band floor) driving the
    /// maker-fee split.
    /// @param planHint The caller's `kStar + 1` (0 ⇒ unhinted): where the boundary search starts, not what it finds.
    /// @return out_ The sweep result (taker output + residual split + maker-fee reserved).
    function sweep(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 netAmountIn,
        uint256 boundPrice,
        uint256 maxFillTicks,
        uint256 lpSwapFeePipsResolved,
        uint256 planHint
    ) public returns (SweepResult memory out_) {
        // the crossed exec grid is the taker OUT side (== the maker INPUT side): token0-out_ fills token0-sellers
        TokenStorage storage inputSide = isToken0Out ? s.token0 : s.token1;

        Ctx memory ctx;
        Pass memory p;
        (int24[] memory ticks, uint256 nTicks) = _preparePass(
            s, inputSide, isToken0Out, netAmountIn, boundPrice, maxFillTicks, lpSwapFeePipsResolved, ctx, p
        );
        ctx.planHint = planHint;

        if (nTicks != 0) {
            // whatever the pass leaves unfilled (cap, bracket, budget) stays resting — stale for the next
            // opposing swap, never a revert
            _runFillLoop(s, ctx, inputSide, ticks, nTicks, p);
            // the walls' own output: a residual the plan solved is already priced
            if (p.res.takerOut != p.res.residualOut) State._emitFillLedgers(s, inputSide, isToken0Out, p.frontBooked);
        }

        if (p.inRemaining > 0) {
            _advanceFinalResidual(ctx, p);
        }

        if (ctx.anchored && p.res.residualNetIn != 0) p.res.walkEnd = PriceEma._walkEndSpot(p.curve, isToken0Out);

        out_ = p.res;
    }

    /// @notice Fills the ONE wall resting at `tick` at its static `B` from an EXTERNAL counterparty's net budget
    /// (RFQ): the same per-tick fill as the swap sweep, off-curve, wherever the spot sits relative to `B`.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the filler's OUT token (== the maker INPUT grid — {sweep}'s convention).
    /// @param tick The exec tick to fill (reverts {TickMath.TickMathInvalidTick} outside the grid's closed
    /// `[minTick, maxTick]`; `maxTick` prices but holds no wall).
    /// @param netAmountIn The filler's PRE-SKIMMED NET IN-token budget (same basis as {sweep}).
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` (dynamic-fee band floor) driving the
    /// maker-fee split.
    /// @return takerOut_ The maker-input (OUT token) amount filled to the caller.
    /// @return netUsed_ The NET IN-token amount actually consumed (the fills' flow; `<= netAmountIn`).
    /// @return makerFeeReserved_ The LP-fee share redirected to the filled makers (into `fillClaimsOwed` or the flip
    /// cell).
    function fillAtTick(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        int24 tick,
        uint256 netAmountIn,
        uint256 lpSwapFeePipsResolved
    ) public returns (uint256 takerOut_, uint256 netUsed_, uint256 makerFeeReserved_) {
        // domain-validate the tick BEFORE the side short-circuits, so an out-of-domain tick always reverts
        // {TickMath.TickMathInvalidTick} (the interface contract) instead of surfacing as a no-liquidity zero
        uint256 b = TickMath._calcPriceAtTick(tick, s.tickGrid);
        TokenStorage storage inputSide = isToken0Out ? s.token0 : s.token1;
        Ctx memory ctx;
        Pass memory p;
        if (!_prepareTickFill(s, inputSide, isToken0Out, netAmountIn, lpSwapFeePipsResolved, ctx, p)) {
            return (0, 0, 0);
        }
        _fillTick(s, ctx, inputSide, tick, b, p);
        if (p.res.takerOut != 0) State._emitFillLedgers(s, inputSide, isToken0Out, p.frontBooked);
        takerOut_ = p.res.takerOut;
        netUsed_ = netAmountIn - p.inRemaining;
        makerFeeReserved_ = p.res.makerFeeReserved;
    }

    /// @notice Builds the fill context and the delivery budgets for {fillAtTick} and
    /// {UniPoolPairSweepInverse.quoteFillAtTick}, which fill at once; false on the zero-escrow / zero-budget
    /// short-circuits.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side (== the taker OUT side).
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param netAmountIn The filler's PRE-SKIMMED NET IN-token budget.
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` driving the maker-fee split (0 skips it).
    /// @param ctx The immutable fill context, filled in place.
    /// @param p The mutable pass state, filled in place.
    /// @return ok_ False when nothing can fill on this side (short-circuit).
    function _prepareTickFill(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        bool isToken0Out,
        uint256 netAmountIn,
        uint256 lpSwapFeePipsResolved,
        Ctx memory ctx,
        Pass memory p
    ) internal view returns (bool ok_) {
        ok_ = _prepareFillContext(s, inputSide, isToken0Out, netAmountIn, lpSwapFeePipsResolved, ctx, p)
            && _prepareDeliveryBudgets(s, inputSide, ctx, p);
    }

    /// @notice Re-prices a pass's receivable-backed budgets on a parked verdict this transaction has not recorded: the
    /// fill quote's projection of the one the fill's own preamble records.
    /// @param inputSide The maker INPUT side (== the taker OUT side).
    /// @param p The pass state, its delivery budgets read; its front budget and receivable room are re-priced in place.
    function _parkDeliveryBudgets(TokenStorage storage inputSide, Pass memory p) internal view {
        if (p.lentBudget == 0) return;
        // a parked verdict only zeroes the receivable: the front budget is the parked ceiling, and the room is too
        // where the capacity-bound pass armed it, while an unarmed room stays 0
        uint256 receivableRoom;
        (p.frontBudget,, receivableRoom) = Claim._frontableAndHeadroomAt(inputSide, p.lentBudget, true);
        p.receivableRoom = FixedPointMathLib.min(p.receivableRoom, receivableRoom);
    }

    /// @notice Builds the fill context, SINGLE-SOURCED for {_prepareTickFill} and {_preparePass} (which adds the
    /// curve, the spot classifier and the tick collection); false on the zero-escrow short-circuit.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side (== the taker OUT side).
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param netAmountIn The filler's PRE-SKIMMED NET IN-token budget.
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` driving the maker-fee split (0 skips it).
    /// @param ctx The immutable fill context, filled in place.
    /// @param p The mutable pass state; its `inRemaining` is filled in place.
    /// @return ok_ False when no order escrow rests on this side (short-circuit).
    function _prepareFillContext(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        bool isToken0Out,
        uint256 netAmountIn,
        uint256 lpSwapFeePipsResolved,
        Ctx memory ctx,
        Pass memory p
    ) private view returns (bool ok_) {
        ctx.isToken0Out = isToken0Out;
        ctx.inCoin = isToken0Out ? 1 : 0;
        ctx.outCoin = isToken0Out ? 0 : 1;
        ctx.precision0 = s.precision0;
        ctx.precision1 = s.precision1;
        ctx.lpSwapFeePipsResolved = lpSwapFeePipsResolved;
        // spot0/boundPrice/curve are the pass preparation's: the single-tick path has no curve legs or stale
        // classification and leaves them zero
        p.inRemaining = netAmountIn;

        // zero-order-escrow short-circuit: orderBalance is exactly the makers' escrow on this grid — zero means
        // nothing can fill, so the pass skips the edge-to-edge collection (a nonzero aggregate with an empty bitmap
        // just finds nothing — benign)
        ok_ = inputSide.orderBalance != 0;
    }

    /// @notice Reads the delivery budgets and the wall-pricing fields, SINGLE-SOURCED for {_prepareTickFill} and the
    /// sweep's fill loops, which read them at the first wall they reach; false on the zero-budget short-circuit.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side (== the taker OUT side).
    /// @param ctx The fill context; its wall-pricing fields are filled in place.
    /// @param p The pass state; its delivery budgets are filled in place.
    /// @return ok_ False when no wall can fill on this side (short-circuit).
    function _prepareDeliveryBudgets(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        Ctx memory ctx,
        Pass memory p
    ) internal view returns (bool ok_) {
        uint256 receivableRoom;
        (p.deadBudget, p.lentBudget, p.surplusBudget, p.frontBudget, p.capacityBudget, receivableRoom) =
            Claim.sweepBudgets(inputSide);
        if (p.deadBudget == 0 && p.lentBudget == 0) {
            return false;
        }
        p.lendBorrowBps = s.lendBorrowBps;
        if (p.lentBudget != 0) {
            if (p.lendBorrowBps == 0) {
                p.capacityBudget = Availability._withinSideCap(inputSide) ? type(uint256).max : 0;
            } else if (Utils._debtBookedOn(ctx.isToken0Out)) {
                // a loan of this token booked earlier in this transaction was sized on capacity the resting lent
                // principal adds: none of it fills in it, so the lent sub-buckets stay resting and the swap goes on
                p.capacityBudget = 0;
            } else {
                // round DOWN (favour the pool): a lower bound of the exit room, enough to decide the lift
                if (p.capacityBudget.fullMulDiv(BPS, p.lendBorrowBps) >= _lentValueCharge(inputSide, p.lendBorrowBps)) {
                    p.capacityBudget = type(uint256).max;
                } else {
                    (p.capacityBudget, p.uncountedBudget, p.countedLent, p.headroom) =
                        _lentExitRoom(inputSide, s.borrowLimitBps, p.lendBorrowBps);
                    p.unbookedBudget = p.surplusBudget;
                    p.receivableRoom = receivableRoom;
                    int256 front = inputSide.frontedYield;
                    // SAFETY: negated only when negative, inside int128
                    // forge-lint: disable-next-line(unsafe-typecast)
                    if (front < 0) p.frontCredit = uint256(-front);
                }
            }
        }
        // wall-pricing fields, read past the zero-budget short-circuit: only a priced wall reads them, and a swap
        // reads the `minTokenAmount` slot nowhere else (cold)
        ctx.makerFeeLentPips = s.makerFeeLentPips;
        ctx.makerFeeNonLentPips = s.makerFeeNonLentPips;
        ctx.minResidual = ctx.isToken0Out ? s.minTokenAmount0 : s.minTokenAmount1;
        ok_ = true;
    }

    /// @notice ONE preparation path for BOTH {sweep} and {UniPoolPairSweepInverse.quoteSweep} (a quote can never read a
    /// different budget/spot/collection than the execution), its context from {_prepareFillContext}; the walk reads
    /// the delivery budgets at the first wall it reaches ({_prepareDeliveryBudgets}). `nTicks_ == 0` on a
    /// short-circuit ⇒ skip the fill loop.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param netAmountIn The taker's PRE-SKIMMED NET IN-token budget.
    /// @param boundPrice The planning cutoff (WAD spot, {Ctx}); the final curve residual is not bounded by it.
    /// @param maxFillTicks The per-call cap on collected order-bearing ticks (already clamped to the pair's band).
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` driving the maker-fee split (0 skips it).
    /// @param ctx The immutable sweep context, filled in place.
    /// @param p The mutable pass state, filled in place.
    /// @return ticks_ The collected ticks in best-price-first order (empty on a short-circuit).
    /// @return nTicks_ The number of collected ticks (0 on a short-circuit).
    function _preparePass(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        bool isToken0Out,
        uint256 netAmountIn,
        uint256 boundPrice,
        uint256 maxFillTicks,
        uint256 lpSwapFeePipsResolved,
        Ctx memory ctx,
        Pass memory p
    ) internal view returns (int24[] memory ticks_, uint256 nTicks_) {
        ctx.boundPrice = boundPrice;
        // curve legs price on the band execution basis: the surplus vs raw pricing stays in the out-side reserve
        bool spotOk = _readBasis(s, isToken0Out, ctx, p);
        // ONE source for the context, the single-tick fill's: same fields, same zero-order-escrow short-circuit (the
        // walls stay resting AND senior)
        if (!_prepareFillContext(s, inputSide, isToken0Out, netAmountIn, lpSwapFeePipsResolved, ctx, p)) {
            return (ticks_, 0);
        }
        // stale classifier: the RAW WAD spot, never a rounded spot tick (a rounded tick would mis-classify the
        // chunk between B(spotTick) and spot and cost the taker (spot − B) on it). Failure-as-value: a
        // one-sided drain classifies via the extreme-spot sentinel — the dead side's walls stay stale/harvestable
        // (terminal-revival harvest after full insolvency); an unclassifiable curve skips the wall pass, walls stay
        // resting AND senior
        if (!spotOk) {
            return (ticks_, 0);
        }
        // best-price-first from the grid edge: the stale prefix first, then the in-path region in crossing order
        ctx.grid = s.tickGrid;
        (ticks_, nTicks_) = _collectCrossedTicks(inputSide, !isToken0Out, maxFillTicks, ctx.grid);
        // SAFETY: shortens the array to the `nTicks_` entries written (it was allocated at `maxFillTicks`), so
        // {UniPoolPairSweepPlan.planSplit}'s arguments carry no unwritten tail; nothing reads past `nTicks_`
        assembly ("memory-safe") {
            mstore(ticks_, nTicks_)
        }
    }

    /// @notice The pass's ONE read of the pre-swap curve, in its own frame (legacy codegen): the execution basis, the
    /// invariant its residual prices on and the stale classifier's spot ({UniPoolPairPriceEma.sweepBasis}). The
    /// basis prices on the band `updateState` leaves at this block ({UniPoolPairPriceEma.previewBand}), never the
    /// stored anchors: {sweep} runs after that advance (elapsed 0, the anchors as stored), the quote twins run
    /// before it.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param ctx The immutable sweep context; its `spot0` is filled in place.
    /// @param p The mutable pass state; its `curve` and `reserveD` are filled in place.
    /// @return spotOk_ False when the curve is unclassifiable, and the wall pass is skipped.
    function _readBasis(IUniPoolPairCore.Storage storage s, bool isToken0Out, Ctx memory ctx, Pass memory p)
        private
        view
        returns (bool spotOk_)
    {
        (uint256 priceBuy, uint256 priceSell) = PriceEma.previewBand(s);
        CryptoSwapMath.CurveState memory raw = _curveState(s);
        (p.curve, p.reserveD, spotOk_, ctx.spot0) = PriceEma.sweepBasis(raw, isToken0Out, priceBuy, priceSell);
        ctx.anchored = p.curve.reserve0 != raw.reserve0 || p.curve.reserve1 != raw.reserve1;
    }

    /// @notice The stale classifier, SINGLE-SOURCED for {_runFillLoop} and its view twin
    /// {UniPoolPairSweepInverse._quoteFillLoop}: a wall
    /// is STALE when its `B` sits at-or-past the pass spot against the sweep direction. The bound is INCLUSIVE —
    /// at `B == spot0` the curve segment has zero length, and a very-stale `B` lies outside the reconstruction
    /// bracket, so routing it through the split plan would cut the candidate prefix there and re-strand every wall
    /// behind it.
    /// @param ctx The immutable sweep context (its `spot0` is the classifier basis).
    /// @param b The wall's static fill price `B` (WAD, coin0/coin1).
    /// @return stale_ Whether the wall belongs to the stale prefix.
    function _isStale(Ctx memory ctx, uint256 b) internal pure returns (bool stale_) {
        stale_ = ctx.isToken0Out ? b >= ctx.spot0 : b <= ctx.spot0;
    }

    /// @notice The stale-prefix-then-split-plan pass over the collected ticks (own frame keeps {sweep} off
    /// stack-too-deep, legacy codegen); the positioning input rejoins `inRemaining` for the caller's single-getDy
    /// residual.
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context (its `spot0` is the stale classifier).
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks in best-price-first order (stale prefix, then in-path crossing order).
    /// @param nTicks The number of collected ticks.
    /// @param p The mutable pass state, mutated in place.
    function _runFillLoop(
        IUniPoolPairCore.Storage storage s,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        uint256 nTicks,
        Pass memory p
    ) private {
        // STALE prefix (B at-or-past spot0 against the direction; INCLUSIVE — at B == spot0 the curve segment has
        // zero length; the walk is monotone, so stale ticks form a prefix). MANDATORY, not an optimization: a
        // very-stale B lies outside the reconstruction bracket, so routing it through the split plan's range cutoff
        // would cut the candidate prefix at it and re-strand every wall behind it. Stale fills never touch p.curve,
        // so spot0 stays exact through the whole prefix
        uint256 k;
        uint256 b;
        for (; k < nTicks; ++k) {
            if (p.inRemaining == 0) return; // budget spent: the remaining collected walls stay resting (stale later)
            b = TickMath._calcPriceAtTick(ticks[k], ctx.grid);
            if (!_isStale(ctx, b)) break;
            // the budgets snapshot the ledger before the first fill writes it
            if (k == 0 && !_prepareDeliveryBudgets(s, inputSide, ctx, p)) return;
            _fillTick(s, ctx, inputSide, ticks[k], b, p);
        }
        if (k == nTicks || p.inRemaining == 0) return;

        // IN-PATH: `kStar` ticks fill; `posInput` is the net curve input positioning the spot at the boundary
        // tick's B (fundable by the plan's predicate, so the subtraction below cannot underflow). The plan is its own
        // library: ONE delegatecall, past the two early exits that need none
        if (!_planCleared(s, ctx, inputSide, b, k, p)) return;
        (uint256 kStar, uint256 posInput, uint256 yFinal, uint256 netFinal) =
            SweepPlan.planSplit(ctx, inputSide, ticks, k, nTicks, p);
        if (kStar == 0) return;
        p.res.plan = kStar;
        uint256 trueBudget = p.inRemaining;
        // flow sentinel: pre-boundary fills reproduce the projection's UNBOUNDED_FLOW exactly — bit-identical fills
        // by construction, closing the conversion-dust hole a merely-large true budget could open
        p.inRemaining = UNBOUNDED_FLOW;
        for (uint256 j; j + 1 < kStar; ++j) {
            _fillTickAtB(s, ctx, inputSide, ticks[k + j], p);
        }
        // the boundary tick nets against the TRUE remaining flow: budget − prior walls − positioning input
        p.inRemaining = trueBudget - (UNBOUNDED_FLOW - p.inRemaining) - posInput;
        _fillTickAtB(s, ctx, inputSide, ticks[k + kStar - 1], p);
        p.inRemaining += posInput; // the positioning input joins the caller's final single-getDy residual
        // the plan solved this very residual's `get_y` on `p.reserveD`: the leg prices on that solve
        if (yFinal != 0 && p.inRemaining == netFinal) _applyCurveSegmentAtY(ctx, p, netFinal, yFinal);
    }

    /// @notice {_applyCurveSegment} on the {CryptoSwapMath._tryGetY} the plan solved for this very leg on `p.reserveD`.
    /// @param ctx The immutable sweep context (its coin indices set the moving reserve/direction).
    /// @param p The mutable pass state (its curve reserves, budget and residual accumulators advance in place).
    /// @param net The NET IN-token amount routed through the curve.
    /// @param y The solved `get_y` of the post-leg IN balance on `p.reserveD`.
    function _applyCurveSegmentAtY(Ctx memory ctx, Pass memory p, uint256 net, uint256 y) private pure {
        (uint256 outAmt, bool ok) = CryptoSwapMath._tryDyAtY(p.curve, ctx.inCoin, ctx.outCoin, net, y); // DOWN
        require(ok, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        _advanceCurve(ctx, p, net, outAmt);
    }

    /* ─────────────────────────────── the in-path flow
    sentinel ─────────────────────────────── */

    /// @dev Flow sentinel for the projection and the pre-boundary apply: large enough that no wall is taker-limited
    /// under it (budgets/caps are uint128-bounded; a saturated {_outToInCeil} cap cost reads as taker-limited and only
    /// ever under-fills), and NEVER converted at `B` — {_computeWallFill} prices the bounded wall cap instead, so
    /// the sentinel only takes the WAD-divide conversion leg, which saturates ({_saturatingDivWad}) rather than
    /// reverting at every representable `B`.
    uint256 internal constant UNBOUNDED_FLOW = 1 << 200;

    /// @dev {_stopsShort}'s relative price margin (`target / STOP_SHORT_MARGIN_DIV`, 1e-6): a curve end inside it
    /// defers to the positioning solve.
    uint256 internal constant STOP_SHORT_MARGIN_DIV = 1e6;

    /// @dev The relative balance margin a solved point keeps from a bracket end to bound that end's price (1e-6).
    uint256 internal constant CERT_MARGIN_DIV = 1e6;

    /// @notice The split plan's two early exits ({UniPoolPairSweepPlan.planSplit}), each skipping the plan outright.
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context; its wall-pricing fields are filled in place when no stale wall filled.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param startPrice The first in-path tick's static price `B` (WAD, coin0/coin1).
    /// @param start The first in-path tick's index (== the stale prefix length).
    /// @param p The pass state; its delivery budgets are filled in place when no stale wall filled.
    /// @return cleared_ False when the plan would fill no in-path wall.
    function _planCleared(
        IUniPoolPairCore.Storage storage s,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        uint256 startPrice,
        uint256 start,
        Pass memory p
    ) internal view returns (bool cleared_) {
        // the search's first predicate (`inRemaining >= I(B)` on the nearest candidate) is monotone in the budget:
        // a budget whose curve end stops short of that `B` reaches no candidate, so no positioning solve runs. A hint
        // of `kStar >= 1` skips the check: such a budget misses every candidate, so the planned path returns 0 too
        if (ctx.planHint < 2 && _stopsShort(ctx, p, startPrice)) return false;
        // the projection reads the delivery budgets: a stale fill has read them, so an empty prefix reads them here
        cleared_ = start != 0 || _prepareDeliveryBudgets(s, inputSide, ctx, p);
    }

    /// @notice Whether the whole remaining budget, spent on the planning curve alone, ends short of `b` by more than
    /// `b`'s {STOP_SHORT_MARGIN_DIV} share: the nearest candidate is then out of reach, and so is every later one.
    /// @param ctx The immutable sweep context (its coin indices set the direction).
    /// @param p The pass state (its curve is the planning curve, its `inRemaining` the budget the plan splits).
    /// @param b The nearest in-path candidate's static fill price `B` (WAD, coin0/coin1).
    /// @return short_ True when the budget provably cannot position the spot at `b`; false defers to the solve.
    function _stopsShort(Ctx memory ctx, Pass memory p, uint256 b) private pure returns (bool short_) {
        uint256 x0;
        uint256 x1;
        uint256 pEnd;
        (short_, x0, x1, pEnd) = _stopsShortEnd(ctx, p.curve, p.inRemaining, b);
        if (short_ || pEnd == 0) return short_;
        // a solved point of the planning curve inside the bracket by the margin bounds that end's price
        CryptoSwapMath.CurveState memory c = p.curve;
        uint256 floor = EffState._bracketFloor(c.gamma, c.d);
        if (ctx.inCoin == 1) {
            uint256 lo = FixedPointMathLib.max(c.d / EffState.BRACKET_LO_DIV, floor);
            if (x0 >= lo + lo / CERT_MARGIN_DIV) ctx.certAbove = pEnd;
        } else {
            uint256 hi = c.d * EffState.BRACKET_HI_MUL;
            if (x0 <= hi - hi / CERT_MARGIN_DIV && x1 >= floor + floor / CERT_MARGIN_DIV) ctx.certBelow = pEnd;
        }
    }

    /// @notice {_stopsShort} for a budget other than the pass's (the remainder past fully-funded candidates).
    /// @param ctx The immutable sweep context (its coin indices set the direction).
    /// @param c The planning curve.
    /// @param budget The NET IN budget the curve alone would spend.
    /// @param b The candidate's static fill price `B` (WAD, coin0/coin1).
    /// @return short_ True when `budget` provably cannot position the spot at `b`; false defers to the solve.
    function _stopsShortAt(Ctx memory ctx, CryptoSwapMath.CurveState memory c, uint256 budget, uint256 b)
        internal
        pure
        returns (bool short_)
    {
        (short_,,,) = _stopsShortEnd(ctx, c, budget, b);
    }

    /// @notice {_stopsShortAt}, and the end point it priced.
    /// @param ctx The immutable sweep context (its coin indices set the direction).
    /// @param c The planning curve.
    /// @param budget The NET IN budget the curve alone would spend.
    /// @param b The candidate's static fill price `B` (WAD, coin0/coin1).
    /// @return short_ True when `budget` provably cannot position the spot at `b`; false defers to the solve.
    /// @return x0_ The end point's value-unit coin0 balance (0 when unpriced).
    /// @return x1_ Its coin1 balance.
    /// @return pEnd_ Its `get_p` (WAD, pre-scale; 0 when unpriced).
    function _stopsShortEnd(Ctx memory ctx, CryptoSwapMath.CurveState memory c, uint256 budget, uint256 b)
        internal
        pure
        returns (bool short_, uint256 x0_, uint256 x1_, uint256 pEnd_)
    {
        uint256 xIn;
        {
            // one raw unit past the budget absorbs the positioning's floor back to raw units
            // ({UniPoolPairSweepPlan._curveInputToPrice})
            uint256 rawIn = (ctx.inCoin == 0 ? c.reserve0 : c.reserve1) + budget + 1;
            if (ctx.inCoin == 0) {
                xIn = rawIn * c.precision0;
            } else {
                // the bracket ceiling is checked before the scale-up, so a budget past it cannot overflow the product
                if (rawIn * c.precision1 > (c.d * EffState.BRACKET_HI_MUL).fullMulDiv(WAD, c.priceScale)) {
                    return (false, 0, 0, 0);
                }
                xIn = (rawIn * c.precision1).fullMulDivUp(c.priceScale, WAD);
            }
        }
        // outside the bracket's caps, or where get_y refuses the end state, the solve decides
        if (xIn < c.d / EffState.BRACKET_LO_DIV || xIn > c.d * EffState.BRACKET_HI_MUL) return (false, 0, 0, 0);
        uint256 xOut;
        {
            bool inDomain;
            (xOut, inDomain) = CryptoSwapMath.tryGetYAnalytic(c.ann, c.gamma, xIn, c.d);
            if (!inDomain) return (false, 0, 0, 0);
        }
        (x0_, x1_) = ctx.inCoin == 0 ? (xIn, xOut) : (xOut, xIn);
        pEnd_ = CryptoSwapMath._getP(c.ann, c.gamma, x0_, x1_, c.d);
        uint256 target = _targetPwad(b, c.priceScale);
        // the positioning lands at or past the exact root in the travel direction (pool-favouring), so the margin
        // only absorbs this probe's own solver dust
        short_ = ctx.inCoin == 0
            ? pEnd_ < target && target - pEnd_ > target / STOP_SHORT_MARGIN_DIV
            : pEnd_ > target && pEnd_ - target > target / STOP_SHORT_MARGIN_DIV;
    }

    /// @notice Every DECISION one sub-bucket fill makes, SINGLE-SOURCED for the mutating {_fillSubBucket} and its
    /// view twin {UniPoolPairSweepPlan._quoteSubBucket}: the versioned bucket read, the priced wall, the leg sub-split
    /// and BOTH skip guards. Storage-write-free, so the mutating fill reaches it exactly as the view does — the twins
    /// can no longer disagree on WHETHER (or how much) a sub-bucket fills, only on what each writes afterwards.
    /// @param versions The tick's version slot, read after any write to it ({UniPoolPairExecVersions._load}).
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The pass state carrying the live delivery budgets (read-only here).
    /// @param isLent Whether this is the LENT sub-bucket (yield shares) or the NON-LENT dead-principal one.
    /// @param o The fill working data, filled in place: resting read, fill split, consumed shares, maker fee.
    /// @return bucket_ The sub-bucket's CURRENT-version slot.
    /// @return f_ The fill decisions (version, the two skip verdicts, the post-fill factor).
    /// @return hasPot_ Whether the tag carries the pot bit (never on a lent sub-bucket).
    function _priceSubBucket(
        uint256 versions,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Pass memory p,
        bool isLent,
        OrderFill memory o
    ) internal view returns (ExecBucket storage bucket_, SubBucketFill memory f_, bool hasPot_) {
        {
            uint8 tag;
            (f_.version, tag) = ExecVersions._leg(versions, tick, isLent);
            bucket_ = isLent
                ? inputSide.execTick[Ticks._calcTickId(tick, f_.version)]
                : inputSide.execTickDead[Ticks._calcTickId(tick, f_.version)];
            // an untagged or drained sub-bucket holds no norm at this version: empty without reading it
            if (tag & ExecMath.SLOT_OPEN == 0) {
                f_.empty = true;
                return (bucket_, f_, hasPot_);
            }
            hasPot_ = tag & ExecMath.SLOT_POT != 0;
            f_.fresh = tag & ExecMath.SLOT_FRESH != 0;
        }
        f_.factor = _readResting(bucket_, inputSide, isLent, hasPot_, f_.fresh, o);
        if (o.combined == 0) {
            f_.empty = true;
            return (bucket_, f_, hasPot_);
        }

        // priced through the ONE pure wall model; scoped so `w` frees before the caller's storage legs (keeps
        // both frames shallow — legacy codegen). Dead sub-buckets draw ONLY the reserved non-lent floor (no front,
        // capacity-neutral); lent sub-buckets draw {_lentDeliveryCap} — the lent deliverable + front under the
        // capacity headroom AND the growth-funding cap, so a lent wall can never fill out of the non-lent floor,
        // past the two-bucket cap, nor out of a co-resident maker's escrow
        {
            WallFill memory w = _wallFill(ctx, bucket_, b, o, p, isLent, f_.factor);
            if (w.filledInput == 0) {
                // a resting worth under one raw IN unit at `B` prices its cap cost and every wall-limited output
                // at zero, so NO budget fills it: valueless to the sweep, exactly like an empty sub-bucket
                f_.empty = _outToIn(ctx.isToken0Out, o.combined, b, ctx.precision0, ctx.precision1) == 0;
                return (bucket_, f_, hasPot_);
            }
            o.filledInput = w.filledInput;
            o.makerOutput = w.makerOutput;
            f_.flowUsed = w.flowUsed;
        }

        // post-fill factor + factor-derived share consumption, BEFORE any storage write
        (f_.newFactor, f_.fullyConsumed) = _computeLegConsumption(bucket_, o, isLent, f_.factor);
        // a LENT sub-bucket consumed whole leaves no member resting: its whole custody mirror leaves with the
        // fill ({_consumeFillBudgets} reads this pre-seed as the floor of the principal debit)
        if (isLent && f_.fullyConsumed) o.custodyDebit = Slot._custody(bucket_);
        // SUB-QUANTUM GUARD: a LENT dust fill consuming NO whole supply share would move the factor (marking the
        // orders filled) while burning nothing — skip it; the wall stays resting (stale-priority intact, never a
        // revert). A NON-LENT fill always consumes its whole `filledInput` of dead principal
        if (isLent && o.sharesConsumed == 0) return (bucket_, f_, hasPot_);

        // maker fee (nominal rate): resolved here so the flip leg downstream is handed `makerOutput + makerFee`
        o.makerFee = _makerFee(ctx, o.makerOutput, isLent);
        f_.filled = true;
    }

    /* ─────────────────────────────── the final curve
    residual ─────────────────────────────── */

    /// @notice Dumps the taker's ENTIRE remaining net budget (boundary positioning input included) on the curve as
    /// ONE {CryptoSwapMath._getDy} — the same single-shot pricing basis as {UniPoolPairFees.getAmountOut}.
    /// @param ctx The immutable sweep context.
    /// @param p The mutable pass state, mutated in place (its budget fully drains).
    function _advanceFinalResidual(Ctx memory ctx, Pass memory p) internal pure {
        // getDy reverts if the residual leaves the curve's safe domain — a liquidity limit, identical to a plain
        // swap of the same size; any wall the dump moves the spot past stays resting and goes STALE (stale-priority)
        _applyCurveSegment(ctx, p, p.inRemaining);
    }

    /// @notice The single point that mutates the memory curve + residual accumulators: prices `net` via
    /// {CryptoSwapMath._getDy} and advances the reserves at par (fee already skimmed by the caller).
    /// @param ctx The immutable sweep context (its coin indices set the moving reserve/direction).
    /// @param p The mutable pass state (its curve reserves, budget and residual accumulators advance in place).
    /// @param net The NET IN-token amount to route through the curve (raw token units, fee already skimmed).
    function _applyCurveSegment(Ctx memory ctx, Pass memory p, uint256 net) private pure {
        if (net == 0) return;

        // {CryptoSwapMath.tryGetDy} prices against a D re-solved from the current reserves, refusing when
        // they are drained/one-sided (the cached D is then the stale pre-drain invariant); refuse rather than sell
        // the seized-collateral surplus at the pre-drain price. `p.reserveD` IS that re-solve, already paid on these
        // exact reserves; it is never the cached `p.curve.d`, and zero falls back to the re-solving form
        (uint256 outAmt, bool ok) = p.reserveD == 0
            ? CryptoSwapMath.tryGetDy(p.curve, ctx.inCoin, ctx.outCoin, net)
            : CryptoSwapMath.tryGetDyOn(p.curve, ctx.inCoin, ctx.outCoin, net, p.reserveD); // DOWN
        require(ok, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        _advanceCurve(ctx, p, net, outAmt);
    }

    /// @notice Advances the memory curve and the residual accumulators by one priced leg.
    /// @param ctx The immutable sweep context (its coin indices set the moving reserve/direction).
    /// @param p The mutable pass state (its curve reserves, budget and residual accumulators advance in place).
    /// @param net The NET IN-token amount routed through the curve.
    /// @param outAmt The OUT-token the curve pays for `net`.
    function _advanceCurve(Ctx memory ctx, Pass memory p, uint256 net, uint256 outAmt) private pure {
        if (ctx.inCoin == 0) {
            p.curve.reserve0 += net;
            p.curve.reserve1 = p.curve.reserve1 > outAmt ? p.curve.reserve1 - outAmt : 0;
        } else {
            p.curve.reserve1 += net;
            p.curve.reserve0 = p.curve.reserve0 > outAmt ? p.curve.reserve0 - outAmt : 0;
        }
        // the reserves moved: the solve no longer describes them
        p.reserveD = 0;

        p.inRemaining -= net;
        p.res.residualNetIn += net;
        p.res.residualOut += outAmt;
        p.res.takerOut += outAmt;
    }

    /* ─────────────────────────────── the ONE pure
    wall-fill model ─────────────────────────────── */

    /// @notice One wall fill's complete AMOUNT split, as computed by {_computeWallFill}.
    /// @param filledInput Total maker input consumed (the taker's OUT at the wall).
    /// @param makerOutput The maker's reserved output: the fill's value at `B`, rounded down (fee-free).
    /// @param flowUsed The taker NET IN flow the fill consumes (`>= makerOutput`; the gap stays in the pair).
    struct WallFill {
        uint256 filledInput;
        uint256 makerOutput;
        uint256 flowUsed;
    }

    /// @notice One sub-bucket fill's DECISIONS, as computed by {_priceSubBucket} — returned as ONE memory pointer
    /// so the mutating twin's frame stays shallow (legacy codegen).
    /// @param version The sub-bucket's current version (the slot the fill reads and the emits land on).
    /// @param empty Whether the sub-bucket carries no resting value, or one worth under one raw IN unit at `B`.
    /// @param filled Whether a fill lands (false on an empty, zero-priced or sub-quantum sub-bucket).
    /// @param fullyConsumed Whether the fill consumes the whole sub-bucket (only meaningful when `filled`).
    /// @param closed Whether the fill closes the slot, its version bumped (set by {_fillSubBucket}).
    /// @param fresh Whether the tag carries {UniPoolPairExecMath.SLOT_FRESH}: a pot alone, its factor RAY by the tag.
    /// @param factor The pre-fill remaining factor, read from storage once (zero on a sub-bucket with no norm).
    /// @param newFactor The post-fill remaining factor (only meaningful when `filled`).
    /// @param flowUsed The taker flow the fill consumes (only meaningful when `filled`).
    struct SubBucketFill {
        uint232 version;
        bool empty;
        bool filled;
        bool fullyConsumed;
        bool closed;
        bool fresh;
        uint256 factor;
        uint256 newFactor;
        uint256 flowUsed;
    }

    /// @notice THE pure wall-fill model: nets a taker's remaining net flow against ONE wall at `B` under the
    /// delivery-budget cap, no storage — the single pricing source for exec, quote and external callers; an
    /// all-zero split means nothing fills and the wall stays resting (never a revert). Takes the memory {Ctx} (not
    /// bare direction) so its `precision0`/`precision1` reach the B-conversions without over-widening the caller frame.
    /// @param ctx The immutable sweep context (its `isToken0Out` sets the direction, its precisions the value axis).
    /// @param b The wall's static fill price `B` (WAD, coin0/coin1 — the 18-dec value axis).
    /// @param inRemaining The taker's remaining NET IN-token budget.
    /// @param deliveryCap The sub-bucket's remaining delivery cap: `deadBudget` or {_lentDeliveryCap}.
    /// @param orderResting The wall's TRUE two-leg order resting (`yieldShares·L + deadPrincipal`, underlying).
    /// @param factorKeep The bucket's residual floor ({UniPoolPairExecMath._residualKeep} at
    /// {UniPoolPairExecMath.MIN_ENTRY_FACTOR}).
    /// @return w_ The complete fill amount split (all-zero when nothing fills).
    function _computeWallFill(
        Ctx memory ctx,
        uint256 b,
        uint256 inRemaining,
        uint256 deliveryCap,
        uint256 orderResting,
        uint256 factorKeep
    ) internal pure returns (WallFill memory w_) {
        // wall-cap: value beyond the deliverable OR the capacity headroom stays resting as a partial fill
        uint256 wallCap = FixedPointMathLib.min(orderResting, deliveryCap);

        // CAP-FIRST: price the BOUNDED wall cap, never the flow — the {UNBOUNDED_FLOW} sentinel (or any real
        // budget) must not ride through the B-multiply, which leaves uint256 at extreme-but-valid `B`.
        // round UP: the taker pays at least the exact value of the cap
        uint256 capCost = _outToInCeil(ctx.isToken0Out, wallCap, b, ctx.precision0, ctx.precision1);
        // `in < ceil(cap·r) ⟺ floor(in/r) < cap` on the one exact ratio `r`: a taker-limited flow converts strictly
        // under the cap, and a wall-limited one can afford the cap's exact value (DOWN, favour pool)
        bool takerLimited = inRemaining < capCost;
        w_.filledInput =
            takerLimited ? _inToOut(ctx.isToken0Out, inRemaining, b, ctx.precision0, ctx.precision1) : wallCap;
        // MIN-RESIDUAL clamp (LAST, after every cap): a fill targets a bucket residual of EXACTLY `minKeep`, or
        // consumes the whole bucket. `minKeep` floors the residual in BOTH domains: `ctx.minResidual` (the
        // placement minimum) and `factorKeep` (the smallest residual whose floored post-fill factor stays at or
        // above {UniPoolPairExecMath.MIN_ENTRY_FACTOR}), so after every fill
        // `remainingFactor ∈ {0} ∪ [MIN_ENTRY_FACTOR, RAY]`, and one rescale step lifts a factor under
        // {UniPoolPairExecMath.RESCALE_FLOOR} back over it ({_fillSubBucket}). The FACTOR-domain floor is exact; the
        // AMOUNT-domain one is slack-tolerant, because the loss is AFTER this clamp, in the (norm, factor) round
        // trip: {UniPoolPairExecMath._applyFill} floors the new factor, `_bucketResting` floors the
        // reconstruction, and the lent leg's `_toUnderlying` floors a third time. The observable resting is
        // therefore `0` or at least `minKeep − (oneUnitPrice · (1 + rescaled) + 1)` — one raw unit on the non-lent
        // leg, one SHARE PRICE (`L/RAY`, growing with the index) on the lent one, and one more when the fill
        // rescales the bucket (its norms floor by the step after this clamp). A clamped fill reprices wall-limited
        // below (never the spend-entire-budget shortcut); the shaved flow joins the curve residual — the same
        // accepted dust class as the zero-proceeds guard
        {
            uint256 minKeep = FixedPointMathLib.max(ctx.minResidual, factorKeep);
            uint256 residual = orderResting - w_.filledInput;
            if (residual != 0 && residual < minKeep) {
                w_.filledInput = orderResting > minKeep ? orderResting - minKeep : 0;
                takerLimited = false;
            }
        }
        if (w_.filledInput == 0) return w_;
        // round DOWN: the maker is credited the floor of what it sold at `B`
        w_.makerOutput = _outToIn(ctx.isToken0Out, w_.filledInput, b, ctx.precision0, ctx.precision1);
        // zero-proceeds guard: a fill worth under one raw IN unit would consume maker input for nothing — not a fill
        if (w_.makerOutput == 0) {
            w_.filledInput = 0;
            return w_;
        }
        // round UP: a taker-limited fill spends the whole budget, a wall-limited one the ceiling of its value; what
        // exceeds `makerOutput` stays in the pair, in no ledger. An unclamped wall-limited fill is the cap itself
        w_.flowUsed = takerLimited
            ? inRemaining
            : (w_.filledInput == wallCap
                    ? capCost
                    : _outToInCeil(ctx.isToken0Out, w_.filledInput, b, ctx.precision0, ctx.precision1));
    }

    /// @notice One sub-bucket's priced wall fill in ONE frame (stack budget, legacy codegen): resolves the leg's
    /// delivery sub-budget and its residual floors, then prices them through the shared wall model. Single-sourced
    /// for the mutating fill ({_fillSubBucket}) and its quote twin ({UniPoolPairSweepPlan._quoteSubBucket}).
    /// @param ctx The immutable sweep context.
    /// @param bucket The sub-bucket being filled.
    /// @param b The wall's static fill price `B` (WAD).
    /// @param o The fill working data (its `combined` is the resting basis).
    /// @param p The pass state holding the live budgets.
    /// @param isLent Whether the sub-bucket is LENT (yield shares) or the NON-LENT dead-principal one.
    /// @param factor The sub-bucket's remaining factor.
    /// @return w_ The priced wall fill.
    function _wallFill(
        Ctx memory ctx,
        ExecBucket storage bucket,
        uint256 b,
        OrderFill memory o,
        Pass memory p,
        bool isLent,
        uint256 factor
    ) private view returns (WallFill memory w_) {
        w_ = _computeWallFill(
            ctx,
            b,
            p.inRemaining,
            isLent ? _lentDeliveryCap(bucket, o, p, factor) : p.deadBudget,
            o.combined,
            ExecMath._residualKeep(ExecMath.MIN_ENTRY_FACTOR, factor, o.combined)
        );
    }

    /// @notice The GROWTH-funding cap on a lent wall's fill: the largest resting value whose delivered yield growth
    /// still fits `fundable` (`surplusBudget + frontBudget`), so {_consumeFillBudgets} never has to smear an
    /// unfunded remainder onto the shared `orderBalance`. Folded into the caller's `deliveryCap`, so a fill that
    /// would outrun the funding is CLAMPED and the rest stays resting — never a revert, never a blocked taker.
    /// @param orderResting The bucket's two-leg resting (the fill basis {_computeWallFill} caps).
    /// @param restingGrowth The yield leg's resting GROWTH (`yieldValue − restingPrincipal`).
    /// @param fundable The pass's live `surplusBudget + frontBudget`.
    /// @return cap_ The fill cap in resting units (`type(uint256).max` when the funding cannot bind).
    function _growthFundedCap(uint256 orderResting, uint256 restingGrowth, uint256 fundable)
        internal
        pure
        returns (uint256 cap_)
    {
        // a fill's growth never exceeds the bucket's WHOLE resting growth, so funding at or above it cannot bind;
        // the same guard keeps the ratio below `orderResting`, so the mulDiv stays in range
        if (restingGrowth == 0 || fundable >= restingGrowth) return type(uint256).max;
        // round DOWN: with `f <= fundable·orderResting/restingGrowth` the delivered growth
        // `f − floor(principal·f/yieldValue)` stays strictly under `fundable + 1`, hence at or under `fundable`
        cap_ = fundable.fullMulDiv(orderResting, restingGrowth);
    }

    /* ─────────────────────────────── (C) fill one exec
    tick ─────────────────────────────── */

    /// @notice The maker fee for one fill (nominal rate `makerFee =
    /// floor(floor(makerOutput·lpSwapFeePips/PIPS)·sharePips/PIPS)`): the class maker share applied to the fill's
    /// LP fee at the STATIC MID rate `lpSwapFeePipsResolved · makerOutput / PIPS`. Single-sourced for exec
    /// ({_fillSubBucket}) and quote ({UniPoolPairSweepPlan._quoteSubBucket}) so `makerFeeReserved` matches.
    /// @param ctx The immutable sweep context (its `lpSwapFeePipsResolved` is the static mid LP rate; the class shares
    /// are the separate `makerFeeLentPips` / `makerFeeNonLentPips`).
    /// @param makerOutput The fill's reserved maker output (the taker IN at `B`).
    /// @param isLent Whether this is a LENT fill (share `makerFeeLentPips`) or a NON-LENT one (`makerFeeNonLentPips`).
    /// @return fee_ The LP-fee share redirected to this fill's makers (0 when disabled or nothing filled).
    function _makerFee(Ctx memory ctx, uint256 makerOutput, bool isLent) private pure returns (uint256 fee_) {
        uint256 sharePips = isLent ? ctx.makerFeeLentPips : ctx.makerFeeNonLentPips;
        if (sharePips == 0 || ctx.lpSwapFeePipsResolved == 0 || makerOutput == 0) return 0;
        // round DOWN twice (favour the LP reserve): at the mid rate `Σ makerFee <= lpFee` (the retained lpFee is
        // earned at a rate >= mid), so the reserve's `lpFee − makerFee` complement never underflows on any path
        fee_ = makerOutput.fullMulDiv(ctx.lpSwapFeePipsResolved, PIPS).fullMulDiv(sharePips, PIPS);
    }

    /// @notice {_fillTick} at the tick's static `B`, in its own frame: keeps {_runFillLoop} off stack-too-deep.
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param tick The crossed tick.
    /// @param p The mutable pass state.
    function _fillTickAtB(
        IUniPoolPairCore.Storage storage s,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        Pass memory p
    ) private {
        _fillTick(s, ctx, inputSide, tick, TickMath._calcPriceAtTick(tick, ctx.grid), p);
    }

    /// @notice Nets the taker's remaining flow against the wall at `tick` (static `B`), fee-free, O(1): mutates the
    /// exec sub-buckets + the maker INPUT ledger and RESERVES the maker output as a no-yield claim (wedge-neutral).
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The mutable pass state (its `inRemaining` shrinks by the flow used; `deadBudget`/`lentBudget`/
    /// `surplusBudget` by the delivery/growth; `takerOut` grows by `filledInput`).
    function _fillTick(
        IUniPoolPairCore.Storage storage s,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Pass memory p
    ) private {
        // NON-LENT first, then LENT, threading the SAME flow but SEPARATE delivery sub-budgets (deadBudget /
        // lentBudget) — a lent wall can never be filled out of a set-aside maker's non-lent floor
        bool restingDead = _fillSubBucket(s, ctx, inputSide, tick, b, p, false);
        bool restingLent = _fillSubBucket(s, ctx, inputSide, tick, b, p, true);
        // un-set the shared bitmap bit only once BOTH sub-buckets are empty (a mass-close of one leaves the other)
        if (!restingDead && !restingLent) {
            inputSide.execBitmap.unset(Utils._calcBitmapIndex(tick));
        }
    }

    /// @notice Fills ONE sub-bucket (LENT: `yieldShares·L`, or NON-LENT: static dead principal) of the wall at
    /// `tick` under the SHARED pass budget/flow; returns whether it still holds resting orders on its CURRENT version.
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The mutable pass state (its budget/flow is shared across both sub-buckets), mutated in place.
    /// @param isLent Whether to fill the LENT sub-bucket (yield shares) or the NON-LENT dead-principal one.
    /// @return resting_ Whether this sub-bucket still rests (`count != 0` or a cell pot on its CURRENT version —
    /// false after a full consume: the bumped version's fresh bucket is empty by construction).
    function _fillSubBucket(
        IUniPoolPairCore.Storage storage s,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Pass memory p,
        bool isLent
    ) private returns (bool resting_) {
        OrderFill memory o;
        (ExecBucket storage bucket, SubBucketFill memory f, bool hasPot) =
            _priceSubBucket(ExecVersions._load(inputSide, tick), ctx, inputSide, tick, b, p, isLent, o);
        if (f.empty) {
            // a valueless sub-bucket (its resting worth under one IN unit at `B`) keeps no bitmap bit, pot or not —
            // else it eats a `maxFillTicks` slot on every sweep. A dead leg only regrows through a join or a pot
            // booking ({UniPoolPairFlip._book}), and both re-set the bit; a lent leg's non-zero shares can regrow
            // with the up-only index while off the bitmap until a join. Members settle through their cancel path,
            // a pot through `closeLiquidity`
            return false;
        }
        // a FRESH slot has no member
        if (!f.filled) return (!f.fresh && bucket.count != 0) || (hasPot && bucket.potNorm != 0);

        // the flip cell's pot re-routes its tranche of the reserved output to the opposite grid at the same tick,
        // BEFORE the claim-pot accrual, on the PRE-fill norms. The inline gate keeps pot-free fills off the
        // flip library entirely
        o.keptProceeds = o.makerOutput + o.makerFee;
        if (hasPot && bucket.potNorm != 0) {
            (o.flippedProceeds, o.keptProceeds) =
                Flip.flipOnFill(bucket, ctx.isToken0Out, tick, o.keptProceeds, f.fresh);
        }

        // (steps 3+4+5) the storage legs on THIS sub-bucket: principal-exact custody debit, share release,
        // budget decrements; the slot's own words follow. The OrderFilled emit lands AFTER the factor/version
        // commit below, on the pre-bump slot, carrying the slot's fields as this fill leaves them.
        _fillOrderLegs(s, ctx, inputSide, o, p, bucket, isLent);

        // a whole consume closes the slot (its version bumped, its pot and accumulator parked for the makers to
        // collect), except a memberless non-lent one whose fill flipped a tranche: no member settles against it, so
        // it drains in place, its words kept for the next booking to overwrite ({UniPoolPairFlip._book},
        // {UniPoolPairLimitOrder._commit})
        if (f.fullyConsumed && (isLent || o.flippedProceeds == 0 || (!f.fresh && bucket.count != 0))) {
            f.closed = true;
            ExecVersions._bump(inputSide, tick, isLent, f.version);
            Slot._close(
                inputSide, ctx.isToken0Out ? s.token1 : s.token0, bucket, o.keptProceeds, o.custodyDebit, isLent
            );
        } else {
            // RESERVE: accrual onto the SAME pre-bump TickId slot `collectOrder` reads, keeping the reservation
            // identity `fillClaimsOwed == Σ pot`; {UniPoolPairLimitOrderExit._drawFilledSlices} caps each leg's
            // reward-debt draw at its sub-pot. The maker fee rides the SAME pot and the SAME accumulator (fold, not a
            // new one): the fill's proceeds + its fee are one reserved amount, attributed to the makers resting for
            // THIS fill at THIS fill's rates, so a maker collects fill + fee in one slice that no later fill, fee
            // change or index move revalues. The FLIPPED tranche accrues NONE of the lockstep terms — its proceeds
            // were re-routed to the flip cell by {UniPoolPairFlip.flipOnFill} and its norm leaves the plain divisor
            if (f.fullyConsumed) {
                // a slot drained FRESH keeps the bit: its plain norm and accumulator stay zero for its reopen
                ExecVersions._setTag(
                    inputSide,
                    tick,
                    false,
                    f.fresh ? ExecMath.SLOT_DRAINED | ExecMath.SLOT_FRESH : ExecMath.SLOT_DRAINED
                );
                // the drained slot's custody residue and reserved-output residue have no remaining owner
                Slot._drain(
                    inputSide, ctx.isToken0Out ? s.token1 : s.token0, bucket, o.keptProceeds, o.custodyDebit, f.fresh
                );
            } else {
                if (f.fresh) {
                    // a FRESH pot keeps no proceeds: the fill writes the custody, factor and scale its tag carried
                    Slot._writeFreshCustody(bucket, o.custodyDebit);
                    (bucket.remainingFactor, bucket.scale) = (f.newFactor.toUint128(), 0);
                    ExecVersions._setTag(inputSide, tick, false, ExecMath.SLOT_OPEN | ExecMath.SLOT_POT);
                } else {
                    Slot._bookFill(bucket, o.keptProceeds, o.custodyDebit, isLent);
                    bucket.remainingFactor = f.newFactor.toUint128();
                }
                resting_ = true; // a partial fill leaves the bucket populated (`count` unchanged, factor > 0)
            }
        }

        // the OrderFilled emit on the PRE-bump version slot, AFTER the factor/version commit, so its post-fill
        // bucket fields are the slot's state as this fill leaves it; no snapshot follows a fill. `newFactor` is 0
        // exactly when the fill consumes the slot whole ({UniPoolPairExecMath._applyFill})
        State._emitOrderFilled(
            Ticks._calcTickId(tick, f.version), ctx.isToken0Out, isLent, o, bucket, f.newFactor, f.closed, f.fresh
        );
        // ORDERING: after this fill's accrual and its OrderFilled, so the ended scale's accumulator holds the fill
        // the event precedes; the rescale's event then carries the lifted factor and the floored norms. No pricing
        // decision reads them
        if (resting_ && f.newFactor < ExecMath.RESCALE_FLOOR) {
            Claim.rescaleBucket(bucket, ctx.isToken0Out, isLent, Ticks._calcTickId(tick, f.version));
        }

        // taker: receives `filledInput` (OUT token), pays `flowUsed` (IN token) — both drawn against the swap.
        p.res.takerOut += o.filledInput;
        p.inRemaining -= f.flowUsed;
        p.res.makerFeeReserved += o.makerFee;
    }

    /// @notice The LENT sub-bucket's delivery cap, SHARED by {_fillSubBucket} and
    /// {UniPoolPairSweepPlan._quoteSubBucket}: the physical deliverable extended by the front and clamped by the
    /// two-bucket capacity headroom, then by {_growthFundedCap} — a lent fill may never deliver more yield growth
    /// than the realized surplus plus the fronting ceiling can fund, so the shared `orderBalance` (co-resident
    /// makers' escrow) is never consumed to pay one order's growth. Whatever the cap shaves stays RESTING for a later
    /// pass.
    /// @param bucket The lent sub-bucket under fill (its principal norm keys the resting growth).
    /// @param o The fill's resting read (`yieldValue` the grown leg, `combined` the clamp basis).
    /// @param p The pass state (its live lent/front/capacity/surplus budgets).
    /// @param factor The sub-bucket's remaining factor.
    /// @return cap_ The delivery cap to hand {_computeWallFill}.
    function _lentDeliveryCap(ExecBucket storage bucket, OrderFill memory o, Pass memory p, uint256 factor)
        private
        view
        returns (uint256 cap_)
    {
        uint256 restingPrincipal = ExecMath._bucketResting(bucket.orderYieldPrincipalNorm, factor);
        // the SAME principal basis {_consumeFillBudgets} splits the fill on — one source, so the cap and the
        // consumption can never disagree on what the growth is
        uint256 restingGrowth = o.yieldValue.zeroFloorSub(restingPrincipal);
        cap_ = p.lentBudget + p.frontBudget;
        uint256 budget = p.capacityBudget;
        if (budget != type(uint256).max) {
            // a growing wall's value tops its principal: its whole consume charges the custody past the principal
            uint256 capacityCap = restingGrowth == 0
                ? _growthFreeCapacityCap(bucket, o.yieldValue, budget + p.uncountedBudget)
                : _lentCapacityCap(o, p, restingGrowth, Slot._custody(bucket).zeroFloorSub(restingPrincipal));
            cap_ = FixedPointMathLib.min(cap_, capacityCap);
        }
        if (restingGrowth != 0) {
            cap_ = FixedPointMathLib.min(
                cap_, _growthFundedCap(o.combined, restingGrowth, p.surplusBudget + p.frontBudget)
            );
        }
    }

    /// @param counted The lent total the side cap counts.
    /// @param headroom The side cap less the gross debt, in tokens.
    /// @param lendBorrowBps The pair's lent-escrow borrow fraction (nonzero).
    /// @return room_ The largest counted principal whose exit the side cap admits (the growth books on `headroom`).
    function _exitRoom(uint256 counted, uint256 headroom, uint256 lendBorrowBps) internal pure returns (uint256 room_) {
        uint256 lentTerm = counted.fullMulDiv(lendBorrowBps, BPS);
        if (headroom >= lentTerm) return counted;
        // round UP (favour the pool): the least counted lent whose floored `lendBorrowBps` share, as the side cap
        // floors it, still covers the debt past the reserve bucket
        room_ = counted - (lentTerm - headroom).fullMulDivUp(BPS, lendBorrowBps);
    }

    /// @param p The pass state (its counted lent, token headroom and lend-borrow rate).
    /// @param counted The counted lent principal an exit takes.
    /// @return headroom_ The token headroom the side cap leaves once that principal is out.
    function _headroomAfter(Pass memory p, uint256 counted) internal pure returns (uint256 headroom_) {
        uint256 lent = p.countedLent;
        uint256 lendBorrowBps = p.lendBorrowBps;
        // round DOWN, as the side cap floors its lent term: the exit sheds the two floors' difference, to the wei
        headroom_ = (p.headroom + lent.zeroFloorSub(counted).fullMulDiv(lendBorrowBps, BPS))
        .zeroFloorSub(lent.fullMulDiv(lendBorrowBps, BPS));
    }

    /// @notice {UniPoolPairClaim._bookInterestLeg} on the pass's projected ledger, the headroom read after the fill's
    /// own principal leaves, as a hand cancel reads it; consumes the pass's booking rooms in place.
    /// @param p The pass state (its credit, receivable room and unbooked budget).
    /// @param growth The fill's delivered growth.
    /// @param headroom The capacity headroom left after the fill's principal, in tokens.
    /// @return booked_ The ledger increase the fill books (`<= growth`).
    /// @return posRise_ The part of it that raises the positive front.
    function _bookedGrowth(Pass memory p, uint256 growth, uint256 headroom)
        internal
        pure
        returns (uint256 booked_, uint256 posRise_)
    {
        uint256 absorbed = FixedPointMathLib.min(growth, p.frontCredit);
        p.frontCredit -= absorbed;
        posRise_ = FixedPointMathLib.min(growth - absorbed, FixedPointMathLib.min(p.receivableRoom, headroom));
        p.receivableRoom -= posRise_;
        booked_ = absorbed + posRise_;
        p.unbookedBudget = p.unbookedBudget.zeroFloorSub(growth - posRise_);
    }

    /// @notice Pass-budget consumption + growth/front split for ONE fill — SHARED by {_fillOrderLegs} and the quote
    /// twin {UniPoolPairSweepPlan._quoteSubBucket} so quote and exec stay bit-identical; reads bucket norms only.
    /// @param bucket The filled sub-bucket (its principal norm keys the yield leg's principal split; read-only).
    /// @param o The fill's order-leg amounts (read-only here).
    /// @param p The mutable pass state (its `surplusBudget`/`frontBudget` and the fill's OWN `deadBudget`/`lentBudget`
    /// are consumed in place).
    /// @param isLent Whether the fill draws the LENT sub-budget (`lentBudget`, growth fronted) or the NON-LENT one
    /// (`deadBudget`, no growth/front).
    /// @return custodyDebit_ The `orderBalance` debit: `filledInput` minus the delivered growth, plus a closing LENT
    /// bucket's custody residue.
    /// @return yieldPrincipalFilled_ The yield leg's consumed PRINCIPAL (pro-rata via the norm sibling, raw units),
    /// the `lentOrderTotal` debit: never above the delivered value, and a closing bucket's whole custody mirror.
    /// @return growthBooked_ The delivered growth the fill books onto `frontedYield`.
    /// @return growthPaid_ The fill's whole delivered growth, the booked part included.
    function _consumeFillBudgets(ExecBucket storage bucket, OrderFill memory o, Pass memory p, bool isLent)
        internal
        view
        returns (uint256 custodyDebit_, uint256 yieldPrincipalFilled_, uint256 growthBooked_, uint256 growthPaid_)
    {
        // the yield leg's consumed PRINCIPAL from the norm sibling (same factor ⇒ same pro-rata fraction as the
        // value)
        // capped at the delivered value: a principal reconstruction above the value it redeems is floor dust,
        // and debiting it would move `lentOrderTotal` further than `orderBalance`
        yieldPrincipalFilled_ = o.yieldValue == 0
            ? 0
            : FixedPointMathLib.min(
                ExecMath._bucketResting(bucket.orderYieldPrincipalNorm, bucket.remainingFactor)
                    .fullMulDiv(o.yieldFilled, o.yieldValue),
                o.yieldFilled
            );
        // SAFETY: the min above
        growthPaid_ = o.yieldFilled - yieldPrincipalFilled_;
        growthBooked_ = growthPaid_;
        uint256 unfunded = growthPaid_.zeroFloorSub(p.surplusBudget); // growth the realized surplus cannot fund
        p.surplusBudget = p.surplusBudget.zeroFloorSub(growthPaid_); // consume growthPaid_ − unfunded
        uint256 fronted = FixedPointMathLib.min(unfunded, p.frontBudget); // collective advance, budget-bounded
        p.frontBudget -= fronted; // fronted <= p.frontBudget (the min above) ⇒ never underflows
        // consume the physical (non-fronted) delivery from the fill's OWN sub-budget; the fronted growth drew from
        // frontBudget. a dead fill has no growth/front (yieldValue == 0) ⇒ draws its full filledInput from deadBudget
        uint256 physicalDraw = o.filledInput.zeroFloorSub(fronted);
        if (isLent) {
            p.lentBudget = p.lentBudget.zeroFloorSub(physicalDraw);
        } else {
            p.deadBudget = p.deadBudget.zeroFloorSub(physicalDraw);
        }
        // a LENT sub-bucket consumed whole sheds its whole custody mirror ({_priceSubBucket}'s pre-seed; 0 on
        // every other fill): the unowned residue leaves `orderBalance` AND `lentOrderTotal` with the fill, so
        // the capacity charge and the quote twin's post-fill ledger both count it
        yieldPrincipalFilled_ = FixedPointMathLib.max(yieldPrincipalFilled_, o.custodyDebit);
        // two-bucket capacity charge, as a hand cancel meets {UniPoolPairClaim._requireLentExitCapacity}: the counted
        // principal leaves the side cap's lent term, then the positive front rises only inside the headroom that
        // principal leaves, so the pass never books past the post-fill `sideCap` and no voluntary lent exit is
        // bricked; a lifted budget binds no wall and the ledger's own clamp books the leg; a dead fill charges
        // nothing, and a bound budget at lendBorrowBps == 0 admits no lent fill
        if (isLent && p.capacityBudget != type(uint256).max) {
            uint256 uncounted = FixedPointMathLib.min(yieldPrincipalFilled_, p.uncountedBudget);
            p.uncountedBudget -= uncounted;
            uint256 counted = yieldPrincipalFilled_ - uncounted;
            uint256 headroom = _headroomAfter(p, counted);
            p.countedLent = p.countedLent.zeroFloorSub(counted);
            if (growthPaid_ != 0) {
                uint256 posRise;
                (growthBooked_, posRise) = _bookedGrowth(p, growthPaid_, headroom);
                headroom -= posRise;
            }
            p.headroom = headroom;
            p.capacityBudget = _exitRoom(p.countedLent, headroom, p.lendBorrowBps);
        }
        // principal-exact: the one leg this sub-bucket holds, raised to the mirror on a lent whole consume; the growth
        // is funded by the surplus or fronted, never taken from co-resident escrow
        custodyDebit_ = o.fixedFilled + yieldPrincipalFilled_;
    }

    /// @notice One fill's ledger legs: custody debit, share release, and the reserved claim on the output side.
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context (its direction picks the OUTPUT side for the reserved claim).
    /// @param inputSide The maker INPUT side (its custody, fronted-interest and share ledgers are debited).
    /// @param o The fill's order-leg amounts; its growth, front and custody debit are written back.
    /// @param p The mutable pass state (its budgets are consumed via {_consumeFillBudgets}).
    /// @param bucket The filled sub-bucket's PRE-BUMP slot (its principal norm is read, its resting shares released).
    /// @param isLent Whether this is the LENT sub-bucket (consumes `lentBudget` + front) or the NON-LENT one
    /// (consumes `deadBudget`).
    function _fillOrderLegs(
        IUniPoolPairCore.Storage storage s,
        Ctx memory ctx,
        TokenStorage storage inputSide,
        OrderFill memory o,
        Pass memory p,
        ExecBucket storage bucket,
        bool isLent
    ) private {
        if (o.filledInput == 0 && o.makerOutput == 0) return;

        {
            // CUSTODY: debit orderBalance by the consumed principal; the delivered yield growth is funded by the
            // surplus first, then fronted into `frontedYield` ({_consumeFillBudgets}); the principal comes from the
            // orderYieldPrincipalNorm sibling (the shares norm alone cannot recover principal once L grew)
            (uint256 custodyDebit, uint256 yieldPrincipalFilled, uint256 growthBooked, uint256 growthPaid) =
                _consumeFillBudgets(bucket, o, p, isLent);
            p.frontBooked += Claim._applyFillCustody(
                inputSide, growthPaid, growthBooked, custodyDebit, yieldPrincipalFilled
            );
            o.custodyDebit = custodyDebit;
        }

        if (isLent) {
            // SHARES: release the factor-derived consumption, so `totalSupplyShares` shrinks in exact lockstep
            // with the makers' remaining resting reads (a floored toShares release left phantom shares
            // behind); nonzero on every landed lent fill (the sub-quantum guard)
            State._burnSupplyShares(inputSide, o.sharesConsumed);
            bucket.restingShares -= o.sharesConsumed;
            State._tagSharesSync(ctx.isToken0Out);
        }
        // RESERVE the maker output + fee on the OUTPUT side (fill-backed no-yield claim) — NOT folded into
        // orderBalance/totalSupplyShares; the fee's backing is the retained LP-fee slice the caller diverts from the
        // reserve growth (physically present in the same tx), keeping `fillClaimsOwed == Σ outputOwed`
        TokenStorage storage outputSide = ctx.isToken0Out ? s.token1 : s.token0;
        outputSide.fillClaimsOwed += o.keptProceeds;
    }

    /// @notice ONE sub-bucket's resting read, its OWN leg alone: a LENT sub-bucket (`execTick`) only ever registers
    /// share norm, a NON-LENT one (`execTickDead`) only fixed norm ({UniPoolPairLimitOrder.placeOrder} books one
    /// leg per order, {UniPoolPairFlip} books its pot on the non-lent grid), so the other leg reads zero by
    /// construction and is not read at all.
    /// @param bucket Storage pointer to the sub-bucket.
    /// @param inputSide The maker INPUT side (its supply index values the lent leg).
    /// @param isLent Whether this is the LENT sub-bucket or the NON-LENT one.
    /// @param hasPot Whether the tag carries the pot bit.
    /// @param fresh Whether the tag carries {UniPoolPairExecMath.SLOT_FRESH}: the pot alone rests, at RAY.
    /// @param o The fill working data (mutated: the leg's resting and `combined`).
    /// @return factor_ The sub-bucket's remaining factor (left zero, unread, when the leg registers no norm).
    function _readResting(
        ExecBucket storage bucket,
        TokenStorage storage inputSide,
        bool isLent,
        bool hasPot,
        bool fresh,
        OrderFill memory o
    ) private view returns (uint256 factor_) {
        // a FRESH slot's plain norm is zero and its factor RAY, by its tag
        uint256 norm = fresh ? bucket.potNorm : Slot._liveNorm(bucket, isLent, hasPot);
        if (norm == 0) return 0;
        factor_ = fresh ? RAY : bucket.remainingFactor;
        if (isLent) {
            o.yieldShares = ExecMath._bucketResting(norm, factor_);
            o.yieldValue = SupplyIndex._toUnderlying(o.yieldShares, inputSide.supplyIndex);
            o.combined = o.yieldValue;
        } else {
            o.fixedResting = ExecMath._bucketResting(norm, factor_);
            o.combined = o.fixedResting;
        }
    }

    /// @notice ONE fill's consumption, single-sourced for the mutating fill AND the quote twin: the post-fill
    /// factor and, on a LENT sub-bucket, the consumed SHARES derived from the SAME factor movement that depletes
    /// the bucket — so the `totalSupplyShares` release telescopes exactly with the per-member resting
    /// reconstruction (a floored `toShares` conversion could zero out while the factor still moved, leaving phantom
    /// shares). Requires `o.combined > 0` (callers return early on an empty sub-bucket).
    /// @param bucket Storage pointer to the sub-bucket being filled.
    /// @param o The fill working data (mutated: the filled leg + consumed shares).
    /// @param isLent Whether this is the LENT sub-bucket or the NON-LENT one.
    /// @param factor The sub-bucket's pre-fill remaining factor.
    /// @return newFactor_ The sub-bucket's post-fill remaining factor.
    /// @return fullyConsumed_ Whether the fill consumed the whole sub-bucket.
    function _computeLegConsumption(ExecBucket storage bucket, OrderFill memory o, bool isLent, uint256 factor)
        private
        view
        returns (uint256 newFactor_, bool fullyConsumed_)
    {
        (newFactor_, fullyConsumed_) = ExecMath._applyFill(factor, o.combined, o.filledInput);
        if (!isLent) {
            // a sub-bucket holds ONE leg: the whole fill is dead principal, and no supply share rests here
            o.fixedFilled = o.filledInput;
            return (newFactor_, fullyConsumed_);
        }
        o.yieldFilled = o.filledInput;
        // pre − post resting: the MINUEND is the exact `restingShares` ledger, only the subtrahend is the floored
        // reconstruction {UniPoolPairExecMath._bucketResting} applies (consumed rounds UP where the numerators do)
        // consume off the EXACT ledger, not off the reconstruction: `restingShares` is what this bucket actually
        // holds in `totalSupplyShares`, and it exceeds `o.yieldShares` by exactly the floors the reconstruction
        // drops. Burning that gap here retires the phantom at its source instead of leaving it unowned
        o.sharesConsumed = fullyConsumed_
            ? bucket.restingShares
            : bucket.restingShares
            .zeroFloorSub(ExecMath._bucketResting(Slot._liveNorm(bucket, true, false), newFactor_));
    }

    /// @notice TEST SEAM: exposes {_stopsShort} for the unit harness; not used on any production path.
    /// @param curve The MEMORY reserves the plan positions on.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param budget The NET IN budget the plan splits (raw IN-coin units).
    /// @param b The nearest candidate's static fill price `B` (WAD spot, coin0/coin1).
    /// @return short_ Whether the plan skips the positioning solve for this budget.
    function _stopsShortForTest(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 budget, uint256 b)
        internal
        pure
        returns (bool short_)
    {
        Ctx memory ctx;
        ctx.isToken0Out = isToken0Out;
        ctx.inCoin = isToken0Out ? 1 : 0;
        ctx.outCoin = isToken0Out ? 0 : 1;
        Pass memory p;
        p.curve = curve;
        p.inRemaining = budget;
        return _stopsShort(ctx, p, b);
    }

    /// @notice TEST SEAM: {_stopsShortForTest} and the certificates it leaves; not used on any production path.
    /// @param curve The MEMORY reserves the plan positions on.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param budget The NET IN budget the plan splits (raw IN-coin units).
    /// @param b The nearest candidate's static fill price `B` (WAD spot, coin0/coin1).
    /// @return short_ Whether the plan skips the positioning solve for this budget.
    /// @return certAbove_ {Ctx.certAbove} as the probe leaves it.
    /// @return certBelow_ {Ctx.certBelow} as the probe leaves it.
    function _stopsShortCertsForTest(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint256 budget,
        uint256 b
    ) internal pure returns (bool short_, uint256 certAbove_, uint256 certBelow_) {
        Ctx memory ctx;
        ctx.isToken0Out = isToken0Out;
        ctx.inCoin = isToken0Out ? 1 : 0;
        ctx.outCoin = isToken0Out ? 0 : 1;
        Pass memory p;
        p.curve = curve;
        p.inRemaining = budget;
        short_ = _stopsShort(ctx, p, b);
        (certAbove_, certBelow_) = (ctx.certAbove, ctx.certBelow);
    }

    /* ─────────────────────────────── price/tick +
    direction conversions ───────────────────────────────
    */

    /// @notice OUT-token the taker's remaining IN budget can buy at `B`; rounds DOWN (favour pool). The pure primitive
    /// kernel: bare direction + precisions, no {Ctx}, so it is reusable by exec, quote and the placement gate.
    /// @param isToken0Out Whether token0 is the taker OUT token (the conversion direction).
    /// @param inAmount The taker IN-token amount to convert (raw token units).
    /// @param b The wall's static fill price `B` (WAD, coin0/coin1 — the 18-dec value axis).
    /// @param precision0 The token0 raw→18-dec-value multiplier (`10^(18 − decimals0)`).
    /// @param precision1 The token1 raw→18-dec-value multiplier (`10^(18 − decimals1)`).
    /// @return amountOut_ The OUT-token amount `inAmount` buys at `B` (raw token units, floored).
    function _inToOut(bool isToken0Out, uint256 inAmount, uint256 b, uint256 precision0, uint256 precision1)
        private
        pure
        returns (uint256 amountOut_)
    {
        // round down ONCE: widen raw→value (`·precision`, exact) BEFORE pricing at `B` and narrow value→raw LAST
        // (`floor(floor(x)/p) == floor(x/p)`) — a floor taken on the raw amount would grow by `10^|dec0 − dec1|`
        // token0-out: raw1 → raw0 (·B); token1-out: raw0 → raw1 (·WAD/B)
        amountOut_ = isToken0Out
            ? _saturatingMulWad(inAmount.saturatingMul(precision1), b) / precision0
            : _saturatingDivWad(inAmount.saturatingMul(precision0), b) / precision1;
    }

    /// @notice IN-token value of `filledInput` of OUT-token at `B`, rounded DOWN once: the maker's credit, the
    /// valueless-wall test and {UniPoolPairLimitOrder.placeOrder}'s zero-output gate. Inverse direction of {_inToOut}.
    /// @param isToken0Out Whether token0 is the taker OUT token (the conversion direction).
    /// @param filledInput The OUT-token (maker input) amount being valued (raw token units).
    /// @param b The wall's static fill price `B` (WAD, coin0/coin1 — the 18-dec value axis).
    /// @param precision0 The token0 raw→18-dec-value multiplier (`10^(18 − decimals0)`).
    /// @param precision1 The token1 raw→18-dec-value multiplier (`10^(18 − decimals1)`).
    /// @return amountIn_ The IN-token amount paid for `filledInput` at `B` (raw token units, floored).
    function _outToIn(bool isToken0Out, uint256 filledInput, uint256 b, uint256 precision0, uint256 precision1)
        internal
        pure
        returns (uint256 amountIn_)
    {
        // round down ONCE, widened first ({_inToOut})
        // token0-out: raw0 → raw1 (·WAD/B); token1-out: raw1 → raw0 (·B)
        amountIn_ = isToken0Out
            ? _saturatingDivWad(filledInput.saturatingMul(precision0), b) / precision1
            : _saturatingMulWad(filledInput.saturatingMul(precision1), b) / precision0;
    }

    /// @notice The ceiling twin of {_inToOut}'s inverse: the SMALLEST taker IN-token budget whose {_inToOut}
    /// conversion at `B` reaches `amountOut` — the forward's single floor inverted as a single ceiling.
    /// Never zero for a nonzero target; typed instead of saturated when no `uint128` budget reaches it. Internal
    /// (not private) only so the rounding harness can pin it against {_computeWallFill}.
    /// @param isToken0Out Whether token0 is the taker OUT token (the conversion direction).
    /// @param amountOut The OUT-token amount to reach (raw token units).
    /// @param b The wall's static fill price `B` (WAD, coin0/coin1 — the 18-dec value axis).
    /// @param precision0 The token0 raw→18-dec-value multiplier (`10^(18 − decimals0)`).
    /// @param precision1 The token1 raw→18-dec-value multiplier (`10^(18 − decimals1)`).
    /// @return amountIn_ The smallest IN-token budget whose conversion reaches `amountOut` (raw token units).
    function _outToInUp(bool isToken0Out, uint256 amountOut, uint256 b, uint256 precision0, uint256 precision1)
        internal
        pure
        returns (uint256 amountIn_)
    {
        amountIn_ = _outToInCeil(isToken0Out, amountOut, b, precision0, precision1);
        require(amountIn_ <= type(uint128).max, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
    }

    /// @notice IN-token the taker pays for `amountOut` of OUT-token at `B`, rounded UP once, saturating.
    /// @param isToken0Out Whether token0 is the taker OUT token (the conversion direction).
    /// @param amountOut The OUT-token amount to pay for (raw token units).
    /// @param b The wall's static fill price `B` (WAD, coin0/coin1 — the 18-dec value axis).
    /// @param precision0 The token0 raw→18-dec-value multiplier (`10^(18 − decimals0)`).
    /// @param precision1 The token1 raw→18-dec-value multiplier (`10^(18 − decimals1)`).
    /// @return amountIn_ The ceiling of the exact value (raw token units), saturated when it overflows.
    function _outToInCeil(bool isToken0Out, uint256 amountOut, uint256 b, uint256 precision0, uint256 precision1)
        internal
        pure
        returns (uint256 amountIn_)
    {
        // round UP once, widened first ({_inToOut}): `ceil(ceil(x)/p) == ceil(x/p)`
        amountIn_ = isToken0Out
            ? _saturatingDivWadUp(amountOut.saturatingMul(precision0), b).divUp(precision1)
            : _saturatingMulWadUp(amountOut.saturatingMul(precision1), b).divUp(precision0);
    }

    /// @notice `floor(a·b/WAD)` saturating at `type(uint256).max` instead of reverting — the B-multiply legs of
    /// {_inToOut}/{_outToIn} run under the {UNBOUNDED_FLOW} sentinel and at extreme-but-valid `B`, where a revert
    /// would freeze every sweep crossing the wall; the saturated value reads correctly as not-taker-limited (a
    /// flow) or unaffordable (a cap cost).
    /// @param a The widened value-axis amount.
    /// @param b The WAD-scaled multiplier.
    /// @return scaled_ `floor(a·b/WAD)`, or `type(uint256).max` when it does not fit.
    function _saturatingMulWad(uint256 a, uint256 b) private pure returns (uint256 scaled_) {
        // exact split `a·b/WAD = a·(b/WAD) + a·(b%WAD)/WAD`: the first term is the only one that can leave
        // uint256 and saturates cleanly, the second is `< a`
        scaled_ = a.saturatingMul(b / WAD).saturatingAdd(a.fullMulDiv(b % WAD, WAD));
    }

    /// @notice `floor(a·WAD/b)` saturating at `type(uint256).max` instead of reverting — {_saturatingMulWad}'s twin
    /// for the `·WAD/B` legs, whose widened amount a small `B` can lift past uint256.
    /// @param a The widened value-axis amount.
    /// @param b The WAD-scaled divisor (nonzero).
    /// @return scaled_ `floor(a·WAD/b)`, or `type(uint256).max` when it does not fit.
    function _saturatingDivWad(uint256 a, uint256 b) private pure returns (uint256 scaled_) {
        // exact split `a·WAD/b = (a/b)·WAD + (a%b)·WAD/b`: the first term is the only one that can leave
        // uint256 and saturates cleanly, the second is `< WAD`
        scaled_ = (a / b).saturatingMul(WAD).saturatingAdd((a % b).fullMulDiv(WAD, b));
    }

    /// @notice `ceil(a·b/WAD)` saturating at `type(uint256).max`, {_saturatingMulWad}'s ceiling twin.
    /// @param a The widened value-axis amount.
    /// @param b The WAD-scaled multiplier.
    /// @return scaled_ `ceil(a·b/WAD)`, or `type(uint256).max` when it does not fit.
    function _saturatingMulWadUp(uint256 a, uint256 b) private pure returns (uint256 scaled_) {
        // round UP: the first term of the exact split is an integer, so ceiling the second ceils the whole
        scaled_ = a.saturatingMul(b / WAD).saturatingAdd(a.fullMulDivUp(b % WAD, WAD));
    }

    /// @notice `ceil(a·WAD/b)` saturating at `type(uint256).max`, {_saturatingDivWad}'s ceiling twin.
    /// @param a The widened value-axis amount.
    /// @param b The WAD-scaled divisor (nonzero).
    /// @return scaled_ `ceil(a·WAD/b)`, or `type(uint256).max` when it does not fit.
    function _saturatingDivWadUp(uint256 a, uint256 b) private pure returns (uint256 scaled_) {
        // round UP: the first term of the exact split is an integer, so ceiling the second ceils the whole
        scaled_ = (a / b).saturatingMul(WAD).saturatingAdd((a % b).fullMulDivUp(WAD, b));
    }

    /// @notice `b·WAD/priceScale` (WAD spot → pre-scale get_p unit), saturating instead of reverting on overflow.
    /// @param b The tick price (WAD spot).
    /// @param priceScale The pricing curve's price scale (WAD).
    /// @return pwad_ The pre-scale get_p target, or `type(uint256).max` when the quotient is unrepresentable.
    function _targetPwad(uint256 b, uint256 priceScale) internal pure returns (uint256 pwad_) {
        // a resting order at an extreme tick (b near MAX_PRICE) over a low priceScale (< ~0.5e18) overflows this
        // quotient; a bare fullMulDiv reverts, and since it runs BEFORE the bracket gate that would skip the tick,
        // one such order would freeze every sweep in this direction. Saturating reads as out-of-bracket (> any real
        // ceiling) so the tick stays resting instead.
        uint256 hi;
        unchecked {
            // SAFETY: high word of the 512-bit product b·WAD (b·WAD wraps by design). fullMulDiv reverts iff
            // priceScale == 0 || hi >= priceScale; `priceScale == 0` is subsumed (any hi >= 0 holds). Solady's exact
            // form subtracts a borrow `(mm < lo)`; omitting it can only mis-set hi by 1 at the overflow
            // boundary, where the true quotient is ~type(uint256).max >> pHiPwad, so the bracket gate breaks either
            // way — the one-tick difference is unobservable (that tick is out of reach regardless).
            uint256 mm = mulmod(b, WAD, type(uint256).max);
            hi = mm - b * WAD;
        }
        if (hi >= priceScale) return type(uint256).max;
        pwad_ = b.fullMulDiv(WAD, priceScale);
    }

    /* ─────────────────────────────── resting-tick
    collection (top-down walk)
    ─────────────────────────────── */

    /// @notice Collects the populated exec ticks from the GRID EDGE, best-price-first, capped at `maxFillTicks` —
    /// the edge start (not spot) is what delivers stale-priority: stale ticks first, then in-path in crossing order.
    /// @param side The exec grid's token side (the maker INPUT side).
    /// @param rising Whether the sweep rises (ASCENDING from the grid's `minTick`) or falls (DESCENDING from `maxTick`)
    /// @param maxFillTicks The per-call cap on collected ticks (already clamped to the pair's band; 0 ⇒ pure-curve).
    /// @param grid The pair's tick grid, whose edges bound the walk.
    /// @return ticks_ The collected ticks in best-price-first order (length `count_`).
    /// @return count_ The number of ticks collected (`<= maxFillTicks`).
    function _collectCrossedTicks(TokenStorage storage side, bool rising, uint256 maxFillTicks, TickGrid grid)
        private
        view
        returns (int24[] memory ticks_, uint256 count_)
    {
        ticks_ = new int24[](maxFillTicks);
        if (maxFillTicks == 0) return (ticks_, 0);
        int24 minTick = TickMath._minTick(grid);
        int24 maxTick = TickMath._maxTick(grid);
        uint256 minTickIndex = Utils._calcBitmapIndex(minTick);
        uint256 maxTickIndex = Utils._calcBitmapIndex(maxTick);
        // inverted tick→index map ({UniPoolPairUtils._calcBitmapIndex}): the rising walk runs down the indices from
        // `minTick`'s, the falling one up from `maxTick`'s. The first search starts where the summaries place it: the
        // edge's own word is almost always empty
        uint256 start = side.execBitmap
            .searchStart(rising ? minTickIndex : maxTickIndex, rising ? maxTickIndex : minTickIndex, rising);
        if (start == UniPoolBitmap.NOT_FOUND) return (ticks_, 0);
        if (rising) {
            // ASCENDING from the `minTick` edge: lowest B first == best price for the rising (token1-out) taker;
            // the stale region (B <= spot0) is the ascending prefix
            while (count_ < maxFillTicks) {
                uint256 index = side.execBitmap.findLastSet(start, maxTickIndex);
                if (index == UniPoolBitmap.NOT_FOUND) break;
                int24 found = Utils._calcTickFromIndex(index);
                ticks_[count_++] = found;
                if (found == maxTick) break; // can't advance past the top tick
                start = Utils._calcBitmapIndex(found + 1);
            }
        } else {
            // DESCENDING from the `maxTick` edge: highest B first == best price for the falling (token0-out) taker;
            // the stale region (B >= spot0) is the descending prefix
            while (count_ < maxFillTicks) {
                uint256 index = side.execBitmap.findFirstSet(start, minTickIndex);
                if (index == UniPoolBitmap.NOT_FOUND) break;
                int24 found = Utils._calcTickFromIndex(index);
                ticks_[count_++] = found;
                if (found == minTick) break; // can't drop below the bottom tick
                start = Utils._calcBitmapIndex(found - 1);
            }
        }
    }

    /* ─────────────────────────────── curve state
    ─────────────────────────────── */

    /// @notice Builds the Curve V2 pricing MEMORY state from storage — identical to {UniPoolPairFees._curveState},
    /// ramp-aware via {UniPoolPairRamp.currentAGammaAndD}.
    /// @param s The pair's main storage.
    /// @return st_ The Curve V2 pricing state (raw pricing reserves + the ramp-live `ann`/`gamma`/`D`).
    function _curveState(IUniPoolPairCore.Storage storage s)
        private
        view
        returns (CryptoSwapMath.CurveState memory st_)
    {
        (uint256 ann, uint256 gamma, uint256 d) = Ramp.currentAGammaAndD(s);
        st_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: s.priceScale,
            d: d,
            precision0: s.precision0,
            precision1: s.precision1,
            reserve0: s.token0.pricingReserve,
            reserve1: s.token1.pricingReserve
        });
    }

    /// @param inputSide The maker INPUT side.
    /// @param borrowLimitBps The pair's reserve-bucket borrow limit.
    /// @param lendBorrowBps The pair's lent-escrow borrow fraction (nonzero).
    /// @return capacity_ The principal-unit room the side cap leaves lent exits, 0 past the cap.
    /// @return uncounted_ The lent principal past the lend budget, free to exit while the side is within its cap.
    /// @return counted_ The lent total the side cap counts.
    /// @return headroom_ The side cap less the gross debt, in tokens, 0 past the cap.
    function _lentExitRoom(TokenStorage storage inputSide, uint256 borrowLimitBps, uint256 lendBorrowBps)
        private
        view
        returns (uint256 capacity_, uint256 uncounted_, uint256 counted_, uint256 headroom_)
    {
        uint256 reserve = inputSide.pricingReserve;
        uint256 lent = uint256(inputSide.lentOrderTotal) + inputSide.lentCollatTotal + inputSide.supplyBalance;
        counted_ = Availability._calcCountedLent(reserve, inputSide.lendFactorBps, lent);
        uint256 gross = uint256(inputSide.totalBorrowed) + Availability._posFront(inputSide);
        // round DOWN, as {UniPoolPairAvailability._calcSideCap} floors both buckets for the exit gate
        uint256 cap =
            Availability._calcMaxBorrowable(reserve, borrowLimitBps, false) + counted_.fullMulDiv(lendBorrowBps, BPS);
        if (gross > cap) return (0, 0, counted_, 0);
        headroom_ = cap - gross;
        capacity_ = _exitRoom(counted_, headroom_, lendBorrowBps);
        uncounted_ = lent - counted_;
    }

    /// @param inputSide The maker INPUT side.
    /// @param lendBorrowBps The pair's lent-escrow borrow fraction (nonzero).
    /// @return charge_ An upper bound on what one pass's lent fills charge the principal-unit capacity budget.
    function _lentValueCharge(TokenStorage storage inputSide, uint256 lendBorrowBps)
        private
        view
        returns (uint256 charge_)
    {
        uint256 lentShares = uint256(inputSide.totalSupplyShares).zeroFloorSub(inputSide.reserveShares);
        // round UP (favour the pool): the fills' principal charges, whole custody mirrors included, sum to at most
        // the `lentOrderTotal` they debit; their growth charges to at most `BPS/lendBorrowBps` per unit of lent value
        // plus one unit each for its ceil, and one pass fills at most `HARD_MAX_FILL_TICKS` < `type(uint16).max`
        charge_ = uint256(inputSide.lentOrderTotal)
            + lentShares.fullMulDivUp(inputSide.supplyIndex, RAY).fullMulDivUp(BPS, lendBorrowBps) + type(uint16).max;
    }

    /// @param bucket The growth-free lent sub-bucket, whose custody mirror a whole consume debits.
    /// @param value Its floored value, at or under its floored principal.
    /// @param room The principal the side cap lets lent exits take, the uncounted part included.
    /// @return cap_ The fill cap in resting units.
    function _growthFreeCapacityCap(ExecBucket storage bucket, uint256 value, uint256 room)
        private
        view
        returns (uint256 cap_)
    {
        // under the value, every fill leaves the wall resting with its custody residue and charges its own input, as
        // the hand cancel of the same slice does
        if (room < value) return room;
        // a whole consume debits the whole custody mirror ({_consumeFillBudgets}): the value, the residue no member
        // owns and the principal a value floored under it; a room short of it stops the fill one unit under the value
        cap_ = room >= Slot._custody(bucket) ? room : value - 1;
    }

    /// @notice The largest fill of a GROWING lent wall the capacity admits as it admits the same hand cancel: the
    /// counted principal fits the room, and the growth no front books fits `unbookedBudget`.
    /// @param o The fill's resting read (`yieldValue` the grown leg, the whole lent resting).
    /// @param p The pass state (its live capacity, uncounted and booking budgets, and the lend-borrow rate).
    /// @param restingGrowth The yield leg's resting growth (`yieldValue − restingPrincipal`), nonzero.
    /// @param residue The custody residue a whole consume charges past the resting principal.
    /// @return cap_ The fill cap in resting units (`type(uint256).max` when the whole wall fits).
    function _lentCapacityCap(OrderFill memory o, Pass memory p, uint256 restingGrowth, uint256 residue)
        private
        pure
        returns (uint256 cap_)
    {
        uint256 principal = o.yieldValue - restingGrowth;
        uint256 uncounted = p.uncountedBudget;
        {
            // the whole consume on {_consumeFillBudgets}' own arithmetic, so the cap and the charge never disagree
            uint256 counted = (principal + residue).zeroFloorSub(uncounted);
            if (counted <= p.capacityBudget) {
                uint256 posRise = FixedPointMathLib.min(
                    restingGrowth.zeroFloorSub(p.frontCredit),
                    FixedPointMathLib.min(p.receivableRoom, _headroomAfter(p, counted))
                );
                if (restingGrowth - posRise <= p.unbookedBudget) return type(uint256).max;
            }
        }
        // any other fill leaves the wall resting, so it sheds no custody residue
        cap_ = o.yieldValue - 1;
        uint256 room = p.capacityBudget + uncounted;
        // round DOWN: the fill's floored principal share stays within the room
        if (room < principal) cap_ = FixedPointMathLib.min(cap_, room.fullMulDiv(o.yieldValue, principal));
        uint256 unbooked = p.unbookedBudget;
        {
            uint256 limit = p.frontCredit > unbooked ? unbooked : unbooked + p.receivableRoom;
            // round DOWN, one unit under: the fill's principal floors, so its growth may round one unit up
            cap_ = FixedPointMathLib.min(cap_, limit == 0 ? 0 : (limit - 1).fullMulDiv(o.yieldValue, restingGrowth));
        }
        cap_ = FixedPointMathLib.min(cap_, _headroomGrowthCap(o, p, restingGrowth, principal));
    }

    /// @param o The fill's resting read (`yieldValue` the grown leg).
    /// @param p The pass state (its live uncounted and unbooked budgets, token headroom and lend-borrow rate).
    /// @param restingGrowth The yield leg's resting growth, nonzero.
    /// @param principal The yield leg's resting principal.
    /// @return cap_ The largest partial fill whose growth the headroom its principal leaves plus the surplus covers.
    function _headroomGrowthCap(OrderFill memory o, Pass memory p, uint256 restingGrowth, uint256 principal)
        private
        pure
        returns (uint256 cap_)
    {
        uint256 lendBorrowBps = p.lendBorrowBps;
        uint256 uncounted = p.uncountedBudget;
        uint256 cover = p.unbookedBudget + p.headroom;
        uint256 room = cover * BPS + uncounted * lendBorrowBps;
        // round DOWN, two units under: the fill's growth may round one unit up and the floored lent term one down
        if (room > 2 * BPS) {
            cap_ = (room - 2 * BPS).fullMulDiv(o.yieldValue, restingGrowth * BPS + principal * lendBorrowBps);
        }
        if (uncounted == 0) return cap_;
        // round DOWN: up to this fill every principal unit is uncounted, so the headroom stays whole below it
        uint256 uncountedFill = principal == 0 ? type(uint256).max : uncounted.fullMulDiv(o.yieldValue, principal);
        if (cap_ > uncountedFill) return cap_;
        // round DOWN, one unit under, as above
        cap_ =
            cover == 0 ? 0 : FixedPointMathLib.min(uncountedFill, (cover - 1).fullMulDiv(o.yieldValue, restingGrowth));
    }
}
