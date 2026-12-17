// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, Delegation, LoanId, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairRepayAmountBoundsTest is UniPoolPairFillFixture {
    uint256 internal constant SIGNER_PK = 0xA11CE;
    uint128 internal constant LOAN = 100e18;

    address internal signer;
    address internal executor = address(0x5EED);

    function setUp() public override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);
        _fundRepayer(borrower);
        _fundRepayer(executor);
    }

    function test_repay_zeroAmountRevertsInvalidAmount() public {
        (LoanId loanId,) = _openToken1Loan(borrower, LOAN, 4);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.repay(_params(loanId, 0));

        vm.prank(borrower);
        (bool repaid, uint256 remaining) = pair.repay(_params(loanId, 1e18));
        assertTrue(repaid, "a positive slice is accepted");
        assertEq(remaining, LOAN - 1e18, "the slice left the loan");
    }

    function test_repay_onePastTheLoanRevertsInvalidAmountAndTheLoanAmountClosesIt() public {
        (LoanId loanId, uint128 collateral) = _openToken1Loan(borrower, LOAN, 4);
        uint256 collateralBefore = token0.balanceOf(borrower);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.repay(_params(loanId, LOAN + 1));

        vm.prank(borrower);
        (bool repaid, uint256 remaining) = pair.repay(_params(loanId, LOAN));
        assertTrue(repaid, "the whole loan amount is accepted");
        assertEq(remaining, 0, "nothing is left to repay");
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "the loan is closed");
        assertEq(token0.balanceOf(borrower) - collateralBefore, collateral, "the collateral came back");
    }

    function test_executeFor_repay_onePastTheLoanRevertsInvalidAmountAndTheLoanAmountClosesIt() public {
        (LoanId loanId,) = _openToken1Loan(signer, LOAN, 4);
        Delegation memory past = _delegation(loanId, LOAN + 1);
        bytes memory pastSignature = _sign(past);
        Delegation memory whole = _delegation(loanId, LOAN);
        bytes memory wholeSignature = _sign(whole);

        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.executeFor(signer, past, pastSignature);

        vm.prank(executor);
        pair.executeFor(signer, whole, wholeSignature);
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "the loan is closed");
    }

    function _fundRepayer(address who) internal {
        token1.mint(who, 1000e18);
        vm.prank(who);
        token1.approve(address(pair), type(uint256).max);
    }

    function _params(LoanId loanId, uint128 amount) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
    }

    function _delegation(LoanId loanId, uint128 amount) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(_params(loanId, amount)) });
        delegation_ = Delegation({
            actions: actions,
            executor: executor,
            nonce: 1,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(SIGNER_PK, IUniPoolPair(address(pair)).hashDelegation(signer, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }
}
