// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolPairBorrowCallback } from "../interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../interfaces/IUniPoolPairLoanTransferCallback.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { MathUtils } from "./MathUtils.sol";
import { TickMath } from "./TickMath.sol";
import { BPS, MIN_COLLATERAL_RAW_UNITS, MIN_SCALED_DEBT, PIPS } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairFees as Fees } from "./UniPoolPairFees.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairSwap as Swap } from "./UniPoolPairSwap.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Functions related to borrowing
library UniPoolPairBorrow {
    using FixedPointMathLib for uint256;
    using MathUtils for uint128;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /**
     * @dev Transient data for {borrowMultiple}.
     * @param state Updated state.
     * @param liqRes The result of the liquidation process.
     * @param borrowParams Parameters for the loan creation.
     * @param multiplier The current interest multiplier for the borrowed token.
     * @param yieldAccumulator The current vault yield accumulator for the collateral token.
     * @param borrowedToken The address of the borrowed token.
     * @param collateralToken The address of the collateral token.
     * @param totalBorrowed The total amount borrowed in `borrowedToken`.
     * @param loanFeeAsCollat The fee to be paid, in collateral denomination.
     * @param protocolFee The fee the protocol books, in collateral denomination ({_calcLoanFee}).
     * @param loanCount The amount of loans to create.
     * @param loans The created loans' data.
     * @param lendingPrice The lending price the loans were validated at (WAD, collateral per borrowed, normalized).
     * @param precisionBorrowed The borrowed token's raw→18-dec-value multiplier.
     * @param precisionCollat The collateral token's raw→18-dec-value multiplier.
     * @param liveSpot The live marginal spot of the post-preamble reserves (WAD, rounded toward the higher loan price).
     * @param solvedD The invariant `D` the `liveSpot` solve produced.
     * @param grid The pair's tick grid.
     * @param tickFloor The tick every loan's liquidation tick must exceed ({_borrowGate}).
     * @param sideCap The borrowed side's two-bucket borrow capacity ({_borrowGate}).
     * @param posFront The borrowed side's outstanding collective advance ({_borrowGate}).
     * @param capacity The capacity query every loan shares, its tick, range and principal set per loan.
     * @param capacityModel The pair's capacity model.
     * @param floor The first loan's cost-floor state in a batch of several loans; an array, so a lone loan has none.
     */
    struct BorrowMultipleData {
        State.UpdatedState state;
        LiquidationResult liqRes;
        BorrowParams borrowParams;
        uint256 multiplier;
        uint256 yieldAccumulator;
        IERC20 borrowedToken;
        IERC20 collateralToken;
        uint128 totalBorrowed;
        uint128 loanFeeAsCollat;
        uint128 protocolFee;
        uint256 loanCount;
        LoanInfo[] loans;
        uint256 lendingPrice;
        uint256 precisionBorrowed;
        uint256 precisionCollat;
        uint256 liveSpot;
        uint256 solvedD;
        TickGrid grid;
        int24 tickFloor;
        uint256 sideCap;
        uint256 posFront;
        ICapacityModel.BorrowCapacityContext capacity;
        ICapacityModel capacityModel;
        BatchFloor[] floor;
    }

    /**
     * @dev The cost-floor state the loans of a batch past its first price on.
     * @param swapInfo The first loan's swap state, its free reserves re-read per loan.
     * @param basis The execution basis the first loan's quote built.
     */
    struct BatchFloor {
        Swap.SwapInfo swapInfo;
        CryptoSwapMath.CurveState basis;
    }

    /**
     * @dev Collateral-pull parameters for {_pullCollateral}: both borrows and a loan move's top-up.
     * @param caller The original caller of `borrow` or `moveLoanTick`.
     * @param loanFeeAsCollat The loan fee in collateral denomination (zero for a move).
     * @param callbackData Arbitrary data from the caller that we forward.
     */
    struct PullCollateralData {
        address caller;
        uint128 loanFeeAsCollat;
        bytes callbackData;
    }

    /// @notice Creates a loan per `loanParams` entry, assigns them to `owner` and sends the borrowed tokens to `to`.
    /// @param params The loan parameters.
    /// @return loanIds_ The ID of every created loan.
    /// @return collateral_ The total amount of collateral used to create the loans.
    /// @return batch_ The loans' batch detail.
    function borrowMultiple(BorrowMultipleParams calldata params)
        external
        returns (LoanId[] memory loanIds_, uint128 collateral_, bytes memory batch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_BORROW_MULTIPLE);
        require(params.loanParams.length > 0, IUniPoolPairCore.UniPoolPairEmptyLoanParams());

        BorrowMultipleData memory data;
        data.loanCount = params.loanParams.length;
        loanIds_ = new LoanId[](data.loanCount);
        data.loans = new LoanInfo[](data.loanCount);
        data.borrowParams = BorrowParams({
            isToken0: params.isToken0,
            owner: params.owner,
            to: params.to,
            callbackData: "",
            // placeholders, overwritten per-loan in the loop
            loanParams: LoanParams({ amountOut: 0, liquidationTick: 0, maxCollateralIn: 0 })
        });

        // state must be updated to ensure virtual price checks are correct
        (data.state, data.liqRes) = Liquidate.stabilizeEntryWithState();
        // parked fence, the single-loan overload's twin
        require(!data.liqRes.parked0 && !data.liqRes.parked1, IUniPoolPairCore.UniPoolPairLiquidationParked());

        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token;
        if (params.isToken0) {
            token = s.token0;
            data.multiplier = data.state.interestMultiplier0;
            data.yieldAccumulator = data.state.yieldAccumulator0;
            (data.borrowedToken, data.collateralToken) = (token.tokenAddress, s.token1.tokenAddress);
            (data.precisionBorrowed, data.precisionCollat) = (s.precision0, s.precision1);
        } else {
            token = s.token1;
            data.multiplier = data.state.interestMultiplier1;
            data.yieldAccumulator = data.state.yieldAccumulator1;
            (data.collateralToken, data.borrowedToken) = (s.token0.tokenAddress, token.tokenAddress);
            (data.precisionBorrowed, data.precisionCollat) = (s.precision1, s.precision0);
        }

        // ONE solve for the whole batch, hoisted out of the loop (the single-loan overload's solve): no loan moves a
        // pricing reserve, the price scale or the curve shape, so every loan prices on this same state
        // round toward the higher loan price: down for a token0 loan, which prices on the spot's reciprocal
        (data.liveSpot, data.solvedD) = PriceEma.spotWadAndD(s, !params.isToken0);
        data.grid = s.tickGrid;
        // ONE gate for the whole batch: a loan books debt and custody only, never what it reads (reserves, anchors,
        // cap knobs, lent totals, advance); the first loan cannot revert before it, so each check keeps its turn
        (data.lendingPrice, data.tickFloor, data.sideCap, data.posFront) =
            _borrowGate(data.borrowParams, token, data.multiplier, data.yieldAccumulator, data.liveSpot, data.grid);
        // ONE capacity query for a batch of loans, as the gate: a loan moves none of its terms, and it cannot revert
        // (storage reads, bounded math, a saturating tick conversion), so no check loses its turn. A lone loan keeps
        // the single-loan gate's query: handing a query over costs more than the one build it would save
        if (data.loanCount > 1) _batchCapacity(data);

        uint256 i;
        do {
            data.borrowParams.loanParams.amountOut = params.loanParams[i].amountOut;
            data.borrowParams.loanParams.liquidationTick = params.loanParams[i].liquidationTick;
            data.borrowParams.loanParams.maxCollateralIn = params.loanParams[i].maxCollateralIn;
            data.totalBorrowed += data.borrowParams.loanParams.amountOut;

            _validateBatchLoan(data, token);

            // ORDER: per loan, before it books and after the batch's earlier loans did — the single-loan path's
            // pre-loan price, so the batch and N single borrows price every loan on the same book
            Swap.SwapInfo memory swapInfo =
                i == 0 ? Swap._getSwapInfoFromStorage(params.isToken0) : data.floor[0].swapInfo;
            // a loan books debt and custody only: of the swap state, the free reserves alone move with it
            if (i != 0) Fees._readFreeReserves(s, swapInfo.fees);
            (loanIds_[i], data.loans[i]) =
                _createLoan(token, data.multiplier, data.yieldAccumulator, data.borrowParams, data.grid);
            collateral_ += data.loans[i].collateral;

            // floored per loan only, as on the single-loan path: a borrow moves no reserve, so N single borrows
            // reach the same book and a floor on the batch total would bind the batch alone
            _validateBatchLoanCost(data, i, swapInfo);

            // slippage checks against the per-loan fee, but the charged fee is on the total; per-loan fees round up,
            // so their sum >= the total fee — slightly stricter: a borderline `maxCollateralIn` can revert
            (data.loanFeeAsCollat,) = _calcLoanFee(
                data.borrowParams.loanParams.amountOut,
                token.protocolLoanFeePips,
                data.lendingPrice,
                data.precisionBorrowed,
                data.precisionCollat
            );
            require(
                data.loans[i].collateral + data.loanFeeAsCollat <= data.borrowParams.loanParams.maxCollateralIn,
                IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded()
            );

            _emitBatchLoan(data, loanIds_[i], data.loans[i]);
            unchecked {
                // SAFETY: i < loanCount, bounded by the array length
                ++i;
            }
        } while (i < data.loanCount);
        batch_ = _storeBatch(s, params.owner, params.isToken0, loanIds_[0], data.loans);

        (data.loanFeeAsCollat, data.protocolFee) = _calcLoanFee(
            data.totalBorrowed,
            token.protocolLoanFeePips,
            data.lendingPrice,
            data.precisionBorrowed,
            data.precisionCollat
        );
        // ORDER: before {_pullCollateral}, as on the single-loan path, so its callback sees the fee pot booked with
        // the loans it belongs to; the loans' own credits happened in {_createLoan}, and the pull moves only tokens
        if (data.protocolFee != 0) {
            State._creditProtocolFee(params.isToken0 ? s.token1 : s.token0, data.protocolFee);
            State._tagSync(State.SYNC_FEE);
        }

        _pullCollateral(
            data.collateralToken,
            collateral_,
            PullCollateralData({
                caller: msg.sender, loanFeeAsCollat: data.loanFeeAsCollat, callbackData: params.callbackData
            })
        );

        data.borrowedToken.safeTransfer(params.to, data.totalBorrowed);

        emit IUniPoolPairCore.MultiLoans(params.owner, loanIds_, data.loanFeeAsCollat);
        State.emitSync();

        if (ERC165Checker.supportsInterface(params.owner, type(IUniPoolPairLoanTransferCallback).interfaceId)) {
            IUniPoolPairLoanTransferCallback(params.owner).uniPoolPairLoansTransferCallback(loanIds_, address(0));
        }
    }

    /// @notice Books a new loan, its tick data, and its collateral custody; shared by both borrows.
    /// @param token The data of the token being borrowed.
    /// @param multiplier The interest multiplier of `token`.
    /// @param yieldAccumulator The vault yield accumulator of the collateral token.
    /// @param params The loan parameters.
    /// @param grid The pair's tick grid.
    /// @return loanId_ The ID of the newly created loan.
    /// @return loan_ The data of the newly created loan.
    function _createLoan(
        TokenStorage storage token,
        uint256 multiplier,
        uint256 yieldAccumulator,
        BorrowParams memory params,
        TickGrid grid
    ) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        loanId_ = s.nextLoanId;
        s.nextLoanId = loanId_.next();

        token.totalBorrowed += params.loanParams.amountOut;
        Utils._markDebtBooked(params.isToken0);
        token.tickBitmap.set(Utils._calcBitmapIndex(params.loanParams.liquidationTick));
        if (params.loanParams.liquidationTick < token.lowestTick) {
            token.lowestTick = params.loanParams.liquidationTick;
        }

        uint232 tickVersion = token.tickVersion[params.loanParams.liquidationTick];
        TickId tickId = Ticks._calcTickId(params.loanParams.liquidationTick, tickVersion);
        TickData storage tickData = token.tick[tickId];
        // since the collateral calculation rounds up, we have at least 1 wei of collateral
        uint128 collateral = _loanCollateral(params, multiplier, yieldAccumulator, grid);
        // SAFETY: subtraction cannot underflow because tickData.collateral <= type(uint128).max
        require(
            collateral <= type(uint128).max.rawSub(tickData.collateral),
            IUniPoolPairCore.UniPoolPairCollateralOverflow()
        );
        tickData.loans++;
        tickData.amount += params.loanParams.amountOut;
        // addition cannot overflow, checked above
        tickData.collateral += collateral;
        TokenStorage storage collateralSide = params.isToken0 ? s.token1 : s.token0;
        // PURE CUSTODY, always: the borrow path never converts an asset amount into supply shares. Opting into the
        // shared lend budget is {UniPoolPairLend.lendCollateral}, a separate call — so the asset→share rounding has
        // exactly ONE site in the pair instead of two that have to agree. `collateralBalance` mirrors
        // Σ TickData.collateral and the tokens pulled in {_pullCollateral}, so the burn gate excludes it
        collateralSide.collateralBalance += collateral;
        // BOUND: liquidating this loan_ folds the seized collateral into `collateralSide.pricingReserve` — a loan_
        // pushing the folded balances past the curve's scale would overflow the fold add or park every later walk on
        // a scale inflow cannot heal, so reject the borrow instead ({UniPoolPairUtils._collateralFoldWithinDomain});
        // the balance RATIO after the fold is left to the walk's plan-first park
        require(
            Utils._collateralFoldWithinDomain(s, s.priceScale), IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );
        loan_ = LoanInfo({
            isToken0: params.isToken0,
            tick: params.loanParams.liquidationTick,
            tickVersion: uint256(tickVersion).toUint56(),
            isLent: false,
            owner: params.owner,
            collateralWedge: 0,
            amount: params.loanParams.amountOut,
            collateral: collateral,
            collateralShares: 0,
            scaledDebt: 0
        });

        loan_.scaledDebt = SupplyIndex._scaledDebt(params.loanParams.amountOut, multiplier).toUint128();
        require(
            params.loanParams.amountOut >= (params.isToken0 ? s.minTokenAmount0 : s.minTokenAmount1),
            IUniPoolPairCore.UniPoolPairBorrowBelowMinimum()
        );
        // ORDER: after the principal floor, so an undersized borrow keeps reporting its own error
        require(collateral >= MIN_COLLATERAL_RAW_UNITS, IUniPoolPairCore.UniPoolPairCollateralBelowMinimum());
        require(loan_.scaledDebt >= MIN_SCALED_DEBT, IUniPoolPairCore.UniPoolPairInvalidAmount());

        token.scaledBorrow += loan_.scaledDebt;
        tickData.scaledDebt += loan_.scaledDebt;
        // the borrowed side's debt aggregates changed — tag its DebtSync group for the group-sync heartbeat
        State._tagDebtSync(params.isToken0);
        State._emitTickDataUpdated(tickData, tickId, loan_.isToken0);
    }

    /// @notice Stores a multi-loan borrow's loans as one batch record, keyed by its first loan id.
    /// @param s The pair's main storage.
    /// @param owner The loans' owner.
    /// @param isToken0 Whether the loans borrowed token0.
    /// @param firstId The batch's first loan id, its key.
    /// @param loans The batch's loans, in id order.
    /// @return batch_ The batch's detail.
    function _storeBatch(
        IUniPoolPairCore.Storage storage s,
        address owner,
        bool isToken0,
        LoanId firstId,
        LoanInfo[] memory loans
    ) private returns (bytes memory batch_) {
        batch_ = LoanBatch._new(LoanId.unwrap(firstId), owner, isToken0, loans.length);
        for (uint256 i; i < loans.length; ++i) {
            LoanBatch._set(batch_, i, loans[i]);
        }
        s.loanBatch[LoanId.unwrap(firstId)] = keccak256(batch_);
    }

    /// @notice {_calcCollateralAmount} at the pair's penalty and precisions, in its own frame (legacy codegen).
    /// @param params The loan parameters.
    /// @param multiplier The interest multiplier of the borrowed token.
    /// @param yieldAccumulator The vault yield accumulator of the collateral token.
    /// @param grid The pair's tick grid.
    /// @return collateral_ The raw collateral the loan requires.
    function _loanCollateral(BorrowParams memory params, uint256 multiplier, uint256 yieldAccumulator, TickGrid grid)
        private
        view
        returns (uint128 collateral_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        collateral_ = _calcCollateralAmount(
            params.loanParams.amountOut,
            params.loanParams.liquidationTick,
            multiplier,
            yieldAccumulator,
            s.liquidationPenaltyBps,
            params.isToken0 ? s.precision0 : s.precision1,
            params.isToken0 ? s.precision1 : s.precision0,
            grid
        );
    }

    /// @notice Pulls the user-supplied collateral and the loan fee into the pair (exact-delta checked).
    /// @param token The collateral token to pull into the pair.
    /// @param collateral The collateral to pull: the loan(s)' whole collateral, or a move's top-up.
    /// @param decoded The caller, loan fee, and forwarded callback data.
    function _pullCollateral(IERC20 token, uint256 collateral, PullCollateralData memory decoded) internal {
        // `collateralBalance` was already credited by `collateral` ({_createLoan}, or the move's escrow booking):
        // only tokens move here
        uint256 amount = collateral;

        uint256 balanceBefore = token.balanceOf(address(this));
        // every caller already holds the pair's nonReentrant guard, but {UniPoolPair.flashLoan} deliberately
        // carries none, so the callback CAN re-enter the pair — and it re-enters a ledgers-ahead-of-tokens
        // window: the debt, the collateral escrow and the fee pot are already credited while
        // the tokens arrive only below, so views read mid-callback over-state the pair's physical backing —
        // integrations must not rely on them during the callback, as for {UniPoolPair.swap} and {UniPoolPair.repay}
        if (ERC165Checker.supportsInterface(decoded.caller, type(IUniPoolPairBorrowCallback).interfaceId)) {
            IUniPoolPairBorrowCallback(decoded.caller)
                .uniPoolPairBorrowCallback(
                    token, amount, address(this), decoded.loanFeeAsCollat, address(this), decoded.callbackData
                );
        } else {
            uint256 pulled = amount + decoded.loanFeeAsCollat;
            if (pulled > 0) token.safeTransferFrom(decoded.caller, address(this), pulled);
        }
        require(
            Utils._receivedExactly(token, balanceBefore, amount + decoded.loanFeeAsCollat),
            IUniPoolPairCore.UniPoolPairInsufficientLoanFee()
        );
    }

    /// @notice The half of {UniPoolPairBorrowSingle._validateBorrow} a batch's loans share: no loan moves its reads.
    /// @param params The loan parameters (owner, recipient, side).
    /// @param token The borrowed side.
    /// @param multiplier The borrowed side's interest multiplier.
    /// @param yieldAccumulator The borrowed side's yield accumulator.
    /// @param liveSpot The live marginal spot of the committed reserves, rounded toward the higher loan price.
    /// @param grid The pair's tick grid.
    /// @return lendingPrice_ The protocol-favouring lending price (WAD, collateral per borrowed, normalized).
    /// @return tickFloor_ The tick a liquidation tick must exceed: the strict current tick plus `tickBuffer`.
    /// @return sideCap_ The side's two-bucket borrow capacity.
    /// @return posFront_ The side's outstanding collective advance.
    function _borrowGate(
        BorrowParams memory params,
        TokenStorage storage token,
        uint256 multiplier,
        uint256 yieldAccumulator,
        uint256 liveSpot,
        TickGrid grid
    ) internal view returns (uint256 lendingPrice_, int24 tickFloor_, uint256 sideCap_, uint256 posFront_) {
        require(params.owner != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        require(params.to != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // maximize the loan's own price (favorBorrower = false) and round the price→tick conversion up, so no loan
        // can be created inside the spread with too little collateral and be almost immediately underwater. The
        // caller's ONE live-spot solve serves this lending price AND the availability gate
        lendingPrice_ = PriceEma._lendingPriceCore(liveSpot, s.priceBuy, s.priceSell, params.isToken0, false);
        tickFloor_ = Ticks._calcTickAtPrice(lendingPrice_, multiplier, yieldAccumulator, true, grid) + s.tickBuffer;
        sideCap_ = Availability._sideCap(token, false);
        posFront_ = Availability._posFront(token);
    }

    /// @notice Emits a batch loan's {IUniPoolPairCore.Loan}, its fee left to {IUniPoolPairCore.MultiLoans}, own frame.
    /// @param data The batch's data: its side, owner, recipient, multiplier and the loan's amount.
    /// @param loanId The loan's ID.
    /// @param loan The loan's booked data.
    function _emitBatchLoan(BorrowMultipleData memory data, LoanId loanId, LoanInfo memory loan) private {
        emit IUniPoolPairCore.Loan(
            data.borrowParams.owner,
            data.borrowParams.to,
            loanId,
            LoanData({
                isToken0: data.borrowParams.isToken0,
                tickId: Ticks._calcTickId(loan.tick, loan.tickVersion),
                amount: data.borrowParams.loanParams.amountOut,
                collateral: loan.collateral,
                isLent: loan.isLent,
                collateralShares: loan.collateralShares,
                loanFeeAsCollat: 0,
                entryMultiplier: data.multiplier,
                scaledDebt: loan.scaledDebt
            })
        );
    }

    /// @notice Builds the batch's capacity query once ({UniPoolPairAvailability.getBorrowBatchContext}), own frame.
    /// @param data The batch's data: its side, state, solve and grid in; its capacity query and model out.
    function _batchCapacity(BorrowMultipleData memory data) private view {
        (data.capacity, data.capacityModel) = Availability.getBorrowBatchContext(
            data.borrowParams.isToken0, data.state, data.liveSpot, data.solvedD, data.grid
        );
    }

    /// @notice The half of {UniPoolPairBorrowSingle._validateBorrow} each loan of a batch runs on its own.
    /// @param data The batch's data: its gate, its capacity query, and the loan's parameters.
    /// @param token The borrowed side.
    function _validateBatchLoan(BorrowMultipleData memory data, TokenStorage storage token) private view {
        BorrowParams memory params = data.borrowParams;
        uint256 totalAvailable = data.sideCap.saturatingSub(uint256(token.totalBorrowed) + data.posFront);
        require(params.loanParams.liquidationTick > data.tickFloor, IUniPoolPairCore.UniPoolPairInvalidTick());
        require(params.loanParams.amountOut <= totalAvailable, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow());
        uint256 availableOnTick;
        uint256 availableInTickRange;
        if (data.loanCount == 1) {
            (availableOnTick, availableInTickRange) = Availability.getAvailableBorrow(
                params.loanParams.amountOut,
                params.loanParams.liquidationTick,
                params.isToken0,
                data.state,
                data.liveSpot,
                data.solvedD,
                data.grid
            );
        } else {
            (availableOnTick, availableInTickRange) = Availability._borrowCapsAt(
                data.capacityModel, token, data.capacity, params.loanParams.liquidationTick, params.loanParams.amountOut
            );
        }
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

    /// @notice {_validateBorrowCost} for a batch's loan; past the first, the quote prices on the first one's basis.
    /// @param data The batch's data: its solve, the loan's amount and the first loan's floor state.
    /// @param i The loan's index in the batch.
    /// @param swapInfo The loan's swap state: the first loan's own read, its free reserves re-read for a later loan.
    function _validateBatchLoanCost(BorrowMultipleData memory data, uint256 i, Swap.SwapInfo memory swapInfo)
        private
        view
    {
        uint128 amountOut = data.borrowParams.loanParams.amountOut;
        uint128 collateral = data.loans[i].collateral;
        // a lone loan keeps the single-loan quote: no later loan would price on the basis it hands back
        if (data.loanCount == 1) {
            _validateBorrowCost(swapInfo, amountOut, collateral, data.solvedD);
            return;
        }
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = swapInfo.isToken0Out ? s.token0 : s.token1;
        require(token.pricingReserve > amountOut, IUniPoolPairCore.UniPoolPairInvalidAmount());
        uint128 swapCost;
        if (i == 0) {
            data.floor = new BatchFloor[](1);
            data.floor[0].swapInfo = swapInfo;
            (swapCost, data.floor[0].basis) = Fees.getAmountInAndBasisAtSolvedD(
                swapInfo.curve, swapInfo.isToken0Out, amountOut, swapInfo.fees, data.solvedD
            );
        } else {
            // the basis is a function of the curve, the band and the solve, none of which a loan moves
            swapCost = Fees.getAmountInOnBasis(
                swapInfo.curve, data.floor[0].basis, swapInfo.isToken0Out, amountOut, swapInfo.fees
            );
        }
        require(collateral >= swapCost, IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap());
    }

    /// @notice Ensures borrowing is never cheaper than swapping, up to `getAmountIn`'s rounding dust: the collateral
    /// must cover the equivalent swap cost.
    /// @param swapInfo The swap state the loan stands in for, resolved before the loan booked its principal.
    /// @param totalUserBorrowed The total amount of tokens being borrowed.
    /// @param totalUserCollateral The total collateral being provided.
    /// @param solvedD The invariant `D` freshly solved from the committed reserves
    /// ({UniPoolPairPriceEma.spotWadAndD}).
    function _validateBorrowCost(
        Swap.SwapInfo memory swapInfo,
        uint128 totalUserBorrowed,
        uint128 totalUserCollateral,
        uint256 solvedD
    ) internal view {
        _coversBorrowCost(swapInfo, totalUserBorrowed, totalUserCollateral, solvedD, true);
    }

    /// @notice Whether the collateral covers the equivalent swap cost, the floor {_validateBorrowCost} enforces.
    /// @param swapInfo The swap state the loan stands in for, resolved before the loan booked its principal.
    /// @param totalUserBorrowed The total amount of tokens being borrowed.
    /// @param totalUserCollateral The total collateral being provided.
    /// @param solvedD The invariant `D` freshly solved from the committed reserves.
    /// @param strict Whether a refusal reverts with its error instead of returning false.
    /// @return covered_ Whether the floor admits the borrow.
    function _coversBorrowCost(
        Swap.SwapInfo memory swapInfo,
        uint128 totalUserBorrowed,
        uint128 totalUserCollateral,
        uint256 solvedD,
        bool strict
    ) internal view returns (bool covered_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = swapInfo.isToken0Out ? s.token0 : s.token1;

        if (token.pricingReserve <= totalUserBorrowed) {
            require(!strict, IUniPoolPairCore.UniPoolPairInvalidAmount());
            return false;
        }

        // the swap info reads the same committed reserves `solvedD` was solved from, so the quote probing them
        // itself would only repeat that solve
        uint128 swapCost;
        if (strict) {
            swapCost = Fees.getAmountInAtSolvedD(
                swapInfo.curve, swapInfo.isToken0Out, totalUserBorrowed, swapInfo.fees, solvedD
            );
        } else {
            // a quote that cannot price refuses: the static call keeps its revert from the caller
            (bool priced, bytes memory quote) = address(Fees)
                .staticcall(
                    abi.encodeWithSelector(
                        Fees.getAmountInAtSolvedD.selector,
                        swapInfo.curve,
                        swapInfo.isToken0Out,
                        totalUserBorrowed,
                        swapInfo.fees,
                        solvedD
                    )
                );
            if (!priced) return false;
            swapCost = abi.decode(quote, (uint128));
        }
        covered_ = totalUserCollateral >= swapCost;
        require(covered_ || !strict, IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap());
    }

    /// @notice Rounds up; at least 1 wei (the ceiling of a positive quantity).
    /// @param amountOut The raw amount of tokens being borrowed.
    /// @param tick The tick corresponding to the liquidation price.
    /// @param interestMultiplier The interest multiplier for the borrowed asset.
    /// @param yieldAccumulator The vault yield accumulator for the collateral asset.
    /// @param liquidationPenaltyBps The value of the liquidation penalty in basis points.
    /// @param precisionBorrowed The borrowed token's raw→18-dec-value multiplier.
    /// @param precisionCollateral The collateral token's raw→18-dec-value multiplier.
    /// @param grid The pair's tick grid.
    /// @return collateral_ The raw amount of the other token that needs to be provided as collateral.
    function _calcCollateralAmount(
        uint128 amountOut,
        int24 tick,
        uint256 interestMultiplier,
        uint256 yieldAccumulator,
        uint256 liquidationPenaltyBps,
        uint256 precisionBorrowed,
        uint256 precisionCollateral,
        TickGrid grid
    ) internal pure returns (uint128 collateral_) {
        // price rounded up to favor the protocol; the normalized price meets the raw amount through the precision
        // bridge (`value = raw·precision`) inside ONE ceiling so the bridge never rounds twice
        // no overflow: (BPS + penalty) < 2^15, amountOut < 2^128, precision <= 1e18 < 2^60
        uint256 price = Ticks._calcPriceAtTick(tick, interestMultiplier, yieldAccumulator, true, grid);
        collateral_ = ((BPS + liquidationPenaltyBps) * amountOut * precisionBorrowed)
            .fullMulDivUp(price, BPS * TickMath.PRICE_DIVISOR * precisionCollateral).toUint128();
    }

    /// @notice The borrower pays the fee rounded up, a nonzero rate at least 1 wei; the protocol books it rounded down.
    /// @param amountOut The raw amount of borrowed tokens.
    /// @param protocolLoanFeePips The loan fee in pips.
    /// @param lendingPrice The lending price the loan was validated at (WAD, collateral per borrowed, normalized).
    /// @param precisionBorrowed The borrowed token's raw→18-dec-value multiplier.
    /// @param precisionCollateral The collateral token's raw→18-dec-value multiplier.
    /// @return loanFeeAsCollat_ The raw amount of collateral tokens to be paid as fee.
    /// @return protocolFee_ The raw collateral the protocol books: `loanFeeAsCollat_`, or one less when inexact.
    function _calcLoanFee(
        uint128 amountOut,
        uint24 protocolLoanFeePips,
        uint256 lendingPrice,
        uint256 precisionBorrowed,
        uint256 precisionCollateral
    ) internal pure returns (uint128 loanFeeAsCollat_, uint128 protocolFee_) {
        // feeAsCollat = (amountOut · protocolLoanFeePips / PIPS) · lendingPrice / WAD, bridged
        // raw→value→raw inside one division; priced on the band-protected lending price, never on an intra-tx
        // steerable reserve ratio
        // no overflow: amountOut < 2^128, fee pips < 2^24, precision <= 1e18 < 2^60
        uint256 scaledFee = uint256(amountOut) * protocolLoanFeePips * precisionBorrowed;
        uint256 divisor = PIPS * TickMath.PRICE_DIVISOR * precisionCollateral;
        // round DOWN for the protocol, UP for the borrower: neither keeps the sub-unit rest, which stays in the
        // pair, ownerless
        uint256 protocolFee = scaledFee.fullMulDiv(lendingPrice, divisor);
        protocolFee_ = protocolFee.toUint128();
        loanFeeAsCollat_ = (mulmod(scaledFee, lendingPrice, divisor) == 0 ? protocolFee : protocolFee + 1).toUint128();
    }
}
