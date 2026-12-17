// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowMultipleParams, BorrowParams, LoanData, LoanId, LoanInfo, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLoanEventFieldsTest is UniPoolPairFillFixture {
    uint128 internal constant LOAN = 1000e18;

    address internal loanOwner = address(0x0A11);
    address internal recipient = address(0xCAFE);

    function setUp() public override {
        super.setUp();
        token0.mint(borrower, 50_000_000e18);
        token1.mint(borrower, 50_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_token1LoanEmitsTheOwnerTheRecipientAndTheChargedFee() public {
        _assertSingleLoanEvent(false);
    }

    function test_borrow_token0LoanEmitsTheOwnerTheRecipientAndTheChargedFee() public {
        _assertSingleLoanEvent(true);
    }

    function test_borrowMultiple_token1LoansEmitTheOwnerTheRecipientAndTheChargedTotalFee() public {
        _assertBatchLoanEvents(false);
    }

    function test_borrowMultiple_token0LoansEmitTheOwnerTheRecipientAndTheChargedTotalFee() public {
        _assertBatchLoanEvents(true);
    }

    function _assertSingleLoanEvent(bool isToken0) internal {
        BorrowParams memory params = _single(isToken0);
        uint256 snap = vm.snapshotState();
        uint256 potBefore = _collateralPot(isToken0);
        uint256 balanceBefore = _collateralBalance(isToken0);
        vm.prank(borrower);
        (LoanId loanId, uint128 collateral) = pair.borrowTracked(params);
        uint128 fee = uint128(balanceBefore - _collateralBalance(isToken0) - collateral);
        LoanData memory expected = _loanData(loanId, fee);
        vm.revertToState(snap);
        assertGt(fee, 0, "the default rate charges a fee");

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.Loan(loanOwner, recipient, loanId, expected);
        vm.prank(borrower);
        pair.borrowTracked(params);

        _assertPotBooksTheFeeRoundedDown(isToken0, potBefore, fee);
    }

    function _assertBatchLoanEvents(bool isToken0) internal {
        BorrowMultipleParams memory params = _batch(isToken0);
        uint256 snap = vm.snapshotState();
        uint256 potBefore = _collateralPot(isToken0);
        uint256 balanceBefore = _collateralBalance(isToken0);
        vm.prank(borrower);
        (LoanId[] memory loanIds, uint128 collateral) = pair.borrowTracked(params);
        uint128 fee = uint128(balanceBefore - _collateralBalance(isToken0) - collateral);
        LoanData memory first = _loanData(loanIds[0], 0);
        LoanData memory second = _loanData(loanIds[1], 0);
        vm.revertToState(snap);
        assertGt(fee, 0, "the default rate charges a fee");

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.Loan(loanOwner, recipient, loanIds[0], first);
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.Loan(loanOwner, recipient, loanIds[1], second);
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.MultiLoans(loanOwner, loanIds, fee);
        vm.prank(borrower);
        pair.borrowTracked(params);

        _assertPotBooksTheFeeRoundedDown(isToken0, potBefore, fee);
    }

    function _loanData(LoanId loanId, uint128 fee) internal view returns (LoanData memory data_) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        data_ = LoanData({
            isToken0: loan.isToken0,
            tickId: Ticks._calcTickId(loan.tick, loan.tickVersion),
            amount: loan.amount,
            collateral: loan.collateral,
            isLent: false,
            collateralShares: 0,
            loanFeeAsCollat: fee,
            entryMultiplier: loan.isToken0
                ? IUniPoolPair(address(pair)).getInterestMultiplier0()
                : IUniPoolPair(address(pair)).getInterestMultiplier1(),
            scaledDebt: loan.scaledDebt
        });
    }

    function _assertPotBooksTheFeeRoundedDown(bool isToken0, uint256 potBefore, uint128 fee) internal view {
        uint256 booked = _collateralPot(isToken0) - potBefore;
        assertLe(booked, fee, "the pot booked more than the charged fee");
        assertLe(fee - booked, 1, "the pot booked the charged fee short of more than a wei");
    }

    function _collateralBalance(bool isToken0) internal view returns (uint256 balance_) {
        balance_ = (isToken0 ? token1 : token0).balanceOf(borrower);
    }

    function _collateralPot(bool isToken0) internal view returns (uint256 pot_) {
        pot_ = isToken0 ? pair.ledger1().protocolFeesAccumulated : pair.ledger0().protocolFeesAccumulated;
    }

    function _single(bool isToken0) internal returns (BorrowParams memory params_) {
        params_ = isToken0 ? _token0BorrowParams() : _token1BorrowParams(loanOwner, LOAN, 4);
        params_.to = recipient;
    }

    function _batch(bool isToken0) internal returns (BorrowMultipleParams memory params_) {
        BorrowParams memory single = _single(isToken0);
        LoanParams[] memory loanParams = new LoanParams[](2);
        loanParams[0] = single.loanParams;
        loanParams[1] = LoanParams({
            amountOut: LOAN, liquidationTick: single.loanParams.liquidationTick + 1, maxCollateralIn: type(uint128).max
        });
        params_ = BorrowMultipleParams({
            isToken0: isToken0, loanParams: loanParams, owner: loanOwner, to: recipient, callbackData: ""
        });
    }

    function _token0BorrowParams() internal returns (BorrowParams memory params_) {
        pair.updateState();
        IUniPoolPair views = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 liquidationTick = views.calcTickAtPrice(
            (r1 * WAD) / r0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        ) + views.getTickBuffer() + 6;
        params_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: LOAN, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
            }),
            owner: loanOwner,
            to: recipient,
            callbackData: ""
        });
    }
}
