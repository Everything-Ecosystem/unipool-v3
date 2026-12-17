// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, OrderFill, TickGrid, TokenStorage } from "../UniPoolTypes.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { TickMath } from "./TickMath.sol";
import { WAD } from "./UniPoolConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "./UniPoolPairEffectiveState.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairSweep as Sweep } from "./UniPoolPairSweep.sol";

/// @title The in-path split plan of the swap sweep (v3 execution layer).
/// @notice How many in-path walls a swap fills, and the curve input that positions the boundary one.
/// @dev View code; the swap and its quote twins call {planSplit} once per pass, the inverse walk {planInverse}.
library UniPoolPairSweepPlan {
    using FixedPointMathLib for uint256;

    /// @notice The split plan's working state, threaded as ONE memory pointer (shallow frames, legacy codegen).
    /// @param start Index of the first IN-PATH tick in the collected walk (the stale prefix ends there).
    /// @param count The candidate count: the in-path ticks before the caller's bound and the bracket's far end.
    /// @param projected How many candidates the lazy full-fill projection has covered so far.
    /// @param cumW `cumW[j]` = cumulative taker-flow consumption of candidates `0..j` filling FULLY
    /// (flow-unbounded, real-budget-capped) — the wall side of the reachability predicate.
    /// @param proj The projection pass: the real delivery budgets under an {UniPoolPairSweep.UNBOUNDED_FLOW} flow, run
    /// through the SAME {_quoteFillTick} path the quote uses (`cumW[j] = UNBOUNDED_FLOW − proj.inRemaining`).
    /// @param memo The positioning solver's warm-start memo: cold at plan start, re-armed by tier-1 hits, left
    /// holding tier-2's final bracket otherwise ({_uWarm} / {_seedPositioning}).
    /// @param inverse Whether the plan serves the inverse walk ({UniPoolPairSweepInverse.quoteSweepIn}): the boundary
    /// search then tests the OUTPUT axis on the very same probe sequence, so its solves are the forward's for the
    /// budget the walk names.
    /// @param target The OUT-token target the inverse search tests against (unused on the forward plan).
    /// @param cumF `cumF[j]` = cumulative taker OUTPUT of candidates `0..j` filling FULLY (inverse plan only).
    /// @param good The largest candidate count a deciding probe ({_probeDet}) reached (0 ⇒ none yet).
    /// @param goodNeed The deciding positioning input at `good`.
    /// @param bad The smallest candidate count a deciding probe missed (`count + 1` ⇒ none yet).
    /// @param mode How the next probe positions: {POS_SOLVE} or {POS_SNAP}.
    /// @param prices `prices[j]` = candidate `j`'s static price `B`, computed once when the plan opens.
    /// @param truncated Whether the list ended at a bracketed candidate no budget split reaches ({_beyondReach}).
    /// @param near The leading candidates priced past the bracket's near end, between the spot and the bracket.
    /// @param nearBehind Whether the planning curve already lies past them, so they need no positioning.
    struct SplitPlan {
        uint256 start;
        uint256 count;
        uint256 projected;
        uint256[] cumW;
        Sweep.Pass proj;
        EffState.Bracket memo;
        bool inverse;
        uint256 target;
        uint256[] cumF;
        uint256 good;
        uint256 goodNeed;
        uint256 bad;
        uint256 mode;
        uint256[] prices;
        bool truncated;
        uint256 near;
        bool nearBehind;
    }

    /// @dev {SplitPlan.mode}: the positioning solve, warm-started from the memo.
    uint256 internal constant POS_SOLVE = 0;
    /// @dev {SplitPlan.mode}: the solve, then its canonical lattice point ({EffState.canonicalPoint}).
    uint256 internal constant POS_SNAP = 1;

    /// @notice The plan across the library seam: the swap's ONE call into it, on a pass its two early exits cleared.
    /// @param ctx The immutable sweep context (a copy: the bracket the plan writes into it stays here).
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param start The first in-path tick's index (== the stale prefix length).
    /// @param nTicks The number of collected ticks.
    /// @param p The pass state, its delivery budgets read (a copy; its `inRemaining` is the budget the plan splits).
    /// @return kStar_ The number of in-path ticks that fill (the last one against the true remaining flow).
    /// @return posInput_ The net curve input to position the spot at the boundary tick's `B` (0 when `kStar_ == 0`).
    /// @return yFinal_ The final residual's `get_y` when the whole book fills ({_fillsWholeBook}), else 0.
    /// @return netFinal_ The final residual `yFinal_` was solved for.
    function planSplit(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        uint256 start,
        uint256 nTicks,
        Sweep.Pass memory p
    ) public view returns (uint256 kStar_, uint256 posInput_, uint256 yFinal_, uint256 netFinal_) {
        SplitPlan memory plan = _openPlan(ctx, ticks, start, nTicks, p);
        if (plan.count == 0) return (0, 0, 0, 0);
        uint256 k0;
        // a hint of `kStar == 0` ran the unreached short-circuit ({UniPoolPairSweep._planCleared}): it is unhinted
        if (ctx.planHint > 1) {
            uint256 k = FixedPointMathLib.min(ctx.planHint - 1, plan.count);
            Locator memory loc = Locator({ k0: 0, bad: plan.bad, x0: 0, x1: 0, reach: 0 });
            k0 = _locate(ctx, inputSide, ticks, plan, p, loc, k == 0 ? 1 : k, 1);
            // the unreached short-circuit a hint skips ({UniPoolPairSweep._planCleared}): its own verdict books nothing
            if (k0 == 0 && Sweep._stopsShortAt(ctx, p.curve, p.inRemaining, plan.prices[0])) return (0, 0, 0, 0);
        } else {
            Locator memory loc = Locator({ k0: 1, bad: plan.bad, x0: 0, x1: 0, reach: 0 });
            k0 = _locate(ctx, inputSide, ticks, plan, p, loc, 2, 2);
        }
        if (k0 == plan.count) {
            (yFinal_, netFinal_) = _fillsWholeBook(ctx, inputSide, ticks, plan, p);
            if (yFinal_ != 0) return (k0, 0, yFinal_, netFinal_);
        }
        (kStar_, posInput_) = _boundaryFrom(ctx, inputSide, ticks, plan, p, k0);
    }

    /// @notice The inverse walk's plan ({UniPoolPairSweepInverse.quoteSweepIn}): the boundary on the OUTPUT axis.
    /// @param ctx The immutable sweep context (a copy).
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param start The first in-path tick's index (== the stale prefix length).
    /// @param nTicks The number of collected ticks.
    /// @param p The pass state after the stale prefix (a copy).
    /// @param target The OUT-token target the search tests against.
    /// @return boundary_ The in-path boundary candidate count (0 when none).
    /// @return positioned_ Its positioning input.
    /// @return prices_ The candidates' static prices `B` (every one below the boundary set).
    /// @return cumF_ The candidates' cumulative full-fill outputs (every one below the boundary set).
    function planInverse(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        uint256 start,
        uint256 nTicks,
        Sweep.Pass memory p,
        uint256 target
    ) public view returns (uint256 boundary_, uint256 positioned_, uint256[] memory prices_, uint256[] memory cumF_) {
        SplitPlan memory plan = _openPlan(ctx, ticks, start, nTicks, p);
        prices_ = plan.prices;
        if (plan.count == 0) return (0, 0, prices_, cumF_);
        plan.inverse = true;
        plan.target = target;
        plan.cumF = new uint256[](plan.count);
        (boundary_, positioned_) = _searchBoundary(ctx, inputSide, ticks, plan, p);
        cumF_ = plan.cumF;
    }

    /// @notice Whether the budget fills every candidate whole and still moves the curve past the last `B` by a margin.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (its projection is extended to every candidate).
    /// @param p The pass state (its `inRemaining` is the budget, its `reserveD` the residual's invariant).
    /// @return yFinal_ The residual's `get_y` when the shortcut holds, else 0.
    /// @return netFinal_ The residual it was solved for.
    function _fillsWholeBook(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p
    ) private view returns (uint256 yFinal_, uint256 netFinal_) {
        CryptoSwapMath.CurveState memory c = p.curve;
        // the residual prices on `reserveD`, the positioning on `c.d`: one curve, or no shortcut
        if (p.reserveD == 0 || p.reserveD != c.d) return (0, 0);
        uint256 last = plan.count - 1;
        _projectTo(ctx, inputSide, ticks, plan, last);
        if (plan.projected != last) return (0, 0);
        bool coin0 = ctx.inCoin == 0;
        {
            uint256 funded = last == 0 ? 0 : plan.cumW[last - 1];
            if (p.inRemaining <= funded) return (0, 0);
            uint256 left = p.inRemaining - funded;
            if (last != 0) left = left.zeroFloorSub(funded / last);
            if (_endBalance(c, coin0, left, false) > c.d * EffState.BRACKET_HI_MUL) return (0, 0);
        }
        uint256 b = plan.prices[last];
        plan.proj.underFilled = false;
        _quoteFillTick(ctx, inputSide, ticks[plan.start + last], b, plan.proj);
        plan.cumW[last] = Sweep.UNBOUNDED_FLOW - plan.proj.inRemaining;
        plan.projected = plan.count;
        if (plan.proj.underFilled || p.inRemaining <= plan.cumW[last]) return (0, 0);
        netFinal_ = p.inRemaining - plan.cumW[last];
        yFinal_ = _endsPast(ctx, c, netFinal_, b);
        if (yFinal_ == 0) netFinal_ = 0;
    }

    /// @notice Whether `net` alone moves the planning curve past `b` by the stop-short margin, on the residual's solve.
    /// @param ctx The immutable sweep context (its coin indices set the direction).
    /// @param c The planning curve.
    /// @param net The NET IN input.
    /// @param b The candidate's static fill price `B` (WAD, coin0/coin1).
    /// @return y_ The end's `get_y` when it lies past `b` by the margin, else 0.
    function _endsPast(Sweep.Ctx memory ctx, CryptoSwapMath.CurveState memory c, uint256 net, uint256 b)
        internal
        pure
        returns (uint256 y_)
    {
        bool coin0 = ctx.inCoin == 0;
        // {CryptoSwapMath.tryGetDyOn}'s own IN balance and `get_y` for this input: the solve the residual reuses
        uint256 xIn = _endBalance(c, coin0, net, false);
        if (xIn < c.d / EffState.BRACKET_LO_DIV || xIn > c.d * EffState.BRACKET_HI_MUL) return 0;
        (uint256 y, bool ok) = CryptoSwapMath._tryGetY(c.ann, c.gamma, xIn, c.d);
        if (!ok) return 0;
        uint256 target = Sweep._targetPwad(b, c.priceScale);
        // a positioning lands within {EffState.POSITIONING_TOL_WAD} of its root: an end past `b` by the margin funds it
        if (coin0) {
            uint256 pEnd = CryptoSwapMath._getP(c.ann, c.gamma, xIn, y, c.d);
            if (pEnd > target && pEnd - target > target / Sweep.STOP_SHORT_MARGIN_DIV) y_ = y;
        } else {
            uint256 pEnd = CryptoSwapMath._getP(c.ann, c.gamma, y, xIn, c.d);
            if (pEnd < target && target - pEnd > target / Sweep.STOP_SHORT_MARGIN_DIV) y_ = y;
        }
    }

    /// @notice Opens the split plan (the candidate cutoff, the prefix sums and the projection pass): ONE preparation
    /// for the forward plan and the inverse walk.
    /// @param ctx The sweep context; its bracket endpoint prices are filled in place.
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param start The first in-path tick's index (== the stale prefix length).
    /// @param nTicks The number of collected ticks.
    /// @param p The pass state (its budgets seed the projection; read-only here).
    /// @return plan_ The opened plan (`count == 0` when no candidate is in reach).
    function _openPlan(Sweep.Ctx memory ctx, int24[] memory ticks, uint256 start, uint256 nTicks, Sweep.Pass memory p)
        internal
        pure
        returns (SplitPlan memory plan_)
    {
        // each bracket end is solved at most once per pass, for a target no solved point already places ({_inBracket})
        _liveCert(ctx, p);
        // candidate cutoff: the first tick beyond the caller's bound or the reconstruction bracket's FAR end ends the
        // prefix; ticks past it stay resting — a residual that crosses one anyway is a mechanical traversal
        // (stale-priority)
        plan_.start = start;
        plan_.prices = new uint256[](nTicks - start);
        while (start + plan_.count < nTicks) {
            uint256 b = TickMath._calcPriceAtTick(ticks[start + plan_.count], ctx.grid);
            plan_.prices[plan_.count] = b;
            if (_clampToBound(ctx, b) != b) break; // beyond the caller's bound: out of reach by policy
            // bridge WAD spot → WAD pre-scale get_p (inverse of spotPriceWad) for the bracket range gate
            uint256 targetPwad = Sweep._targetPwad(b, p.curve.priceScale);
            // past the whole budget's own curve end by the stop-short margin: every count misses it and the ones after
            if (_beyondReach(ctx, targetPwad)) {
                plan_.truncated = _inBracket(ctx, p.curve, targetPwad);
                break;
            }
            if (!_inBracket(ctx, p.curve, targetPwad)) {
                // past the NEAR end the tick lies between the spot and the bracket: the walk is monotone, so these
                // candidates form the prefix and the bracket's own candidates still follow them
                if (!_pastNearEnd(ctx, targetPwad)) break;
                ++plan_.near;
            }
            ++plan_.count;
        }
        if (plan_.near != 0) {
            plan_.nearBehind = ctx.anchored && _insideNearEnd(ctx, p.curve);
            // a near prefix the curve has not passed positions at the first candidate inside the bracket: none, no fill
            if (!plan_.nearBehind && plan_.count == plan_.near) plan_.count = 0;
        }
        if (plan_.count == 0) return plan_;

        plan_.cumW = new uint256[](plan_.count);
        plan_.bad = plan_.count + 1;
        plan_.proj = Sweep.Pass({
            inRemaining: Sweep.UNBOUNDED_FLOW,
            deadBudget: p.deadBudget,
            lentBudget: p.lentBudget,
            surplusBudget: p.surplusBudget,
            frontBudget: p.frontBudget,
            capacityBudget: p.capacityBudget,
            uncountedBudget: p.uncountedBudget,
            countedLent: p.countedLent,
            headroom: p.headroom,
            unbookedBudget: p.unbookedBudget,
            receivableRoom: p.receivableRoom,
            frontCredit: p.frontCredit,
            lendBorrowBps: p.lendBorrowBps,
            curve: p.curve,
            reserveD: p.reserveD,
            res: Sweep.SweepResult({
                takerOut: 0,
                residualNetIn: 0,
                residualOut: 0,
                makerFeeReserved: 0,
                custodyDebit: 0,
                lentPrincipalFilled: 0,
                growthBooked: 0,
                plan: 0,
                walkEnd: 0
            }),
            frontBooked: 0,
            underFilled: false
        });
    }

    /// @notice Finds the fill BOUNDARY — the deepest candidate count the budget funds (`inRemaining ≥ cumW[k−2] +
    /// I(B_k)`, so only candidates `0..k−2` are fully funded and the boundary tick `k` fills from the residual
    /// flow, possibly partially) — located from the front of the walk ({_locate}), decided by the deciding probes
    /// ({_boundaryFrom}).
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (candidate cutoff computed; projection extended lazily by the probes).
    /// @param p The pass state (its `inRemaining` is the budget the predicate tests against; read-only here).
    /// @return kStar_ The number of in-path ticks that fill (0 when even the first is unfundable).
    /// @return posInput_ The deciding positioning input `I(B_kStar)` (0 when `kStar_ == 0`).
    function _searchBoundary(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p
    ) internal view returns (uint256 kStar_, uint256 posInput_) {
        Locator memory loc = Locator({ k0: 0, bad: plan.bad, x0: 0, x1: 0, reach: 0 });
        // the plan's own stop-short exit cleared the first candidate ({UniPoolPairSweep._planCleared})
        if (!plan.inverse) loc.k0 = 1;
        uint256 k0 = _locate(ctx, inputSide, ticks, plan, p, loc, loc.k0 + 1, 2);
        return _boundaryFrom(ctx, inputSide, ticks, plan, p, k0);
    }

    /// @notice The locator's bracket ({_locate}): the boundary lies in `[k0, bad)` as far as the curve's reach tells.
    /// @param k0 The deepest count located so far.
    /// @param bad The shallowest count located out of reach so far.
    /// @param x0 The coin0 value balance where the last priced probe's curve ended (0 before one).
    /// @param x1 Its `get_y`.
    /// @param reach That end's spot price (WAD, coin0/coin1; 0 before one).
    struct Locator {
        uint256 k0;
        uint256 bad;
        uint256 x0;
        uint256 x1;
        uint256 reach;
    }

    /// @notice Locates the boundary from count `c` (gallop, then bisection); it decides nothing.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (candidate cutoff computed; projection extended lazily by the probes).
    /// @param p The pass state (its `inRemaining` is the budget the predicate tests against; read-only here).
    /// @param loc The locator's bracket, narrowed in place.
    /// @param c The first count probed, inside the bracket.
    /// @param step The gallop's step past the count located by the first probe.
    /// @return k0_ The located count, where the deciding probes start.
    function _locate(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        Locator memory loc,
        uint256 c,
        uint256 step
    ) private view returns (uint256 k0_) {
        while (loc.k0 + 1 < loc.bad) {
            uint256 verdict = _located(ctx, inputSide, ticks, plan, p, loc, c);
            if (verdict == 2) {
                if (_jumpsToLast(ctx, plan, p, loc, c)) step = loc.bad;
            } else if (verdict == 0) {
                step = 0;
            }
            c = step != 0 ? FixedPointMathLib.min(loc.k0 + step, loc.bad - 1) : loc.k0 + (loc.bad - loc.k0) / 2;
            step <<= 1;
        }
        k0_ = loc.k0;
        // the last curve end lies next to the boundary: the first deciding solve starts there, its point canonical
        if (loc.x0 != 0) _armPoint(plan.memo, loc.x0, loc.x1);
    }

    /// @notice Whether the walls up to the bracket's last count, at the projected mean, and the curve fit what is left.
    /// @param ctx The immutable sweep context (its direction and spot).
    /// @param plan The split plan (its prefix sums cover `k − 1` candidates).
    /// @param p The pass state (its `inRemaining` is the budget).
    /// @param loc The locator (its last priced reach).
    /// @param k The located count.
    /// @return jump_ Whether the last count is the next probe.
    function _jumpsToLast(
        Sweep.Ctx memory ctx,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        Locator memory loc,
        uint256 k
    ) private pure returns (bool jump_) {
        if (plan.inverse || k < 2 || loc.reach == 0) return true;
        uint256 top = loc.bad - 1;
        uint256 funded = plan.cumW[k - 2];
        uint256 left = p.inRemaining - funded;
        uint256 walls = funded * (top - k + 1) / (k - 1);
        uint256 last = plan.prices[top - 1];
        uint256 spot = ctx.spot0;
        uint256 toLast = spot > last ? spot - last : last - spot;
        uint256 toReach = spot > loc.reach ? spot - loc.reach : loc.reach - spot;
        if (toReach == 0) return true;
        // past this reach the last price leaves nothing for the walls, and below it the scaling stays under `left`
        if (toLast > toReach) return false;
        jump_ = left >= walls && left - walls >= left.fullMulDiv(toLast, toReach);
    }

    /// @notice Where the curve alone ends on what the first `k − 1` full fills leave, against the walk's prices.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (its projection is extended to `k − 1` candidates).
    /// @param p The pass state (its `inRemaining` is the budget; read-only here).
    /// @param loc The locator's bracket, narrowed in place.
    /// @param k The candidate count under test (1-indexed, inside the bracket).
    /// @return verdict_ 0 when `k` is out of reach, 1 when located, 2 when every deeper count of the bracket is too.
    function _located(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        Locator memory loc,
        uint256 k
    ) private view returns (uint256 verdict_) {
        _projectTo(ctx, inputSide, ticks, plan, k - 1);
        (bool left, uint256 rem) = _left(plan, p, k);
        if (!left) {
            loc.bad = k;
            return 0;
        }
        (bool priced, uint256 reach) = _reach(ctx, p.curve, rem, plan.inverse, loc);
        if (!priced) {
            loc.k0 = k;
            return 1;
        }
        loc.reach = reach;
        verdict_ = _bound(ctx, plan, loc, k, reach);
    }

    /// @param plan The split plan (its prefix sums cover `k − 1` candidates).
    /// @param p The pass state (its `inRemaining` is the budget).
    /// @param k The candidate count under test (1-indexed).
    /// @return left_ Whether the first `k − 1` full fills leave anything to the curve.
    /// @return rem_ What they leave: budget on the forward plan, target output on the inverse walk.
    function _left(SplitPlan memory plan, Sweep.Pass memory p, uint256 k)
        private
        pure
        returns (bool left_, uint256 rem_)
    {
        uint256 total = plan.inverse ? plan.target : p.inRemaining;
        uint256 funded = k >= 2 ? (plan.inverse ? plan.cumF[k - 2] : plan.cumW[k - 2]) : 0;
        if (total >= funded) (left_, rem_) = (true, total - funded);
    }

    /// @notice Narrows the bracket by the reach of probe `k`.
    /// @param ctx The immutable sweep context (its direction).
    /// @param plan The split plan (its prices).
    /// @param loc The locator's bracket, narrowed in place.
    /// @param k The probed count.
    /// @param reach The curve's end price for what the first `k − 1` full fills leave (WAD spot).
    /// @return verdict_ As {_located}.
    function _bound(Sweep.Ctx memory ctx, SplitPlan memory plan, Locator memory loc, uint256 k, uint256 reach)
        private
        pure
        returns (uint256 verdict_)
    {
        // widened by the stop-short margin: a count priced inside it may be reached, one priced past it is not
        reach =
            ctx.isToken0Out ? reach - reach / Sweep.STOP_SHORT_MARGIN_DIV : reach + reach / Sweep.STOP_SHORT_MARGIN_DIV;
        if (!_within(ctx, plan.prices[k - 1], reach)) {
            loc.bad = k;
            // a shallower count is left more for the curve: one priced inside this reach is located as well
            for (uint256 j = k - 1; j > loc.k0; --j) {
                if (_within(ctx, plan.prices[j - 1], reach)) {
                    loc.k0 = j;
                    break;
                }
            }
            return 0;
        }
        loc.k0 = k;
        // a deeper count is left less for the curve: the first priced past this reach is out of it
        for (uint256 j = k + 1; j < loc.bad; ++j) {
            if (!_within(ctx, plan.prices[j - 1], reach)) {
                loc.bad = j;
                return 1;
            }
        }
        return 2;
    }

    /// @param ctx The immutable sweep context (its direction).
    /// @param b A candidate's static price `B` (WAD spot).
    /// @param reach The curve's widened end price (WAD spot).
    /// @return within_ Whether `b` sits at or before `reach` in the sweep direction.
    function _within(Sweep.Ctx memory ctx, uint256 b, uint256 reach) private pure returns (bool within_) {
        within_ = ctx.isToken0Out ? b >= reach : b <= reach;
    }

    /// @notice The spot where the planning curve ends when `amount` alone is fed (forward) or drawn (inverse).
    /// @param ctx The immutable sweep context (its coin indices).
    /// @param c The planning curve.
    /// @param amount The raw amount moved.
    /// @param inverse Whether the amount is drawn as output.
    /// @param loc The locator, whose end point is set when the end is priced.
    /// @return ok_ False where the end leaves the bracket's caps or `get_y` refuses it.
    /// @return spot_ The end's spot price (WAD, coin0/coin1).
    function _reach(
        Sweep.Ctx memory ctx,
        CryptoSwapMath.CurveState memory c,
        uint256 amount,
        bool inverse,
        Locator memory loc
    ) private pure returns (bool ok_, uint256 spot_) {
        bool coin0 = (inverse ? ctx.outCoin : ctx.inCoin) == 0;
        uint256 x = _endBalance(c, coin0, amount, inverse);
        if (x < c.d / EffState.BRACKET_LO_DIV || x > c.d * EffState.BRACKET_HI_MUL) return (false, 0);
        (uint256 y, bool inDomain) = CryptoSwapMath.tryGetYAnalytic(c.ann, c.gamma, x, c.d);
        if (!inDomain) return (false, 0);
        (loc.x0, loc.x1) = coin0 ? (x, y) : (y, x);
        (ok_, spot_) = (true, _endSpot(c, loc));
    }

    /// @param c The planning curve.
    /// @param coin0 Whether the amount moves coin 0.
    /// @param amount The raw amount moved.
    /// @param inverse Whether the amount is drawn (else fed).
    /// @return x_ The moved coin's value balance: 0 when the amount drains it, `max` past the bracket's ceiling.
    function _endBalance(CryptoSwapMath.CurveState memory c, bool coin0, uint256 amount, bool inverse)
        private
        pure
        returns (uint256 x_)
    {
        uint256 raw = coin0 ? c.reserve0 : c.reserve1;
        if (inverse) {
            if (amount >= raw) return 0;
            raw -= amount;
        } else {
            raw += amount;
        }
        if (coin0) return raw * c.precision0;
        // the bracket ceiling is checked before the scale-up, so an amount past it cannot overflow the product
        if (raw * c.precision1 > (c.d * EffState.BRACKET_HI_MUL).fullMulDiv(WAD, c.priceScale)) {
            return type(uint256).max;
        }
        x_ = (raw * c.precision1).fullMulDiv(c.priceScale, WAD);
    }

    /// @param c The planning curve.
    /// @param loc The locator (its end point).
    /// @return spot_ The end point's spot price (WAD, coin0/coin1).
    function _endSpot(CryptoSwapMath.CurveState memory c, Locator memory loc) private pure returns (uint256 spot_) {
        spot_ = CryptoSwapMath._getP(c.ann, c.gamma, loc.x0, loc.x1, c.d).fullMulDiv(c.priceScale, WAD);
    }

    /// @notice Narrows the plan's deciding bounds by one verdict.
    /// @param plan The split plan.
    /// @param k The candidate count decided.
    /// @param ok Its verdict.
    /// @param needIn Its deciding positioning input.
    function _record(SplitPlan memory plan, uint256 k, bool ok, uint256 needIn) private pure {
        if (ok) {
            if (k > plan.good) (plan.good, plan.goodNeed) = (k, needIn);
        } else if (k < plan.bad) {
            plan.bad = k;
        }
    }

    /// @notice The deciding boundary (the largest `k` {_probeDet} reaches), galloped out of `k0` and bisected.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (its `good`/`bad`: deciding verdicts already known, `good < bad`).
    /// @param p The pass state (its `inRemaining` is the budget the predicate tests against; read-only here).
    /// @param k0 The start (`<= plan.count`).
    /// @return kStar_ The number of in-path ticks that fill (0 when even the first is unfundable).
    /// @return posInput_ The deciding positioning input `I(B_kStar)` (0 when `kStar_ == 0`).
    function _boundaryFrom(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        uint256 k0
    ) private view returns (uint256 kStar_, uint256 posInput_) {
        if (k0 > plan.good && k0 < plan.bad) {
            _probeDet(ctx, inputSide, ticks, plan, p, k0, false);
        }
        uint256 step = 1;
        if (plan.good >= k0) {
            while (plan.good + 1 < plan.bad) {
                uint256 c = k0 + step;
                if (c <= plan.good) c = plan.good + 1;
                if (c >= plan.bad) c = plan.bad - 1;
                if (!_probeDet(ctx, inputSide, ticks, plan, p, c, true)) break;
                step <<= 1;
            }
        } else {
            while (plan.good + 1 < plan.bad) {
                uint256 c = k0 > step ? k0 - step : 0;
                if (c <= plan.good) c = plan.good + 1;
                if (c >= plan.bad) c = plan.bad - 1;
                if (_probeDet(ctx, inputSide, ticks, plan, p, c, false)) break;
                step <<= 1;
            }
        }
        while (plan.bad - plan.good > 1) {
            _probeDet(ctx, inputSide, ticks, plan, p, plan.good + (plan.bad - plan.good) / 2, false);
        }
        return (plan.good, plan.goodNeed);
    }

    /// @notice One deciding probe, recorded into the plan: its verdict and input are functions of the state and `k`.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan.
    /// @param p The pass state (its `inRemaining` is the budget; read-only here).
    /// @param k The candidate count under test (1-indexed).
    /// @param quick Whether to try the stop-short check first (a probe expected to miss).
    /// @return ok_ Whether `k` is reachable.
    function _probeDet(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        uint256 k,
        bool quick
    ) private view returns (bool ok_) {
        // a miss decided without positioning is the same miss at the last count too: its cold solve only prices hits
        if (quick && k >= 2 && !plan.inverse && _missesPastGood(ctx, inputSide, ticks, plan, p, k)) {
            if (k < plan.bad) plan.bad = k;
            return false;
        }
        // the first and last counts position cold, every other one on its canonical point (a near count on the point
        // it positions at, {_positionedAt}: every count of a near prefix then books one input)
        uint256 positioned = _positionedAt(plan, k);
        if (positioned == 1 || (positioned == plan.count && !plan.truncated)) {
            plan.memo = EffState.Bracket({ lo: 0, hi: 0, pLo: 0, pHi: 0, fLo: 0, fHi: 0, side: 0, yLo: 0, yHi: 0 });
        } else {
            plan.mode = POS_SNAP;
        }
        uint256 needIn;
        (ok_, needIn) = _reachable(ctx, inputSide, ticks, plan, p, k);
        plan.mode = POS_SOLVE;
        _record(plan, k, ok_, needIn);
    }

    /// @notice A miss at `k` decided without positioning it: `I(k) >= I(k − 1)`, or the budget stops short of `B_k`.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (its projection is extended to `k − 1` candidates).
    /// @param p The pass state (its `inRemaining` is the budget; read-only here).
    /// @param k The candidate count under test (1-indexed, `>= 2`).
    /// @return miss_ True when `k` is decided out of reach.
    function _missesPastGood(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        uint256 k
    ) private view returns (bool miss_) {
        _projectTo(ctx, inputSide, ticks, plan, k - 1);
        if (k == plan.good + 1 && p.inRemaining < plan.cumW[k - 2] + plan.goodNeed) return true;
        miss_ = _quickShort(ctx, inputSide, ticks, plan, p, k);
    }

    /// @notice Whether the budget left past candidates `0..k−2`'s full fills provably stops short of `B_k`.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (its projection is extended to `k − 1` candidates).
    /// @param p The pass state (its `inRemaining` is the budget; read-only here).
    /// @param k The candidate count under test (1-indexed, `>= 2`).
    /// @return short_ True when `k` is provably out of reach.
    function _quickShort(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        uint256 k
    ) private view returns (bool short_) {
        _projectTo(ctx, inputSide, ticks, plan, k - 1);
        uint256 funded = plan.cumW[k - 2];
        if (p.inRemaining < funded) return true;
        short_ = Sweep._stopsShortAt(ctx, p.curve, p.inRemaining - funded, plan.prices[k - 1]);
    }

    /// @notice The reachability predicate at candidate count `k` (1-indexed): the budget covers the first `k−1`
    /// candidates' FULL fills plus the net curve input positioning the spot at candidate `k`'s `B`.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan (its projection is extended to `k − 1` candidates; its memo warm-starts the solve).
    /// @param p The pass state (its `inRemaining` is the budget; read-only here).
    /// @param k The candidate count under test (1-indexed).
    /// @return ok_ Whether the budget funds `k − 1` full fills plus the positioning at candidate `k` (on an inverse
    /// plan: whether the target sits at or past what that positioning budget delivers).
    /// @return needIn_ The positioning input at the count {_positionedAt} names (0 when it is out of the bracket).
    function _reachable(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        Sweep.Pass memory p,
        uint256 k
    ) private view returns (bool ok_, uint256 needIn_) {
        _projectTo(ctx, inputSide, ticks, plan, k - 1);
        bool inRange = true;
        // a near candidate the planning curve already lies past needs no positioning
        if (k > plan.near || !plan.nearBehind) {
            uint256 b = plan.prices[_positionedAt(plan, k) - 1];
            (needIn_, inRange) = _curveInputToPrice(ctx, p.curve, b, plan.memo, plan.mode);
        }
        if (!inRange) return (false, needIn_);
        if (!plan.inverse) return (p.inRemaining >= (k >= 2 ? plan.cumW[k - 2] : 0) + needIn_, needIn_);
        // the inverse walk tests the OUTPUT axis on the SAME probe sequence: candidate `k` is reachable when the
        // target sits at or past what its positioning budget delivers — the prefix's full fills plus the curve up
        // to `B_k` — so the solves, and every positioning input, are the ones the forward finds for that budget
        (uint256 curveOut, bool priced) = _curveOutAt(ctx, p, needIn_);
        ok_ = priced && plan.target >= (k >= 2 ? plan.cumF[k - 2] : 0) + curveOut;
    }

    /// @notice The count the probe at `k` positions at: `k`, or the first count past a near prefix not yet passed.
    /// @param plan The split plan (its near prefix).
    /// @param k The candidate count under test (1-indexed).
    /// @return at_ The count positioned at.
    function _positionedAt(SplitPlan memory plan, uint256 k) private pure returns (uint256 at_) {
        at_ = k <= plan.near && !plan.nearBehind ? plan.near + 1 : k;
    }

    /// @notice The curve's output for a residual `net`, exactly as {UniPoolPairSweep._applyCurveSegment} prices it:
    /// nothing for nothing (the forward never solves a zero residual, and a solve at zero can refuse on solver dust).
    /// @param ctx The immutable sweep context (its coin indices set the direction).
    /// @param p The pass state (its curve is the planning curve; read-only here).
    /// @param net The NET IN-token amount routed through the curve.
    /// @return out_ The OUT-token the curve pays for `net` (zero when `priced_` is false).
    /// @return priced_ Whether the curve prices the leg.
    function _curveOutAt(Sweep.Ctx memory ctx, Sweep.Pass memory p, uint256 net)
        internal
        pure
        returns (uint256 out_, bool priced_)
    {
        if (net == 0) return (0, true);
        (out_, priced_) = CryptoSwapMath.tryGetDy(p.curve, ctx.inCoin, ctx.outCoin, net);
    }

    /// @notice Lazily extends the full-fill projection to `count` candidates via the shared {_quoteFillTick} under
    /// the {UniPoolPairSweep.UNBOUNDED_FLOW} flow: every wall's budget-capped FULL consumption joins `cumW`.
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid).
    /// @param ticks The collected ticks (stale prefix, then in-path crossing order).
    /// @param plan The split plan, its `projected`/`cumW`/`proj` advanced in place.
    /// @param count The candidate count the projection must cover before returning.
    function _projectTo(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24[] memory ticks,
        SplitPlan memory plan,
        uint256 count
    ) private view {
        while (plan.projected < count) {
            _quoteFillTick(ctx, inputSide, ticks[plan.start + plan.projected], plan.prices[plan.projected], plan.proj);
            plan.cumW[plan.projected] = Sweep.UNBOUNDED_FLOW - plan.proj.inRemaining;
            if (plan.inverse) plan.cumF[plan.projected] = plan.proj.res.takerOut;
            ++plan.projected;
        }
    }

    /// @notice VIEW twin of {UniPoolPairSweep._fillTick}: same reads, same pass bookkeeping, no storage write — the
    /// skipped storage legs never feed back into the taker amounts within one sweep (each collected tick is visited at
    /// most once).
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The mutable pass state (memory), updated exactly like the mutating fills update it.
    function _quoteFillTick(
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Sweep.Pass memory p
    ) internal view {
        // mirror of {UniPoolPairSweep._fillTick}: NON-LENT sub-bucket first, then LENT, each capped by its OWN delivery
        // sub-budget (deadBudget/lentBudget) and threading the SAME flow — quote and exec decision-for-decision
        uint256 versions = ExecVersions._load(inputSide, tick);
        _quoteSubBucket(versions, ctx, inputSide, tick, b, p, false);
        _quoteSubBucket(versions, ctx, inputSide, tick, b, p, true);
    }

    /// @notice VIEW twin of {UniPoolPairSweep._fillSubBucket}: the SHARED {UniPoolPairSweep._priceSubBucket} decisions,
    /// then the pass bookkeeping alone — every storage leg the execution runs afterwards is skipped.
    /// @param versions The tick's version slot ({UniPoolPairExecVersions._load}).
    /// @param ctx The immutable sweep context.
    /// @param inputSide The maker INPUT side (== the crossed exec grid == the taker OUT side).
    /// @param tick The crossed tick.
    /// @param b The tick's static fill price `B` (WAD, coin0/coin1).
    /// @param p The mutable pass state, updated exactly like {UniPoolPairSweep._fillSubBucket} updates it.
    /// @param isLent Whether to quote the LENT sub-bucket (yield shares) or the NON-LENT dead-principal one.
    function _quoteSubBucket(
        uint256 versions,
        Sweep.Ctx memory ctx,
        TokenStorage storage inputSide,
        int24 tick,
        uint256 b,
        Sweep.Pass memory p,
        bool isLent
    ) internal view {
        OrderFill memory o;
        (ExecBucket storage bucket, Sweep.SubBucketFill memory f,) =
            Sweep._priceSubBucket(versions, ctx, inputSide, tick, b, p, isLent, o);
        // a sub-bucket filled whole, or empty, fills alike under any flow at or above its cost
        if (!f.filled) {
            if (!f.empty) p.underFilled = true;
            return;
        }
        if (o.filledInput != o.combined) p.underFilled = true;

        // consume the pass budgets IDENTICALLY to {UniPoolPairSweep._fillOrderLegs} (the shared helper it calls),
        // storage-write-free — the front extends the wall-cap past the sub-budget, so a plain `-=` here would
        // underflow
        (uint256 custodyDebit, uint256 yieldPrincipalFilled, uint256 growthBooked,) =
            Sweep._consumeFillBudgets(bucket, o, p, isLent);
        // the maker-input ledger move the EXECUTION commits through {UniPoolPairClaim._applyFillCustody}: carried
        // here so the quote's residual guard can read the ledger the fills leave, as the execution's guard does
        p.res.custodyDebit += custodyDebit;
        p.res.lentPrincipalFilled += yieldPrincipalFilled;
        p.res.growthBooked += growthBooked;
        // flip outcomes never feed back into the taker amounts or `makerFeeReserved` within one pass (opposite-grid
        // booking only), so the quote needs no flip leg
        p.res.takerOut += o.filledInput;
        p.inRemaining -= f.flowUsed;
        p.res.makerFeeReserved += o.makerFee;
    }

    /* ─────────────────────────────── Curve V2 seam
    ─────────────────────────────── */

    /// @notice The Curve V2 seam: the NET IN-coin input that moves the spot to the tick price `b` on the given
    /// memory reserves, and whether `b` is within the reconstruction bracket's representable range.
    /// @param ctx The immutable sweep context (for `inCoin` / direction and the hoisted bracket endpoints).
    /// @param curve The current MEMORY reserves.
    /// @param b The target tick price (WAD spot, coin0/coin1).
    /// @param memo The warm-start memo ({SplitPlan.memo}): seeded per target, left holding the solve's final bracket.
    /// @param mode {SplitPlan.mode}: the solve, or the canonical point of the solve.
    /// @return netIn_ The NET raw IN-coin input to move spot to `b` (0 if already reached in the sweep direction).
    /// @return ok_ Whether `b` is within the reconstruction bracket's representable price range (NOT whether the price
    /// can physically move there — `getDy`'s domain is wider; see the dev note).
    function _curveInputToPrice(
        Sweep.Ctx memory ctx,
        CryptoSwapMath.CurveState memory curve,
        uint256 b,
        EffState.Bracket memory memo,
        uint256 mode
    ) private pure returns (uint256 netIn_, bool ok_) {
        // bridge WAD spot → WAD pre-scale get_p (inverse of spotPriceWad); as in {_openPlan}'s bracket range gate
        uint256 targetPwad = Sweep._targetPwad(b, curve.priceScale);

        // hoisted range gate: outside the bracket ⇒ the sweep cannot POSITION the wall — NOT that the price can't
        // move there (the bracket is a strict sub-interval of getDy's safe domain, so the residual dump may still
        // cross it: a mechanical traversal, the wall goes stale)
        if (!_inBracket(ctx, curve, targetPwad)) return (0, false);
        ok_ = true;

        // reconstruct the value-unit reserves at `b` on the LIVE D, direction-favouring so the positioning always
        // REACHES the tick with pool-favouring overshoot dust — falling favours DEBT (implied price <= b, the `lo`
        // side), rising favours CREDIT (>= b, the `hi` side): the clamp sides named by
        // {UniPoolPairEffectiveState._tryReconstructForDebt}/{_tryReconstructForCredit}, which the price-EMA's
        // tier-2 basis also uses. TIER 1 is the closed-probe fast
        // solve ({EffState.tryFastReconstruct}), warm-started from the memo (the planning curve never moves and
        // consecutive targets are adjacent ticks); a hit re-arms the memo as a degenerate bracket
        uint256 x0;
        uint256 x1;
        bool fastOk;
        if (mode == POS_SNAP) {
            (fastOk, x0, x1) = _tryFastCanonical(ctx, curve, memo, targetPwad);
            if (fastOk) mode = POS_SOLVE;
        } else {
            (fastOk, x0, x1) = _tryFastPositioning(ctx, curve, memo, targetPwad);
        }
        if (!fastOk) {
            // TIER 2 (fast-path miss): seed the bracketed Illinois solver ({EffState.solvePositioning}) from
            // the memo — the valid-side re-check keeps `p(lo) <= target <= p(hi)` true by construction — and
            // adopt its value-returned bracket back into the memo ({_adoptBracket})
            if (ctx.pLoPwad == 0) _setBracketLo(ctx, curve);
            if (ctx.pHiPwad == 0) _setBracketHi(ctx, curve);
            _seedPositioning(ctx, memo, targetPwad);
            _adoptBracket(memo, EffState.solvePositioning(curve.ann, curve.gamma, curve.d, targetPwad, memo));
            x0 = ctx.isToken0Out ? memo.lo : memo.hi;
            // the chosen endpoint's `y` when the bracket carries it; 0 ⇒ cold-solved in the conversion below
            x1 = ctx.isToken0Out ? memo.yLo : memo.yHi;
        }
        if (mode != POS_SOLVE) {
            // the canonical point is a function of the target alone, whatever start the solve came from
            if (!_snap(ctx, curve, memo, targetPwad, x0)) return (0, false);
            (x0, x1) = (memo.lo, memo.yLo);
        }

        // the IN coin's value-unit target back to a RAW reserve, diffed against the current reserve (0 if reached)
        if (ctx.inCoin == 0) {
            uint256 targetRaw0 = x0 / curve.precision0; // inverse of `bal·precision0`
            netIn_ = targetRaw0 > curve.reserve0 ? targetRaw0 - curve.reserve0 : 0;
        } else {
            if (x1 == 0) x1 = CryptoSwapMath.getYAnalytic(curve.ann, curve.gamma, x0, curve.d);
            uint256 targetRaw1 = x1.fullMulDiv(WAD, curve.priceScale) / curve.precision1; // inverse coin1 transform
            netIn_ = targetRaw1 > curve.reserve1 ? targetRaw1 - curve.reserve1 : 0;
        }
    }

    /// @notice Arms the memo with the canonical lattice point of a solve's landing ({EffState.canonicalPoint}).
    /// @param ctx The immutable sweep context (the clamp side).
    /// @param curve The current MEMORY reserves.
    /// @param memo The warm-start memo, rewritten in place on success.
    /// @param targetPwad The positioning target (WAD, pre-scale `get_p` unit).
    /// @param xLanding The landing to snap from.
    /// @return ok_ False when the lattice holds no point on the clamp side inside the bracket.
    function _snap(
        Sweep.Ctx memory ctx,
        CryptoSwapMath.CurveState memory curve,
        EffState.Bracket memory memo,
        uint256 targetPwad,
        uint256 xLanding
    ) private pure returns (bool ok_) {
        uint256 x0;
        uint256 x1;
        (ok_, x0, x1) = EffState.canonicalPoint(curve.ann, curve.gamma, curve.d, targetPwad, !ctx.isToken0Out, xLanding);
        _armPoint(memo, x0, x1);
    }

    /// @notice TIER 1 snapped to its canonical point ({EffState.tryFastCanonical}); a hit arms the memo.
    /// @param ctx The immutable sweep context (the clamp side).
    /// @param curve The current MEMORY reserves.
    /// @param memo The warm-start memo (its warm start read, re-armed on a hit).
    /// @param targetPwad The positioning target (WAD, pre-scale `get_p` unit).
    /// @return ok_ Whether tier 1 hit and the canonical point exists.
    /// @return x0_ The canonical value-unit balance of coin0.
    /// @return x1_ Its `get_y`.
    function _tryFastCanonical(
        Sweep.Ctx memory ctx,
        CryptoSwapMath.CurveState memory curve,
        EffState.Bracket memory memo,
        uint256 targetPwad
    ) private pure returns (bool ok_, uint256 x0_, uint256 x1_) {
        uint256 uWarm = _uWarm(curve, memo);
        (ok_, x0_, x1_) =
            EffState.tryFastCanonical(curve.ann, curve.gamma, curve.d, targetPwad, !ctx.isToken0Out, uWarm);
        if (ok_) _armPoint(memo, x0_, x1_);
    }

    /// @notice Arms the memo with a canonical point as a degenerate bracket.
    /// @param memo The warm-start memo, rewritten in place.
    /// @param x0 The point's value-unit coin0 balance.
    /// @param x1 Its `get_y`.
    function _armPoint(EffState.Bracket memory memo, uint256 x0, uint256 x1) private pure {
        memo.lo = x0;
        memo.hi = x0;
        memo.yLo = x1;
        memo.yHi = x1;
        memo.pLo = 0;
        memo.pHi = 0;
    }

    /// @notice TIER 1 in its own frame (legacy codegen): {EffState.tryFastReconstruct}; on a hit, re-arms the memo as a
    /// degenerate bracket holding the anchored point.
    /// @param ctx The immutable sweep context (for the direction's solvency clamp side).
    /// @param curve The current MEMORY reserves.
    /// @param memo The warm-start memo, re-armed in place on a hit.
    /// @param targetPwad The positioning target (WAD, pre-scale `get_p` unit).
    /// @return ok_ Whether the fast path found and anchored a root (false ⇒ tier 2 decides).
    /// @return x0_ The anchored value-unit balance of coin0 (zero on a miss).
    /// @return x1_ The anchored value-unit balance of coin1 (zero on a miss).
    function _tryFastPositioning(
        Sweep.Ctx memory ctx,
        CryptoSwapMath.CurveState memory curve,
        EffState.Bracket memory memo,
        uint256 targetPwad
    ) private pure returns (bool ok_, uint256 x0_, uint256 x1_) {
        uint256 p;
        (ok_, x0_, x1_, p) = EffState.tryFastReconstruct(
            curve.ann, curve.gamma, curve.d, targetPwad, !ctx.isToken0Out, _uWarm(curve, memo)
        );
        if (!ok_) return (false, 0, 0);
        memo.lo = memo.hi = x0_;
        memo.pLo = memo.pHi = p;
        memo.yLo = memo.yHi = x1_;
    }

    /// @notice The tier-1 warm start (0 ⇒ cold): the memo's last root product `lo·yLo` when armed, else the LIVE
    /// on-curve balance product in value units ({CryptoSwapMath._toValueUnit}'s transform).
    /// @param curve The current MEMORY reserves.
    /// @param memo The warm-start memo (read-only here).
    /// @return uWarm_ The tier-1 warm start (0 ⇒ cold).
    function _uWarm(CryptoSwapMath.CurveState memory curve, EffState.Bracket memory memo)
        private
        pure
        returns (uint256 uWarm_)
    {
        // memo products are on-curve, so bounded by the curve domain
        if (memo.lo != 0 && memo.yLo != 0) return memo.lo * memo.yLo;
        // overflow guard: an out-of-domain factor (synthetic/drained state beyond MAX_X) returns 0 instead of
        // overflowing — the fast solve then cold-starts mid-domain, correctness unaffected
        uint256 p0 = curve.precision0;
        uint256 p1 = curve.precision1;
        if (
            p0 != 0 && p1 != 0 && curve.priceScale != 0 && curve.priceScale <= 1e45 && curve.reserve0 <= 1e33 / p0
                && curve.reserve1 <= 1e33 / p1
        ) {
            uint256 x1v = (curve.reserve1 * p1).fullMulDiv(curve.priceScale, WAD);
            if (x1v <= 1e33) uWarm_ = curve.reserve0 * p0 * x1v;
        }
    }

    /// @notice Assembles a VALID solver bracket for `targetPwad` into `memo`: an endpoint survives only when its
    /// recorded price sits on its own side of THIS target, else it falls back to the hoisted global endpoint.
    /// @param ctx The immutable sweep context (for the hoisted global bracket: its `x0` endpoints and their prices).
    /// @param memo The warm-start memo, rewritten in place into a valid bracket for this target.
    /// @param targetPwad The positioning target (WAD, pre-scale `get_p` unit).
    function _seedPositioning(Sweep.Ctx memory ctx, EffState.Bracket memory memo, uint256 targetPwad) private pure {
        // get_p is strictly increasing in x0, so two valid sides always satisfy lo <= hi; the caller gates the
        // target inside the globals, so the assembled bracket always contains it (the solver requires that)
        uint256 gLo = ctx.bracketLo;
        uint256 gHi = ctx.bracketHi;
        if (memo.pLo == 0 || memo.pLo > targetPwad || memo.lo <= gLo || memo.lo >= gHi) {
            memo.lo = gLo;
            memo.pLo = ctx.pLoPwad;
            memo.yLo = 0; // the endpoint moved without a solve: its Newton seed is unknown (cold)
        }
        if (memo.pHi == 0 || memo.pHi < targetPwad || memo.hi >= gHi || memo.hi <= gLo) {
            memo.hi = gHi;
            memo.pHi = ctx.pHiPwad;
            memo.yHi = 0;
        }
    }

    /// @notice Adopts the tier-2 solver's returned bracket into the caller's memo: {EffState.solvePositioning} is
    /// value-in/value-out across the delegatecall and `memo` is reached through a pointer ({SplitPlan.memo}), so the
    /// fields are copied rather than the pointer reassigned.
    /// @param memo The warm-start memo to overwrite (the caller's pointer).
    /// @param solved The solver's final bracket (a fresh memory copy).
    function _adoptBracket(EffState.Bracket memory memo, EffState.Bracket memory solved) private pure {
        memo.lo = solved.lo;
        memo.hi = solved.hi;
        memo.pLo = solved.pLo;
        memo.pHi = solved.pHi;
        memo.fLo = solved.fLo;
        memo.fHi = solved.fHi;
        memo.side = solved.side;
        memo.yLo = solved.yLo;
        memo.yHi = solved.yHi;
    }

    /// @notice Writes the reconstruction bracket of `c`'s fixed-`D` curve ({EffState.bracket}) into `ctx`.
    /// @param ctx The sweep context; its bracket fields are filled in place.
    /// @param c The MEMORY curve state (its `ann`/`gamma`/`d` fix the curve).
    function _setBracket(Sweep.Ctx memory ctx, CryptoSwapMath.CurveState memory c) private pure {
        _setBracketLo(ctx, c);
        _setBracketHi(ctx, c);
    }

    /// @notice Writes the bracket's lower end ({EffState.bracketLo}) into `ctx`.
    /// @param ctx The sweep context; its `bracketLo`/`pLoPwad` are filled in place.
    /// @param c The MEMORY curve state (its `ann`/`gamma`/`d` fix the curve).
    function _setBracketLo(Sweep.Ctx memory ctx, CryptoSwapMath.CurveState memory c) private pure {
        (ctx.bracketLo,, ctx.pLoPwad) = EffState.bracketLo(c.ann, c.gamma, c.d);
    }

    /// @notice Writes the bracket's upper end ({EffState.bracketHi}) into `ctx`.
    /// @param ctx The sweep context; its `bracketHi`/`pHiPwad` are filled in place.
    /// @param c The MEMORY curve state (its `ann`/`gamma`/`d` fix the curve).
    function _setBracketHi(Sweep.Ctx memory ctx, CryptoSwapMath.CurveState memory c) private pure {
        (ctx.bracketHi,, ctx.pHiPwad) = EffState.bracketHi(c.ann, c.gamma, c.d);
    }

    /// @notice Whether `pLo <= targetPwad <= pHi`, an end solved only when no certificate places the target past it.
    /// @param ctx The sweep context (its certificates; the bracket ends solved into it on demand).
    /// @param c The MEMORY curve state.
    /// @param targetPwad The target (WAD, pre-scale `get_p` unit).
    /// @return in_ Whether `pLo <= targetPwad <= pHi`.
    function _inBracket(Sweep.Ctx memory ctx, CryptoSwapMath.CurveState memory c, uint256 targetPwad)
        private
        pure
        returns (bool in_)
    {
        if (ctx.certAbove == 0 || targetPwad < ctx.certAbove) {
            if (ctx.pLoPwad == 0) _setBracketLo(ctx, c);
            if (targetPwad < ctx.pLoPwad) return false;
        }
        if (ctx.certBelow == 0 || targetPwad > ctx.certBelow) {
            if (ctx.pHiPwad == 0) _setBracketHi(ctx, c);
            if (targetPwad > ctx.pHiPwad) return false;
        }
        in_ = true;
    }

    /// @notice Whether a target {_inBracket} just refused lies past the bracket's NEAR end, not its far one.
    /// @param ctx The sweep context (its direction and the end prices {_inBracket} solved).
    /// @param targetPwad The target (WAD, pre-scale `get_p` unit).
    /// @return past_ True when the target lies between the spot and the bracket.
    function _pastNearEnd(Sweep.Ctx memory ctx, uint256 targetPwad) private pure returns (bool past_) {
        // a refusal at the far end may leave the near end unsolved (zero): only a solved end places the target
        past_ = ctx.isToken0Out ? ctx.pHiPwad != 0 && targetPwad > ctx.pHiPwad : targetPwad < ctx.pLoPwad;
    }

    /// @notice Whether the planning curve's own price lies inside the bracket's near end, which is then behind it.
    /// @param ctx The sweep context (its direction and the near end's price, solved).
    /// @param c The planning curve: a basis rebuilt inside the bracket at the band anchor.
    /// @return inside_ True when every target past the near end lies behind the curve.
    function _insideNearEnd(Sweep.Ctx memory ctx, CryptoSwapMath.CurveState memory c)
        private
        pure
        returns (bool inside_)
    {
        uint256 x1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        uint256 pCurve = CryptoSwapMath._getP(c.ann, c.gamma, c.reserve0 * c.precision0, x1, c.d);
        inside_ = ctx.isToken0Out ? pCurve <= ctx.pHiPwad : pCurve >= ctx.pLoPwad;
    }

    /// @notice Whether `targetPwad` lies past the whole budget's own curve end by the stop-short margin.
    /// @param ctx The sweep context (its direction and far certificate).
    /// @param targetPwad The target (WAD, pre-scale `get_p` unit).
    /// @return beyond_ True when no budget split reaches the target.
    function _beyondReach(Sweep.Ctx memory ctx, uint256 targetPwad) private pure returns (bool beyond_) {
        if (ctx.isToken0Out) {
            uint256 end = ctx.certAbove;
            beyond_ = end != 0 && targetPwad < end && end - targetPwad > end / Sweep.STOP_SHORT_MARGIN_DIV;
        } else {
            uint256 end = ctx.certBelow;
            beyond_ = end != 0 && targetPwad > end && targetPwad - end > end / Sweep.STOP_SHORT_MARGIN_DIV;
        }
    }

    /// @notice The near side's certificate: the spot of the planning curve's own reserves, inside the bracket.
    /// @param ctx The sweep context (its `spot0`; a certificate is written in place).
    /// @param p The pass state (its planning curve and the invariant solved from it).
    function _liveCert(Sweep.Ctx memory ctx, Sweep.Pass memory p) private pure {
        CryptoSwapMath.CurveState memory c = p.curve;
        if (p.reserveD == 0 || p.reserveD != c.d || ctx.spot0 == 0 || ctx.spot0 == type(uint256).max) return;
        uint256 x0 = c.reserve0 * c.precision0;
        uint256 x1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        uint256 floor = EffState._bracketFloor(c.gamma, c.d);
        // in-path targets lie past `spot0` in the travel direction: its own target bounds them on the near side
        uint256 spotTarget = Sweep._targetPwad(ctx.spot0, c.priceScale);
        if (ctx.isToken0Out) {
            uint256 hi = c.d * EffState.BRACKET_HI_MUL;
            if (x0 <= hi - hi / Sweep.CERT_MARGIN_DIV && x1 >= floor + floor / Sweep.CERT_MARGIN_DIV) {
                ctx.certBelow = spotTarget;
            }
        } else {
            uint256 lo = FixedPointMathLib.max(c.d / EffState.BRACKET_LO_DIV, floor);
            if (x0 >= lo + lo / Sweep.CERT_MARGIN_DIV) ctx.certAbove = spotTarget;
        }
    }

    /// @notice TEST SEAM: exposes {_curveInputToPrice} for the unit harness; not used on any production path.
    /// @param curve The MEMORY reserves to solve on.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param b The target tick price (WAD spot, coin0/coin1).
    /// @return netIn_ The NET raw IN-coin input to move spot to `b` (0 if already reached in the sweep direction).
    /// @return ok_ Whether `b` is within the reconstruction bracket's representable price range.
    function _curveInputToPriceForTest(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 b)
        internal
        pure
        returns (uint256 netIn_, bool ok_)
    {
        (netIn_, ok_) = _seamInputToPrice(curve, isToken0Out, b, POS_SOLVE);
    }

    /// @notice TEST SEAM: {_curveInputToPriceForTest} on the deciding probe's canonical point ({POS_SNAP}).
    /// @param curve The MEMORY reserves to solve on.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param b The target tick price (WAD spot, coin0/coin1).
    /// @return netIn_ The NET raw IN-coin input to move spot to `b`'s canonical point.
    /// @return ok_ Whether `b` is in the bracket's range and its canonical point exists.
    function _canonicalInputToPriceForTest(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 b)
        internal
        pure
        returns (uint256 netIn_, bool ok_)
    {
        (netIn_, ok_) = _seamInputToPrice(curve, isToken0Out, b, POS_SNAP);
    }

    /// @notice TEST SEAM: exposes {_endsPast} for the unit harness; not used on any production path.
    /// @param curve The planning curve.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param net The NET IN input.
    /// @param b The candidate's static fill price `B` (WAD spot, coin0/coin1).
    /// @return y_ As {_endsPast}.
    function _endsPastForTest(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 net, uint256 b)
        internal
        pure
        returns (uint256 y_)
    {
        Sweep.Ctx memory ctx;
        ctx.isToken0Out = isToken0Out;
        ctx.inCoin = isToken0Out ? 1 : 0;
        ctx.outCoin = isToken0Out ? 0 : 1;
        y_ = _endsPast(ctx, curve, net, b);
    }

    /// @notice TEST SEAM: exposes {_liveCert} for the unit harness; not used on any production path.
    /// @param curve The planning curve.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param spot0 The pass spot (WAD, coin0/coin1).
    /// @param reserveD The invariant solved from the curve's reserves (0 when none).
    /// @return certAbove_ {UniPoolPairSweep.Ctx.certAbove} as the plan's opening leaves it.
    /// @return certBelow_ {UniPoolPairSweep.Ctx.certBelow} as the plan's opening leaves it.
    function _liveCertForTest(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 spot0, uint256 reserveD)
        internal
        pure
        returns (uint256 certAbove_, uint256 certBelow_)
    {
        Sweep.Ctx memory ctx;
        ctx.isToken0Out = isToken0Out;
        ctx.spot0 = spot0;
        Sweep.Pass memory p;
        p.curve = curve;
        p.reserveD = reserveD;
        _liveCert(ctx, p);
        (certAbove_, certBelow_) = (ctx.certAbove, ctx.certBelow);
    }

    /// @param curve The MEMORY reserves to solve on.
    /// @param isToken0Out Whether token0 is the taker OUT token (the sweep direction).
    /// @param b The target tick price (WAD spot, coin0/coin1).
    /// @param mode {SplitPlan.mode}, from a cold memo.
    /// @return netIn_ The NET raw IN-coin input of the positioning.
    /// @return ok_ As {_curveInputToPrice}.
    function _seamInputToPrice(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 b, uint256 mode)
        private
        pure
        returns (uint256 netIn_, bool ok_)
    {
        Sweep.Ctx memory ctx = Sweep.Ctx({
            isToken0Out: isToken0Out,
            inCoin: isToken0Out ? 1 : 0,
            outCoin: isToken0Out ? 0 : 1,
            spot0: 0, // never read here: the seam drives only the curve math, no stale classification
            boundPrice: 0,
            bracketLo: 0,
            bracketHi: 0,
            pLoPwad: 0,
            pHiPwad: 0,
            precision0: curve.precision0,
            precision1: curve.precision1,
            lpSwapFeePipsResolved: 0, // the test seam drives only the curve math — no maker-fee accrual
            makerFeeLentPips: 0,
            makerFeeNonLentPips: 0,
            minResidual: 0, // no residual keep: the seam drives only the curve math, it never fills a wall
            grid: TickGrid.wrap(0),
            planHint: 0,
            certAbove: 0,
            certBelow: 0,
            anchored: false
        });
        _setBracket(ctx, curve);
        EffState.Bracket memory memo; // cold: tier 1 warm-starts from the live product; a tier-2 miss seeds globals
        (netIn_, ok_) = _curveInputToPrice(ctx, curve, b, memo, mode);
    }

    /// @notice Clamps a target price to the sweep's bound: a falling sweep floors at it, a rising sweep caps at it.
    /// @param ctx The immutable sweep context (its direction and `boundPrice` pick the clamp side).
    /// @param targetPrice The candidate price to clamp (WAD spot, coin0/coin1).
    /// @return clamped_ The clamped price (WAD) — unchanged iff `targetPrice` is within the bound.
    function _clampToBound(Sweep.Ctx memory ctx, uint256 targetPrice) private pure returns (uint256 clamped_) {
        if (ctx.isToken0Out) {
            return targetPrice < ctx.boundPrice ? ctx.boundPrice : targetPrice;
        }
        clamped_ = targetPrice > ctx.boundPrice ? ctx.boundPrice : targetPrice;
    }
}
