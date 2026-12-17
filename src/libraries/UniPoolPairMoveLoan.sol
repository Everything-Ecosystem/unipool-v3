// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MathUtils } from "./MathUtils.sol";
import { TickMath } from "./TickMath.sol";
import { MIN_COLLATERAL_RAW_UNITS, RAY } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairBorrow as Borrow } from "./UniPoolPairBorrow.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairSwap as Swap } from "./UniPoolPairSwap.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Moves an open loan to another liquidation tick in place.
/// @notice A higher tick adds margin, a lower one frees it; only the loan's tick, stamp and collateral change.
library UniPoolPairMoveLoan {
    using FixedPointMathLib for uint256;
    using MathUtils for uint128;
    using SafeCastLib for uint256;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /**
     * @dev Transient data for {moveLoanTick}.
     * @param state The updated interest multipliers and yield accumulators.
     * @param loan The loan as it stood before the move (`collateralShares` left unread).
     * @param up Whether the destination tick is higher: a higher liquidation price.
     * @param fromEmptied Whether the loan was the last one of its source tick.
     * @param toVersion The destination tick's current version.
     * @param required The collateral the destination tick requires.
     * @param totalBorrowed The borrowed side's principal before the move, which {_joinTick} restores.
     * @param data The move breakdown {IUniPoolPairCore.LoanTickMoved} carries.
     * @param grid The pair's tick grid.
     */
    struct MoveData {
        State.UpdatedState state;
        LoanInfo loan;
        bool up;
        bool fromEmptied;
        uint232 toVersion;
        uint128 required;
        uint128 totalBorrowed;
        LoanTickMovedData data;
        TickGrid grid;
    }

    /// @notice Moves a loan to `params.tick`, pulling or releasing the collateral the new tick requires.
    /// @param params The move parameters.
    /// @param batch The loan's batch detail, updated in place.
    /// @param settled Whether a same-block re-run of the entry preamble would change nothing (skips it).
    /// @return collateral_ The loan's collateral after the move.
    /// @return batch_ The batch's detail after the move.
    function moveLoanTick(MoveLoanTickParams memory params, bytes memory batch, bool settled)
        external
        returns (uint128 collateral_, bytes memory batch_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        MoveData memory d;
        (LoanInfo memory loan, uint256 index) = LoanBatch._load(s, batch, params.loanId);
        // ORDER: the direction picks the pause bit, so the tick is read before the preamble, which never rewrites a
        // loan record
        d.up = params.tick > loan.tick;
        Utils._requireNotPaused(d.up ? Constants.PAUSE_MOVE_LOAN_UP : Constants.PAUSE_MOVE_LOAN_DOWN);
        if (settled) {
            // a settled preamble parked nothing, and no walk writes the multipliers or the supply indices
            d.state = State._storedState(s);
        } else {
            LiquidationResult memory liqRes;
            (d.state, liqRes) = Liquidate.stabilizeEntryWithState();
            // parked fence: a parked walk leaves the due ticks above its stop unbumped, and the stamp check below is
            // the only proof the loan is not due
            require(!liqRes.parked0 && !liqRes.parked1, IUniPoolPairCore.UniPoolPairLiquidationParked());
        }
        d.grid = s.tickGrid;
        _load(s, loan, d, params.tick);

        TokenStorage storage token = d.loan.isToken0 ? s.token0 : s.token1;
        d.data.fromTickId = _leaveTick(token, d);
        // ORDER: the gates read the book a close leaves, the loan out of its source tick and its principal out of the
        // side's, so neither the range netting nor the cost floor's utilization surcharge counts it twice
        _gate(s, token, d, params.tick);
        _bookCollateral(s, d);
        d.data.toTickId = _joinTick(token, d, params.tick);
        loan.tick = params.tick;
        loan.tickVersion = uint256(d.toVersion).toUint56();
        loan.collateral = d.data.collateralAfter;
        LoanBatch._set(batch, index, loan);
        LoanBatch._store(s, batch);
        batch_ = batch;
        // ORDER: every ledger is written before a token moves, as in {UniPoolPairRepay.repay}
        _settle(s, d, params);

        collateral_ = d.data.collateralAfter;
        State._emitTickDataUpdated(token.tick[d.data.fromTickId], d.data.fromTickId, d.loan.isToken0);
        State._emitTickDataUpdated(token.tick[d.data.toTickId], d.data.toTickId, d.loan.isToken0);
        emit IUniPoolPairCore.LoanTickMoved(d.loan.owner, params.loanId, msg.sender, d.data);
        State.emitSync();
    }

    /// @notice Loads and authorizes the loan, then prices the collateral the destination tick requires.
    /// @param s The pair's main storage.
    /// @param loan The loan, as its batch detail holds it.
    /// @param d The move data (writes `loan` and the collateral legs of `data`).
    /// @param tick The destination tick.
    function _load(IUniPoolPairCore.Storage storage s, LoanInfo memory loan, MoveData memory d, int24 tick)
        private
        view
    {
        d.loan.owner = loan.owner;
        require(d.loan.owner != address(0), IUniPoolPairCore.UniPoolPairLoanNotFound());
        (d.loan.isToken0, d.loan.tick, d.loan.tickVersion, d.loan.isLent) =
        (loan.isToken0, loan.tick, loan.tickVersion, loan.isLent);
        require(
            d.loan.tickVersion == (d.loan.isToken0 ? s.token0 : s.token1).tickVersion[d.loan.tick],
            IUniPoolPairCore.UniPoolPairLoanLiquidated()
        );
        require(d.loan.owner == Utils._actor(), IUniPoolPairCore.UniPoolPairUnauthorized());
        // a lent collateral's asset→share conversion has one site, {UniPoolPairLend.lendCollateral}
        require(!d.loan.isLent, IUniPoolPairCore.UniPoolPairLoanCollateralLent());
        require(tick != d.loan.tick, IUniPoolPairCore.UniPoolPairLoanTickUnchanged());
        require(TickMath._storable(tick, d.grid), IUniPoolPairCore.UniPoolPairInvalidTick());
        (d.loan.amount, d.loan.collateral, d.loan.scaledDebt) = (loan.amount, loan.collateral, loan.scaledDebt);

        d.data.isToken0 = d.loan.isToken0;
        d.data.collateralBefore = d.loan.collateral;
        // the debt is carried as it is: at its tick it is worth `scaledDebt·e^(tick·lnBase)` collateral whatever the
        // multiplier, so the borrow formula prices the scaled debt at M = RAY
        d.required = d.loan.isToken0
            ? Borrow._calcCollateralAmount(
                d.loan.scaledDebt, tick, RAY, RAY, s.liquidationPenaltyBps, s.precision0, s.precision1, d.grid
            )
            : Borrow._calcCollateralAmount(
                d.loan.scaledDebt, tick, RAY, RAY, s.liquidationPenaltyBps, s.precision1, s.precision0, d.grid
            );
        // a higher tick pulls only what the loan lacks and keeps an excess (a lowered penalty, crystallized yield)
        // unless {_gate} admits it as a new borrow at the destination
        d.data.collateralAfter = d.up && d.required < d.loan.collateral ? d.loan.collateral : d.required;
        require(
            d.data.collateralAfter >= MIN_COLLATERAL_RAW_UNITS, IUniPoolPairCore.UniPoolPairCollateralBelowMinimum()
        );
    }

    /// @notice Debits the whole loan from its source tick's aggregates, and its principal from the side's until
    /// {_joinTick} restores it.
    /// @param token The loan's borrowed side.
    /// @param d The move data (writes `fromEmptied` and `totalBorrowed`).
    /// @return tickId_ The source tick.
    function _leaveTick(TokenStorage storage token, MoveData memory d) private returns (TickId tickId_) {
        tickId_ = Ticks._calcTickId(d.loan.tick, d.loan.tickVersion);
        TickData storage tickData = token.tick[tickId_];
        uint64 loans = tickData.loans;
        d.fromEmptied = loans == 1;
        tickData.loans = loans - 1;
        tickData.amount -= d.loan.amount;
        tickData.collateral -= d.loan.collateral;
        tickData.scaledDebt -= d.loan.scaledDebt;
        d.totalBorrowed = token.totalBorrowed;
        // zeroFloorSub: the write a full repay makes ({UniPoolPairRepay.repay}); `totalBorrowed` is a DOWN-rounded
        // mirror whose wei-low drift must never underflow-brick a move up
        token.totalBorrowed = uint128(uint256(d.totalBorrowed).zeroFloorSub(d.loan.amount));
    }

    /// @notice Reverts unless the destination admits the loan, and settles whether a higher tick hands back an excess.
    /// @param s The pair's main storage.
    /// @param token The loan's borrowed side.
    /// @param d The move data (a higher tick admitted as a new borrow writes `data.collateralAfter`).
    /// @param tick The destination tick.
    function _gate(IUniPoolPairCore.Storage storage s, TokenStorage storage token, MoveData memory d, int24 tick)
        private
        view
    {
        bool isToken0 = d.loan.isToken0;
        // round toward the higher loan price: down for a token0 loan, which prices on the spot's reciprocal
        (uint256 liveSpot, uint256 solvedD) = PriceEma.spotWadAndD(s, !isToken0);
        uint256 multiplier = isToken0 ? d.state.interestMultiplier0 : d.state.interestMultiplier1;
        // a lower tick, and a higher one handing back an excess, take the risk of a new borrow there: a refused gate
        // reverts the first and leaves the second its collateral, so these gates never block the rescue path
        bool admitted =
            (!d.up || d.required < d.data.collateralAfter) && _newBorrowGates(s, token, d, tick, liveSpot, multiplier);
        _capacityGate(d, tick, isToken0, liveSpot, solvedD);
        if (
            admitted
                && Borrow._coversBorrowCost(
                    Swap._getSwapInfoFromStorage(isToken0),
                    // the floor prices the swap the debt stands in for at its current value, what a reopen borrows
                    SupplyIndex._aggregateDebt(d.loan.scaledDebt, multiplier).toUint128(),
                    d.required,
                    solvedD,
                    !d.up
                )
        ) {
            d.data.collateralAfter = d.required;
        }
    }

    /// @notice The destination's tick and range capacity gate, in its own frame (legacy codegen).
    /// @param d The move data.
    /// @param tick The destination tick.
    /// @param isToken0 The loan's side.
    /// @param liveSpot The live spot the gate prices.
    /// @param solvedD The invariant `D` the same solve produced.
    function _capacityGate(MoveData memory d, int24 tick, bool isToken0, uint256 liveSpot, uint256 solvedD)
        private
        view
    {
        (uint256 availableOnTick, uint256 availableInRange) =
            Availability.getAvailableBorrow(d.loan.amount, tick, isToken0, d.state, liveSpot, solvedD, d.grid);
        if (d.loan.amount > availableOnTick) {
            revert IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable(isToken0, tick, d.loan.amount, availableOnTick);
        }
        if (d.loan.amount > availableInRange) {
            revert IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable(isToken0, tick, d.loan.amount, availableInRange);
        }
    }

    /// @notice A new borrow's gates at `tick` short of capacity and cost; a lower tick reverts on the first refusal.
    /// @param s The pair's main storage.
    /// @param token The loan's borrowed side.
    /// @param d The move data.
    /// @param tick The destination tick.
    /// @param liveSpot The live spot the strict tick prices.
    /// @param multiplier The borrowed side's interest multiplier.
    /// @return admitted_ Whether the pause, the minimums, the strict tick and the side cap admit the borrow.
    function _newBorrowGates(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage token,
        MoveData memory d,
        int24 tick,
        uint256 liveSpot,
        uint256 multiplier
    ) private view returns (bool admitted_) {
        bool isToken0 = d.loan.isToken0;
        bool strict = !d.up;
        // a lower tick passed the pause bit at its entry and the collateral floor at its load; read for a higher tick
        // only, so an early refusal never lets a lower tick past the gates below
        if (!strict && (s.pausedMask & Constants.PAUSE_MOVE_LOAN_DOWN != 0 || d.required < MIN_COLLATERAL_RAW_UNITS)) {
            return false;
        }
        if (d.loan.amount < (isToken0 ? s.minTokenAmount0 : s.minTokenAmount1)) {
            require(!strict, IUniPoolPairCore.UniPoolPairBorrowBelowMinimum());
            return false;
        }
        int24 strictTick = Ticks._calcTickAtPrice(
            PriceEma._lendingPriceCore(liveSpot, s.priceBuy, s.priceSell, isToken0, false),
            multiplier,
            isToken0 ? d.state.yieldAccumulator0 : d.state.yieldAccumulator1,
            true,
            d.grid
        );
        if (tick <= strictTick + s.tickBuffer) {
            require(!strict, IUniPoolPairCore.UniPoolPairInvalidTick());
            return false;
        }
        // the principal is off the side's book ({_leaveTick}), so it must fit what the cap leaves, as a reopen's does
        admitted_ = d.loan.amount
            <= Availability._sideCap(token, false)
                .saturatingSub(uint256(token.totalBorrowed) + Availability._posFront(token));
        require(admitted_ || !strict, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow());
    }

    /// @notice Books the collateral difference into the collateral side's escrow.
    /// @param s The pair's main storage.
    /// @param d The move data.
    function _bookCollateral(IUniPoolPairCore.Storage storage s, MoveData memory d) private {
        TokenStorage storage collateralSide = d.loan.isToken0 ? s.token1 : s.token0;
        if (d.data.collateralAfter > d.data.collateralBefore) {
            // SAFETY: the branch orders the operands
            collateralSide.collateralBalance += d.data.collateralAfter.rawSub(d.data.collateralBefore);
            // BOUND: the escrow grew, and a liquidation folds it into the pricing reserve
            require(
                Utils._collateralFoldWithinDomain(s, s.priceScale),
                IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
            );
        } else if (d.data.collateralAfter < d.data.collateralBefore) {
            // zeroFloorSub: as {UniPoolPairRepay.repay}, a release never underflow-bricks on accounting dust
            collateralSide.collateralBalance = uint128(
                uint256(collateralSide.collateralBalance)
                    .zeroFloorSub(d.data.collateralBefore.rawSub(d.data.collateralAfter))
            );
        }
    }

    /// @notice Credits the loan to the destination tick's aggregates, restores the side's principal and keeps the
    /// side's tick bitmap current.
    /// @param token The loan's borrowed side.
    /// @param d The move data (writes `toVersion`).
    /// @param tick The destination tick.
    /// @return tickId_ The destination tick, at its current version.
    function _joinTick(TokenStorage storage token, MoveData memory d, int24 tick) private returns (TickId tickId_) {
        d.toVersion = token.tickVersion[tick];
        tickId_ = Ticks._calcTickId(tick, d.toVersion);
        TickData storage tickData = token.tick[tickId_];
        // SAFETY: subtraction cannot underflow because tickData.collateral <= type(uint128).max
        require(
            d.data.collateralAfter <= type(uint128).max.rawSub(tickData.collateral),
            IUniPoolPairCore.UniPoolPairCollateralOverflow()
        );
        uint64 loans = tickData.loans;
        tickData.loans = loans + 1;
        tickData.amount += d.loan.amount;
        tickData.collateral += d.data.collateralAfter;
        tickData.scaledDebt += d.loan.scaledDebt;
        token.totalBorrowed = d.totalBorrowed;
        // either direction: {_gate} admitted the whole loan on the destination's caps, sized on the live curve
        Utils._markDebtBooked(d.loan.isToken0);
        // a tick's bit is set exactly while it holds a loan, so only a first loan sets it
        if (loans == 0) {
            token.tickBitmap.set(Utils._calcBitmapIndex(tick));
        }
        if (tick < token.lowestTick) {
            token.lowestTick = tick;
        }
        // ORDER: after the destination joined, so a source that was the lowest tick resumes its search no higher than
        // the loan's new tick; a source above the lowest tick leaves it unchanged
        if (d.fromEmptied) {
            token.tickBitmap.unset(Utils._calcBitmapIndex(d.loan.tick));
            if (d.loan.tick == token.lowestTick) {
                token.lowestTick = State._findLowestTick(token.tickBitmap, d.loan.tick, d.grid);
            }
        }
    }

    /// @notice Moves the tokens: pulls an increase from the caller, or pays a release to the recipient.
    /// @param s The pair's main storage.
    /// @param d The move data.
    /// @param params The move parameters.
    function _settle(IUniPoolPairCore.Storage storage s, MoveData memory d, MoveLoanTickParams memory params) private {
        TokenStorage storage collateralSide = d.loan.isToken0 ? s.token1 : s.token0;
        if (d.data.collateralAfter > d.data.collateralBefore) {
            // SAFETY: the branch orders the operands
            uint128 pulled = d.data.collateralAfter.rawSub(d.data.collateralBefore);
            require(pulled <= params.maxCollateralIn, IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded());
            Borrow._pullCollateral(
                collateralSide.tokenAddress,
                pulled,
                Borrow.PullCollateralData({ caller: msg.sender, loanFeeAsCollat: 0, callbackData: params.callbackData })
            );
        } else if (d.data.collateralAfter < d.data.collateralBefore) {
            // SAFETY: the branch orders the operands
            Claim._returnCollateralOrRevert(
                collateralSide,
                params.to == address(0) ? d.loan.owner : params.to,
                d.data.collateralBefore.rawSub(d.data.collateralAfter),
                0
            );
        }
    }
}
