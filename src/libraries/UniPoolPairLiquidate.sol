// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_X, MIN_X_RATIO } from "./CryptoSwapConstants.sol";
import { RAY, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidateCommit as LiquidateCommit } from "./UniPoolPairLiquidateCommit.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "./UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRepeg as Repeg } from "./UniPoolPairRepeg.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Functions for liquidating positions
/// @notice Seizes underwater ticks' collateral into the collateral-side reserve and absorbs the loss on the
/// borrowed side's junior LP-reserve slice (`L` is up-only; seniors are deferred via the physical payout bases,
/// never value-haircut).
library UniPoolPairLiquidate {
    using SafeCastLib for uint256;
    using FixedPointMathLib for uint256;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /// @notice Accumulates the effects of liquidating multiple ticks.
    /// @param totalLoans The total number of liquidated loans.
    /// @param decreaseBorrowedReserve The amount to subtract from the reserve of the borrowed token.
    /// @param increaseCollateralReserve The amount to add to the reserve of the collateral token.
    /// @param increaseLentCollateralReserve The LENT subset of `increaseCollateralReserve`.
    /// @param seizedCollateralShares Σ liquidated ticks' `TickData.collateralShares`, re-homed to reserveShares.
    /// @param realizedFeeBefore The side's pre-pass realized fee reserve ({UniPoolPairClaim._realizedFeeReserve}), the
    /// floor the per-tick fee write-off must never purge below.
    /// @param unrealizedCutBefore The side's pre-pass tracked unrealized interest cut.
    /// @param unpaidBefore The side's pre-pass aggregate unpaid interest (the cut's pro-rata basis).
    /// @param scaledDebtRemoved Σ liquidated ticks' `TickData.scaledDebt`; the VIEW twin's stand-in for the live
    /// walk's running `scaledBorrow`, which it does not seed.
    /// @param scaledBorrow The live walk's `scaledBorrow`, net of the ticks settled so far ({_settleTickLedger}).
    /// @param totalBorrowedBefore The side's pre-pass `totalBorrowed` (the walk leaves it to the commit).
    /// @param interestMultiplier The side's borrow multiplier (`M`), which the walk does not move.
    /// @param protocolFeesAccumulated The live walk's fee pot, net of the tick write-offs so far.
    struct LiquidationEffects {
        uint256 totalLoans;
        uint128 decreaseBorrowedReserve;
        uint128 increaseCollateralReserve;
        uint128 increaseLentCollateralReserve;
        uint128 seizedCollateralShares;
        uint256 realizedFeeBefore;
        uint256 unrealizedCutBefore;
        uint256 unpaidBefore;
        uint256 scaledDebtRemoved;
        uint256 scaledBorrow;
        uint256 totalBorrowedBefore;
        uint256 interestMultiplier;
        uint128 protocolFeesAccumulated;
    }

    /// @notice One side's projected post-settle ledger, threaded across the preview's passes so each pass's
    /// write-down prices off the previous pass's committed state — the storage {liquidateUntilStable} re-reads
    /// between its own passes.
    /// @param scaledBorrow The side's scaled-debt accumulator after the previewed settles.
    /// @param totalBorrowed The side's borrowed-principal mirror after the previewed settles.
    /// @param reserveShares The side's pricing-reserve share slice after the previewed credits and write-downs.
    /// @param totalSupplyShares The side's total supply shares after the previewed credits and write-downs.
    /// @param frontedYield The side's retained fronted interest after the previewed write-downs.
    /// @param reserveDust The side's banked whole-unit remainder.
    /// @param reserveDustFraction The side's banked sub-unit remainder (RAY).
    /// @param supplyIndex The side's supply index (`L`).
    /// @param interestMultiplier The side's borrow multiplier (`M`), previewed to `block.timestamp`.
    /// @param unrealizedInterestCut The side's tracked, uncashed protocol interest cut ({_splitPassCut}).
    /// @param interestCutFraction The side's carried protocol cut remainder after the previewed accrual.
    /// @param seniorPrincipal The seniors' booked principal (supply, lent orders, lent collateral) after the seizures.
    /// @param lentCollatTotal The side's lent-collateral principal after the previewed seizures.
    struct SideProjection {
        uint256 scaledBorrow;
        uint256 totalBorrowed;
        uint256 reserveShares;
        uint256 totalSupplyShares;
        uint256 frontedYield;
        uint256 reserveDust;
        uint256 reserveDustFraction;
        uint256 supplyIndex;
        uint256 interestMultiplier;
        uint256 unrealizedInterestCut;
        uint256 interestCutFraction;
        uint256 seniorPrincipal;
        uint256 lentCollatTotal;
    }

    /// @notice The preview's cross-pass state: both sides' projections and their walk resume points (one struct —
    /// keeps {_computePreviewPass} off stack-too-deep, legacy codegen).
    /// @param p0 The token0 side projection.
    /// @param p1 The token1 side projection.
    /// @param last0 The last previewed token0 tick across the passes so far; `int24.max` (nothing previewed yet)
    /// resumes at the side's `lowestTick`. CARRIED, not overwritten, by a pass that previews nothing on the side
    /// ({_computePreviewWalks}).
    /// @param last1 The token1 twin of `last0`.
    /// @param armedWork Whether any pass previewed a tick on a side whose gate was armed — the trigger of
    /// {UniPoolPairLiquidatePreview.planLiquidation}'s verdict.
    /// @param leftDomain Whether a pass after armed work started unpriceable — the plan refuses such a walk.
    /// @param liq0 Whether the CURRENT pass previewed a token0 tick — the phase-3 gate, overwritten every pass.
    /// @param liq1 The token1 twin of `liq0`.
    /// @param solves The solves the passes recorded, handed to the commit the plan admits.
    struct PreviewPass {
        SideProjection p0;
        SideProjection p1;
        int24 last0;
        int24 last1;
        bool armedWork;
        bool leftDomain;
        bool liq0;
        bool liq1;
        PlanSolves solves;
    }

    /// @notice The walk-entry ledger the gate's projections price off: live storage on the exec walk, the pass
    /// projection on the view twin, or the preview parks a different prefix than the commit.
    /// @param front The side's fronted interest at walk entry (the positive, debt-like slice only).
    /// @param scaledBorrow The side's scaled debt at walk entry.
    /// @param totalBorrowed The side's borrowed principal at walk entry.
    /// @param interestCut The side's tracked protocol interest cut at walk entry.
    /// @param interestCutFraction The side's carried protocol cut remainder (a pass leaves it as it is).
    /// @param multiplier The side's borrow interest multiplier (RAY).
    /// @param seniorBook Whether the side carries senior shares (`totalSupplyShares > reserveShares`) at walk entry —
    /// the pass projection on the view twin, since a pass re-homes seized lent collateral into `reserveShares`
    /// before the next pass rebuilds its gate.
    struct GateBasis {
        uint256 front;
        uint256 scaledBorrow;
        uint256 totalBorrowed;
        uint256 interestCut;
        uint256 interestCutFraction;
        uint256 multiplier;
        bool seniorBook;
    }

    /// @notice One side's domain-gate context: the walk-entry reserves and pricing terms the per-tick
    /// projections check against ({_gateAdmitsTick}).
    /// @param armed Whether the gate runs — the side's threshold priced as {PriceEma.Priceability.Priced}.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param baseBorrowed The borrowed side's reserve at walk entry.
    /// @param baseCollateral The collateral side's reserve at walk entry.
    /// @param precision0 The token0 `10^(18 − decimals)` normalizer.
    /// @param precision1 The token1 normalizer.
    /// @param priceScale The pool's price scale (WAD).
    /// @param seniorBook Whether the borrowed side carries any SENIOR shares (`totalSupplyShares > reserveShares`)
    /// — a write-off's dead interest reaches `pricingReserve` only through their charge ({_deadSupplierCharge});
    /// carried in from the {GateBasis} so the view twin's later passes read their projection, not storage.
    /// @param consumedDead Running Σ of the admitted prefix's projected dead interest — the charge's clamp chain
    /// consumes the same reserve the principal write-down does ({_chargeDeadSupplierInterest}), so absorption
    /// must budget for both.
    /// @param consumedScaledDebt Running Σ of the admitted prefix's removed scaled debt — sizes the surviving
    /// receivable the front-loss projection prices against ({_projectedFrontLoss}).
    /// @param basis The walk-entry ledger the front-loss projection prices off.
    struct GateContext {
        bool armed;
        bool isToken0;
        uint128 baseBorrowed;
        uint128 baseCollateral;
        uint256 precision0;
        uint256 precision1;
        uint256 priceScale;
        bool seniorBook;
        uint256 consumedDead;
        uint256 consumedScaledDebt;
        GateBasis basis;
    }

    /// @notice Both sides' walk-entry thresholds ({_entryTicks}), carried so a walk whose caller already priced them
    /// at the same reserves does not price them again.
    /// @param known Whether the thresholds are set; a walk handed unknown ones prices its own.
    /// @param tick0 The token0-side threshold tick.
    /// @param tick1 The token1-side threshold tick.
    /// @param priced0 Whether the token0 threshold priced as {PriceEma.Priceability.Priced} (arms the gate).
    /// @param priced1 The token1 twin of `priced0`.
    struct EntryTicks {
        bool known;
        int24 tick0;
        int24 tick1;
        bool priced0;
        bool priced1;
    }

    /// @notice What the walk plan already solved, handed to the commit it admits so the commit does not solve the
    /// same states again; each record is used only where the commit holds the reserves it was made at.
    /// @param settled The plan's latest solve — of its final reserves whenever its verdict needed them — which
    /// serves the commit's checkpoint re-solve of the same reserves ({_liquidate}).
    /// @param rebased The plan's second-pass thresholds, which the commit's first fold pass prices again
    /// ({_rebasedEntry}).
    /// @param rebasedReserve0 The token0 reserve `rebased` was priced at.
    /// @param rebasedReserve1 The token1 reserve `rebased` was priced at.
    struct PlanSolves {
        PriceEma.CurveSolve settled;
        EntryTicks rebased;
        uint128 rebasedReserve0;
        uint128 rebasedReserve1;
    }

    /// @notice Liquidates underwater ticks on both sides.
    /// @param maxIter Maximum number of ticks to liquidate on each side at once.
    /// @return result_ The result of the liquidation process.
    function liquidateExternal(uint256 maxIter) external returns (LiquidationResult memory result_) {
        Utils._requireNotPaused(Constants.PAUSE_LIQUIDATE);
        State.UpdatedState memory state = State.updateState();
        // the preamble's idle check ({liquidateUntilStable}): with no tick due on either side the plan previews
        // nothing and the walk settles nothing, so the result is the committed reserves with nothing parked
        (PriceEma.Priceability status, int24 tick0, int24 tick1) = _parkTicksDueAtCommit(result_, state);
        if (!result_.parked0 && !result_.parked1) {
            State.emitSync();
            return result_;
        }
        EntryTicks memory entry = _seededEntryTicks(status, tick0, tick1);
        (bool planned, bool admits, bool work0, bool work1, PlanSolves memory solves) =
            _plan(maxIter, state, false, entry);
        if (planned && !admits) {
            result_ = _parkedResult(work0, work1);
            State.emitSync();
            return result_;
        }
        bool unpriceable;
        (result_, unpriceable) = _liquidate(maxIter, state, entry, solves.settled);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        // the plan admitted this walk's projection: a committed state the plan did not reproduce is an invariant
        // breach, never a live path
        require(!planned || !unpriceable, IUniPoolPairCore.UniPoolPairLiquidationUnpriceable());
        // the walk's flags price its ENTRY threshold and its commit can raise the next one: re-check at the commit,
        // so a keeper reading both flags false knows the backlog drained
        if (result_.liquidatedTicks0 + result_.liquidatedTicks1 != 0) _parkTicksDueAtCommit(result_, state);
        State.emitSync();
    }

    /// @notice The standard entry-point preamble (accrue + the BOUNDED, plan-first settle of {liquidateUntilStable}
    /// — whatever outlives the budget stays `parked`) as an EXTERNAL wrapper, so a facade entry point can
    /// delegatecall it without inlining the settle code into the pair's runtime — and so a caller in a
    /// State↔Liquidate import cycle still runs the identical `updateState` + `liquidateUntilStable` preamble the
    /// other entry points run inline. The `LiquidationResult` is discarded, so the parked outcome is not visible.
    function stabilize() external {
        Utils._requireNotPaused(Constants.PAUSE_STABILIZE);
        liquidateUntilStable(State.updateState());
        State.emitSync();
    }

    /// @notice The {IUniPoolPairCore.distributeProtocolFees} entry: the {stabilize} preamble, then the realized-fee
    /// payout ({UniPoolPairState.distributeProtocolFeesExternal}), gated by its own pause bit rather than
    /// `PAUSE_STABILIZE`, so fee payouts stop without freezing liquidation; the mint/burn-internal payouts skip on the
    /// same bit ({UniPoolPairPayments._distributeProtocolFees}), so mint and burn stay open.
    function distributeProtocolFees() external {
        Utils._requireNotPaused(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);
        // accrue interest, THEN settle any pending liquidation (preamble parity): the payout is
        // {UniPoolPairClaim._realizedFeeReserve}, which the cascade nets back to its pre-pass floor (pot and tracked
        // cut move together), so the settle is entry-point parity, NOT a correction to the realized fee. The
        // mint/burn-internal runs call {UniPoolPairPayments._distributeProtocolFees} directly (already post-preamble),
        // so this external-only preamble never double-liquidates. No Sync emission between the two: the payout's own
        // epilogue drains the preamble's tags with its own, so every group is published once, post-payout, last.
        liquidateUntilStable(State.updateState());
        State.distributeProtocolFeesExternal();
    }

    /// @notice {stabilize} for the entry-point preambles that discard the results: no returns (the ABI copy is not
    /// paid), and the Sync emission is left to the entry's own epilogue.
    function stabilizeEntry() external {
        liquidateUntilStable(State.updateState());
    }

    /// @notice {stabilizeEntry} for the entries whose only use of the results is the parked fence: the check runs
    /// here so the caller's frame stays shallow (legacy codegen).
    /// @param fence Whether to reject a walk that did not prove the backlog drained (`parked`).
    function stabilizeEntryFenced(bool fence) external {
        LiquidationResult memory res = liquidateUntilStable(State.updateState());
        require(!fence || (!res.parked0 && !res.parked1), IUniPoolPairCore.UniPoolPairLiquidationParked());
    }

    /// @notice {stabilizeEntry} for {UniPoolPairSwap.swap}: rejects a swap taking OUT a side the walk left parked
    /// (the domain plan, the absorption gate, the pass bound, or a tick still due past the budget stop), so the curve
    /// leg never sells a reserve a write-down the walk did not settle still overstates. The IN direction is the
    /// refill channel and stays open. The budget-stop re-read reopens the fence only; the transaction's recorded
    /// verdict ({UniPoolPairUtils._setParked}) keeps both sides parked, so the swap books no front and runs no repeg.
    /// @param isToken0Out Whether token0 is the taker OUT token (the side the fence reads).
    function stabilizeEntryFencedOut(bool isToken0Out) external {
        State.UpdatedState memory state = State.updateState();
        LiquidationResult memory res = liquidateUntilStable(state);
        // the budget stop parks both sides blind: re-read each side at the commit, so the OTHER side's spend never
        // opens this side's fence and a side with a tick still due stays fenced
        if (res.liquidatedTicks0 + res.liquidatedTicks1 >= Constants.PREAMBLE_LIQUIDATION_ITER) {
            (res.parked0, res.parked1) = (false, false);
            _parkTicksDueAtCommit(res, state);
        }
        require(!(isToken0Out ? res.parked0 : res.parked1), IUniPoolPairCore.UniPoolPairLiquidationParked());
    }

    /// @notice As {stabilizeEntry} for the entries that consume the results.
    /// @return state_ The updated interest multipliers and yield accumulators.
    /// @return liqRes_ The result of the liquidation process.
    function stabilizeEntryWithState()
        external
        returns (State.UpdatedState memory state_, LiquidationResult memory liqRes_)
    {
        state_ = State.updateState();
        liqRes_ = liquidateUntilStable(state_);
    }

    /// @notice One liquidation pass over both sides; commits storage and re-baselines the curve checkpoint.
    /// @param maxIter Maximum number of ticks to liquidate on each side at once.
    /// @param state The updated state.
    /// @param entry The thresholds at the committed reserves when the caller already priced them; unknown ones are
    /// priced here.
    /// @param settled The walk plan's latest solve ({PlanSolves}); an unknown one solves nothing here.
    /// @return result_ The result of the liquidation process.
    /// @return unpriceable_ Whether the pass settled ticks and its committed state failed the checkpoint re-solve.
    function _liquidate(
        uint256 maxIter,
        State.UpdatedState memory state,
        EntryTicks memory entry,
        PriceEma.CurveSolve memory settled
    ) internal returns (LiquidationResult memory result_, bool unpriceable_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;

        // BOTH thresholds priced at the ENTRY reserves, before either walk mutates `result_`: pricing the second
        // side off the first side's mid-pass seizure inflow suppressed its threshold below the anchor cap and
        // re-armed it once the pass committed — the cross-side cascade that forced an unbounded stabilization
        // loop. At an advanced band (priceSell ≤ spot ≤ priceBuy) both entry thresholds sit exactly at their
        // frozen anchor caps and every post-commit threshold is ≤ its cap, so no pass's commit RAISES a
        // threshold. That bounds the cascade; it does NOT make one pass sufficient — the absorption gate can stop
        // a walk short of the threshold it was handed ({liquidateUntilStable}).
        if (!entry.known) (entry,) = _entryTicks(s, state, result_);
        int24 lastLiqTick0 = _processLiquidation(true, maxIter, entry.tick0, entry.priced0, result_);
        int24 lastLiqTick1 = _processLiquidation(false, maxIter, entry.tick1, entry.priced1, result_);
        // a liquidation is a DISCRETE off-curve reserve move the twocrypto-ng port never had: re-baseline
        // `invariantD`/`virtualPrice`/`xcpProfit` or the stale checkpoint bricks the next price-moving op — see
        // {_refreshCurveCheckpoint}
        if (lastLiqTick0 != type(int24).max || lastLiqTick1 != type(int24).max) {
            result_ = LiquidateCommit.commit(lastLiqTick0, lastLiqTick1, result_);
            // the plan solved the reserves this commit leaves: its cold solve serves the checkpoint re-solve
            if (s.token0.pricingReserve == settled.reserve0 && s.token1.pricingReserve == settled.reserve1) {
                PriceEma._seedSpotCache(settled);
            }
            unpriceable_ = !_refreshCurveCheckpoint(s);
        }
    }

    /// @notice Re-baselines `D`/`virtualPrice`/`xcpProfit` and the repeg oracle to the post-liquidation reserves.
    /// @param s The pair's main storage.
    /// @return ok_ False when the committed reserves are outside the priceable domain (checkpoint kept stale).
    function _refreshCurveCheckpoint(IUniPoolPairCore.Storage storage s) private returns (bool ok_) {
        // the drained-domain skip — an out-of-domain re-solve ({CryptoSwapMath._tryGetD}) must not revert inside
        // liquidation; the checkpoint keeps its stale baseline until an in-domain re-solve, reachable only through
        // a DISARMED walk since {UniPoolPairLiquidatePreview.planLiquidation} parks an armed walk projecting it.
        // `ok_` gates the tag because it is exactly "an oracle-group field moved": the skip's only persistent write
        // is the checkpoint's unsolved flag, which no event carries, so tagging ahead of the call would publish an
        // {IUniPoolPairCore.OracleSync} snapshot of a group this call left unchanged. The re-anchor is
        // unconditional: it re-anchors `s.lastPrices` to the commit, EMA advanced at
        // the old held price first (integrate-before-write: absorb the elapsed window before rewriting the
        // zero-order hold)
        ok_ = Repeg.refreshCheckpoint(s, Utils._lpSupply(s));
        if (ok_) State._tagSync(State.SYNC_ORACLE);
    }

    /// @notice Settles the due liquidations by re-basing until a pass admits nothing, within the
    /// preamble's tick budget; whatever outlives the budget stays unsettled (`parked`), never a revert — the
    /// drain continues on later calls and the bounded {liquidateExternal} keeper path. A first pass whose SUMMED
    /// spend reaches the budget parks both sides even with every due tick settled (no room to prove the flip pass
    /// idle); the fenced entries then revert, and their revert discards the walk: each fenced call meets the same
    /// backlog until an unfenced call commits the drain. A later pass stopped by either bound parks
    /// each side left with a tick due at the committed threshold. An armed walk whose projection leaves the curve's
    /// priceable domain, at any pass's commit, parks each side the projection walked or that holds a tick due at
    /// entry, and commits nothing ({UniPoolPairLiquidatePreview.planLiquidation}). The parked verdict is also
    /// recorded for the transaction ({UniPoolPairUtils._setParked}): the front ceilings read a zero receivable on a
    /// parked side, and the swap/fill repeg is frozen ({UniPoolPairRepeg.tweakPrice}).
    /// @param state The updated state.
    /// @return result_ The aggregated liquidation results across every pass.
    function liquidateUntilStable(State.UpdatedState memory state) public returns (LiquidationResult memory result_) {
        // the plan's walk and the settle both stop at this same first check ({_tickDue} from `lowestTick` at the
        // entry thresholds), so with no tick due on either side neither previews nor settles anything: skip both,
        // leaving the verdict a full run leaves. A due side is flagged here only; the full run rebuilds `result_`
        (PriceEma.Priceability status, int24 tick0, int24 tick1) = _parkTicksDueAtCommit(result_, state);
        if (!result_.parked0 && !result_.parked1) {
            Utils._setParked(false, false);
            return result_;
        }
        result_ = _settleUntilStable(state, _seededEntryTicks(status, tick0, tick1));
    }

    /// @notice {liquidateUntilStable} once a tick is due: the plan, the first walk and the fold passes (own frame —
    /// keeps the idle check free of the plan's memory and off stack-too-deep, legacy codegen).
    /// @param state The updated state.
    /// @param entry The first pass's thresholds at the committed reserves, as the due check priced them.
    /// @return result_ The aggregated liquidation results across every pass.
    function _settleUntilStable(State.UpdatedState memory state, EntryTicks memory entry)
        private
        returns (LiquidationResult memory result_)
    {
        // an UNBOUNDED settle lets an attacker-seeded dust-tick backlog gas-DoS every entry point: spend a fixed
        // tick budget and leave the rest unfinished
        uint256 budget = Constants.PREAMBLE_LIQUIDATION_ITER;
        bool planned;
        PlanSolves memory solves;
        {
            bool admits;
            bool work0;
            bool work1;
            (planned, admits, work0, work1, solves) = _plan(budget, state, true, entry);
            if (planned && !admits) {
                // plan-first park: the per-tick gate brackets each side's balances, not the joint solve — a walk
                // the reserves cannot absorb without leaving the domain is refused BEFORE any tick settles, so the
                // entry proceeds on the untouched in-domain state (fenced entries revert, healing inflow stays open)
                Utils._setParked(work0, work1);
                return _parkedResult(work0, work1);
            }
        }
        bool unpriceable;
        (result_, unpriceable) = _liquidate(budget, state, entry, solves.settled);
        // the two bounds cap the GAS, not the backlog. Each pass re-reads the committed reserves ({_liquidate}) so
        // its threshold and gate context are rebuilt; band/multipliers/priceScale stay frozen intra-tx. A pass
        // ends with work left for either of two reasons: its tick budget ran out, or the absorption gate refused
        // a due tick. That refusal is not always terminal — where a senior book carries the dead interest the
        // gate budgets it GROSS ({_absorbsTick}) while the commit charges only the senior slice
        // ({_deadSupplierCharge}), so the pass reserves more than it spends and a re-based pass can admit what
        // this one refused. What no later pass admits is a tick whose own principal exceeds `pricingReserve`:
        // liquidation only shrinks that reserve, so it takes an INFLOW to reopen it — a swap bringing the side in
        // or a repay, neither fenced by `parked`. A mint is an inflow too, and `parked` fences it, as it does a swap
        // taking the side out; a lend adds nothing to `pricingReserve`. The gate's domain stage ({_gateAdmitsTick})
        // refuses a tick as well while its settle would leave the curve's priceable domain
        uint256 spent = result_.liquidatedTicks0 + result_.liquidatedTicks1;
        if (spent >= budget) {
            // summed spend (each side had `budget` of its own) on the FIRST pass: no room for a further pass, so
            // nothing can prove the commit's own OutOfRatio flip armed nothing — park both sides, possibly with
            // the backlog already drained
            (result_.parked0, result_.parked1) = (true, true);
        } else if (spent != 0) {
            // keep re-basing while a pass still admits something. A pass that admits NOTHING is the fixed point —
            // either the backlog drained or the refusal is one no re-base lifts — so stop rather than pay another
            // walk to learn the same thing. Exhausting the budget mid-loop is NOT a blanket park: the last walk's
            // flags stand ({_liquidateTicksLoop}), and only the committed state they never priced is re-checked
            bool idle;
            for (uint256 pass = 1; pass < Constants.PREAMBLE_LIQUIDATION_PASSES; ++pass) {
                uint256 admitted = spent;
                bool passUnpriceable = _foldPass(result_, budget - spent, state, solves);
                spent = result_.liquidatedTicks0 + result_.liquidatedTicks1;
                if (spent == admitted) {
                    idle = true;
                    break;
                }
                // the verdict follows the LAST commit: an idle pass (the break above) re-solves nothing and leaves
                // the previous pass's state in place
                unpriceable = passUnpriceable;
                if (spent >= budget) break;
            }
            // a bound stopped the loop right after a commit: with the spot outside the frozen band the threshold is
            // the live spot's, so a commit moving it back toward the band arms ticks the last walk never saw
            if (!idle) _parkTicksDueAtCommit(result_, state);
        }
        // COMMITTED reserves, not the last pass's walk accumulator: the commit's junior write-down cuts
        // `pricingReserve` by the un-backed front and caps it at the junior claim AFTER the accumulator value was
        // assigned ({_commitJuniorWriteDown}), and same-tx consumers (Burn's payout base, both Borrow overloads) price
        // off these fields, as Mint's LP pricing prices off the storage they copy — the write-down commit ordering
        // (junior write-downs last, nothing re-writes `pricingReserve` after) guarantees the equality
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        // the verdict outlives this frame: the front ceilings ({UniPoolPairClaim}) read it so no exit or fill of this
        // transaction books an advance against a receivable the parked write-down still overstates, and
        // {UniPoolPairRepeg.tweakPrice} reads it so no repeg spends a virtual price the same write-down overstates
        Utils._setParked(result_.parked0, result_.parked1);
        // the plan admitted this walk's projection: a committed state the plan did not reproduce is an invariant
        // breach, never a live path
        require(!planned || !unpriceable, IUniPoolPairCore.UniPoolPairLiquidationUnpriceable());
    }

    /// @notice One further settle pass, folded into the running accumulator (own frame — keeps
    /// {liquidateUntilStable} off stack-too-deep, legacy codegen).
    /// @param result The running accumulator, extended by this pass's legs.
    /// @param maxIter The tick budget left for each side.
    /// @param state The updated state.
    /// @param solves The admitted plan's recorded solves.
    /// @return unpriceable_ Whether the pass's committed state failed the checkpoint re-solve — meaningful only
    /// when the pass settled a tick (an idle pass re-solves nothing).
    function _foldPass(
        LiquidationResult memory result,
        uint256 maxIter,
        State.UpdatedState memory state,
        PlanSolves memory solves
    ) private returns (bool unpriceable_) {
        LiquidationResult memory second;
        // no re-cache of the committed spot: a fold pass follows a settling one, whose checkpoint refresh wrote this
        // state's solve into the spot cache ({UniPoolPairRepeg.refreshCheckpoint})
        (second, unpriceable_) = _liquidate(maxIter, state, _rebasedEntry(solves), solves.settled);
        result.liquidatedTicks0 += second.liquidatedTicks0;
        result.liquidatedTicks1 += second.liquidatedTicks1;
        result.totalPositions0 += second.totalPositions0;
        result.totalPositions1 += second.totalPositions1;
        result.totalAmount0 += second.totalAmount0;
        result.totalAmount1 += second.totalAmount1;
        result.totalCollateral0 += second.totalCollateral0;
        result.totalCollateral1 += second.totalCollateral1;
        result.totalLentCollateral0 += second.totalLentCollateral0;
        result.totalLentCollateral1 += second.totalLentCollateral1;
        result.collateralShares0 += second.collateralShares0;
        result.collateralShares1 += second.collateralShares1;
        result.frontLoss0 += second.frontLoss0;
        result.frontLoss1 += second.frontLoss1;
        // the LAST walk's outcome, not the OR: `parked` states what is left AT THE STOP, and a tick an earlier
        // pass refused is settled work once a re-based pass admits it. ORing would fence the junior entries on a
        // backlog this call already drained
        result.parked0 = second.parked0;
        result.parked1 = second.parked1;
    }

    /// @notice Parks each side whose next walk, priced at the committed reserves, would find a due tick in hand — at
    /// entry the preamble's and the keeper's idle check, after a bound stop or a settling keeper pass the re-check;
    /// caches the committed spot first.
    /// @param result The running accumulator; receives the committed reserves and the park flags.
    /// @param state The updated state.
    /// @return status_ The committed reserves' priceability; unset when no side has an open loan.
    /// @return tick0_ The token0-side threshold at the committed reserves ({_entryTicks}); unset likewise.
    /// @return tick1_ The token1 twin of `tick0_`.
    function _parkTicksDueAtCommit(LiquidationResult memory result, State.UpdatedState memory state)
        private
        returns (PriceEma.Priceability status_, int24 tick0_, int24 tick1_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result.reserve0 = s.token0.pricingReserve;
        result.reserve1 = s.token1.pricingReserve;
        bool loans0 = State._hasLoans(s.token0);
        bool loans1 = State._hasLoans(s.token1);
        // a pool with no open loan has no tick to find due, so it pays no solve
        if (!loans0 && !loans1) return (status_, tick0_, tick1_);
        // the cache write and both lending ticks in one delegatecall: this check runs on every entry point
        (status_, tick0_, tick1_) = PriceEma.cacheCommittedLendingTicks(
            s, loans0 ? state.interestMultiplier0 : 0, loans1 ? state.interestMultiplier1 : 0
        );
        if (status_ == PriceEma.Priceability.OutOfRatio) {
            (tick0_, tick1_) = _outOfRatioTicks(result, loans0, loans1);
        }
        if (_tickDue(s.token0, _resumeTick(s.token0, type(int24).max), tick0_)) result.parked0 = true;
        if (_tickDue(s.token1, _resumeTick(s.token1, type(int24).max), tick1_)) result.parked1 = true;
    }

    /// @param status The committed reserves' priceability ({_parkTicksDueAtCommit}).
    /// @param tick0 The token0-side threshold the due check priced.
    /// @param tick1 The token1-side threshold the due check priced.
    /// @return entry_ The thresholds {_entryTicks} prices at the same committed reserves: a side's gate arms only with
    /// a loan open and the reserves `Priced`.
    function _seededEntryTicks(PriceEma.Priceability status, int24 tick0, int24 tick1)
        private
        view
        returns (EntryTicks memory entry_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (entry_.known, entry_.tick0, entry_.tick1) = (true, tick0, tick1);
        entry_.priced0 = State._hasLoans(s.token0) && status == PriceEma.Priceability.Priced;
        entry_.priced1 = State._hasLoans(s.token1) && status == PriceEma.Priceability.Priced;
    }

    /// @notice The walk plan's verdict ({UniPoolPairLiquidatePreview.planLiquidation}); a pool with no open loan
    /// has nothing to plan, so the delegatecall is skipped outright.
    /// @param budget The walk's tick budget per side.
    /// @param state The updated state.
    /// @param untilStable Whether the walk is {liquidateUntilStable} (bounded convergence) or {liquidateExternal}
    /// (one pass).
    /// @param entry The first pass's thresholds at the committed reserves, as the due check priced them.
    /// @return planned_ Whether an armed walk previewed work — the verdict binds.
    /// @return admits_ Whether every projected commit stays in the curve's priceable domain.
    /// @return work0_ Whether a refused plan parks token0: the projection walked a token0 tick, or one is due at entry.
    /// @return work1_ The token1 twin of `work0_`.
    /// @return solves_ The plan's recorded solves, for the commit it admits.
    function _plan(uint256 budget, State.UpdatedState memory state, bool untilStable, EntryTicks memory entry)
        private
        view
        returns (bool planned_, bool admits_, bool work0_, bool work1_, PlanSolves memory solves_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (!State._hasLoans(s.token0) && !State._hasLoans(s.token1)) {
            return (false, true, false, false, solves_);
        }
        (planned_, admits_, work0_, work1_, solves_) =
            LiquidatePreview.planLiquidation(budget, state, untilStable, entry);
    }

    /// @param solves The admitted plan's recorded solves.
    /// @return entry_ {_entryTicks} at the committed reserves off the plan's second-pass thresholds when the commit
    /// holds the reserves they priced, else unknown.
    function _rebasedEntry(PlanSolves memory solves) private view returns (EntryTicks memory entry_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        EntryTicks memory rebased = solves.rebased;
        if (
            !rebased.known || s.token0.pricingReserve != solves.rebasedReserve0
                || s.token1.pricingReserve != solves.rebasedReserve1
        ) {
            return entry_;
        }
        // the plan priced the walk-entry loan set, which the commit only shrinks: a side it emptied prices as
        // {_entryTicks} prices a loan-free side
        entry_.known = true;
        (entry_.tick0, entry_.priced0) =
            State._hasLoans(s.token0) ? (rebased.tick0, rebased.priced0) : (type(int24).min, false);
        (entry_.tick1, entry_.priced1) =
            State._hasLoans(s.token1) ? (rebased.tick1, rebased.priced1) : (type(int24).min, false);
    }

    /// @param park0 Whether the token0 side parks (the projection walked a token0 tick, or one is due at entry).
    /// @param park1 The token1 twin of `park0`.
    /// @return result_ The refused projection's sides parked at the untouched committed reserves.
    function _parkedResult(bool park0, bool park1) private view returns (LiquidationResult memory result_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (result_.parked0, result_.parked1) = (park0, park1);
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
    }

    /// @notice Both sides' liquidation thresholds at the shared entry-state reserves (`int24.min` when a side has no
    /// loans): each side's lending tick ({UniPoolPairPriceEma.lendingTicks}), or its orientation sentinel on a
    /// drained curve.
    /// @param s The pair's main storage.
    /// @param state The updated state.
    /// @param result The pass's result accumulator, still holding the entry reserves.
    /// @return entry_ Both sides' threshold ticks and whether each priced as {PriceEma.Priceability.Priced} (arms the
    /// gate).
    /// @return solve_ The raw solve the thresholds priced off; unknown when no side has loans.
    function _entryTicks(
        IUniPoolPairCore.Storage storage s,
        State.UpdatedState memory state,
        LiquidationResult memory result
    ) internal view returns (EntryTicks memory entry_, PriceEma.CurveSolve memory solve_) {
        entry_.known = true;
        bool loans0 = State._hasLoans(s.token0);
        bool loans1 = State._hasLoans(s.token1);
        if (!loans0 && !loans1) {
            (entry_.tick0, entry_.tick1) = (type(int24).min, type(int24).min);
            return (entry_, solve_);
        }
        PriceEma.Priceability status;
        (status, entry_.tick0, entry_.tick1, solve_) = PriceEma.lendingTicks(
            s,
            result.reserve0,
            result.reserve1,
            loans0 ? state.interestMultiplier0 : 0,
            loans1 ? state.interestMultiplier1 : 0
        );
        // drained-curve attempt-then-classify (the liquidation-brick guard): only OutOfRatio carries orientation
        if (status == PriceEma.Priceability.OutOfRatio) {
            (entry_.tick0, entry_.tick1) = _outOfRatioTicks(result, loans0, loans1);
            return (entry_, solve_);
        }
        // the gate arms only on a priced threshold: the OutOfRatio sweep and the OutOfBounds band fallback both run
        // DISARMED (never gate an already-unpriceable state's settle)
        entry_.priced0 = loans0 && status == PriceEma.Priceability.Priced;
        entry_.priced1 = loans1 && status == PriceEma.Priceability.Priced;
    }

    /// @notice Absorbs a realized loss on the junior claim (the LP basis), then caps the curve reserve at what the
    /// claim keeps.
    /// @param reserveShares The side's reserve share slice.
    /// @param totalSupplyShares The side's total supply shares.
    /// @param reserveDust The side's banked whole-unit remainder (underlying).
    /// @param reserveDustFraction The side's banked sub-unit remainder (RAY).
    /// @param pricingReserve The side's reserve after the principal, charge and front legs.
    /// @param loss The value the claims lost (underlying).
    /// @param supplyIndex The side's supply index (`L`).
    /// @return absorbed_ The reserve shares burned (all of them once the loss reaches the claim).
    /// @return reserveDust_ The banked whole-unit remainder after the burn.
    /// @return reserveDustFraction_ The banked sub-unit remainder after the burn (RAY).
    /// @return pricingReserve_ The curve reserve, capped at the post-loss claim.
    function _juniorLoss(
        uint256 reserveShares,
        uint256 totalSupplyShares,
        uint256 reserveDust,
        uint256 reserveDustFraction,
        uint256 pricingReserve,
        uint256 loss,
        uint256 supplyIndex
    )
        internal
        pure
        returns (uint256 absorbed_, uint256 reserveDust_, uint256 reserveDustFraction_, uint256 pricingReserve_)
    {
        uint256 claim = SupplyIndex._lpPricingBasis(reserveShares, supplyIndex, reserveDust, reserveDustFraction);
        if (totalSupplyShares <= reserveShares) {
            // a senior-less claim holds every unit of interest the side's claims were credited, so a loss taking it
            // below the curve reserve counted interest no claim was credited (a saturated fee pot, the zero-supply
            // guard): the reserve is the floor. With a senior book the gap is the seniors' unbacked interest, which
            // the cap below hands to them
            loss = FixedPointMathLib.min(loss, claim.zeroFloorSub(pricingReserve));
        }
        // no senior claim moves in a pass, so the junior claim drops by the loss itself — never rebuilt from the
        // receivable, which cannot see the cash (repaid interest, mint surplus) the claim also holds; the outflow
        // fold lands the basis on `claim − loss` exactly
        (absorbed_, reserveDust_, reserveDustFraction_) =
            SupplyIndex._foldReserveOutflow(loss, reserveShares, reserveDust, reserveDustFraction, supplyIndex);
        // a burn pays `max(claim, principal)`, so a reserve above the claim would pay the LP out of senior backing
        pricingReserve_ = FixedPointMathLib.min(pricingReserve, claim.zeroFloorSub(loss));
    }

    /// @notice The front a write-down may keep: the cash-anchored DOWN receivable, not the UP valuation basis.
    /// @param survivingSupplierInterest The surviving supplier-net receivable on the UP basis.
    /// @param scaledBorrow The side's post-settle scaled borrow.
    /// @param interestMultiplier The side's interest multiplier.
    /// @param totalBorrowed The side's post-settle principal.
    /// @param unrealizedInterestCut The side's surviving tracked protocol cut.
    /// @param cutFraction The side's carried protocol cut remainder.
    /// @return retainable_ The front the write-down may keep.
    function _retainableFront(
        uint256 survivingSupplierInterest,
        uint256 scaledBorrow,
        uint256 interestMultiplier,
        uint256 totalBorrowed,
        uint256 unrealizedInterestCut,
        uint256 cutFraction
    ) internal pure returns (uint256 retainable_) {
        retainable_ = FixedPointMathLib.min(
            survivingSupplierInterest,
            SupplyIndex._supplierUnpaidInterest(
                scaledBorrow, interestMultiplier, totalBorrowed, unrealizedInterestCut, cutFraction
            )
        );
    }

    /// @notice The surviving loans' supplier-net accrued interest — the receivable a retained front can still back.
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param totalBorrowed The side's post-settle borrowed principal.
    /// @param survivingCut The tracked protocol cut the surviving unpaid interest still carries ({_splitPassCut}).
    /// @return survivingSupplierInterest_ The surviving interest, net of the protocol cut.
    function _survivingSupplierInterest(uint256 debtAfter, uint256 totalBorrowed, uint256 survivingCut)
        internal
        pure
        returns (uint256 survivingSupplierInterest_)
    {
        // surviving interest backs the reserve only while debt is open — gate on `tb == 0`, the multiplier reset's
        // own test (exact slices zero `sb` with it, so the gate is a backstop); post-settle `sb` holds only the
        // surviving loans, so this is exactly their accrued interest.
        // `_aggregateDebt` rounds UP by design (the canonical "debt to the pool, never understated" basis used
        // everywhere debt is valued), so the surviving interest is never under-valued here. This is deliberately NOT
        // the DOWN, cash-anchored `_supplierUnpaidInterest` the frontable-advance cap uses ({UniPoolPairClaim}): that
        // caps how much may be advanced (under-cap = pool-safe), a distinct quantity — the two are not meant to
        // match.
        uint256 survivingInterest = totalBorrowed == 0 ? 0 : debtAfter.zeroFloorSub(totalBorrowed);
        // supplier-only backing: the protocol cut on the surviving unpaid interest is the protocol fee pot's
        // claim on the SAME future repay cash ({UniPoolPairClaim._realizedFeeReserve}) — gross backing would promise
        // it twice. The TRACKED cut, never a re-derivation at the current fee: a fee raise since the front was
        // admitted must not turn a still-backed front into a loss
        survivingSupplierInterest_ = survivingInterest.zeroFloorSub(survivingCut);
    }

    /// @notice The value a pass takes out of one side's claims: the receivable it removes, net of the fee pot's own
    /// write-off — the removed principal plus the supplier-net interest that died with it.
    /// @param debtBefore The side's pre-pass aggregate debt.
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param totalBorrowed The side's post-settle borrowed principal.
    /// @param principalRemoved The pass's removed principal.
    /// @param deadCut The tracked protocol cut written off with the pass's dead interest ({_splitPassCut}).
    /// @return loss_ The claims' loss (underlying).
    function _passLoss(
        uint256 debtBefore,
        uint256 debtAfter,
        uint256 totalBorrowed,
        uint256 principalRemoved,
        uint256 deadCut
    ) internal pure returns (uint256 loss_) {
        // a fully-unwound side's residual scaled dust is written-off interest, never a surviving receivable
        uint256 survivingDebt = totalBorrowed == 0 ? 0 : debtAfter;
        loss_ = principalRemoved
            + debtBefore.zeroFloorSub(survivingDebt).zeroFloorSub(principalRemoved).zeroFloorSub(deadCut);
    }

    /// @notice A pass's split of one side's tracked unrealized cut ({UniPoolPairSupplyIndex._splitInterestCut}): the
    /// survivors keep their pro-rata slice (the same value the per-tick fee write-off netted the pot down to, so
    /// {UniPoolPairClaim._realizedFeeReserve} is invariant across the pass); the dead slice is written off with the
    /// interest it was booked on. Pure, so the preview twin ({_previewWriteDown}) settles
    /// its projection off the SAME split the commit applies. Prices off the SETTLED ledger — a fully-unwound side
    /// carries no cut.
    /// @param cutBefore The side's pre-pass tracked unrealized interest cut.
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param debtBefore The side's pre-pass aggregate debt ({LiquidationResult}.debtBefore).
    /// @param totalBorrowed The side's post-settle borrowed principal.
    /// @param principalRemoved The pass's removed principal.
    /// @return cutAfter_ The cut the surviving unpaid interest still carries.
    /// @return deadCut_ The tracked cut the pass loss nets out with the dead interest (`<= cutBefore − cutAfter_`).
    function _splitPassCut(
        uint256 cutBefore,
        uint256 debtAfter,
        uint256 debtBefore,
        uint256 totalBorrowed,
        uint256 principalRemoved
    ) internal pure returns (uint256 cutAfter_, uint256 deadCut_) {
        if (cutBefore == 0) {
            return (0, 0);
        }
        if (totalBorrowed == 0) {
            return (0, cutBefore);
        }
        // pre-pass unpaid = debtBefore − pre-pass tb; the settled mirror plus the removed principal rebuilds it
        // (a clamped mirror only ever lands on the `tb == 0` terminal, where the whole cut dies anyway)
        (cutAfter_, deadCut_) = SupplyIndex._splitInterestCut(
            cutBefore, debtBefore.zeroFloorSub(totalBorrowed + principalRemoved), debtAfter.zeroFloorSub(totalBorrowed)
        );
    }

    /// @notice The pass's senior dead-interest charge: the written-off interest's senior, supplier-net slice.
    /// @param debtBefore The side's pre-pass aggregate debt.
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param principalRemoved The pass's removed principal.
    /// @param reserveShares The side's live reserve share slice.
    /// @param totalSupplyShares The side's live total supply shares.
    /// @param deadCut The tracked protocol cut written off with the pass's dead interest ({_splitPassCut}).
    /// @param frontLoss The pass's front write-off ({_writeOffFront}).
    /// @return seniorNet_ The reserve cut the charge applies.
    function _deadSupplierCharge(
        uint256 debtBefore,
        uint256 debtAfter,
        uint256 principalRemoved,
        uint256 reserveShares,
        uint256 totalSupplyShares,
        uint256 deadCut,
        uint256 frontLoss
    ) internal pure returns (uint256 seniorNet_) {
        if (debtBefore == 0 || totalSupplyShares == 0) {
            return 0;
        }
        uint256 deadInterest = debtBefore.zeroFloorSub(debtAfter).zeroFloorSub(principalRemoved);
        if (deadInterest == 0) {
            return 0;
        }
        // SENIOR-scoped by the share split: the junior's own slice of the dead yield leaves its interest leg
        // through the loss burn, never through this charge (a share-less-senior side charges nothing); saturating:
        // a side already one share under its reserve slice reads no senior book. Capped at what the front write-off
        // left of the dead interest: an exited holder's slice is never booked twice
        seniorNet_ = FixedPointMathLib.min(
            _seniorDeadSlice(deadInterest, deadCut, totalSupplyShares.zeroFloorSub(reserveShares), totalSupplyShares),
            deadInterest.zeroFloorSub(deadCut).zeroFloorSub(frontLoss)
        );
    }

    /// @notice The senior slice of a pass's written-off dead interest.
    /// @param deadInterest The pass's written-off interest (gross).
    /// @param deadCut The tracked protocol cut written off with it (the fee pot's own write-off).
    /// @param senior The live senior shares (`tss − rs`).
    /// @param tss The live `totalSupplyShares`.
    /// @return slice_ The senior-scoped, supplier-net slice.
    function _seniorDeadSlice(uint256 deadInterest, uint256 deadCut, uint256 senior, uint256 tss)
        internal
        pure
        returns (uint256 slice_)
    {
        // supplier-net: the cut slice is the fee pot's own write-off, already netted out of the pot
        // round down: never over-cut the curve reserve
        slice_ = deadInterest.zeroFloorSub(deadCut).fullMulDiv(senior, tss);
    }

    /// @param reserveShares The side's reserve share slice.
    /// @param totalSupplyShares The side's total supply shares.
    /// @param supplyIndex The side's supply index (`L`).
    /// @param seniorPrincipal The seniors' booked principal (supply, lent orders, lent collateral).
    /// @return growth_ The interest the live senior book was credited and still holds.
    function _seniorGrowth(
        uint256 reserveShares,
        uint256 totalSupplyShares,
        uint256 supplyIndex,
        uint256 seniorPrincipal
    ) internal pure returns (uint256 growth_) {
        // round down: never over-cut the curve reserve
        growth_ =
            totalSupplyShares.zeroFloorSub(reserveShares).fullMulDiv(supplyIndex, RAY).zeroFloorSub(seniorPrincipal);
    }

    /// @notice Liquidates one side's underwater ticks up to the caller's entry-state threshold.
    /// @param isToken0 Whether to operate on the token0 or token1 loans.
    /// @param maxIter The maximum number of ticks to liquidate.
    /// @param currentTick The side's entry-state threshold tick ({_entryTicks}).
    /// @param armed Whether the domain gate runs on this walk ({GateContext.armed}).
    /// @param result The accumulated result of liquidating positions.
    /// @return lastLiquidatedTick_ The last (highest) liquidated tick, or `int24.max` if none.
    function _processLiquidation(
        bool isToken0,
        uint256 maxIter,
        int24 currentTick,
        bool armed,
        LiquidationResult memory result
    ) internal returns (int24 lastLiquidatedTick_) {
        lastLiquidatedTick_ = type(int24).max;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // the collateral side's `TokenStorage` resolves only at the {_writeWalkLedger} call (the liquidation moves no
        // tokens, so no address is needed): keeps this frame off stack-too-deep (legacy codegen)
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        if (!State._hasLoans(token)) {
            return lastLiquidatedTick_;
        }
        int24 iTick = token.lowestTick;
        if (iTick > currentTick) {
            return lastLiquidatedTick_;
        }
        // PRE-pass aggregate: the dead-interest basis for {_chargeDeadSupplierInterest}
        if (isToken0) {
            result.debtBefore0 = SupplyIndex._aggregateDebt(token.scaledBorrow, token.interestMultiplier);
        } else {
            result.debtBefore1 = SupplyIndex._aggregateDebt(token.scaledBorrow, token.interestMultiplier);
        }
        // per-tick loop in its own frame (stack-too-deep, legacy codegen); the junior write-down runs later in
        // {_updateLiquidationStorage} off the settled ledger
        LiquidationEffects memory effects;
        // capture the realized fee floor and the tracked cut at the PRE-pass ledger: the per-tick fee write-off nets
        // the pool down to this floor plus the surviving debt's pro-rata unrealized cut, keeping
        // {UniPoolPairClaim._realizedFeeReserve} invariant across the walk
        effects.unrealizedCutBefore = token.unrealizedInterestCut;
        effects.realizedFeeBefore =
            SupplyIndex._realizedFeeReserve(token.protocolFeesAccumulated, effects.unrealizedCutBefore);
        effects.unpaidBefore = (isToken0 ? result.debtBefore0 : result.debtBefore1).zeroFloorSub(token.totalBorrowed);
        // the walk's ledger, read once here and written once at its end: nothing reads these slots mid-walk (the
        // gate prices its own entry basis), and the commit reads them after {_writeWalkLedger}
        effects.scaledBorrow = token.scaledBorrow;
        effects.totalBorrowedBefore = token.totalBorrowed;
        effects.interestMultiplier = token.interestMultiplier;
        effects.protocolFeesAccumulated = token.protocolFeesAccumulated;
        lastLiquidatedTick_ = _liquidateTicksLoop(
            token,
            _buildGateContext(s, isToken0, armed, result, _storageGateBasis(token)),
            maxIter,
            currentTick,
            iTick,
            effects,
            result
        );
        // token0 loans posted token1 collateral: the walk releases it from `s.token1.collateralBalance`, and vice versa
        if (lastLiquidatedTick_ != type(int24).max) _writeWalkLedger(token, isToken0 ? s.token1 : s.token0, effects);
    }

    /// @notice The exec walk's front-loss basis, read off the live ledger.
    /// @param token Storage pointer to the borrowed side.
    /// @return basis_ The walk-entry ledger the front-loss projection prices off.
    function _storageGateBasis(TokenStorage storage token) private view returns (GateBasis memory basis_) {
        int128 frontSigned = token.frontedYield;
        // SAFETY: the ternary guards the positive branch, so the int128 -> uint128 reinterpretation is exact
        // forge-lint: disable-next-line(unsafe-typecast)
        basis_.front = frontSigned > 0 ? uint256(uint128(frontSigned)) : 0;
        basis_.scaledBorrow = token.scaledBorrow;
        basis_.totalBorrowed = token.totalBorrowed;
        basis_.interestCut = token.unrealizedInterestCut;
        basis_.interestCutFraction = token.interestCutFraction;
        basis_.multiplier = token.interestMultiplier;
        basis_.seniorBook = token.totalSupplyShares > token.reserveShares;
    }

    /// @notice The view twin's front-loss basis, read off the pass projection so each pass prices its own state.
    /// @param pass The preview's cross-pass state.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @return basis_ The walk-entry ledger the front-loss projection prices off.
    function _projectedGateBasis(PreviewPass memory pass, bool isToken0)
        private
        pure
        returns (GateBasis memory basis_)
    {
        SideProjection memory p = isToken0 ? pass.p0 : pass.p1;
        basis_.front = p.frontedYield;
        basis_.scaledBorrow = p.scaledBorrow;
        basis_.totalBorrowed = p.totalBorrowed;
        basis_.interestCut = p.unrealizedInterestCut;
        basis_.interestCutFraction = p.interestCutFraction;
        basis_.multiplier = p.interestMultiplier;
        basis_.seniorBook = p.totalSupplyShares > p.reserveShares;
    }

    /// @param s The pair's main storage.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param armed Whether the gate runs on this walk.
    /// @param result The pass accumulator holding the walk-entry reserves.
    /// @param basis The walk-entry ledger the gate's projections price off — read off live storage on the exec
    /// walk, off the pass projection on the view twin, or the preview parks a different prefix than the commit.
    /// @return gate_ The walk's domain-gate context (zeroed while disarmed — the loop only reads `armed`).
    function _buildGateContext(
        IUniPoolPairCore.Storage storage s,
        bool isToken0,
        bool armed,
        LiquidationResult memory result,
        GateBasis memory basis
    ) private view returns (GateContext memory gate_) {
        // `isToken0` is set unconditionally: the loop settles through this context whether or not the gate runs
        gate_.isToken0 = isToken0;
        if (!armed) {
            return gate_;
        }
        gate_.armed = true;
        gate_.basis = basis;
        (gate_.baseBorrowed, gate_.baseCollateral) =
            isToken0 ? (result.reserve0, result.reserve1) : (result.reserve1, result.reserve0);
        gate_.precision0 = s.precision0;
        gate_.precision1 = s.precision1;
        gate_.priceScale = s.priceScale;
        gate_.seniorBook = basis.seniorBook;
    }

    /// @notice Whether the domain gate admits settling one more tick: the projected write-down must fit the
    /// reserve, and the projected post-state must clear the classifier's cheap acceptance.
    /// @param gate The walk's domain-gate context.
    /// @param effects The walk's running accumulator (the already-admitted prefix).
    /// @param td The candidate tick's data, as the settle reads it.
    /// @return admits_ True when the tick may settle; false parks the walk here.
    function _gateAdmitsTick(GateContext memory gate, LiquidationEffects memory effects, TickData memory td)
        private
        pure
        returns (bool admits_)
    {
        (uint256 decrease, bool absorbs) = _absorbsTick(gate, effects, td);
        if (!absorbs) {
            return false;
        }
        uint256 borrowedAfter = gate.baseBorrowed - decrease;
        uint256 collateralAfter = uint256(gate.baseCollateral) + effects.increaseCollateralReserve + td.collateral;
        (uint256 amount0, uint256 amount1) =
            gate.isToken0 ? (borrowedAfter, collateralAfter) : (collateralAfter, borrowedAfter);
        uint256 value0 = amount0 * gate.precision0;
        uint256 value1 = (amount1 * gate.precision1).fullMulDiv(gate.priceScale, WAD);
        (uint256 hi, uint256 lo) = value0 >= value1 ? (value0, value1) : (value1, value0);
        // the classifier's cheap stages ({CryptoSwapMath._tryGetD}'s bounds and ratio rejections), margin-free:
        // balances only — the `D` domain of the joint end state is what the walk plan solves once
        // ({UniPoolPairLiquidatePreview.planLiquidation})
        admits_ = hi >= MIN_X && hi <= MAX_X && lo.fullMulDiv(WAD, hi) >= MIN_X_RATIO;
    }

    /// @notice Absorption stage: whether the walk-entry reserve covers the admitted prefix's projected write-down,
    /// this tick included (own frame — keeps {_gateAdmitsTick} off stack-too-deep, legacy codegen).
    /// @param gate The walk's domain-gate context; credited with the tick's dead interest and scaled debt on admit.
    /// @param effects The walk's running accumulator (the already-admitted prefix).
    /// @param td The candidate tick's data.
    /// @return decrease_ The projected reserve decrease through this tick: principal, dead interest AND the front
    /// write-off — every leg the commit cuts `pricingReserve` by, so the domain stage classifies the committed state.
    /// @return absorbs_ True when the reserve covers the projected write-down.
    function _absorbsTick(GateContext memory gate, LiquidationEffects memory effects, TickData memory td)
        private
        pure
        returns (uint256 decrease_, bool absorbs_)
    {
        // dead interest reaches the reserve ONLY through the senior charge ({_deadSupplierCharge}): with no
        // senior shares that charge is identically zero — the junior slice is absorbed by the share write-down
        // ({_absorbJuniorLoss}) — so budgeting it there parks, forever and for free, ticks the commit
        // settles. Where a senior book does exist the budget stays GROSS: the senior fraction moves as each
        // write-down burns junior shares, so scaling by it would make the admitted prefix depend on the caller's
        // `maxIter` ladder instead of the state
        uint256 dead = gate.seniorBook
            ? uint256(td.scaledDebt).fullMulDivUp(gate.basis.multiplier, RAY).zeroFloorSub(td.amount)
            : 0;
        uint256 principalRemoved = uint256(effects.decreaseBorrowedReserve) + td.amount;
        decrease_ = principalRemoved + gate.consumedDead + dead;
        // absorption, conservative-sufficient: the projected write-down may never clamp — a parked tick is never
        // booked short. With the GROSS `dead` budget this can refuse a tick a re-based pass admits; one whose
        // principal alone exceeds `pricingReserve` needs an INFLOW, not another pass. BOTH legs the
        // commit cuts the reserve by are budgeted: the principal-and-dead decrease here, and the front unwind
        // that lands on the SAME reserve afterwards, clamped at zero ({_writeOffFront}) — omitting the
        // front let a walk whose principal fits commit a write-off the reserve could not absorb, zeroing
        // `pricingReserve` with `frontedYield` still standing and the walk unparked
        uint256 frontLoss = _projectedFrontLoss(gate, principalRemoved, gate.consumedScaledDebt + td.scaledDebt);
        if (decrease_ + frontLoss > gate.baseBorrowed) {
            return (0, false);
        }
        gate.consumedDead += dead;
        gate.consumedScaledDebt += td.scaledDebt;
        // the front leg rides into the domain stage's `borrowedAfter` too: budgeted for absorption alone, the
        // classifier read a reserve larger than the one the commit leaves by exactly `frontLoss`, so at the
        // `MIN_X_RATIO` edge the walk over-admitted a tick whose committed post-state the plan then refused — an
        // all-or-nothing park of a walk whose correctly-stopped prefix commits
        // ({UniPoolPairLiquidatePreview.planLiquidation})
        decrease_ += frontLoss;
        absorbs_ = true;
    }

    /// @notice The front loss a write-down commits when the walk stops with this tick admitted.
    /// @param gate The walk's domain-gate context.
    /// @param principalRemoved The admitted prefix's removed principal, this tick included.
    /// @param scaledDebtRemoved The admitted prefix's removed scaled debt, this tick included.
    /// @return frontLoss_ The fronted interest the write-down would realize as a junior loss.
    function _projectedFrontLoss(GateContext memory gate, uint256 principalRemoved, uint256 scaledDebtRemoved)
        private
        pure
        returns (uint256 frontLoss_)
    {
        if (gate.basis.front == 0) {
            return 0;
        }
        uint256 scaledBorrowAfter = gate.basis.scaledBorrow.zeroFloorSub(scaledDebtRemoved);
        uint256 totalBorrowedAfter = gate.basis.totalBorrowed.zeroFloorSub(principalRemoved);
        uint256 debtAfter = SupplyIndex._aggregateDebt(scaledBorrowAfter, gate.basis.multiplier);
        // the ENTRY cut stands in for the surviving one the commit nets ({_splitPassCut} only ever shrinks it): a
        // larger cut shrinks `retainable`, so the projected loss never under-states the committed one — the same
        // conservative-sufficient direction the GROSS `dead` budget takes
        uint256 survivingSupplierInterest =
            _survivingSupplierInterest(debtAfter, totalBorrowedAfter, gate.basis.interestCut);
        uint256 retainable = _retainableFront(
            survivingSupplierInterest,
            scaledBorrowAfter,
            gate.basis.multiplier,
            totalBorrowedAfter,
            gate.basis.interestCut,
            gate.basis.interestCutFraction
        );
        frontLoss_ = gate.basis.front.zeroFloorSub(retainable);
    }

    /// @notice Per-tick liquidation walk in its own frame (keeps {_processLiquidation} off stack-too-deep, legacy
    /// codegen).
    /// @param token Storage pointer to the borrowed token data.
    /// @param gate The walk's domain-gate context (carries `isToken0`).
    /// @param maxIter The maximum number of ticks to liquidate.
    /// @param currentTick The highest tick that can be liquidated this pass.
    /// @param startTick The lowest tick to start searching from (`token.lowestTick`).
    /// @param effects The accumulator mutated across the liquidated ticks.
    /// @param result The pass accumulator: receives the settle commit and the parked flag — absorbed into this
    /// frame to keep {_processLiquidation} off stack-too-deep (legacy codegen).
    /// @return lastLiquidatedTick_ The last (highest) liquidated tick, or `int24.max` if none.
    function _liquidateTicksLoop(
        TokenStorage storage token,
        GateContext memory gate,
        uint256 maxIter,
        int24 currentTick,
        int24 startTick,
        LiquidationEffects memory effects,
        LiquidationResult memory result
    ) private returns (int24 lastLiquidatedTick_) {
        lastLiquidatedTick_ = type(int24).max;
        bool parked;
        uint256 iterations;
        int24 iTick = startTick;
        // the threshold bounds the search: no populated tick above it is due
        uint256 floorIndex = Utils._calcBitmapIndex(currentTick);
        do {
            uint256 index = token.tickBitmap.findLastSet(Utils._calcBitmapIndex(iTick), floorIndex);
            // the search's exhaustion means the backlog is DRAINED at this threshold; the budget and gate exits
            // below both mark the walk unfinished (`parked`) — one outcome, one policy: skip and retry next call
            if (index == UniPoolBitmap.NOT_FOUND) {
                break;
            }
            iTick = Utils._calcTickFromIndex(index);
            // budget checked BEFORE the commit and only once a due tick is in hand: `parked` then means work is
            // left, never "the budgeted tick happened to be the last one". The first tick is always processed, so
            // a keeper call makes progress even at `maxIter == 0` ({IUniPoolPairCore.liquidate}); the walk spends
            // max(1, maxIter) per side — {liquidateUntilStable}'s preamble bound holds only because {_foldPass}
            // runs with `spent < budget`
            if (iterations != 0 && iterations >= maxIter) {
                parked = true;
                break;
            }
            if (!_processTickLiquidation(token, gate, iTick, index, effects)) {
                parked = true;
                break;
            }
            lastLiquidatedTick_ = iTick;
            iterations = iterations.rawAdd(1);
        } while (true);
        if (parked) {
            if (gate.isToken0) result.parked0 = true;
            else result.parked1 = true;
        }
        _updateStateAndResult(gate.isToken0, iterations, effects, result);
    }

    /// @notice View twin of {liquidateUntilStable}: one full pass at the entry-state thresholds, then — while a pass
    /// previewed any tick and both bounds hold — further passes re-priced at the previous pass's projected reserves,
    /// until a pass previews nothing; `result` must be pre-seeded with the storage reserves.
    /// @param maxIter The tick budget, spent as {liquidateUntilStable} spends it: `maxIter` per side on the first
    /// pass, the SUMMED remainder per side on each further pass, at most {Constants.PREAMBLE_LIQUIDATION_PASSES}
    /// passes. The park flags are the door's: both sides when the FIRST pass's summed spend reaches `maxIter`,
    /// otherwise the last walk's own ({_computeTicksLoop}), plus each side due at the projected commit when a
    /// bound stopped the loop ({_parkTicksDue}).
    /// @param state The interest multipliers / yield accumulators used to price ticks while liquidating positions.
    /// @param result The accumulated result of liquidating positions.
    /// @param entry The first pass's thresholds at the storage reserves ({_entryTicks}).
    /// @return pass_ Both sides' post-cascade projections — the ledger the exit gates then price against; its
    /// `armedWork` is the plan verdict's trigger ({UniPoolPairLiquidatePreview.planLiquidation}).
    function _computeStableLiquidation(
        uint256 maxIter,
        State.UpdatedState memory state,
        LiquidationResult memory result,
        EntryTicks memory entry
    ) internal view returns (PreviewPass memory pass_) {
        pass_ = _seedPreview(state);
        _computePreviewPass(maxIter, entry, result, pass_);
        if (pass_.last0 == type(int24).max && pass_.last1 == type(int24).max) {
            return pass_;
        }
        uint256 spent = result.liquidatedTicks0 + result.liquidatedTicks1;
        if (spent >= maxIter) {
            // the door's FIRST-pass rule: no room for a pass that could prove the commit's own flip armed nothing
            (result.parked0, result.parked1) = (true, true);
            return pass_;
        }
        // the walk left the bitmap untouched: each side resumes ABOVE its last previewed tick — the view stand-in
        // for the committed bitmap unsets — so a re-priced pass can never re-count a previewed tick. Mirrors
        // {liquidateUntilStable}'s loop pass for pass: a preview that stops earlier than the commit would report
        // reserves the commit never holds
        bool idle;
        for (uint256 pass = 1; pass < Constants.PREAMBLE_LIQUIDATION_PASSES; ++pass) {
            uint256 admitted = spent;
            // the LAST walk's flags, not the OR ({_foldPass}): a tick an earlier pass refused is settled work once
            // a re-based pass admits it
            (result.parked0, result.parked1) = (false, false);
            _computePreviewPass(maxIter - spent, _rebasedEntryTicks(state, result, pass_, pass == 1), result, pass_);
            spent = result.liquidatedTicks0 + result.liquidatedTicks1;
            if (spent == admitted) {
                idle = true;
                break;
            }
            if (spent >= maxIter) break;
        }
        // the door's bound-stop re-check ({_parkTicksDueAtCommit}), priced at the projected commit
        if (!idle) {
            pass_.solves.settled = _parkTicksDue(Utils._getMainStorage(), state, result, pass_.last0, pass_.last1);
        }
    }

    /// @notice A re-based pass's thresholds ({_entryTicks}) at the previewed reserves, recorded for the commit the
    /// plan admits ({PlanSolves}).
    /// @param state The updated state.
    /// @param result The preview accumulator holding the reserves to price.
    /// @param pass The cross-pass state; receives the solve, and on the first re-based pass the thresholds.
    /// @param first Whether this is the first re-based pass — the state the commit's first fold pass prices.
    /// @return entry_ The pass's thresholds.
    function _rebasedEntryTicks(
        State.UpdatedState memory state,
        LiquidationResult memory result,
        PreviewPass memory pass,
        bool first
    ) private view returns (EntryTicks memory entry_) {
        (entry_, pass.solves.settled) = _entryTicks(Utils._getMainStorage(), state, result);
        if (first) {
            pass.solves.rebased = entry_;
            (pass.solves.rebasedReserve0, pass.solves.rebasedReserve1) = (result.reserve0, result.reserve1);
        }
    }

    /// @notice View twin of {liquidateExternal}'s single pass; `result` must be pre-seeded with the storage reserves.
    /// @param maxIter The maximum number of ticks to liquidate on each side.
    /// @param state The interest multipliers / yield accumulators used to price ticks while liquidating positions.
    /// @param result The accumulated result of liquidating positions.
    /// @param entry The pass's thresholds at the storage reserves ({_entryTicks}).
    /// @return pass_ Both sides' post-pass projections; its `armedWork` is the plan verdict's trigger.
    function _computeSinglePass(
        uint256 maxIter,
        State.UpdatedState memory state,
        LiquidationResult memory result,
        EntryTicks memory entry
    ) internal view returns (PreviewPass memory pass_) {
        pass_ = _seedPreview(state);
        _computePreviewPass(maxIter, entry, result, pass_);
    }

    /// @notice View twin of {stabilizeEntryFencedOut}'s verdict, on the walk {_computeStableLiquidation} projected.
    /// @param isToken0Out Whether token0 is the taker OUT token (the side the fence reads).
    /// @param state The interest multipliers / yield accumulators the walk priced its ticks with.
    /// @param result The projected walk; its park flags are re-read in place after a budget stop.
    /// @param pass The walk's cross-pass state, read for each side's resume point.
    /// @return parked_ Whether the fence refuses a swap taking that side out.
    function _computeFencedOut(
        bool isToken0Out,
        State.UpdatedState memory state,
        LiquidationResult memory result,
        PreviewPass memory pass
    ) internal view returns (bool parked_) {
        // the door's budget-stop re-read at the projected commit: each side from past its last previewed tick, so the
        // other side's spend never fences it
        if (result.liquidatedTicks0 + result.liquidatedTicks1 >= Constants.PREAMBLE_LIQUIDATION_ITER) {
            (result.parked0, result.parked1) = (false, false);
            _parkTicksDue(Utils._getMainStorage(), state, result, pass.last0, pass.last1);
        }
        parked_ = isToken0Out ? result.parked0 : result.parked1;
    }

    /// @param state The updated state.
    /// @return pass_ Both sides' storage-seeded projections; `int24.max` starts each walk at its `lowestTick`
    /// ({_resumeTick}) — the first pass's walk entry.
    function _seedPreview(State.UpdatedState memory state) internal view returns (PreviewPass memory pass_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        pass_.p0 = _seedProjection(s.token0, state.interestMultiplier0);
        pass_.p1 = _seedProjection(s.token1, state.interestMultiplier1);
        (pass_.last0, pass_.last1) = (type(int24).max, type(int24).max);
    }

    /// @notice One previewed pass: both sides' walks, then the phase-3 twin (seizure credits, then junior
    /// write-downs) — the ordering {_updateLiquidationStorage} commits in.
    /// @param maxIter The maximum number of ticks to liquidate on each side.
    /// @param entry The pass's thresholds at `result`'s reserves ({_entryTicks}).
    /// @param result The accumulated result of liquidating positions.
    /// @param pass The cross-pass state: read for the resume points, overwritten with this pass's last ticks.
    function _computePreviewPass(
        uint256 maxIter,
        EntryTicks memory entry,
        LiquidationResult memory result,
        PreviewPass memory pass
    ) private view {
        (LiquidationEffects memory effects0, LiquidationEffects memory effects1) =
            _computePreviewWalks(maxIter, entry, result, pass);
        _previewCommit(result, pass, effects0, effects1);
    }

    /// @notice A pass's two walks in their own frame (keeps {_computePreviewPass} off stack-too-deep, legacy codegen).
    /// @param maxIter The maximum number of ticks to liquidate on each side.
    /// @param entry The pass's thresholds at `result`'s reserves ({_entryTicks}).
    /// @param result The accumulated result of liquidating positions.
    /// @param pass The cross-pass state: read for the resume points, overwritten with this pass's last ticks.
    /// @return effects0_ The token0-borrowed walk's effects.
    /// @return effects1_ The token1-borrowed walk's effects.
    function _computePreviewWalks(
        uint256 maxIter,
        EntryTicks memory entry,
        LiquidationResult memory result,
        PreviewPass memory pass
    ) private view returns (LiquidationEffects memory effects0_, LiquidationEffects memory effects1_) {
        // an armed walk never steps through an unpriceable commit: this pass would run disarmed at the band-only
        // threshold, a mode reserved for an entry state already unpriceable. The plan refuses the walk, so the
        // preview stops here and the refusal parks only the sides the armed passes walked
        if (pass.armedWork && !entry.priced0 && !entry.priced1) {
            pass.leftDomain = true;
            (pass.liq0, pass.liq1) = (false, false);
            return (effects0_, effects1_);
        }
        // CARRY the resume point when a pass previews nothing on a side: `_computeLiquidation` returns the
        // `int24.max` sentinel there, and {_resumeTick} reads that as "restart at `lowestTick`". The preview never
        // unsets the bitmap, so restarting re-counts ticks an earlier pass already previewed — invisible while the
        // preview ran twice, reachable once it runs until the fixed point
        int24 last0;
        int24 last1;
        (last0, effects0_) = _computeLiquidation(true, maxIter, entry.tick0, entry.priced0, result, pass);
        (last1, effects1_) = _computeLiquidation(false, maxIter, entry.tick1, entry.priced1, result, pass);
        // per-pass, never the carried resume point: the commit gates phase 3 on THIS pass's walk
        // ({_updateLiquidationStorage}), so a side idle this pass must skip the write-down twin
        pass.liq0 = last0 != type(int24).max;
        pass.liq1 = last1 != type(int24).max;
        if (pass.liq0) pass.last0 = last0;
        if (pass.liq1) pass.last1 = last1;
        // latched across passes: the plan verdict binds as soon as ANY pass previews a tick on an armed side
        if ((entry.priced0 && pass.liq0) || (entry.priced1 && pass.liq1)) pass.armedWork = true;
    }

    /// @notice View twin of {_updateLiquidationStorage}'s phases 2-3: both sides' seizure share credits, then both
    /// sides' junior write-downs, applied to the previewed reserves and the carried projections; the front
    /// write-offs land in `result` as the commit books them.
    /// @param result The preview accumulator holding the post-walk reserves.
    /// @param pass The cross-pass state holding both sides' projections and this pass's phase-3 gates.
    /// @param effects0 The pass's token0-borrowed walk effects.
    /// @param effects1 The pass's token1-borrowed walk effects.
    function _previewCommit(
        LiquidationResult memory result,
        PreviewPass memory pass,
        LiquidationEffects memory effects0,
        LiquidationEffects memory effects1
    ) private pure {
        bool liq0 = pass.liq0;
        bool liq1 = pass.liq1;
        // the charge's basis is the PRE-pass aggregate ({_processLiquidation}), read before the settle projection
        uint256 debtBefore0 = liq0 ? SupplyIndex._aggregateDebt(pass.p0.scaledBorrow, pass.p0.interestMultiplier) : 0;
        uint256 debtBefore1 = liq1 ? SupplyIndex._aggregateDebt(pass.p1.scaledBorrow, pass.p1.interestMultiplier) : 0;
        // phased exactly as the commit: BOTH sides settle and credit before EITHER write-down burns its loss
        if (liq0) {
            _projectSettledSide(pass.p0, effects0);
            _projectSeizedCollateral(pass.p1, effects0);
        }
        if (liq1) {
            _projectSettledSide(pass.p1, effects1);
            _projectSeizedCollateral(pass.p0, effects1);
        }
        uint128 frontLoss;
        if (liq0) {
            (result.reserve0, frontLoss) =
                _previewWriteDown(pass.p0, result.reserve0, debtBefore0, effects0.decreaseBorrowedReserve);
            result.frontLoss0 += frontLoss;
        }
        if (liq1) {
            (result.reserve1, frontLoss) =
                _previewWriteDown(pass.p1, result.reserve1, debtBefore1, effects1.decreaseBorrowedReserve);
            result.frontLoss1 += frontLoss;
        }
    }

    /// @param token Storage pointer to the side.
    /// @param interestMultiplier The side's previewed borrow multiplier (storage still holds the pre-accrual one).
    /// @return p_ The side's projection, seeded on the state the accrual leaves — the cascade runs AFTER it.
    function _seedProjection(TokenStorage storage token, uint256 interestMultiplier)
        private
        view
        returns (SideProjection memory p_)
    {
        uint256 reserveCredit;
        uint256 reserveCreditFraction;
        (p_.supplyIndex, p_.unrealizedInterestCut, p_.interestCutFraction, reserveCredit, reserveCreditFraction) =
            State._previewSupplyAccrual(token, interestMultiplier);
        // multiplier reset ({UniPoolPairState._accrueSupplyIndex}): the accrual wipes the residual scaled debt it
        // could never cash, so the walk must not carry it
        p_.scaledBorrow = interestMultiplier < token.interestMultiplier ? 0 : token.scaledBorrow;
        p_.totalBorrowed = token.totalBorrowed;
        p_.reserveShares = token.reserveShares;
        p_.totalSupplyShares = token.totalSupplyShares;
        // the projection prices write-downs, which touch only the POSITIVE (debt-like) slice of the signed ledger
        int128 frontSigned = token.frontedYield;
        // SAFETY: the ternary guards the positive branch, so the int128 -> uint128 reinterpretation is exact
        // forge-lint: disable-next-line(unsafe-typecast)
        p_.frontedYield = frontSigned > 0 ? uint256(uint128(frontSigned)) : 0;
        p_.reserveDust = token.reserveDust;
        p_.reserveDustFraction = token.reserveDustFraction;
        if (reserveCredit | reserveCreditFraction != 0) {
            // view twin of the accrual's reserve credit ({UniPoolPairState._accrueSupplyIndex}), at the index it leaves
            uint256 shares;
            (shares, p_.reserveDust, p_.reserveDustFraction) = SupplyIndex._foldReserveInflow(
                reserveCredit, reserveCreditFraction, p_.reserveDust, p_.reserveDustFraction, p_.supplyIndex
            );
            p_.reserveShares += shares;
            p_.totalSupplyShares += shares;
        }
        p_.interestMultiplier = interestMultiplier;
        p_.lentCollatTotal = token.lentCollatTotal;
        p_.seniorPrincipal = uint256(token.supplyBalance) + token.lentOrderTotal + p_.lentCollatTotal;
    }

    /// @notice View twin of the {_settleBorrowedSide} / {_settleTickLedger} debt legs.
    /// @param p The borrowed side's projection.
    /// @param effects The pass's walk effects for that side.
    function _projectSettledSide(SideProjection memory p, LiquidationEffects memory effects) private pure {
        p.scaledBorrow = p.scaledBorrow.zeroFloorSub(effects.scaledDebtRemoved);
        p.totalBorrowed = p.totalBorrowed.zeroFloorSub(effects.decreaseBorrowedReserve);
    }

    /// @notice View twin of {_creditSeizedCollateral}'s share legs (its reserve leg already landed in `result`).
    /// @param p The collateral side's projection.
    /// @param effects The pass's walk effects for the OPPOSITE (borrowed) side.
    function _projectSeizedCollateral(SideProjection memory p, LiquidationEffects memory effects) private pure {
        uint256 nonLentSeized =
            uint256(effects.increaseCollateralReserve).zeroFloorSub(effects.increaseLentCollateralReserve);
        (uint256 unrepresented, uint256 unrepresentedFraction) = SupplyIndex._unrepresented(
            effects.increaseLentCollateralReserve, effects.seizedCollateralShares, p.supplyIndex
        );
        uint256 shares;
        (shares, p.reserveDust, p.reserveDustFraction) = SupplyIndex._foldReserveInflow(
            nonLentSeized + unrepresented, unrepresentedFraction, p.reserveDust, p.reserveDustFraction, p.supplyIndex
        );
        // the lockstep credit leaves `tss − rs` untouched; the re-homed lent shares cut the senior slice by exactly
        // `seizedCollateralShares`, which is what {_deadSupplierCharge} prices the next write-down off
        p.reserveShares += shares + effects.seizedCollateralShares;
        p.totalSupplyShares += shares;
        // mirrors the commit's `lentCollatTotal` debit: the seized lent principal leaves the senior book
        uint256 lentAfter = p.lentCollatTotal.zeroFloorSub(effects.increaseLentCollateralReserve);
        p.seniorPrincipal -= p.lentCollatTotal - lentAfter;
        p.lentCollatTotal = lentAfter;
    }

    /// @notice View twin of {_commitJuniorWriteDown}: the pass's reserve cut, plus the share and front projections
    /// the next pass prices off.
    /// @param p The borrowed side's projection (post-settle).
    /// @param reserve The side's reserve after the pass's principal and seizure legs.
    /// @param debtBefore The side's pre-pass aggregate debt.
    /// @param principalRemoved The pass's removed principal.
    /// @return reserve_ The reserve after the dead-interest charge, the front write-off and the claim cap.
    /// @return frontLoss_ The fronted interest the write-down writes off.
    function _previewWriteDown(SideProjection memory p, uint128 reserve, uint256 debtBefore, uint128 principalRemoved)
        private
        pure
        returns (uint128 reserve_, uint128 frontLoss_)
    {
        (uint256 pricingReserve, uint256 survivingSupplierInterest, uint256 loss) =
            _previewCharge(p, reserve, debtBefore, principalRemoved);
        uint256 frontedAfter =
            FixedPointMathLib.min(p.frontedYield, _projectedRetainableFront(p, survivingSupplierInterest));
        frontLoss_ = (p.frontedYield - frontedAfter).toUint128();
        reserve_ = _projectJuniorLoss(p, pricingReserve.zeroFloorSub(frontLoss_), loss).toUint128();
        // the projection carries the positive front only: the held reserve's credit ({_bookHeldReserve}) nets it
        p.frontedYield = frontedAfter.zeroFloorSub((uint256(reserve) - reserve_).zeroFloorSub(frontLoss_));
    }

    /// @notice {_retainableFront} off a side projection, in its own frame (stack-too-deep, legacy codegen).
    /// @param p The borrowed side's projection (post-settle, its cut settled).
    /// @param survivingSupplierInterest The surviving supplier-net receivable on the UP basis.
    /// @return retainable_ The front the write-down may keep.
    function _projectedRetainableFront(SideProjection memory p, uint256 survivingSupplierInterest)
        private
        pure
        returns (uint256 retainable_)
    {
        retainable_ = _retainableFront(
            survivingSupplierInterest,
            p.scaledBorrow,
            p.interestMultiplier,
            p.totalBorrowed,
            p.unrealizedInterestCut,
            p.interestCutFraction
        );
    }

    /// @notice The cut settle, the dead-interest charge and the pass loss of {_previewWriteDown}, in the order
    /// {_commitJuniorWriteDown} applies them, in their own frame (stack-too-deep, legacy codegen).
    /// @param p The borrowed side's projection (post-settle); its tracked cut is settled here.
    /// @param reserve The side's reserve after the pass's principal and seizure legs.
    /// @param debtBefore The side's pre-pass aggregate debt.
    /// @param principalRemoved The pass's removed principal.
    /// @return pricingReserve_ The reserve after the dead-interest charge.
    /// @return survivingSupplierInterest_ The side's surviving supplier-net receivable.
    /// @return loss_ The value the pass took out of the side's claims ({_passLoss}).
    function _previewCharge(SideProjection memory p, uint128 reserve, uint256 debtBefore, uint128 principalRemoved)
        private
        pure
        returns (uint256 pricingReserve_, uint256 survivingSupplierInterest_, uint256 loss_)
    {
        uint256 debtAfter = SupplyIndex._aggregateDebt(p.scaledBorrow, p.interestMultiplier);
        // settle the projected cut FIRST: the dead cut sizes the charge and the loss, the surviving cut is what the
        // front unwind nets out of the surviving receivable
        (uint256 cutAfter, uint256 deadCut) =
            _splitPassCut(p.unrealizedInterestCut, debtAfter, debtBefore, p.totalBorrowed, principalRemoved);
        p.unrealizedInterestCut = cutAfter;
        survivingSupplierInterest_ = _survivingSupplierInterest(debtAfter, p.totalBorrowed, cutAfter);
        pricingReserve_ = uint256(reserve)
            .zeroFloorSub(
                _projectedCharge(p, debtBefore, debtAfter, principalRemoved, deadCut, survivingSupplierInterest_)
            );
        loss_ = _passLoss(debtBefore, debtAfter, p.totalBorrowed, principalRemoved, deadCut);
    }

    /// @notice {_chargeDeadSupplierInterest}'s charge off a side projection, in its own frame (stack-too-deep, no
    /// via-IR).
    /// @param p The borrowed side's projection (post-settle).
    /// @param debtBefore The side's pre-pass aggregate debt.
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param principalRemoved The pass's removed principal.
    /// @param deadCut The tracked protocol cut written off with the pass's dead interest.
    /// @param survivingSupplierInterest The side's surviving supplier-net receivable.
    /// @return charge_ The reserve cut the charge applies.
    function _projectedCharge(
        SideProjection memory p,
        uint256 debtBefore,
        uint256 debtAfter,
        uint128 principalRemoved,
        uint256 deadCut,
        uint256 survivingSupplierInterest
    ) private pure returns (uint256 charge_) {
        uint256 frontLoss = p.frontedYield.zeroFloorSub(_projectedRetainableFront(p, survivingSupplierInterest));
        charge_ = FixedPointMathLib.min(
            _deadSupplierCharge(
                debtBefore, debtAfter, principalRemoved, p.reserveShares, p.totalSupplyShares, deadCut, frontLoss
            ),
            _seniorGrowth(p.reserveShares, p.totalSupplyShares, p.supplyIndex, p.seniorPrincipal)
        );
    }

    /// @notice The share and dust legs of {_previewWriteDown} in their own frame (stack-too-deep, legacy codegen).
    /// @param p The borrowed side's projection.
    /// @param pricingReserve The side's reserve after the charge and the front write-off.
    /// @param loss The value the pass took out of the side's claims ({_passLoss}).
    /// @return pricingReserve_ The reserve capped at the post-loss junior claim.
    function _projectJuniorLoss(SideProjection memory p, uint256 pricingReserve, uint256 loss)
        private
        pure
        returns (uint256 pricingReserve_)
    {
        uint256 absorbed;
        (absorbed, p.reserveDust, p.reserveDustFraction, pricingReserve_) = _juniorLoss(
            p.reserveShares,
            p.totalSupplyShares,
            p.reserveDust,
            p.reserveDustFraction,
            pricingReserve,
            loss,
            p.supplyIndex
        );
        p.reserveShares -= absorbed;
        p.totalSupplyShares -= absorbed;
    }

    /// @param token Storage pointer to the borrowed token data.
    /// @param lastTick The side's last previewed tick across the passes so far (`int24.max` until the side has
    /// previewed any).
    /// @return startTick_ The side's next-pass walk start.
    function _resumeTick(TokenStorage storage token, int24 lastTick) private view returns (int24 startTick_) {
        startTick_ = lastTick == type(int24).max ? token.lowestTick : lastTick + 1;
    }

    /// @notice Parks each side whose next walk, priced at `result`'s reserves, would find a due tick in hand — the
    /// one decision behind the door's bound-stop re-check, its view twin and a refused plan's per-side park.
    /// @param s The pair's main storage.
    /// @param state The updated state.
    /// @param result The accumulator holding the reserves to price; receives the park flags.
    /// @param last0 The last previewed token0 tick ({_resumeTick}); `int24.max` starts at `lowestTick`, as the
    /// committed bitmap does.
    /// @param last1 The token1 twin of `last0`.
    /// @return solve_ The raw solve the thresholds priced off ({_entryTicks}).
    function _parkTicksDue(
        IUniPoolPairCore.Storage storage s,
        State.UpdatedState memory state,
        LiquidationResult memory result,
        int24 last0,
        int24 last1
    ) internal view returns (PriceEma.CurveSolve memory solve_) {
        EntryTicks memory entry;
        (entry, solve_) = _entryTicks(s, state, result);
        if (_tickDue(s.token0, _resumeTick(s.token0, last0), entry.tick0)) result.parked0 = true;
        if (_tickDue(s.token1, _resumeTick(s.token1, last1), entry.tick1)) result.parked1 = true;
    }

    /// @param token Storage pointer to the borrowed token data.
    /// @param startTick The side's next walk start.
    /// @param currentTick The side's threshold tick.
    /// @return due_ Whether the first populated tick at or above `startTick` sits at or below `currentTick`.
    function _tickDue(TokenStorage storage token, int24 startTick, int24 currentTick) private view returns (bool due_) {
        if (!State._hasLoans(token) || startTick > currentTick) return false;
        // the threshold bounds the search: a populated tick above it is not due
        due_ = token.tickBitmap.findLastSet(Utils._calcBitmapIndex(startTick), Utils._calcBitmapIndex(currentTick))
            != UniPoolBitmap.NOT_FOUND;
    }

    /// @notice View twin of {_processLiquidation}.
    /// @param isToken0 Whether to operate on the token0 or token1 loans.
    /// @param maxIter The maximum number of ticks to liquidate.
    /// @param currentTick The side's threshold tick ({_entryTicks}).
    /// @param armed Whether the domain gate runs on this walk — must mirror the live walk or previews lie.
    /// @param result The accumulated result of liquidating positions; receives the side's parked flag.
    /// @param pass The cross-pass state: supplies the walk's resume point and the side's previewed multiplier.
    /// @return lastTick_ The last (highest) previewed tick, or `int24.max` if none.
    /// @return effects_ The walk's accumulated effects, feeding the pass's phase-3 twin ({_previewCommit}).
    function _computeLiquidation(
        bool isToken0,
        uint256 maxIter,
        int24 currentTick,
        bool armed,
        LiquidationResult memory result,
        PreviewPass memory pass
    ) private view returns (int24 lastTick_, LiquidationEffects memory effects_) {
        lastTick_ = type(int24).max;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        if (!State._hasLoans(token)) {
            return (lastTick_, effects_);
        }
        int24 iTick = _resumeTick(token, isToken0 ? pass.last0 : pass.last1);
        if (iTick > currentTick) {
            return (lastTick_, effects_);
        }
        GateBasis memory basis = _projectedGateBasis(pass, isToken0);
        GateContext memory gate = _buildGateContext(s, isToken0, armed, result, basis);
        // per-tick loop in its own frame, as the exec walk's ({_processLiquidation}): stack-too-deep, legacy codegen
        lastTick_ = _computeTicksLoop(token, gate, maxIter, currentTick, iTick, effects_, result);
    }

    /// @notice View twin of {_liquidateTicksLoop}: MUST take its stops decision for decision (any divergence is a
    /// preview bug) — only the tick settle is swapped for its memory twin.
    /// @param token Storage pointer to the borrowed token data.
    /// @param gate The walk's domain-gate context (carries `isToken0`).
    /// @param maxIter The maximum number of ticks to liquidate.
    /// @param currentTick The highest tick that can be liquidated this pass.
    /// @param startTick The side's resume point ({_resumeTick}).
    /// @param effects The accumulator mutated across the previewed ticks.
    /// @param result The pass accumulator: receives the walk's legs and the parked flag.
    /// @return lastTick_ The last (highest) previewed tick, or `int24.max` if none.
    function _computeTicksLoop(
        TokenStorage storage token,
        GateContext memory gate,
        uint256 maxIter,
        int24 currentTick,
        int24 startTick,
        LiquidationEffects memory effects,
        LiquidationResult memory result
    ) private view returns (int24 lastTick_) {
        lastTick_ = type(int24).max;
        bool parked;
        uint256 iterations;
        int24 iTick = startTick;
        // the threshold bounds the search: no populated tick above it is due
        uint256 floorIndex = Utils._calcBitmapIndex(currentTick);
        do {
            uint256 index = token.tickBitmap.findLastSet(Utils._calcBitmapIndex(iTick), floorIndex);
            if (index == UniPoolBitmap.NOT_FOUND) {
                break;
            }
            iTick = Utils._calcTickFromIndex(index);
            if (iterations != 0 && iterations >= maxIter) {
                parked = true;
                break;
            }
            if (!_computeTickLiquidation(token, gate, iTick, effects)) {
                parked = true;
                break;
            }
            lastTick_ = iTick;
            unchecked {
                // SAFETY: there can't be more than uint256.max ticks
                iterations++;
                // SAFETY: a stored tick is below the grid's `maxTick`, within {TickMath.TICK_CAP} < int24.max
                iTick++; // since we don't modify the bitmap, we need to increment to continue searching
            }
        } while (true);
        if (parked) {
            if (gate.isToken0) result.parked0 = true;
            else result.parked1 = true;
        }
        _updateStateAndResult(gate.isToken0, iterations, effects, result);
    }

    /// @notice A drained curve's thresholds: each loan-holding side's {_outOfRatioOrientationTick}.
    /// @param result The current (possibly mid-cascade) reserves.
    /// @param loans0 Whether the token0 side has loans.
    /// @param loans1 Whether the token1 side has loans.
    /// @return tick0_ The token0-side threshold tick (`int24.min` when it has no loans).
    /// @return tick1_ The token1-side threshold tick (`int24.min` when it has no loans).
    function _outOfRatioTicks(LiquidationResult memory result, bool loans0, bool loans1)
        private
        view
        returns (int24 tick0_, int24 tick1_)
    {
        tick0_ = loans0 ? _outOfRatioOrientationTick(true, result) : type(int24).min;
        tick1_ = loans1 ? _outOfRatioOrientationTick(false, result) : type(int24).min;
    }

    /// @notice OutOfRatio-side sentinel: `int24.max` if the borrowed side is drained (sweep all), else `int24.min`
    /// (skip).
    /// @param isToken0 Whether the borrowed side being priced is token0.
    /// @param result The current (possibly mid-cascade) reserves.
    /// @return currentTick_ `int24.max` when the borrowed side is the drained one, `int24.min` otherwise.
    function _outOfRatioOrientationTick(bool isToken0, LiquidationResult memory result)
        private
        view
        returns (int24 currentTick_)
    {
        // reached only on a OutOfRatio rejection: {CryptoSwapMath._tryGetD}'s failure-as-value cases are all ~20x+
        // value imbalance, so the drained side is unambiguously the smaller value side (in value units)
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 value0 = uint256(result.reserve0) * s.precision0;
        uint256 value1 = (uint256(result.reserve1) * s.precision1).fullMulDiv(s.priceScale, WAD);
        (uint256 valueBorrowed, uint256 valueCollateral) = isToken0 ? (value0, value1) : (value1, value0);
        currentTick_ = valueBorrowed < valueCollateral ? type(int24).max : type(int24).min;
    }

    /**
     * @notice Applies the result of liquidating a side's ticks to the result accumulator.
     * @dev This function mutates the `result` struct in memory. The BORROWED-side reserve leg is CLAMPED
     * (`zeroFloorSub`), mirroring its storage twin (`totalBorrowed = zeroFloorSub(...)` in
     * {_updateLiquidationStorage}): under the capacity fold a side can legitimately owe MORE than its pricing
     * reserve (`sideCap = reserve cap + lendable escrow`), so liquidating a DEFAULTED SPILL makes
     * `decreaseBorrowedReserve` (the liquidated principal) exceed the remaining reserve — the borrowed-out escrow
     * slice never had a reserve leg to give back. The pre-clamp checked subtraction panicked here (0x11), and
     * because every entry point runs `liquidateUntilStable` in its preamble, that one panic bricked the whole
     * pair (swap/mint/burn/borrow/repay/leverage — repay could no longer even heal the spill).
     *
     * The clamped remainder is deliberately NOT an LP write-down: that would over-charge (a phantom LP loss even
     * when the seized collateral fully covers the debt) AND double-count the junior write-down
     * {_updateLiquidationStorage} applies off the SETTLED ledger — still the ONLY loss-absorption site. The escrow
     * lenders stay senior via the untouched `orderBalance`; their payouts stay capped by the PHYSICAL legs of the
     * payout bases until inflows return. The collateral `+=` legs are exact (the seized collateral physically
     * backs them) and stay unclamped.
     * @param isToken0 Whether the liquidation is being performed for token0 loans.
     * @param liquidatedTicks The total number of ticks liquidated for that side.
     * @param effects The liquidation effects.
     * @param result The accumulated result of liquidating positions.
     */
    function _updateStateAndResult(
        bool isToken0,
        uint256 liquidatedTicks,
        LiquidationEffects memory effects,
        LiquidationResult memory result
    ) private pure {
        // zeroFloorSub on the borrowed legs (mirrors the `totalBorrowed` commit): under the capacity fold a
        // DEFAULTED spill's principal can exceed the remaining reserve — the pre-clamp 0x11 panic bricked every
        // entry-point preamble; the write-down in {_updateLiquidationStorage} stays the only loss site
        if (isToken0) {
            result.totalAmount0 += effects.decreaseBorrowedReserve;
            result.totalCollateral1 += effects.increaseCollateralReserve;
            result.totalLentCollateral1 += effects.increaseLentCollateralReserve;
            result.collateralShares1 += effects.seizedCollateralShares;
            result.reserve0 = uint128(uint256(result.reserve0).zeroFloorSub(effects.decreaseBorrowedReserve));
            result.reserve1 += effects.increaseCollateralReserve;
            result.liquidatedTicks0 += liquidatedTicks;
            result.totalPositions0 += effects.totalLoans;
        } else {
            result.totalAmount1 += effects.decreaseBorrowedReserve;
            result.totalCollateral0 += effects.increaseCollateralReserve;
            result.totalLentCollateral0 += effects.increaseLentCollateralReserve;
            result.collateralShares0 += effects.seizedCollateralShares;
            result.reserve1 = uint128(uint256(result.reserve1).zeroFloorSub(effects.decreaseBorrowedReserve));
            result.reserve0 += effects.increaseCollateralReserve;
            result.liquidatedTicks1 += liquidatedTicks;
            result.totalPositions1 += effects.totalLoans;
        }
    }

    /// @notice Accumulates one tick's effects in memory once the gate admits it (view twin of
    /// {_processTickLiquidation}).
    /// @param token Storage pointer to the borrowed token data.
    /// @param gate The walk's domain-gate context.
    /// @param tick The tick number.
    /// @param effects The struct used to accumulate multiple tick liquidation effects.
    /// @return admitted_ False when the armed gate refuses the tick, which then adds nothing.
    function _computeTickLiquidation(
        TokenStorage storage token,
        GateContext memory gate,
        int24 tick,
        LiquidationEffects memory effects
    ) private view returns (bool admitted_) {
        TickData memory tickData = token.tick[Ticks._calcTickId(tick, token.tickVersion[tick])];
        if (gate.armed && !_gateAdmitsTick(gate, effects, tickData)) {
            return false;
        }
        effects.totalLoans += tickData.loans;
        effects.decreaseBorrowedReserve += tickData.amount;
        effects.increaseCollateralReserve += tickData.collateral;
        effects.increaseLentCollateralReserve += tickData.lentCollateral;
        effects.seizedCollateralShares += tickData.collateralShares;
        // the live twin removes this from its running `scaledBorrow` per tick ({_settleTickLedger}); the view
        // carries it into the pass's projected post-settle ledger instead
        effects.scaledDebtRemoved += tickData.scaledDebt;
        admitted_ = true;
    }

    /// @notice Liquidates one tick once the gate admits it: version bump, bitmap unset, collateral seize, ledger
    /// settle, event.
    /// @param token Storage pointer to the borrowed token data.
    /// @param gate The walk's domain-gate context (carries `isToken0`, which selects the event's side).
    /// @param tick The tick number.
    /// @param index The index of the tick in the bitmap.
    /// @param effects The struct used to accumulate multiple tick liquidation effects.
    /// @return settled_ False when the armed gate refuses the tick, which then stays untouched.
    function _processTickLiquidation(
        TokenStorage storage token,
        GateContext memory gate,
        int24 tick,
        uint256 index,
        LiquidationEffects memory effects
    ) private returns (bool settled_) {
        // ONE storage->memory copy of the closing tick, read by the gate, the effects accumulation, the ledger settle
        // and the {IUniPoolPairCore.LiquidatedTick} emit — the version bump orphans (never clears) the entry and
        // nothing below mutates it, so a single snapshot is exact
        uint232 tickVersion = token.tickVersion[tick];
        TickId tickId = Ticks._calcTickId(tick, tickVersion);
        TickData memory td = token.tick[tickId];
        // check-then-process: the refused tick's storage is untouched, so the stop needs no undo
        if (gate.armed && !_gateAdmitsTick(gate, effects, td)) {
            return false;
        }
        token.tickVersion[tick] = tickVersion + 1;
        token.tickBitmap.unset(index);
        effects.totalLoans += td.loans;
        effects.decreaseBorrowedReserve += td.amount;
        // the pair self-custodies collateral, so the seized amount is the tick's own `TickData.collateral`: the walk
        // releases it from the collateral side's escrow once, at its end ({_writeWalkLedger})
        effects.increaseCollateralReserve += td.collateral;
        effects.increaseLentCollateralReserve += td.lentCollateral; // the lent subset of the seize
        effects.seizedCollateralShares += td.collateralShares; // owned shares re-homed to reserveShares
        // STEP 1 (scaled-debt removal + phantom-fee write-off) in its own frame to keep this one shallow. The
        // loss write-down is not per-tick: it runs once per side off the settled ledger in
        // {_updateLiquidationStorage}. `decreaseBorrowedReserve` already includes this tick's principal, so it is the
        // running Σ liquidated principal the write-off subtracts from the still-pre-pass `totalBorrowed`.
        uint128 protocolFeeWriteOff = _settleTickLedger(td.scaledDebt, effects);
        _emitLiquidatedTick(gate.isToken0, tickId, td, protocolFeeWriteOff);
        settled_ = true;
    }

    /// @notice STEP 1: removes the tick's exact entry-basis scaled debt and writes off its share of the phantom fee
    /// cut, on the walk's running ledger ({_writeWalkLedger} stores it).
    /// @param tickScaledDebt The tick's summed entry-basis scaled debt (`tickData.scaledDebt`).
    /// @param effects The walk's accumulator: the running `scaledBorrow` and fee pot, the pre-pass fee floor / cut /
    /// unpaid basis, and the running Σ liquidated principal through this tick (`totalBorrowed` is still pre-pass).
    /// @return protocolFeeWriteOff_ The actual `protocolFeesAccumulated` decrement applied for this tick.
    function _settleTickLedger(uint256 tickScaledDebt, LiquidationEffects memory effects)
        private
        pure
        returns (uint128 protocolFeeWriteOff_)
    {
        // remove the tick's EXACT entry-basis `scaledDebt`: removing amount·RAY/M_now instead orphaned
        // accrued-interest residue in `scaledBorrow`, fabricating supplier yield; zeroFloorSub is the never-revert
        // backstop (scaledBorrow == Σ tick scaledDebt by construction)
        uint256 scaledBorrowAfter = effects.scaledBorrow.zeroFloorSub(tickScaledDebt);
        effects.scaledBorrow = scaledBorrowAfter;
        // phantom-fee write-off: liquidation is principal-only, so the booked protocol cut on the tick's written-off
        // interest never cashes. The cut was booked on the AGGREGATE unpaid interest, so purge it pro-rata to the
        // interest the walk has removed so far: net the pool to `realizedFeeBefore` plus the tracked cut still
        // carried by the SURVIVING unpaid interest, keeping {UniPoolPairClaim._realizedFeeReserve} invariant across
        // the settle. `totalBorrowed` is still the pre-pass mirror (settled once later in {_settleBorrowedSide}), so
        // subtract the running liquidated principal to value the survivors; the tracked cut itself is settled once
        // per side at the commit ({_settleUnrealizedCut}) off the same numbers, so both land on the same value.
        uint256 totalBorrowedAfter = effects.totalBorrowedBefore.zeroFloorSub(effects.decreaseBorrowedReserve);
        uint256 unpaidInterestAfter =
            SupplyIndex._aggregateDebt(scaledBorrowAfter, effects.interestMultiplier).zeroFloorSub(totalBorrowedAfter);
        // a fully-unwound side carries no surviving cut (mirrors the commit's `tb == 0` kill)
        uint256 unrealizedCutAfter = totalBorrowedAfter == 0
            ? 0
            : SupplyIndex._survivingInterestCut(effects.unrealizedCutBefore, effects.unpaidBefore, unpaidInterestAfter);
        uint128 feeBefore = effects.protocolFeesAccumulated;
        // min(): the surviving-debt cut is monotone non-increasing across ticks, so this never creates fees and never
        // purges below the pre-pass realized floor — the terminal (all ticks gone) lands exactly at
        // `realizedFeeBefore`
        effects.protocolFeesAccumulated =
            uint128(FixedPointMathLib.min(uint256(feeBefore), effects.realizedFeeBefore + unrealizedCutAfter));
        protocolFeeWriteOff_ = feeBefore - effects.protocolFeesAccumulated;
    }

    /// @notice Stores the walk's running ledger once, at its end: the borrowed side's `scaledBorrow` and fee pot, and
    /// the collateral side's escrow release.
    /// @param token Storage pointer to the borrowed token data.
    /// @param collateralSide Storage pointer to the other side, whose escrow held the seized collateral.
    /// @param effects The walk's accumulator.
    function _writeWalkLedger(
        TokenStorage storage token,
        TokenStorage storage collateralSide,
        LiquidationEffects memory effects
    ) private {
        token.scaledBorrow = effects.scaledBorrow;
        token.protocolFeesAccumulated = effects.protocolFeesAccumulated;
        // liquidation must never revert (defaulted-spill brick class): a tick's `collateral` is a subset of
        // `collateralBalance`, so `zeroFloorSub` absorbs accounting dust; a clamped subtraction composes, so one debit
        // of the walk's Σ seized collateral lands where the per-tick debits would
        collateralSide.collateralBalance =
            uint128(uint256(collateralSide.collateralBalance).zeroFloorSub(effects.increaseCollateralReserve));
    }

    /// @notice Emits {IUniPoolPairCore.LiquidatedTick} in its own frame (keeps {_processTickLiquidation} off
    /// stack-too-deep) from the caller's already-loaded `td` snapshot — no re-resolve, no re-read.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param tickId The closed tick's PK (packed tick + pre-bump version).
    /// @param td The closing tick's data snapshot.
    /// @param protocolFeeWriteOff The actual phantom-fee decrement for this tick.
    function _emitLiquidatedTick(bool isToken0, TickId tickId, TickData memory td, uint128 protocolFeeWriteOff)
        private
    {
        emit IUniPoolPairCore.LiquidatedTick(
            tickId,
            isToken0,
            td.loans,
            td.amount,
            td.collateral,
            td.lentCollateral,
            td.collateralShares,
            td.scaledDebt,
            protocolFeeWriteOff
        );
    }
}
