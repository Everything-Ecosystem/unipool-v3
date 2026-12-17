// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { Delegation, LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayDoorFixture } from "./UniPoolPairRepayDoorFixture.t.sol";

using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPair;

contract UniPoolPairRepayDeadlineTest is UniPoolPairRepayDoorFixture {
    function test_repay_token0DebtOneSecondPastItsDeadline_revertsDeadline() public {
        _assertExpiredRepayReverts(true, false);
    }

    function test_repay_token1DebtOneSecondPastItsDeadline_revertsDeadline() public {
        _assertExpiredRepayReverts(false, false);
    }

    function test_repay_partialOneSecondPastItsDeadline_revertsDeadline() public {
        _assertExpiredRepayReverts(true, true);
    }

    function test_repay_token0DebtAtItsDeadline_closesTheLoan() public {
        _assertRepayAtDeadlineCloses(true);
    }

    function test_repay_token1DebtAtItsDeadline_closesTheLoan() public {
        _assertRepayAtDeadlineCloses(false);
    }

    function test_executeFor_repay_liveDelegationCarryingAnExpiredRepay_revertsDeadline() public {
        LoanId loanId = _openLoan(signer, true, 4);
        LoanInfo memory opened = _views().getLoan(loanId);
        (Delegation memory delegation, bytes memory signature) =
            _signedRepay(_repayParams(loanId, opened.amount, vm.getBlockTimestamp()), 3);
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDeadline.selector);
        pair.executeFor(signer, delegation, signature);
    }

    function test_executeFor_repay_liveDelegationCarryingARepayAtItsDeadline_closesTheLoan() public {
        LoanId loanId = _openLoan(signer, true, 4);
        LoanInfo memory opened = _views().getLoan(loanId);
        vm.warp(vm.getBlockTimestamp() + 1);
        (Delegation memory delegation, bytes memory signature) =
            _signedRepay(_repayParams(loanId, opened.amount, vm.getBlockTimestamp()), 3);
        uint256 signerCollateralBefore = token1.balanceOf(signer);

        vm.prank(keeper);
        pair.executeFor(signer, delegation, signature);

        assertFalse(_views().getIsLoanActive(loanId), "the loan is closed");
        assertEq(token1.balanceOf(signer) - signerCollateralBefore, opened.collateral, "the collateral is released");
        assertEq(_views().getNonceBitmap(signer, 0), 1 << 3, "the delegation's nonce is consumed");
    }

    function _assertExpiredRepayReverts(bool debtIsToken0, bool isPartial) internal {
        LoanId loanId = _openLoan(signer, debtIsToken0, 4);
        LoanInfo memory opened = _views().getLoan(loanId);
        RepayParams memory params =
            _repayParams(loanId, isPartial ? opened.amount / 2 : opened.amount, vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDeadline.selector);
        pair.repay(params);
    }

    function _assertRepayAtDeadlineCloses(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(signer, debtIsToken0, 4);
        LoanInfo memory opened = _views().getLoan(loanId);
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 collateralBefore = (debtIsToken0 ? token1 : token0).balanceOf(signer);

        vm.prank(signer);
        (bool success, uint256 remaining) = pair.repay(_repayParams(loanId, opened.amount, vm.getBlockTimestamp()));

        assertTrue(success, "a repay at its deadline lands");
        assertEq(remaining, 0, "and closes the loan");
        assertFalse(_views().getIsLoanActive(loanId), "the record is closed");
        assertEq(
            (debtIsToken0 ? token1 : token0).balanceOf(signer) - collateralBefore,
            opened.collateral,
            "the collateral is released"
        );
    }
}
