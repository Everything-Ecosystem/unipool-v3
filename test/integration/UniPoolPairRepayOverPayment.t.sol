// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayDoorFixture } from "./UniPoolPairRepayDoorFixture.t.sol";

using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPair;

contract UniPoolPairRepayOverPaymentTest is UniPoolPairRepayDoorFixture, IUniPoolPairRepayCallback {
    uint256 internal callbackSurplus;
    uint256 internal callbackCalls;

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ =
            interfaceId == type(IUniPoolPairRepayCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address, bytes calldata) external {
        ++callbackCalls;
        token.transfer(msg.sender, amount + callbackSurplus);
    }

    function test_repay_token0DebtCallbackPayingOneWeiOverRevertsInsufficientPayment() public {
        _assertOverPaymentRefused(true, false, 1);
    }

    function test_repay_token1DebtCallbackPayingOneWeiOverRevertsInsufficientPayment() public {
        _assertOverPaymentRefused(false, false, 1);
    }

    function test_repay_partialCallbackPayingOneWeiOverRevertsInsufficientPayment() public {
        _assertOverPaymentRefused(true, true, 1);
    }

    function test_repay_callbackPayingTheAmountTwiceRevertsInsufficientPayment() public {
        _assertOverPaymentRefused(false, false, LOAN);
    }

    function _assertOverPaymentRefused(bool debtIsToken0, bool isPartial, uint256 surplus) internal {
        LoanId loanId = _openLoan(address(this), debtIsToken0, 4);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        LoanInfo memory opened = _views().getLoan(loanId);
        RepayParams memory params =
            _repayParams(loanId, isPartial ? opened.amount / 2 : opened.amount, vm.getBlockTimestamp() + 1);
        IERC20 debt = debtIsToken0 ? IERC20(address(token0)) : IERC20(address(token1));
        uint256 pairDebtBefore = debt.balanceOf(address(pair));
        uint256 payerDebtBefore = debt.balanceOf(address(this));

        callbackSurplus = surplus;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.repay(params);

        callbackSurplus = 0;
        callbackCalls = 0;
        (bool success, uint256 remaining) = pair.repay(params);
        uint256 paid = payerDebtBefore - debt.balanceOf(address(this));

        assertTrue(success, "the exact payment repays");
        assertEq(callbackCalls, 1, "through the callback");
        if (isPartial) {
            assertEq(remaining, _views().getLoan(loanId).amount, "the survivor is what remains");
            assertLt(remaining, opened.amount, "the slice is repaid");
        } else {
            assertEq(remaining, 0, "the loan is closed");
        }
        assertEq(debt.balanceOf(address(pair)) - pairDebtBefore, paid, "the pair received exactly what was paid");
        assertGt(paid, params.amount, "the payment carried interest");
    }
}
