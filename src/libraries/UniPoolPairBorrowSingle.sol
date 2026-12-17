// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../interfaces/IUniPoolPairLoanTransferCallback.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairBorrow as Borrow } from "./UniPoolPairBorrow.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSwap as Swap } from "./UniPoolPairSwap.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title The single-loan borrow, on the helpers it shares with {UniPoolPairBorrow.borrowMultiple}
library UniPoolPairBorrowSingle {
    using FixedPointMathLib for uint256;
    using SafeERC20 for IERC20;

    /**
     * @dev Transient data for {borrow}.
     * @param state Updated state.
     * @param multiplier The current interest multiplier for the borrowed token.
     * @param yieldAccumulator The current vault yield accumulator for the collateral token.
     * @param borrowedToken The address of the borrowed token.
     * @param collateralToken The address of the collateral token.
     * @param loan The created loan's data.
     * @param loanFeeAsCollat The fee to be paid, in collateral denomination.
     * @param protocolFee The fee the protocol books, in collateral denomination ({UniPoolPairBorrow._calcLoanFee}).
     * @param lendingPrice The lending price the loan was validated at (WAD, collateral per borrowed, normalized).
     * @param precisionBorrowed The borrowed token's raw→18-dec-value multiplier.
     * @param precisionCollat The collateral token's raw→18-dec-value multiplier.
     * @param liveSpot The live marginal spot of the post-preamble reserves (WAD, rounded toward the higher loan price).
     * @param solvedD The invariant `D` the `liveSpot` solve produced.
     * @param grid The pair's tick grid.
     */
    struct BorrowData {
        State.UpdatedState state;
        uint256 multiplier;
        uint256 yieldAccumulator;
        IERC20 borrowedToken;
        IERC20 collateralToken;
        LoanInfo loan;
        uint128 loanFeeAsCollat;
        uint128 protocolFee;
        uint256 lendingPrice;
        uint256 precisionBorrowed;
        uint256 precisionCollat;
        uint256 liveSpot;
        uint256 solvedD;
        TickGrid grid;
    }

    /**
     * @notice Creates a new loan for the `owner` address and sends the tokens to the `to` address.
     * @param params The loan parameters.
     * @return loanId_ The ID of the newly created loan.
     * @return collateral_ The amount deposited by `msg.sender`, denominated in the collateral token.
     * @return batch_ The loan's batch detail.
     */
    function borrow(BorrowParams calldata params)
        external
        returns (LoanId loanId_, uint128 collateral_, bytes memory batch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_BORROW);
        BorrowData memory data;

        // state must be updated before liquidating so the virtual price checks are correct
        LiquidationResult memory liqRes;
        (data.state, liqRes) = Liquidate.stabilizeEntryWithState();
        // parked fence: new debt may not be underwritten while the risk ladder is knowingly behind (both sides —
        // the seizure fold couples them); keyed to THIS transaction's own walk outcome
        require(!liqRes.parked0 && !liqRes.parked1, IUniPoolPairCore.UniPoolPairLiquidationParked());

        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token;
        TokenStorage storage collateralSide;
        if (params.isToken0) {
            token = s.token0;
            collateralSide = s.token1;
            data.multiplier = data.state.interestMultiplier0;
            data.yieldAccumulator = data.state.yieldAccumulator0;
            (data.borrowedToken, data.collateralToken) = (token.tokenAddress, s.token1.tokenAddress);
            (data.precisionBorrowed, data.precisionCollat) = (s.precision0, s.precision1);
        } else {
            token = s.token1;
            collateralSide = s.token0;
            data.multiplier = data.state.interestMultiplier1;
            data.yieldAccumulator = data.state.yieldAccumulator1;
            (data.collateralToken, data.borrowedToken) = (s.token0.tokenAddress, token.tokenAddress);
            (data.precisionBorrowed, data.precisionCollat) = (s.precision1, s.precision0);
        }

        // ONE solve of the post-preamble reserves prices the whole borrow — lending price, availability gate and
        // cost floor: a borrow moves no pricing reserve, price scale or curve shape, so it stays that state's solve
        // round toward the higher loan price: down for a token0 loan, which prices on the spot's reciprocal
        (data.liveSpot, data.solvedD) = PriceEma.spotWadAndD(s, !params.isToken0);
        data.grid = s.tickGrid;
        data.lendingPrice = _validateBorrow(
            params, token, data.multiplier, data.yieldAccumulator, data.state, data.liveSpot, data.solvedD, data.grid
        );

        // ORDER: before {UniPoolPairBorrow._createLoan} books this principal — the floor prices the swap the loan
        // stands in for, and that swap pays the utilization surcharge of the book it finds, not of the book the loan
        // leaves
        Swap.SwapInfo memory swapInfo = Swap._getSwapInfoFromStorage(params.isToken0);
        (loanId_, data.loan) = Borrow._createLoan(token, data.multiplier, data.yieldAccumulator, params, data.grid);
        collateral_ = data.loan.collateral;
        batch_ = LoanBatch._new(LoanId.unwrap(loanId_), params.owner, params.isToken0, 1);
        LoanBatch._set(batch_, 0, data.loan);
        s.loanBatch[LoanId.unwrap(loanId_)] = keccak256(batch_);

        Borrow._validateBorrowCost(swapInfo, params.loanParams.amountOut, collateral_, data.solvedD);

        (data.loanFeeAsCollat, data.protocolFee) = Borrow._calcLoanFee(
            data.loan.amount, token.protocolLoanFeePips, data.lendingPrice, data.precisionBorrowed, data.precisionCollat
        );
        require(
            collateral_ + data.loanFeeAsCollat <= params.loanParams.maxCollateralIn,
            IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded()
        );
        if (data.protocolFee != 0) {
            State._creditProtocolFee(collateralSide, data.protocolFee);
            State._tagSync(State.SYNC_FEE);
        }

        Borrow._pullCollateral(
            data.collateralToken,
            collateral_,
            Borrow.PullCollateralData({
                caller: msg.sender, loanFeeAsCollat: data.loanFeeAsCollat, callbackData: params.callbackData
            })
        );

        data.borrowedToken.safeTransfer(params.to, params.loanParams.amountOut);

        emit IUniPoolPairCore.Loan(
            params.owner,
            params.to,
            loanId_,
            LoanData({
                isToken0: params.isToken0,
                tickId: Ticks._calcTickId(data.loan.tick, data.loan.tickVersion),
                amount: params.loanParams.amountOut,
                collateral: collateral_,
                isLent: data.loan.isLent,
                collateralShares: data.loan.collateralShares,
                loanFeeAsCollat: data.loanFeeAsCollat,
                entryMultiplier: data.multiplier,
                scaledDebt: data.loan.scaledDebt
            })
        );
        State.emitSync();

        if (ERC165Checker.supportsInterface(params.owner, type(IUniPoolPairLoanTransferCallback).interfaceId)) {
            IUniPoolPairLoanTransferCallback(params.owner).uniPoolPairLoanTransferCallback(loanId_, address(0));
        }
    }

    /// @param params The loan parameters.
    /// @param token The borrowed side.
    /// @param multiplier The borrowed side's interest multiplier.
    /// @param yieldAccumulator The borrowed side's yield accumulator.
    /// @param state The updated interest multipliers and yield accumulators.
    /// @param liveSpot The live marginal spot of the committed reserves ({UniPoolPairPriceEma.spotWadAndD}, rounded
    /// toward the higher loan price).
    /// @param solvedD The invariant `D` the same solve produced, which the capacity model prices on.
    /// @param grid The pair's tick grid.
    /// @return lendingPrice_ The protocol-favouring lending price the tick gate priced at (WAD, collateral per
    /// borrowed, normalized) — the loan fee's basis.
    function _validateBorrow(
        BorrowParams memory params,
        TokenStorage storage token,
        uint256 multiplier,
        uint256 yieldAccumulator,
        State.UpdatedState memory state,
        uint256 liveSpot,
        uint256 solvedD,
        TickGrid grid
    ) internal view returns (uint256 lendingPrice_) {
        {
            int24 tickFloor;
            uint256 sideCap;
            uint256 posFront;
            (lendingPrice_, tickFloor, sideCap, posFront) =
                Borrow._borrowGate(params, token, multiplier, yieldAccumulator, liveSpot, grid);
            // total capacity (reserve cap + lendable escrow up to the lend budget) minus outstanding debt;
            // `saturatingSub` because swaps, fills / cancels and lend-factor cuts can shrink its terms below
            // `totalBorrowed` (utilization > 100%), where the remaining capacity is exactly 0 — zero new borrows,
            // resolved via rates → repayments, never a revert here
            uint256 totalAvailable = sideCap.saturatingSub(uint256(token.totalBorrowed) + posFront);
            require(params.loanParams.liquidationTick > tickFloor, IUniPoolPairCore.UniPoolPairInvalidTick());
            require(params.loanParams.amountOut <= totalAvailable, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow());
        }
        (uint256 availableOnTick, uint256 availableInTickRange) = Availability.getAvailableBorrow(
            params.loanParams.amountOut,
            params.loanParams.liquidationTick,
            params.isToken0,
            state,
            liveSpot,
            solvedD,
            grid
        );
        if (params.loanParams.amountOut > availableOnTick) {
            revert IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable(
                params.isToken0, params.loanParams.liquidationTick, params.loanParams.amountOut, availableOnTick
            );
        }
        if (params.loanParams.amountOut > availableInTickRange) {
            revert IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable(
                params.isToken0, params.loanParams.liquidationTick, params.loanParams.amountOut, availableInTickRange
            );
        }
    }
}
