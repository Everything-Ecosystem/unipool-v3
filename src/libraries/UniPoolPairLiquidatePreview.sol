// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title The liquidation walk's view twin as its own linked runtime
/// @notice The plan-first domain gate the walks delegatecall ({planLiquidation}) and every read priced off the
/// previewed entry-point preamble: the settle it commits ({previewPreamble}, {previewReserves}), the LP claim basis
/// it leaves ({previewMintBasis}) and one side's post-settle exit ledger ({projectSide}). The twin's bodies stay in
/// {UniPoolPairLiquidate}, textually next to the commit paths they mirror; this library only HOSTS them — inlined,
/// they are ~14 kB of runtime, more than any sibling library has left under EIP-170.
library UniPoolPairLiquidatePreview {
    using FixedPointMathLib for uint256;

    /// @notice Plan-first domain gate for the liquidation walks: previews the walk it guards —
    /// {UniPoolPairLiquidate.liquidateUntilStable}'s bounded convergence within its tick budget or
    /// {UniPoolPairLiquidate.liquidateExternal}'s single pass — and classifies every projected commit, so an armed
    /// walk the reserves cannot absorb inside the priceable domain parks instead of committing. External so the
    /// walk delegatecalls the view twin instead of inlining it into its own runtime (EIP-170 budget).
    /// @param budget The walk's tick budget per side.
    /// @param state The updated state.
    /// @param untilStable Whether to mirror the bounded preamble walk or the single keeper pass.
    /// @param entry The first pass's thresholds at the storage reserves when the walk already priced them; unknown
    /// ones are priced here.
    /// @return planned_ Whether an armed walk previewed work — the verdict binds the caller.
    /// @return admits_ Whether every projected commit stays in the curve's priceable domain.
    /// @return work0_ Whether a refused plan parks token0: the projection walked a token0 tick, or one is due at
    /// entry; false while `admits_`.
    /// @return work1_ The token1 twin of `work0_`.
    /// @return solves_ The solves the plan recorded, which the admitted commit reuses where it holds their reserves.
    function planLiquidation(
        uint256 budget,
        State.UpdatedState memory state,
        bool untilStable,
        Liquidate.EntryTicks memory entry
    )
        external
        view
        returns (bool planned_, bool admits_, bool work0_, bool work1_, Liquidate.PlanSolves memory solves_)
    {
        (, Liquidate.PreviewPass memory pass, bool planned, bool admits, bool work0, bool work1) =
            _planWalk(budget, state, untilStable, entry);
        return (planned, admits, work0, work1, pass.solves);
    }

    /// @notice Previews the reserves after the next entry-point preamble ({previewPreamble}).
    /// @return reserve0_ Previewed reserve for token0.
    /// @return reserve1_ Previewed reserve for token1.
    function previewReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        // the DOOR's budget, not an unbounded settle ({previewPreamble}): a swap's preamble drains at most
        // `PREAMBLE_LIQUIDATION_ITER` ticks — an unbounded preview drains past that, under-states one reserve and
        // over-states the other, and a quote priced on it lands ABOVE what the swap can deliver. Nothing on-chain
        // turns these reserves into a min-out floor: the pair enforces only the caller's own `amountOut`
        LiquidationResult memory preamble = previewPreamble();
        reserve0_ = preamble.reserve0;
        reserve1_ = preamble.reserve1;
    }

    /// @notice Previews the LP mint basis ({UniPoolPairState._lpMintBasis}) as the mint's preamble leaves it.
    /// @return basis0_ The previewed token0 basis (raw token units).
    /// @return basis1_ The previewed token1 basis (raw token units).
    function previewMintBasis() external view returns (uint256 basis0_, uint256 basis1_) {
        // the mint's own preamble budget and pass-bounded fixed point ({UniPoolPairLiquidate.liquidateUntilStable})
        (,, Liquidate.PreviewPass memory pass) = _previewLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER);
        basis0_ = SupplyIndex._lpMintBasis(
            pass.p0.reserveShares, pass.p0.supplyIndex, pass.p0.reserveDust, pass.p0.reserveDustFraction
        );
        basis1_ = SupplyIndex._lpMintBasis(
            pass.p1.reserveShares, pass.p1.supplyIndex, pass.p1.reserveDust, pass.p1.reserveDustFraction
        );
    }

    /// @notice One side's ledger as the exit preamble leaves it: accrue first, then settle the backlog within the
    /// SAME tick budget — the order and the bound {UniPoolPairSupply.unlendShares} runs them at. External so the
    /// exit sizers ({UniPoolPairGetters.getLentExitCapacity}, {UniPoolPairGetters.getMaxUnlendShares}) delegatecall
    /// the twin instead of inlining it into their own runtime (EIP-170 budget).
    /// @param isToken0 Whether to project the token0 side.
    /// @return side_ The side's projected ledger.
    /// @return supplyIndex_ The side's projected supply index.
    function projectSide(bool isToken0) external view returns (ProjectedSide memory side_, uint256 supplyIndex_) {
        (LiquidationResult memory result,, Liquidate.PreviewPass memory pass) =
            _previewLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER);
        (side_, supplyIndex_) = _projectFrom(isToken0, result, pass);
    }

    /// @notice {projectSide} plus the settle it was projected from, off ONE walk — for a caller that prices against
    /// both the post-preamble reserves and the side's ledger ({UniPoolPairGetters.getAvailableBorrow},
    /// {UniPoolPairGetters.getAvailableLentOrder}); two separate calls would walk the cascade twice.
    /// @param isToken0 Whether to project the token0 side.
    /// @return result_ The projected settle (reserves, removed principal, seized collateral, parked flags).
    /// @return state_ The projected interest multipliers and yield accumulators.
    /// @return side_ The side's projected ledger.
    function projectSideWithPreamble(bool isToken0)
        external
        view
        returns (LiquidationResult memory result_, State.UpdatedState memory state_, ProjectedSide memory side_)
    {
        Liquidate.PreviewPass memory pass;
        (result_, state_, pass) = _previewLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER);
        (side_,) = _projectFrom(isToken0, result_, pass);
    }

    /// @notice {previewPreamble} plus both sides' ledgers it leaves, off ONE walk — for a caller that prices both
    /// sides' free reserves ({UniPoolPairViews.getReservesAndFees}).
    /// @return result_ The projected settle (reserves, removed principal, seized collateral, parked flags).
    /// @return side0_ The token0 side's projected ledger.
    /// @return side1_ The token1 side's projected ledger.
    function projectPreamble()
        external
        view
        returns (LiquidationResult memory result_, ProjectedSide memory side0_, ProjectedSide memory side1_)
    {
        Liquidate.PreviewPass memory pass;
        (result_,, pass) = _previewLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER);
        (side0_,) = _projectFrom(true, result_, pass);
        (side1_,) = _projectFrom(false, result_, pass);
    }

    /// @notice The liquidation settle the next entry-point preamble commits
    /// ({UniPoolPairLiquidate.liquidateUntilStable} within the preamble tick budget, plan-first park included) — the
    /// state a same-block action prices against.
    /// @return result_ The projected settle (reserves, removed principal, seized collateral, parked flags).
    function previewPreamble() public view returns (LiquidationResult memory result_) {
        (result_,,) = _previewLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER);
    }

    /// @notice Previews liquidating all underwater positions, mirroring the entry-point stabilization
    /// ({UniPoolPairLiquidate.liquidateUntilStable}'s bounded convergence, plan-first park included).
    /// @param maxIter The maximum number of ticks to liquidate on each side per pass.
    /// @return result_ The result of liquidation (including reserves).
    /// @return state_ The updated interest multipliers and yield accumulators (multipliers don't change during
    /// liquidation).
    /// @return pass_ Both sides' post-cascade ledger projections.
    function _previewLiquidation(uint256 maxIter)
        internal
        view
        returns (LiquidationResult memory result_, State.UpdatedState memory state_, Liquidate.PreviewPass memory pass_)
    {
        state_ = State._previewUpdateState();
        Liquidate.EntryTicks memory unknown;
        (result_, pass_,,,,) = _planWalk(maxIter, state_, true, unknown);
    }

    /// @param budget The walk's tick budget per side.
    /// @param state The updated state.
    /// @param untilStable Whether to mirror the bounded preamble walk or the single keeper pass.
    /// @param entry The first pass's thresholds at the storage reserves, or unknown ones to price here.
    /// @return result_ The projected walk, or the refused projection's sides parked at the storage reserves when
    /// the plan refuses it.
    /// @return pass_ Both sides' post-cascade ledger projections, re-seeded to the UNWALKED state on a refusal —
    /// the exit sizers ({projectSide}) must price the settle that actually commits, not the refused one.
    /// @return planned_ Whether an armed walk previewed work.
    /// @return admits_ Whether every projected commit stays in the curve's priceable domain.
    /// @return work0_ Whether a refused plan parks token0 (a walked token0 tick, or one due at entry); false while
    /// `admits_`.
    /// @return work1_ The token1 twin of `work0_`.
    function _planWalk(
        uint256 budget,
        State.UpdatedState memory state,
        bool untilStable,
        Liquidate.EntryTicks memory entry
    )
        private
        view
        returns (
            LiquidationResult memory result_,
            Liquidate.PreviewPass memory pass_,
            bool planned_,
            bool admits_,
            bool work0_,
            bool work1_
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        if (!entry.known) (entry,) = Liquidate._entryTicks(s, state, result_);
        pass_ = untilStable
            ? Liquidate._computeStableLiquidation(budget, state, result_, entry)
            : Liquidate._computeSinglePass(budget, state, result_, entry);
        planned_ = pass_.armedWork;
        // a DISARMED walk (already-unpriceable entry state) keeps its terminal settle: never plan-gated. An armed
        // one is refused when any pass's commit leaves the domain, not only the last
        admits_ = !planned_ || (!pass_.leftDomain && _settlesPriced(s, result_, pass_.solves));
        if (!admits_) {
            LiquidationResult memory parked;
            parked.reserve0 = s.token0.pricingReserve;
            parked.reserve1 = s.token1.pricingReserve;
            // a refusal commits nothing, so it parks a side only on work of its own — a tick the projection walked,
            // or one due at the untouched entry state — never on the projection's park flags: their first-pass
            // budget rule parks BOTH sides to cover a commit's flip, and would close an idle side's refill direction
            // ({UniPoolPairLiquidate.stabilizeEntryFencedOut})
            Liquidate._parkTicksDue(s, state, parked, type(int24).max, type(int24).max);
            work0_ = pass_.last0 != type(int24).max || parked.parked0;
            work1_ = pass_.last1 != type(int24).max || parked.parked1;
            (parked.parked0, parked.parked1) = (work0_, work1_);
            result_ = parked;
            pass_ = Liquidate._seedPreview(state);
        }
    }

    /// @param s The pair's main storage.
    /// @param result The projected walk's final reserves.
    /// @param solves The walk's recorded solves; receives the final reserves' solve when none of them priced those.
    /// @return priced_ Whether the final reserves solve inside the curve's priceable domain
    /// ({PriceEma.projectedSolve}).
    function _settlesPriced(
        IUniPoolPairCore.Storage storage s,
        LiquidationResult memory result,
        Liquidate.PlanSolves memory solves
    ) private view returns (bool priced_) {
        PriceEma.CurveSolve memory settled = solves.settled;
        // every multi-pass walk ends on a threshold read of its final reserves (the idle pass or the bound-stop
        // re-check), and that read's raw solve is the one a re-solve of the same state returns
        if (!settled.known || settled.reserve0 != result.reserve0 || settled.reserve1 != result.reserve1) {
            // a library call, not the inlined solve: the solver would put this library past EIP-170
            settled = PriceEma.projectedSolve(s, result.reserve0, result.reserve1);
            solves.settled = settled;
        }
        priced_ = settled.status == PriceEma.Priceability.Priced;
    }

    /// @notice One side's projected ledger off a walk the caller already ran — the seam that lets one cascade walk
    /// serve several reads in the same call.
    /// @param isToken0 Whether to project the token0 side.
    /// @param result The walk's post-cascade reserves and seizure aggregates.
    /// @param pass Both sides' post-cascade projections.
    /// @return side_ The side's projected ledger.
    /// @return supplyIndex_ The side's projected supply index.
    function _projectFrom(bool isToken0, LiquidationResult memory result, Liquidate.PreviewPass memory pass)
        private
        view
        returns (ProjectedSide memory side_, uint256 supplyIndex_)
    {
        Liquidate.SideProjection memory p = isToken0 ? pass.p0 : pass.p1;
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        side_.pricingReserve = isToken0 ? result.reserve0 : result.reserve1;
        side_.totalBorrowed = p.totalBorrowed;
        side_.posFront = p.frontedYield;
        side_.scaledBorrow = p.scaledBorrow;
        side_.interestMultiplier = p.interestMultiplier;
        side_.unrealizedInterestCut = p.unrealizedInterestCut;
        side_.interestCutFraction = p.interestCutFraction;
        // the seizure debits are one clamp per walk ({UniPoolPairLiquidate._writeWalkLedger}) and per pass in the
        // commit; a clamped subtraction composes, so the aggregate the walk reports lands on the same floor
        side_.lentCollatTotal = uint256(side.lentCollatTotal)
            .zeroFloorSub(isToken0 ? result.totalLentCollateral0 : result.totalLentCollateral1);
        side_.collateralBalance =
            uint256(side.collateralBalance).zeroFloorSub(isToken0 ? result.totalCollateral0 : result.totalCollateral1);
        side_.parked = isToken0 ? result.parked0 : result.parked1;
        supplyIndex_ = p.supplyIndex;
    }
}
