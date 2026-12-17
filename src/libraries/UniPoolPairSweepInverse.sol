// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { TickMath } from "./TickMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairSweep as Sweep } from "./UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "./UniPoolPairSweepPlan.sol";

/// @title The sweep's view twins and its exact-out inverse as their own linked runtime
/// @notice The quote side of {UniPoolPairSweep}: the forward quote ({quoteSweep}), the single-tick quote
/// ({quoteFillAtTick}) and the exact-out inverse walk ({quoteSweepIn}), which no execution path runs.
/// @dev Pure move out of {UniPoolPairSweep} (EIP-170 room for its execution paths): the preparation, the stale
/// classifier, the split plan, the wall model and the curve seams are that library's own internal code, so quote
/// and execution stay single-sourced decision-for-decision.
library UniPoolPairSweepInverse {
    using FixedPointMathLib for uint256;

    /// @notice VIEW twin of {UniPoolPairSweep.sweep}: exact on call-time storage BY CONSTRUCTION — shared
    /// {UniPoolPairSweep._preparePass}, curve seams and {UniPoolPairSweep._computeWallFill}; only the storage legs
    /// are skipped ({UniPoolPairSwap.quoteAmountOut} lists divergences).
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param netAmountIn The taker's PRE-SKIMMED NET IN-token budget (same basis as {UniPoolPairSweep.sweep}).
    /// @param boundPrice The planning cutoff (WAD spot, {Ctx}) — pass the same unreachable bound as the execution.
    /// @param maxFillTicks The per-call tick-fill cap — pass the SAME clamped value as the execution (parity).
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` — pass the SAME value as the execution
    /// (parity).
    /// @return out_ The predicted sweep result (taker output + residual split), field-identical to
    /// {UniPoolPairSweep.sweep}'s.
    function quoteSweep(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 netAmountIn,
        uint256 boundPrice,
        uint256 maxFillTicks,
        uint256 lpSwapFeePipsResolved
    ) public view returns (Sweep.SweepResult memory out_) {
        TokenStorage storage inputSide = isToken0Out ? s.token0 : s.token1;

        Sweep.Ctx memory ctx;
        Sweep.Pass memory p;
        (int24[] memory ticks, uint256 nTicks) = Sweep._preparePass(
            s, inputSide, isToken0Out, netAmountIn, boundPrice, maxFillTicks, lpSwapFeePipsResolved, ctx, p
        );

        if (nTicks != 0) {
            _quoteFillLoop(s, ctx, inputSide, ticks, nTicks, p);
        }

        if (p.inRemaining > 0) {
            Sweep._advanceFinalResidual(ctx, p);
        }

        out_ = p.res;
    }

    /// @notice VIEW twin of {UniPoolPairSweep._runFillLoop} for {quoteSweep}: MUST mirror its control flow
    /// decision-for-decision (any divergence is a quote and exec bug — the amount math is single-sourced; this loop
    /// only carries the ORDER).
    /// @param s The pair's main storage.
    /// @param ctx The immutable sweep context (its `spot0` is the stale classifier).
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks in best-price-first order (stale prefix, then in-path crossing order).
    /// @param nTicks The number of collected ticks.
    /// @param p The mutable pass state, mutated in place (memory only — no storage writes anywhere below).
    function _quoteFillLoop(
        IUniPoolPairCore.Storage storage s,
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        uint256 nTicks,
        Sweep.Pass memory p
    ) private view {
        uint256 k;
        for (; k < nTicks; ++k) {
            if (p.inRemaining == 0) return;
            uint256 b = TickMath._calcPriceAtTick(ticks[k], ctx.grid);
            if (!Sweep._isStale(ctx, b)) break;
            if (k == 0 && !Sweep._prepareDeliveryBudgets(s, inputSide, ctx, p)) return;
            SweepPlan._quoteFillTick(ctx, inputSide, ticks[k], b, p);
        }
        if (k == nTicks || p.inRemaining == 0) return;

        if (!Sweep._planCleared(s, ctx, inputSide, TickMath._calcPriceAtTick(ticks[k], ctx.grid), k, p)) return;
        (uint256 kStar, uint256 posInput,,) = SweepPlan.planSplit(ctx, inputSide, ticks, k, nTicks, p);
        if (kStar == 0) return;
        p.res.plan = kStar;
        uint256 trueBudget = p.inRemaining;
        p.inRemaining = Sweep.UNBOUNDED_FLOW;
        for (uint256 j; j + 1 < kStar; ++j) {
            SweepPlan._quoteFillTick(ctx, inputSide, ticks[k + j], TickMath._calcPriceAtTick(ticks[k + j], ctx.grid), p);
        }
        p.inRemaining = trueBudget - (Sweep.UNBOUNDED_FLOW - p.inRemaining) - posInput;
        SweepPlan._quoteFillTick(
            ctx, inputSide, ticks[k + kStar - 1], TickMath._calcPriceAtTick(ticks[k + kStar - 1], ctx.grid), p
        );
        p.inRemaining += posInput;
    }

    /// @notice VIEW inverse of {quoteSweep}: the smallest NET IN budget whose sweep delivers at least `amountOut`
    /// (one wei less delivers under it) — a one-pass walk over the fill regimes on the SAME preparation, wall model,
    /// projection and boundary search, the search's predicate turned to the output axis so every positioning solve
    /// is the forward's own for the budget named. Reachable outputs have gaps (a wall's min-residual clamp, its
    /// price step, one supply share): inside one the budget names the smallest reachable output above `amountOut`.
    /// The curve leg is inverted on its own solve ({CryptoSwapMath.tryGetDx}), which is not monotone below its
    /// resolution: the budget is a crossing to the wei, a cheaper crossing may sit inside that solver band.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountOut The OUT-token amount the sweep must deliver (`uint128` scale, the swap's output domain).
    /// @param boundPrice The planning cutoff (WAD spot, {Ctx}) — pass the same unreachable bound as the execution.
    /// @param maxFillTicks The per-call tick-fill cap — pass the SAME clamped value as the execution (parity).
    /// @param lpSwapFeePipsResolved The static mid LP rate `s.lpSwapFeePips` — pass the SAME value as the execution.
    /// @return netIn_ The smallest NET IN budget delivering at least `amountOut`.
    /// @return closingIn_ The cheapest one-wall fill closing the quote by itself (`max` when none); above `netIn_`
    /// when the walk routes a curve leg past a pinned or skipped wall, a leg the swap's commit gates may refuse.
    function quoteSweepIn(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 amountOut,
        uint256 boundPrice,
        uint256 maxFillTicks,
        uint256 lpSwapFeePipsResolved
    ) public view returns (uint256 netIn_, uint256 closingIn_) {
        TokenStorage storage inputSide = isToken0Out ? s.token0 : s.token1;

        Sweep.Ctx memory ctx;
        Sweep.Pass memory p;
        (int24[] memory ticks, uint256 nTicks) =
            Sweep._preparePass(s, inputSide, isToken0Out, 0, boundPrice, maxFillTicks, lpSwapFeePipsResolved, ctx, p);
        // the inverse walk has no unreached-wall exit: it reads the budgets with its first collected wall, and a
        // zero budget routes it all to the curve
        if (nTicks != 0 && !Sweep._prepareDeliveryBudgets(s, inputSide, ctx, p)) nTicks = 0;

        Inverse memory inv;
        (inv.target, inv.bestAlt) = (amountOut, type(uint256).max);
        // the stale prefix fills sequentially off the real budget: walk it wall by wall, in the fill order
        uint256 k;
        for (; k < nTicks && !_closed(inv); ++k) {
            uint256 b = TickMath._calcPriceAtTick(ticks[k], ctx.grid);
            if (!Sweep._isStale(ctx, b)) break;
            _invertTick(ctx, inputSide, ticks[k], b, p, inv);
        }
        if (!_closed(inv)) {
            if (k < nTicks) _invertInPath(ctx, inputSide, ticks, k, nTicks, p, inv);
            else _invertCurve(ctx, p, inv);
        }
        // the walk's budget, lifted to where every pinned wall upstream pins, against the cheapest closing full fill
        netIn_ = FixedPointMathLib.min(FixedPointMathLib.max(inv.netIn, inv.floorIn), inv.bestAlt);
        require(netIn_ != type(uint256).max, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        closingIn_ = inv.bestAlt;
    }

    /// @notice VIEW twin of {UniPoolPairSweep.fillAtTick}: shared {UniPoolPairSweep._prepareTickFill}, re-priced on the
    /// preamble's parked verdict ({UniPoolPairSweep._parkDeliveryBudgets}), + {UniPoolPairSweepPlan._quoteFillTick}, so
    /// quote and execution are bit-identical on the same state and verdict.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param tick The exec tick to fill.
    /// @param netAmountIn The filler's PRE-SKIMMED NET IN-token budget.
    /// @param parked Whether the fill's preamble will leave the OUT side parked.
    /// @return takerOut_ The predicted OUT-token amount.
    /// @return netUsed_ The predicted NET IN-token consumption.
    /// @return makerFeeReserved_ The LP-fee share redirected to the filled makers (matches
    /// {UniPoolPairSweep.fillAtTick}; the caller's quote-side fee-commit gate grows the in-side reserve by
    /// `lpFee − makerFeeReserved`).
    function quoteFillAtTick(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        int24 tick,
        uint256 netAmountIn,
        bool parked
    ) public view returns (uint256 takerOut_, uint256 netUsed_, uint256 makerFeeReserved_) {
        // domain-validate first — the {UniPoolPairSweep.fillAtTick} ordering, so quote and execution revert
        // identically
        uint256 b = TickMath._calcPriceAtTick(tick, s.tickGrid);
        Sweep.Ctx memory ctx;
        Sweep.Pass memory p;
        if (!_prepareQuotedFill(s, isToken0Out, netAmountIn, parked, ctx, p)) {
            return (0, 0, 0);
        }
        SweepPlan._quoteFillTick(ctx, isToken0Out ? s.token0 : s.token1, tick, b, p);
        takerOut_ = p.res.takerOut;
        netUsed_ = netAmountIn - p.inRemaining;
        makerFeeReserved_ = p.res.makerFeeReserved;
    }

    /// @notice {quoteFillAtTick}'s preparation, re-priced on `parked`, in its own frame (stack budget, legacy codegen).
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param netAmountIn The filler's PRE-SKIMMED NET IN-token budget.
    /// @param parked Whether the fill's preamble will leave the OUT side parked.
    /// @param ctx The immutable fill context, filled in place.
    /// @param p The mutable pass state, filled in place.
    /// @return ok_ False when nothing can fill on this side (short-circuit).
    function _prepareQuotedFill(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 netAmountIn,
        bool parked,
        Sweep.Ctx memory ctx,
        Sweep.Pass memory p
    ) private view returns (bool ok_) {
        TokenStorage storage inputSide = isToken0Out ? s.token0 : s.token1;
        ok_ = Sweep._prepareTickFill(s, inputSide, isToken0Out, netAmountIn, s.lpSwapFeePips, ctx, p);
        if (ok_ && parked) Sweep._parkDeliveryBudgets(inputSide, p);
    }

    /// @notice The inverse walk's state, threaded as ONE memory pointer (shallow frames, legacy codegen).
    /// @param target The OUT-token amount the legs the walk has not committed still have to deliver.
    /// @param netIn The NET IN budget committed so far: full wall fills, pinned fills, the curve positioning.
    /// @param floorIn The smallest total budget at which every pinned wall upstream pins (`max` over the carries).
    /// @param bestAlt The cheapest one-wall fill closing the quote by itself: a pinned or all-or-nothing wall's full
    /// fill, a skipped wall's next unit (`max` when none).
    /// @param positioned The curve input the committed budget already holds (the boundary positioning).
    /// @param boundary The in-path boundary candidate count the output-axis search found.
    /// @param prices The in-path candidates' static prices `B` ({UniPoolPairSweepPlan.planInverse}).
    /// @param cumF The candidates' cumulative full-fill outputs, up to the boundary.
    struct Inverse {
        uint256 target;
        uint256 netIn;
        uint256 floorIn;
        uint256 bestAlt;
        uint256 positioned;
        uint256 boundary;
        uint256[] prices;
        uint256[] cumF;
    }

    /// @notice One sub-bucket's inverse working data (ONE memory pointer keeps the frame shallow, legacy codegen).
    /// @param full The sub-bucket's FULL fill (taker OUT) under the flow sentinel.
    /// @param fullIn The NET IN that full fill consumes.
    /// @param want The smallest budget worth the target at `B` (the ceiling conversion).
    /// @param got The taker OUT `want` fills.
    /// @param used The NET IN the fill at `want` consumes.
    /// @param deadBudget The pass budgets before the sub-bucket, restored when it does not fill whole.
    /// @param lentBudget As `deadBudget`.
    /// @param surplusBudget As `deadBudget`.
    /// @param frontBudget As `deadBudget`.
    /// @param capacityBudget As `deadBudget`.
    /// @param uncountedBudget As `deadBudget`.
    /// @param countedLent As `deadBudget`.
    /// @param headroom As `deadBudget`.
    /// @param unbookedBudget As `deadBudget`.
    /// @param receivableRoom As `deadBudget`.
    /// @param frontCredit As `deadBudget`.
    struct Unit {
        uint256 full;
        uint256 fullIn;
        uint256 want;
        uint256 got;
        uint256 used;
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
    }

    /// @param inv The inverse walk's state.
    /// @return closed_ Whether the walk is over: the target is met, or the closing alternative already costs less.
    function _closed(Inverse memory inv) private pure returns (bool closed_) {
        closed_ = inv.target == 0 || inv.netIn >= inv.bestAlt;
    }

    /// @notice One exec tick of the inverse walk: the NON-LENT sub-bucket, then the LENT one —
    /// {UniPoolPairSweepPlan._quoteFillTick}'s order, threading the same flow.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The pass state the fills consume (memory only).
    /// @param inv The inverse walk's state, advanced in place.
    function _invertTick(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Sweep.Pass memory p,
        Inverse memory inv
    ) private view {
        _invertSubBucket(ctx, inputSide, tick, b, p, false, inv);
        if (!_closed(inv)) _invertSubBucket(ctx, inputSide, tick, b, p, true, inv);
    }

    /// @notice One sub-bucket of the inverse walk. A target outrunning the full fill commits it whole (the split
    /// plan's own projection, budgets consumed). Else the smallest budget worth the target at `B` is priced through
    /// the shared wall model, which reaches it, skips it (sub-quantum or all-or-nothing: the budget passes through),
    /// or PINS it on the min-residual clamp — the wall keeps the pinned value and shaves the rest of the flow into
    /// the next leg, so the shortfall carries on and the smallest pinning budget floors the total. Past a skip or a
    /// pin, the wall's full fill (a skipped wall's next unit, when it reaches the target) stays the alternative that
    /// closes the quote by itself.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The pass state the fills consume (memory only).
    /// @param isLent Whether this is the LENT sub-bucket or the NON-LENT one.
    /// @param inv The inverse walk's state, advanced in place.
    function _invertSubBucket(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Sweep.Pass memory p,
        bool isLent,
        Inverse memory inv
    ) private view {
        Unit memory u;
        _saveBudgets(p, u);
        (u.full, u.fullIn) = _fillUnit(ctx, inputSide, tick, b, p, isLent, Sweep.UNBOUNDED_FLOW);
        if (u.full == 0) return;
        if (inv.target >= u.full) {
            inv.netIn += u.fullIn;
            inv.target -= u.full;
            return;
        }
        _restoreBudgets(p, u);
        u.want = Sweep._outToInUp(ctx.isToken0Out, inv.target, b, ctx.precision0, ctx.precision1);
        // a price step lands past the wall's own cost: the full fill is the cheaper way to the target
        if (u.want >= u.fullIn) {
            inv.netIn += u.fullIn;
            inv.target = 0;
            return;
        }
        (u.got, u.used) = _fillUnit(ctx, inputSide, tick, b, p, isLent, u.want);
        if (u.got >= inv.target) {
            inv.netIn += u.want;
            inv.target = 0;
            return;
        }
        if (u.got == 0) {
            // skipped: a budget worth under one raw IN unit at `B` (one unit more may close the quote), or an
            // all-or-nothing wall (min-residual clamp, one supply share) whose full fill does; the walk passes it on
            (u.got,) = _fillUnit(ctx, inputSide, tick, b, p, isLent, u.want + 1);
            inv.bestAlt = FixedPointMathLib.min(
                inv.bestAlt,
                FixedPointMathLib.max(inv.netIn + (u.got >= inv.target ? u.want + 1 : u.fullIn), inv.floorIn)
            );
            _restoreBudgets(p, u);
            return;
        }
        // pinned: only a wall whose whole resting is deliverable pins, so `fullIn` is its cap cost and the full fill
        // lands exactly there; the pin itself needs a flow worth one wei past the pinned value
        inv.bestAlt = FixedPointMathLib.min(inv.bestAlt, FixedPointMathLib.max(inv.netIn + u.fullIn, inv.floorIn));
        inv.floorIn = FixedPointMathLib.max(
            inv.floorIn, inv.netIn + Sweep._outToInUp(ctx.isToken0Out, u.got + 1, b, ctx.precision0, ctx.precision1)
        );
        inv.netIn += u.used;
        inv.target -= u.got;
    }

    /// @notice Offers `budget` to one sub-bucket through the shared quote fill and reports what it fills and consumes.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The pass state the fill consumes (memory only).
    /// @param isLent Whether this is the LENT sub-bucket or the NON-LENT one.
    /// @param budget The NET IN budget offered.
    /// @return out_ The taker OUT the fill delivers.
    /// @return used_ The NET IN the fill consumes (`<= budget`).
    function _fillUnit(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Sweep.Pass memory p,
        bool isLent,
        uint256 budget
    ) private view returns (uint256 out_, uint256 used_) {
        uint256 outBefore = p.res.takerOut;
        p.inRemaining = budget;
        SweepPlan._quoteSubBucket(ExecVersions._load(inputSide, tick), ctx, inputSide, tick, b, p, isLent);
        out_ = p.res.takerOut - outBefore;
        used_ = budget - p.inRemaining;
    }

    /// @param p The pass state whose budgets are saved.
    /// @param u The unit the budgets are saved into.
    function _saveBudgets(Sweep.Pass memory p, Unit memory u) private pure {
        u.deadBudget = p.deadBudget;
        u.lentBudget = p.lentBudget;
        u.surplusBudget = p.surplusBudget;
        u.frontBudget = p.frontBudget;
        u.capacityBudget = p.capacityBudget;
        u.uncountedBudget = p.uncountedBudget;
        u.countedLent = p.countedLent;
        u.headroom = p.headroom;
        u.unbookedBudget = p.unbookedBudget;
        u.receivableRoom = p.receivableRoom;
        u.frontCredit = p.frontCredit;
    }

    /// @param p The pass state whose budgets are restored.
    /// @param u The unit the budgets were saved into.
    function _restoreBudgets(Sweep.Pass memory p, Unit memory u) private pure {
        p.deadBudget = u.deadBudget;
        p.lentBudget = u.lentBudget;
        p.surplusBudget = u.surplusBudget;
        p.frontBudget = u.frontBudget;
        p.capacityBudget = u.capacityBudget;
        p.uncountedBudget = u.uncountedBudget;
        p.countedLent = u.countedLent;
        p.headroom = u.headroom;
        p.unbookedBudget = u.unbookedBudget;
        p.receivableRoom = u.receivableRoom;
        p.frontCredit = u.frontCredit;
    }

    /// @notice The IN-PATH leg of the inverse walk: the split plan's candidate cutoff and projection, the boundary
    /// search on the OUTPUT axis (same probe sequence ⇒ the forward's positioning solves), then the boundary
    /// candidate's own fill on top of the positioned curve and the curve past it.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param start The first in-path tick's index (== the stale prefix length).
    /// @param nTicks The number of collected ticks.
    /// @param p The pass state after the stale prefix (memory only).
    /// @param inv The inverse walk's state, advanced in place.
    function _invertInPath(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        uint256 start,
        uint256 nTicks,
        Sweep.Pass memory p,
        Inverse memory inv
    ) private view {
        (inv.boundary, inv.positioned, inv.prices, inv.cumF) =
            SweepPlan.planInverse(ctx, inputSide, ticks, start, nTicks, p, inv.target);
        if (inv.boundary != 0) _invertBoundary(ctx, inputSide, ticks, start, p, inv);
        if (!_closed(inv)) _invertCurve(ctx, p, inv);
    }

    /// @notice The boundary regime of the inverse walk: the pre-boundary candidates fill FULLY on the live pass (the
    /// forward's apply, bit-identical to the projection), the positioning input joins the budget, and the boundary
    /// candidate fills what the positioned curve leaves of the target.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param start The first in-path tick's index.
    /// @param p The pass state after the stale prefix (memory only).
    /// @param inv The inverse walk's state (its candidates' prices and outputs), advanced in place.
    function _invertBoundary(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        uint256 start,
        Sweep.Pass memory p,
        Inverse memory inv
    ) private view {
        uint256 kStar = inv.boundary;
        p.inRemaining = Sweep.UNBOUNDED_FLOW;
        for (uint256 j; j + 1 < kStar; ++j) {
            SweepPlan._quoteFillTick(ctx, inputSide, ticks[start + j], inv.prices[j], p);
        }
        inv.netIn += Sweep.UNBOUNDED_FLOW - p.inRemaining + inv.positioned;
        if (kStar >= 2) inv.target -= inv.cumF[kStar - 2];
        // priced, and at or under the target: the winning probe passed the output-axis predicate on this very input
        (uint256 curveOut,) = SweepPlan._curveOutAt(ctx, p, inv.positioned);
        inv.target -= curveOut;
        if (inv.target != 0) {
            _invertTick(ctx, inputSide, ticks[start + kStar - 1], inv.prices[kStar - 1], p, inv);
        }
        // the curve past the positioning delivers the positioned output again: hand it the whole remainder
        if (!_closed(inv)) inv.target += curveOut;
    }

    /// @notice The curve leg of the inverse walk: ONE exact inversion of the residual `getDy` on the unmoved curve,
    /// from the committed positioning (lifted to where the pinned walls upstream pin); a refused curve voids the
    /// walk's candidate, leaving the closing alternative (or the caller's typed refusal).
    /// @param ctx The immutable sweep context.
    /// @param p The pass state (its curve is the planning curve; read-only here).
    /// @param inv The inverse walk's state, closed in place.
    function _invertCurve(Sweep.Ctx memory ctx, Sweep.Pass memory p, Inverse memory inv) private pure {
        uint256 cLo = inv.positioned + inv.floorIn.zeroFloorSub(inv.netIn);
        (uint256 c, bool ok) = CryptoSwapMath.tryGetDx(p.curve, ctx.inCoin, ctx.outCoin, inv.target, cLo);
        if (!ok) {
            inv.netIn = type(uint256).max;
            return;
        }
        inv.netIn += c - inv.positioned;
        inv.target = 0;
    }
}
