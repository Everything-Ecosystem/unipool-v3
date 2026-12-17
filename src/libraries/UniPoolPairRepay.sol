// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairRepayCallback } from "../interfaces/IUniPoolPairRepayCallback.sol";
import { MathUtils } from "./MathUtils.sol";
import { MIN_SCALED_DEBT, RAY } from "./UniPoolConstants.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupply as Supply } from "./UniPoolPairSupply.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Functions related to repaying a loan
/// @notice Repays principal + interest and releases the self-custodied collateral. Interest is only REALIZED here:
/// it was already credited to suppliers via `supplyIndex` during accrual, so repay never re-credits it into the
/// reserve or the protocol fee pot.
library UniPoolPairRepay {
    using FixedPointMathLib for uint256;
    using MathUtils for uint128;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /// @notice Temporary data during one loan's repay ({_repayOne}).
    /// @param state The updated state.
    /// @param loan The loan information.
    /// @param to The resolved recipient of the released collateral's cash (the owner when unnamed).
    /// @param currentTickVersion The current version of the loan's tick.
    /// @param isTotal Whether the totality of the loan is being repaid.
    /// @param yieldAccumulator The yield accumulator (supply index) of the collateral token.
    /// @param interestMultiplier The interest multiplier for the borrowed token.
    /// @param amountToRepay The amount to repay, with interests.
    /// @param principalRepaid The raw principal this repay actually writes off (the cash it collects bounds it).
    /// @param principalReleased The raw principal whose collateral this repay releases (`<= principalRepaid`).
    /// @param collateralToWithdraw The amount of collateral to release from the pair's self-custody.
    /// @param tickId The combination of the tick number and tick version.
    /// @param remainingCollateral The remaining collateral (unscaled) in the loan after repayment.
    /// @param collateralSharesWithdrawn The owned supply shares released from the loan for the withdrawn LENT
    /// collateral; burned on a cash exit, moved whole to the owner's supply position on a re-home.
    /// @param collateralPayout Cash paid: a lent slice's image plus wedge (0 on a re-home), else raw principal.
    /// @param scaledDebtRemoved The loan's scaled-debt slice removed this repay (exact on a full repay, pro-rata down).
    /// @param fronted The collateral side's yield leg booked onto the net-interest ledger by the return (0 when
    /// non-lent or re-homed).
    /// @param unpaidBefore The borrowed side's aggregate unpaid interest before this repay's ledger decrements.
    /// @param rehomed Whether the released LENT collateral was re-homed whole to the owner's supply position.
    /// @param lentWithdrawn The lent principal released with the slice's shares (lent loans only).
    /// @param wedgeWithdrawn The opt-in wedge released with the slice (lent loans only).
    /// @param index The loan's entry in its batch detail.
    struct RepayData {
        State.UpdatedState state;
        LoanInfo loan;
        address to;
        uint232 currentTickVersion;
        bool isTotal;
        uint256 yieldAccumulator;
        uint256 interestMultiplier;
        uint256 amountToRepay;
        uint128 principalRepaid;
        uint128 principalReleased;
        uint128 collateralToWithdraw;
        TickId tickId;
        uint128 remainingCollateral;
        uint128 collateralSharesWithdrawn;
        uint256 collateralPayout;
        uint256 scaledDebtRemoved;
        uint128 fronted;
        uint256 unpaidBefore;
        bool rehomed;
        uint128 lentWithdrawn;
        uint256 wedgeWithdrawn;
        uint256 index;
    }

    /// @notice Repays the entirety or part of a loan; the actor — the caller, or a delegation's signer — must be
    /// its owner.
    /// @param params The parameters of the repay action.
    /// @param batch The loan's batch detail, updated in place.
    /// @return success_ Whether the loan could be repaid (true) or was liquidated (false).
    /// @return remainingAmount_ The remaining loan size.
    /// @return batch_ The batch's detail after the repay.
    function repay(RepayParams memory params, bytes memory batch)
        external
        returns (bool success_, uint128 remainingAmount_, bytes memory batch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_REPAY);
        // interest multipliers must be current before pricing the repay; entry preamble: settle all cascades before
        // touching the loan
        State.UpdatedState memory state = State.updateState();
        Liquidate.liquidateUntilStable(state);
        (success_, remainingAmount_) = _repayOne(state, params, Utils._actor(), batch);
        State.emitSync();
        batch_ = batch;
    }

    /// @notice {repay} as a delegated batch's action, past its pause check, its preamble skipped after a settled one.
    /// @param params The parameters of the repay action.
    /// @param settled Whether a same-block re-run of the entry preamble would change nothing (skips it).
    /// @param actor The delegation's signer.
    /// @param batch The loan's batch detail, updated in place.
    /// @return success_ Whether the loan could be repaid (true) or was liquidated (false).
    /// @return carried_ Whether the repay moved no reserve, the one walk input a repay can move.
    /// @return batch_ The batch's detail after the repay.
    function repayInBatch(RepayParams memory params, bool settled, address actor, bytes memory batch)
        external
        returns (bool success_, bool carried_, bytes memory batch_)
    {
        // a settled preamble found no tick due, and the batch's loan doors since wrote no walk input but the loan
        // set, which only shrinks or gains a tick the borrow gate keeps above the threshold: a re-run would be idle
        if (!settled) Liquidate.stabilizeEntry();
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // no walk writes the multipliers or the supply indices, so the stored ones are the ones the preamble priced
        State.UpdatedState memory state = State._storedState(s);
        uint128 reserve0 = s.token0.pricingReserve;
        uint128 reserve1 = s.token1.pricingReserve;
        (success_,) = _repayOne(state, params, actor, batch);
        State.emitSync();
        batch_ = batch;
        // the front write-off ({_absorbWriteOff}) is the one repay leg that moves a walk input, the reserve
        carried_ = s.token0.pricingReserve == reserve0 && s.token1.pricingReserve == reserve1;
    }

    /// @notice The repay of ONE loan on an already-stabilized pair, in its own frame (keeps {repay} off
    /// stack-too-deep, legacy codegen).
    /// @param state The updated state (the preamble already ran).
    /// @param params The repay parameters of this loan.
    /// @param actor The address the loan must be owned by: the caller, or a delegation's signer.
    /// @param batch The loan's batch detail, updated in place.
    /// @return success_ Whether the loan could be repaid (true) or was liquidated (false).
    /// @return remainingAmount_ The remaining loan size.
    function _repayOne(State.UpdatedState memory state, RepayParams memory params, address actor, bytes memory batch)
        private
        returns (bool success_, uint128 remainingAmount_)
    {
        RepayData memory data;
        data.state = state;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (data.loan, data.index) = LoanBatch._load(s, batch, params.loanId);
        // an absent record (never opened, or closed and deleted below) has a zero `tick`/`tickVersion` stamp, so the
        // liquidation compare below would read tick 0 of the token1 side: live until that tick's first liquidation,
        // liquidated after it; name the condition instead, mirroring {IUniPoolPairCore.UniPoolPairOrderNotFound}
        require(data.loan.owner != address(0), IUniPoolPairCore.UniPoolPairLoanNotFound());

        TokenStorage storage token = data.loan.isToken0 ? s.token0 : s.token1;
        data.currentTickVersion = token.tickVersion[data.loan.tick];
        // baseline is the loan's OWN stamp, never a pre-stabilize snapshot: a caller cannot observe WHETHER the tick
        // died in this tx or an earlier one, so the outcome must not split on it — {UniPoolPairLend} and
        // {UniPoolPairTransferLoan} gate on `loan.tickVersion` for the same reason
        if (data.currentTickVersion > data.loan.tickVersion) {
            // the loan's tick was liquidated: report `success_ == false`, never revert
            return (false, 0);
        }
        // unreachable while tick versions only ever increment; kept as the guard against a regressed baseline
        require(data.currentTickVersion == data.loan.tickVersion, IUniPoolPairCore.UniPoolPairLoanLiquidated());

        _validateRepay(data.loan, params, actor);
        // the unnamed cash recipient is the owner; a re-home credits the owner whatever `to` names
        data.to = params.to == address(0) ? data.loan.owner : params.to;
        data.isTotal = params.amount == data.loan.amount;
        if (data.loan.isToken0) {
            data.interestMultiplier = data.state.interestMultiplier0;
            data.yieldAccumulator = data.state.yieldAccumulator0;
        } else {
            data.interestMultiplier = data.state.interestMultiplier1;
            data.yieldAccumulator = data.state.yieldAccumulator1;
        }
        // interest is NOT re-credited here (no interest-into-reserve, no protocol fee at repay): it was already
        // credited to suppliers via `supplyIndex` during accrual — re-adding would double-count and break solvency
        data.tickId = Ticks._calcTickId(data.loan.tick, data.loan.tickVersion);
        // remove the loan's EXACT stored scaled-debt slice (full repay ⇒ all of it, partial ⇒ pro-rata DOWN so the
        // recorded debt is never understated). Borrow stored the ceil-rounded contribution, so add and remove cancel
        // to zero on a full unwind instead of orphaning a residual; the tick's slice drops by the same
        // amount below — scaledBorrow == Σ tick scaledDebt
        data.scaledDebtRemoved = data.isTotal
            ? data.loan.scaledDebt
            : uint256(data.loan.scaledDebt).fullMulDiv(params.amount, data.loan.amount);
        // a partial repay that removes no scaled debt would release collateral against an undiminished debt slice —
        // reject it; the caller can repay a size that clears at least one scaled unit (or close the loan in full)
        require(data.scaledDebtRemoved > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        if (!data.isTotal) {
            require(
                data.loan.amount - params.amount >= (data.loan.isToken0 ? s.minTokenAmount0 : s.minTokenAmount1),
                IUniPoolPairCore.UniPoolPairBorrowBelowMinimum()
            );
            require(
                data.loan.scaledDebt - data.scaledDebtRemoved >= MIN_SCALED_DEBT,
                IUniPoolPairCore.UniPoolPairInvalidAmount()
            );
        }
        // CHARGE OFF THE SLICE BEING REMOVED, not off the raw principal: `scaledBorrow` is what accrual mints
        // supplier yield from ({UniPoolPairSupplyIndex._accrueSupplyIndex}) and what
        // {UniPoolPairClaim.frontableCeiling} fronts against, so pricing the repay off the raw principal instead lets
        // the ceil in the stored slice accrue and front as yield that no repay ever collects — at a seasoned
        // multiplier one scaled unit is `M/RAY` underlying, so that gap is unbounded. Charging the slice makes the
        // cash basis and the accrual basis the same number.
        data.amountToRepay = _calcAmountToRepay(data.scaledDebtRemoved, data.interestMultiplier);
        // ONE basis for the whole repay: the principal write-off — and the collateral it releases — follows the
        // cash
        // the slice above charges. The partial slice FLOORS, so at a seasoned multiplier `amountToRepay` can land
        // below the requested principal by up to one scaled unit (`M/RAY` underlying); debiting the request there
        // writes off principal the pair never collected and hands back the collateral that backed it. A full repay
        // needs no clamp: `scaledDebt` was ceil-rounded off the whole principal
        // ({UniPoolPairSupplyIndex._scaledDebt}) and no partial below raises the survivor's principal per scaled
        // unit, so its value can only exceed it
        if (data.isTotal) {
            data.principalRepaid = data.loan.amount;
            data.principalReleased = data.loan.amount;
        } else {
            // the removed slice's ENTRY principal (<= params.amount): its write-off rounds UP, so the survivor never
            // keeps principal its scaled slice cannot collect at the close, and its collateral release rounds DOWN.
            // `amountToRepay` also carries the slice's accrued interest, which must not write off principal or
            // release collateral
            data.principalRepaid = FixedPointMathLib.min(
                    data.scaledDebtRemoved.fullMulDivUp(data.loan.amount, data.loan.scaledDebt), data.amountToRepay
                ).toUint128();
            data.principalReleased = FixedPointMathLib.min(
                    data.scaledDebtRemoved.fullMulDiv(data.loan.amount, data.loan.scaledDebt), data.amountToRepay
                ).toUint128();
        }
        data.collateralToWithdraw = data.principalReleased.mulDivChecked(data.loan.collateral, data.loan.amount);
        // the aggregate unpaid interest this repay's cash is drawn from — read BEFORE the ledger decrements below,
        // it apportions the pot's tracked unrealized cut to the arriving interest cash ({_unwindFront})
        data.unpaidBefore =
            SupplyIndex._aggregateDebt(token.scaledBorrow, data.interestMultiplier).zeroFloorSub(token.totalBorrowed);
        // zeroFloorSub: `totalBorrowed` is the DOWN-rounded aggregate mirror (authoritative debt is per-loan +
        // `scaledBorrow`); a wei-LOW mirror is conservative for every consumer and must never underflow-brick a close
        token.totalBorrowed = uint128(uint256(token.totalBorrowed).zeroFloorSub(data.principalRepaid));
        // remove the loan's EXACT stored scaled-debt slice; the tick's `scaledDebt` slice drops by the same
        // amount below — scaledBorrow == Σ tick scaledDebt
        token.scaledBorrow = token.scaledBorrow.zeroFloorSub(data.scaledDebtRemoved);
        State._tagDebtSync(data.loan.isToken0);
        // front unwind (emits {IUniPoolPairCore.FrontingUnwound}); `tb == 0 ? 0` mirrors
        // {UniPoolPairLiquidateCommit._writeOffFront} — exact slices zero `scaledBorrow` with the last loan, so the
        // gate is a backstop: a residual outliving the debt would stick the front and brick burns on a 0-limit pair
        _unwindFront(
            token,
            data.interestMultiplier,
            data.loan.isToken0,
            data.amountToRepay.zeroFloorSub(data.principalRepaid),
            data.unpaidBefore
        );
        // cash-at-exit: only a LENT loan booked shares/budget — release, for the repaid fraction, its shares (paid at
        // their grown value), the lent principal they carry and its wedge; a non-lent loan is paid the raw principal
        // (the default below); zeroFloorSub on the share burn is solvency-safe
        TokenStorage storage collateralSide = data.loan.isToken0 ? s.token1 : s.token0;
        data.collateralPayout = data.collateralToWithdraw;
        if (data.loan.isLent) {
            // round DOWN the shares and the wedge, pro rata of the principal released: the borrower keeps the rest
            // for the close (a full repay, `principalReleased == amount`, takes them whole)
            data.collateralSharesWithdrawn =
                data.principalReleased.mulDivChecked(data.loan.collateralShares, data.loan.amount);
            data.wedgeWithdrawn =
                FixedPointMathLib.mulDiv(data.principalReleased, data.loan.collateralWedge, data.loan.amount);
            // round DOWN: the lent principal leaves no faster than its own ratio to the shares, so the survivor's
            // principal still covers the price its shares cost (all of it on a full repay)
            data.lentWithdrawn = uint256(data.collateralSharesWithdrawn)
                .fullMulDiv(data.loan.collateral - data.loan.collateralWedge, data.loan.collateralShares).toUint128();
            // SAFETY: each leg is at most its own part of the custody (`collateral − w`, `w`), so the sum is at most
            // `collateral`, a uint128
            // forge-lint: disable-next-line(unsafe-typecast)
            data.collateralToWithdraw = uint128(data.lentWithdrawn + data.wedgeWithdrawn);
            // round DOWN: the shares' image floors against the borrower
            data.collateralPayout =
                SupplyIndex._toUnderlying(data.collateralSharesWithdrawn, data.yieldAccumulator) + data.wedgeWithdrawn;
            collateralSide.lentCollatTotal =
                uint128(uint256(collateralSide.lentCollatTotal).zeroFloorSub(data.lentWithdrawn));
        }
        // release the escrow aggregate in lockstep with the per-tick `tickData.collateral` debit below;
        // zeroFloorSub: a close must never underflow-brick on accounting dust
        collateralSide.collateralBalance =
            uint128(uint256(collateralSide.collateralBalance).zeroFloorSub(data.collateralToWithdraw));
        if (data.loan.isLent) {
            // ALL-OR-NOTHING, never gated: a repay must never be blocked, so a release the side cannot pay as
            // cash — past its capacity, or beyond what the payout base and the collective can front — comes back
            // WHOLE as supply shares, the same stack moved to the owner's position instead of burned, and its
            // wedge is left to the pool. A cash-required repay skips the choice and lets the cash path's
            // own gates refuse it ({Claim._returnCollateralOrRevert}, {Claim._requireLentExitCapacity}). Read here,
            // AFTER both the lent-bucket and the custody debits, so the exit's own claim has already left the payout
            // base's reservation. A slice that releases nothing has nothing to route
            data.rehomed = data.collateralPayout != 0 && !params.requireCash
                && !Claim.lentExitPaysCash(collateralSide, data.collateralPayout);
            if (data.rehomed) {
                // round DOWN against the borrower: a re-home pays no cash, so the released wedge (under one share
                // price) already debited from the custody ledgers stays in the pair as ownerless surplus
                data.collateralPayout = 0;
            } else if (data.collateralSharesWithdrawn != 0) {
                // only a cash exit burns and dirties the shares group; a re-homed stack stays outstanding and moves
                // to the position, and a zero-share slice moves nothing
                State._burnSupplyShares(collateralSide, data.collateralSharesWithdrawn);
                State._tagSharesSync(!data.loan.isToken0);
            }
        }
        TickData storage tickData = token.tick[data.tickId];
        bool tickEmptied;
        if (data.isTotal) {
            uint64 tickLoansCount = tickData.loans;
            if (tickLoansCount == 1) {
                tickEmptied = true;
                token.tickBitmap.unset(Utils._calcBitmapIndex(data.loan.tick));
                token.lowestTick = State._findLowestTick(token.tickBitmap, token.lowestTick, s.tickGrid);
            }
            tickData.loans = tickLoansCount - 1;
        }
        tickData.amount -= data.principalRepaid;
        tickData.collateral -= data.collateralToWithdraw;
        // exact removal of the loan's stored scaled-debt slice; force a just-emptied tick's slot to zero so a reused
        // slot can never carry a stale residual — keeps scaledBorrow == Σ tick scaledDebt
        tickData.scaledDebt =
            tickEmptied ? 0 : uint256(tickData.scaledDebt).zeroFloorSub(data.scaledDebtRemoved).toUint192();
        // keep the per-tick lent aggregate in lockstep for a LENT loan (lentWithdrawn <= tickData.lentCollateral, so
        // the raw sub holds). Subtract the SAME `collateralSharesWithdrawn` the loan's own `collateralShares` is
        // debited by — identity-tight, no drift (a full repay releases ALL the loan's shares; `totalSupplyShares`
        // moves by the cash leg only).
        if (data.loan.isLent) {
            tickData.lentCollateral -= data.lentWithdrawn;
            tickData.collateralShares -= data.collateralSharesWithdrawn;
        }

        unchecked {
            // SAFETY: the principal written off is at most the loan's amount (clamped to it on a full repay,
            // bounded by the requested slice otherwise)
            remainingAmount_ = data.loan.amount - data.principalRepaid;
            // SAFETY: the lent principal released is at most the loan's (a floored share of it), the wedge
            // released at most its own, and a non-lent release is a floored fraction of the collateral
            data.remainingCollateral = data.loan.collateral - data.collateralToWithdraw;
        }
        // a closed loan leaves its batch: its entry reads as no loan (`owner == 0`, the repaid marker the liveness
        // view and the owner-gated doors key off), and a batch with no open loan left is deleted. A LIQUIDATED loan is
        // the deliberate opposite: its entry persists and `tickVersion` marks it dead
        if (data.isTotal) LoanBatch._close(batch, data.index);
        else LoanBatch._set(batch, data.index, _survivor(data, remainingAmount_));
        LoanBatch._store(s, batch);

        _settleRepayCollateral(data, params);
        // two-bucket capacity gate on the COLLATERAL side, cross-side: this repay shrank its `lentCollatTotal`
        // while that side's own debt is untouched. Provably redundant when the cash route was CHOSEN
        // ({Claim.lentExitPaysCash} read this very predicate and the front booking is capped inside the envelope)
        // — kept as the invariant assert so a regression in that reasoning fails closed — and the live gate when
        // cash was REQUIRED. A re-home skips it: the credit leaves every cap term unchanged.
        // `lentWithdrawn != 0` because a slice whose share cut floored to zero releases no lent principal (a wedge is
        // non-lent custody), so it spends no capacity: without it a dust slice asks an ABSOLUTE state predicate
        // about a leg that moved nothing, and refuses a repay in exactly the over-cap regime the re-home serves
        if (data.loan.isLent && !data.rehomed && data.lentWithdrawn != 0) {
            Claim._requireLentExitCapacity(collateralSide);
        }
        success_ = true;
        _emitLoanRepaid(params.loanId, data.principalRepaid, data, remainingAmount_);
        State._emitTickDataUpdated(tickData, data.tickId, data.loan.isToken0);
    }

    /// @notice Cashes the pot's slice of this repay's interest and applies the SUPPLIER remainder to the SIGNED
    /// net-interest ledger: the arriving `interestPaid` realizes a pro-rata slice of the tracked unrealized cut
    /// ({UniPoolPairSupplyIndex._cashedInterestCut} — the protocol's cut slice is the protocol fee pot's, never the
    /// front's), and the rest DECREMENTS the ledger — reimbursing the outstanding advance first and accruing PAST
    /// ZERO as the borrower-prepaid credit — then the retained POSITIVE part is capped to the new SUPPLIER-NET
    /// receivable ({UniPoolPairSupplyIndex._supplierUnpaidInterest}): whatever the shrunken receivable can no
    /// longer back has NO cash behind it. `tb == 0` forces the POSITIVE part to 0 (a backstop: the exact slices
    /// already zero `scaledBorrow` with the last loan, and a residual outliving the debt would stick the front and
    /// brick burns on a 0-limit pair) while the credit survives: its cash is physically present. Emits
    /// {IUniPoolPairCore.FrontingUnwound}.
    /// @param token Storage pointer to the borrowed token side.
    /// @param interestMultiplier The borrowed side's current interest multiplier (RAY).
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param interestPaid The gross interest cash this repay delivered.
    /// @param unpaidBefore The side's aggregate unpaid interest before this repay's ledger decrements.
    function _unwindFront(
        TokenStorage storage token,
        uint256 interestMultiplier,
        bool isToken0,
        uint256 interestPaid,
        uint256 unpaidBefore
    ) private {
        // FEE LEG: the pot's tracked cut on the interest just cleared is now cash-backed — realize it (rounded UP,
        // so the credit below never accrues the pot's slice as supplier cash)
        uint256 cashedCut = SupplyIndex._cashedInterestCut(interestPaid, token.unrealizedInterestCut, unpaidBefore);
        if (cashedCut > 0) {
            // SAFETY: a checked difference from the uint128 `unrealizedInterestCut` never exceeds it
            // forge-lint: disable-next-line(unsafe-typecast)
            token.unrealizedInterestCut = uint128(uint256(token.unrealizedInterestCut) - cashedCut);
            // the pot is untouched but its cash-backed slice grew: the heartbeat carries the cut
            State._tagSync(State.SYNC_FEE);
        }
        // CASH LEG: the arriving supplier interest decrements the signed ledger — a realization above zero, the
        // prepaid credit below it
        uint256 supplierCash = interestPaid - cashedCut;
        int256 front = token.frontedYield;
        // the growth the surplus advanced was paid already: cash past the front refills it before any credit
        if (token.surplusAdvanced) {
            supplierCash -= Claim.refillSurplusAdvance(token, supplierCash, front, interestMultiplier);
        }
        // SAFETY: `supplierCash <= interestPaid <= the uint128 repay amount`, far inside int256
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 afterCash = front - int256(supplierCash);
        int256 capped = afterCash;
        uint256 receivable;
        if (afterCash > 0) {
            // CAP LEG (positive part only): the credit is cash-backed, the receivable does not bound it
            receivable = token.totalBorrowed == 0
                ? 0
                : SupplyIndex._supplierUnpaidInterest(
                    token.scaledBorrow,
                    interestMultiplier,
                    token.totalBorrowed,
                    token.unrealizedInterestCut,
                    token.interestCutFraction
                );
            // SAFETY: `afterCash > 0` here, and `receivable < afterCash <= int128.max` when the cap binds
            // forge-lint: disable-next-line(unsafe-typecast)
            if (uint256(afterCash) > receivable) {
                // forge-lint: disable-next-line(unsafe-typecast)
                capped = int256(receivable);
            }
        } else if (afterCash < type(int128).min) {
            // saturate, never revert: mirrors {UniPoolPairClaim._bookInterestLeg}
            capped = type(int128).min;
        }
        // SAFETY: `capped <= afterCash <= frontedBefore <= int128.max` and the negative side is saturated above
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 frontedAfter = int128(capped);
        token.frontedYield = frontedAfter;
        if (supplierCash > 0) {
            // saturate the disclosure to its field width; the ledger itself saturated above
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128 realized = uint128(FixedPointMathLib.min(supplierCash, type(uint128).max));
            emit IUniPoolPairCore.FrontingUnwound(isToken0, realized, frontedAfter, false);
        }
        if (afterCash > capped) {
            // the receivable vanished without matching cash: this slice is a LOSS, not a realization
            // SAFETY: `0 < afterCash - capped <= afterCash <= int128.max`, and `capped == int256(receivable) >= 0`
            // forge-lint: disable-next-line(unsafe-typecast)
            _absorbWriteOff(token, isToken0, uint128(uint256(afterCash - capped)), uint256(capped));
        }
    }

    /// @notice Books the cap leg's un-backed slice as a junior loss, the way the liquidation twin books its own.
    /// @param token Storage pointer to the borrowed token side.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param writtenOff The fronted slice the shrunken receivable no longer backs.
    /// @param frontedAfter The retained front (the post-cap `frontedYield`).
    function _absorbWriteOff(TokenStorage storage token, bool isToken0, uint128 writtenOff, uint256 frontedAfter)
        private
    {
        // `frontedYield` is an ASSET of the backing identity and `pricingReserve` a CLAIM on it, so dropping the
        // front alone leaves the claim sum above the balance backing it and every payout base read off that sum
        // ({UniPoolPairClaim._escrowExitPayoutBase}) comes back short by the write-off; the junior claim carries
        // exactly that loss
        (uint256 absorbed, uint256 reserveDust, uint256 reserveDustFraction, uint256 pricingReserve) = Liquidate._juniorLoss(
            token.reserveShares,
            token.totalSupplyShares,
            token.reserveDust,
            token.reserveDustFraction,
            uint256(token.pricingReserve).zeroFloorSub(writtenOff),
            writtenOff,
            token.supplyIndex
        );
        // SAFETY: the reserve and the shares only shrink from their uint128-born ledgers, the re-banked dust stays
        // under one share price plus a unit and the fraction under RAY
        // forge-lint: disable-next-line(unsafe-typecast)
        token.pricingReserve = uint128(pricingReserve);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveShares -= uint128(absorbed);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.totalSupplyShares -= uint160(absorbed);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveDust = uint128(reserveDust);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveDustFraction = uint96(reserveDustFraction);
        Ramp._markCheckpointUnsolved(Utils._getMainStorage());
        State._tagSync(State.SYNC_RESERVE);
        State._tagSharesSync(isToken0);
        // SAFETY: `frontedAfter` is the post-cap `frontedYield`, int128-born and non-negative here
        // forge-lint: disable-next-line(unsafe-typecast)
        emit IUniPoolPairCore.FrontingUnwound(isToken0, writtenOff, int128(uint128(frontedAfter)), true);
    }

    /// @notice The loan a partial repay leaves, in its own frame (keeps {repay} off stack-too-deep, legacy codegen).
    /// @param data The repay working data.
    /// @param remainingAmount The principal left open.
    /// @return loan_ The survivor.
    function _survivor(RepayData memory data, uint128 remainingAmount) private pure returns (LoanInfo memory loan_) {
        LoanInfo memory loan = data.loan;
        loan_.isToken0 = loan.isToken0;
        loan_.isLent = loan.isLent;
        loan_.tick = loan.tick;
        loan_.tickVersion = loan.tickVersion;
        loan_.owner = loan.owner;
        loan_.amount = remainingAmount;
        loan_.collateral = data.remainingCollateral;
        // SAFETY: scaledDebtRemoved < loan.scaledDebt on a partial repay (pro-rata down), so no underflow; the
        // survivor keeps exactly its remaining entry-scaled slice so a later repay/liquidation closes to zero
        loan_.scaledDebt = uint128(uint256(loan.scaledDebt) - data.scaledDebtRemoved);
        // SAFETY: the shares and the wedge withdrawn are pro-rata cuts of the loan's own, zero when not lent
        loan_.collateralShares = loan.collateralShares - data.collateralSharesWithdrawn;
        loan_.collateralWedge = loan.collateralWedge - data.wedgeWithdrawn;
    }

    /// @notice The {IUniPoolPairCore.LoanRepaid} emit in its own frame (keeps {repay} off stack-too-deep, legacy
    /// codegen).
    /// @param loanId The repaid loan.
    /// @param amount The principal repaid this call.
    /// @param data The repay working data (settlement amounts).
    /// @param remainingAmount The loan's remaining principal after this repay.
    function _emitLoanRepaid(LoanId loanId, uint128 amount, RepayData memory data, uint128 remainingAmount) private {
        LoanRepaidData memory d;
        d.amount = amount;
        d.amountWithInterest = data.amountToRepay;
        d.remainingAmount = remainingAmount;
        d.remainingCollateral = data.remainingCollateral;
        d.collateralWithdrawn = data.collateralToWithdraw;
        d.collateralSharesWithdrawn = data.collateralSharesWithdrawn;
        d.collateralPayout = data.collateralPayout;
        d.fronted = data.fronted;
        d.collateralWedgeWithdrawn = data.wedgeWithdrawn;
        // SAFETY: the slice removed is at most the loan's, all of it on a full repay
        d.remainingScaledDebt = uint128(uint256(data.loan.scaledDebt) - data.scaledDebtRemoved);
        emit IUniPoolPairCore.LoanRepaid(data.loan.owner, loanId, msg.sender, d);
    }

    /// @notice Settles a repay in its own frame — pulls the debt payment, then either returns the freed collateral
    /// as cash (booking the admitted front onto `data`) or re-homes it whole. Keeps {repay} off stack-too-deep
    /// (legacy codegen): re-derives the token sides from storage rather than threading them through the caller's
    /// already-tight frame.
    /// @param data The repay working data (reads the payout and the route; writes `fronted`).
    /// @param params The repay parameters (repayment callback data).
    function _settleRepayCollateral(RepayData memory data, RepayParams memory params) private {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = data.loan.isToken0 ? s.token0 : s.token1;
        TokenStorage storage collateralSide = data.loan.isToken0 ? s.token1 : s.token0;
        // pricing reserve untouched: the principal was always counted in it and interest lives in
        // `supplyIndex` — the incoming tokens stay as physical buffer backing the already-grown index
        // debt leg is UNCONDITIONAL (a borrower can always kill their debt); the lent-collateral refund is
        // ROUTED, not gated ({UniPoolPairClaim.lentExitPaysCash}): a release the side cannot deliver as cash is
        // re-homed whole as supply shares onto the owner's {SupplyPosition} rather than reverting. Still NO IOU —
        // the owner is handed a live, redeemable position on the spot, not a deferred promise; only the FORM
        // changes, cash for shares. The NON-LENT return is pay-or-revert
        // ({UniPoolPairClaim._returnCollateralOrRevert}); byte-neutral at the wired default lentCollatTotal == 0
        _handleRepayment(token.tokenAddress, data.amountToRepay, params.callbackData);
        if (data.rehomed) {
            // the lent principal and its shares move whole: no burn, no front — cap- and lend-budget-neutral up to
            // the rounding dust the credit keeps out of `supplyBalance`. The lent principal is credited, capped at
            // the shares' image, never the grown value: capitalizing unrealized yield into `supplyBalance` would
            // double-count the receivable the fronting ceiling already reserves. The position is the OWNER's,
            // whatever `to` names: `to` takes cash only, so the slice's unrealized growth never lands at its old
            // principal in a third party's position
            Supply._creditSupplyPosition(
                s, data.loan.owner, !data.loan.isToken0, data.lentWithdrawn, data.collateralSharesWithdrawn, 0
            );
        } else {
            // the only site that books the advance and discloses it; a cash route CHOSEN by
            // {Claim.lentExitPaysCash} cannot revert here (same admission), a cash route REQUIRED can. The ledger
            // leg is the payout's growth over the released escrow (0 on a non-lent return)
            data.fronted = Claim._returnCollateralOrRevert(
                collateralSide,
                data.to,
                data.collateralPayout,
                data.collateralPayout.zeroFloorSub(data.collateralToWithdraw)
            );
        }
    }

    /// @notice Reverts unless `actor` owns this loan and the parameters are well-formed.
    /// @param loan The loan information.
    /// @param params The repayment parameters.
    /// @param actor The address the loan must be owned by (the caller, or a delegation's signer).
    function _validateRepay(LoanInfo memory loan, RepayParams memory params, address actor) internal view {
        // forge-lint: disable-next-line(block-timestamp)
        require(block.timestamp <= params.deadline, IUniPoolPairCore.UniPoolPairDeadline());
        require(loan.owner == actor, IUniPoolPairCore.UniPoolPairUnauthorized());
        require(params.amount > 0 && params.amount <= loan.amount, IUniPoolPairCore.UniPoolPairInvalidAmount());
    }

    /// @notice Pulls repayment via {IUniPoolPairRepayCallback} when supported, else via allowance; exact receipt only.
    /// @param token The token to use for the repayment.
    /// @param amount The amount to repay.
    /// @param data The arbitrary callback data sent by the caller.
    function _handleRepayment(IERC20 token, uint256 amount, bytes memory data) internal {
        uint256 balance = token.balanceOf(address(this));
        if (ERC165Checker.supportsInterface(msg.sender, type(IUniPoolPairRepayCallback).interfaceId)) {
            IUniPoolPairRepayCallback(msg.sender).uniPoolPairRepayCallback(token, amount, address(this), data);
        } else {
            token.safeTransferFrom(msg.sender, address(this), amount);
        }
        require(Utils._receivedExactly(token, balance, amount), IUniPoolPairCore.UniPoolPairInsufficientPayment());
    }

    /// @notice Values a scaled-debt slice at the current multiplier, rounding up to favor the protocol.
    /// @param scaledDebtRemoved The stored scaled-debt slice this repay removes from `scaledBorrow`.
    /// @param currentMultiplier The current value of the interest multiplier.
    /// @return amount_ The amount to repay, with interests.
    function _calcAmountToRepay(uint256 scaledDebtRemoved, uint256 currentMultiplier)
        internal
        pure
        returns (uint256 amount_)
    {
        amount_ = scaledDebtRemoved.fullMulDivUp(currentMultiplier, RAY);
    }
}
