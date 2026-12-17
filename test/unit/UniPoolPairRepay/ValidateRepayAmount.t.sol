// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { LoanId, LoanInfo, RepayParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../../src/libraries/UniPoolPairRepay.sol";

contract ValidateRepayAmountHarness {
    function validate(uint128 loanAmount, uint128 amount) external view {
        LoanInfo memory loan;
        loan.owner = msg.sender;
        loan.amount = loanAmount;
        Repay._validateRepay(
            loan,
            RepayParams({
                loanId: LoanId.wrap(1),
                amount: amount,
                to: address(0),
                deadline: uint40(block.timestamp),
                requireCash: false,
                callbackData: ""
            }),
            msg.sender
        );
    }
}

contract ValidateRepayAmountTest is Test {
    uint128 internal constant LOAN = 100e18;

    ValidateRepayAmountHarness internal harness;

    function setUp() public {
        harness = new ValidateRepayAmountHarness();
    }

    function test_validateRepay_zeroAmountRevertsInvalidAmount() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        harness.validate(LOAN, 0);
    }

    function test_validateRepay_onePastTheLoanRevertsInvalidAmount() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        harness.validate(LOAN, LOAN + 1);
    }

    function test_validateRepay_acceptsOneWeiAndTheWholeLoan() public view {
        harness.validate(LOAN, 1);
        harness.validate(LOAN, LOAN);
    }
}
