// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLentExitDeadBandFixture } from "./UniPoolPairLentExitDeadBand.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRepayRequireCashTest is UniPoolPairLentExitDeadBandFixture {
    function _repay(LoanInfo memory loan, uint128 amount, bool requireCash)
        internal
        returns (bool reverted, bytes4 sel)
    {
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(borrower, Repay._calcAmountToRepay(loan.scaledDebt, m0) + 100e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        RepayParams memory lbRepay1 = RepayParams({
            loanId: loans[0],
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: requireCash,
            callbackData: ""
        });
        try pair.repay(lbRepay1, LoanBook.batchOf(address(pair), lbRepay1.loanId)) returns (
            bool, uint256, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
        } catch (bytes memory err) {
            reverted = true;
            if (err.length >= 4) sel = bytes4(err);
        }
        vm.stopPrank();
    }

    function _unlendCollateral() internal returns (bool reverted, bytes4 sel) {
        vm.prank(borrower);
        try pair.unlendCollateral(loans[0], LoanBook.batchOf(address(pair), loans[0])) returns (bytes memory lbBatch2) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
        } catch (bytes memory err) {
            reverted = true;
            if (err.length >= 4) sel = bytes4(err);
        }
    }

    function _assertLoanUntouched(LoanInfo memory loan, uint256 balBefore) internal view {
        LoanInfo memory live = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertEq(live.owner, borrower, "the loan is untouched");
        assertEq(live.amount, loan.amount, "the debt is untouched");
        assertEq(live.collateralShares, loan.collateralShares, "the collateral shares are untouched");
        assertEq(token1.balanceOf(borrower), balBefore, "no cash left the pair");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, 0, "nothing re-homed");
        assertEq(posShares, 0, "no shares moved");
    }

    function test_repay_requireCash_shortfallBeyondTheEnvelope_revertsInsufficientLiquidity() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * 4) / 5);
        uint256 balBefore = token1.balanceOf(borrower);

        (bool reverted, bytes4 sel) = _repay(loan, loan.amount, true);

        assertTrue(reverted, "cash required beyond the envelope refuses instead of re-homing");
        assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "the front admission refuses");
        _assertLoanUntouched(loan, balBefore);
    }

    function test_repay_requireCash_pastTheCapWithCashPresent_revertsLentCapacityExceeded() public {
        (LoanInfo memory loan,) = _agedLentCollateralLoan();
        _forcePastCap(false);
        Ledger memory l1 = pair.ledger1();
        assertGt(
            uint256(l1.totalBorrowed) + l1.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(false),
            "setup: the collateral side is past its two-bucket cap"
        );
        token1.mint(address(pair), uint256(loan.collateral) * 4);
        uint256 balBefore = token1.balanceOf(borrower);

        (bool reverted, bytes4 sel) = _repay(loan, loan.amount, true);

        assertTrue(reverted, "cash required past the cap refuses instead of re-homing");
        assertEq(sel, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "the capacity gate refuses");
        _assertLoanUntouched(loan, balBefore);
    }

    function test_repay_requireCash_withinTheEnvelope_paysTheSameCashAsTheDefault() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, growth);
        uint256 balBefore = token1.balanceOf(borrower);
        uint256 snap = vm.snapshotState();

        (bool revertedDefault,) = _repay(loan, loan.amount, false);
        uint256 cashDefault = token1.balanceOf(borrower) - balBefore;
        Ledger memory ledgerDefault = pair.ledger1();
        vm.revertToState(snap);

        (bool revertedRequired,) = _repay(loan, loan.amount, true);
        uint256 cashRequired = token1.balanceOf(borrower) - balBefore;

        assertFalse(revertedDefault, "the default route pays cash within the envelope");
        assertFalse(revertedRequired, "so does the cash-required route");
        assertGt(cashRequired, 0, "the grown value is paid");
        assertEq(cashRequired, cashDefault, "the flag changes nothing where cash was the route anyway");
        assertEq(keccak256(abi.encode(pair.ledger1())), keccak256(abi.encode(ledgerDefault)), "same ledger");
        (uint128 posRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, 0, "nothing re-homed");
    }

    function test_repay_requireCash_partialSliceWithinTheEnvelope_paysCash() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, growth);
        uint256 balBefore = token1.balanceOf(borrower);

        (bool reverted,) = _repay(loan, loan.amount / 2, true);

        assertFalse(reverted, "a fundable partial slice pays cash");
        assertGt(token1.balanceOf(borrower) - balBefore, 0, "the slice's grown value is paid");
        LoanInfo memory survivor = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertEq(survivor.amount, loan.amount - loan.amount / 2, "half the principal stays open");
        (uint128 posRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, 0, "nothing re-homed");
    }

    function test_repay_requireCash_nonLentLoan_isInert() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, false);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertFalse(loan.isLent, "setup: pure custody");
        uint256 balBefore = token1.balanceOf(borrower);

        (bool reverted,) = _repay(loan, loan.amount, true);

        assertFalse(reverted, "cash is the only route a non-lent loan ever had");
        assertEq(token1.balanceOf(borrower) - balBefore, loan.collateral, "the raw collateral is returned");
        assertEq(IUniPoolPair(address(pair)).getLoan(loans[0]).owner, address(0), "the loan closed");
    }

    function testFuzz_repay_requireCash_refusesExactlyWhereUnlendCollateralDoes(uint16 envSeed) public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * uint256(envSeed)) / type(uint16).max);
        uint256 snap = vm.snapshotState();

        (bool unlendReverted, bytes4 unlendSel) = _unlendCollateral();
        vm.revertToState(snap);

        (bool repayReverted, bytes4 repaySel) = _repay(loan, loan.amount, true);

        assertEq(repayReverted, unlendReverted, "a cash-required full close is gated exactly like unlendCollateral");
        assertEq(repaySel, unlendSel, "and refuses with the same error");
    }

    function _seasonedAgedLentCollateralLoan() internal returns (LoanInfo memory loan, uint256 growth) {
        _openRegime();
        LoanId seasonId = this.extBorrowT1(25e18 + 7, 12);
        t1Loans.push(seasonId);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayAllT1();
        assertGt(pair.ledger1().supplyIndex, RAY, "setup: the collateral index grew before the opt-in");
        _tryBorrowToken0(50e18 + 7, 8, true);
        loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertGt(
            loan.collateral - loan.collateralWedge,
            SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex),
            "setup: the opt-in booked the shares' price above their image"
        );
        _ladderT1Toward((IUniPoolPair(address(pair)).getSideCap(false) * 70) / 100);
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        growth = SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex) + loan.collateralWedge
            - loan.collateral;
        assertGt(growth, 0, "setup: the lent collateral accrued yield");
    }

    function testFuzz_repay_requireCash_seasonedOptIn_refusesExactlyWhereUnlendCollateralDoes(uint16 envSeed) public {
        (LoanInfo memory loan, uint256 growth) = _seasonedAgedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * uint256(envSeed)) / type(uint16).max);
        uint256 snap = vm.snapshotState();

        (bool unlendReverted, bytes4 unlendSel) = _unlendCollateral();
        vm.revertToState(snap);

        (bool repayReverted, bytes4 repaySel) = _repay(loan, loan.amount, true);

        assertEq(repayReverted, unlendReverted, "a cash-required full close is gated exactly like unlendCollateral");
        assertEq(repaySel, unlendSel, "and refuses with the same error");
    }
}
