// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Test.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { Delegation, LoanId, LoanInfo, LoanRepaidData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayDoorFixture } from "./UniPoolPairRepayDoorFixture.t.sol";

using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPair;

contract UniPoolPairLoanRepaidFieldsTest is UniPoolPairRepayDoorFixture {
    struct ToggledEvt {
        bool isToken0;
        bool isLent;
        uint128 collateral;
        uint128 collateralShares;
        uint128 yieldCrystallized;
        uint128 fronted;
        uint128 lentCollatTotalAfter;
        uint128 collateralBalanceAfter;
        uint256 collateralWedge;
    }

    function test_repay_token0DebtAfterAYear_amountWithInterestIsTheCashCharged() public {
        _assertAmountWithInterestIsTheCashCharged(true, false);
    }

    function test_repay_token1DebtAfterAYear_amountWithInterestIsTheCashCharged() public {
        _assertAmountWithInterestIsTheCashCharged(false, false);
    }

    function test_repay_partialAfterAYear_amountWithInterestIsTheCashCharged() public {
        _assertAmountWithInterestIsTheCashCharged(true, true);
    }

    function test_executeFor_repay_emitsTheSignerAsOwnerTheKeeperAsCallerAndTheCashCharged() public {
        LoanId loanId = _openLoan(signer, true, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        LoanInfo memory loan = _views().getLoan(loanId);
        (Delegation memory delegation, bytes memory signature) =
            _signedRepay(_repayParams(loanId, loan.amount, vm.getBlockTimestamp() + 1), 0);
        uint256 keeperBefore = token0.balanceOf(keeper);
        uint256 signerBefore = token0.balanceOf(signer);

        vm.recordLogs();
        vm.prank(keeper);
        pair.executeFor(signer, delegation, signature);

        Vm.Log memory log = _onlyLog(vm.getRecordedLogs(), IUniPoolPairCore.LoanRepaid.selector);
        assertEq(log.topics[1], bytes32(uint256(uint160(signer))), "owner topic is the signer");
        assertEq(uint256(log.topics[2]), LoanId.unwrap(loanId), "loanId topic");
        assertEq(log.topics[3], bytes32(uint256(uint160(keeper))), "caller topic is the keeper");
        LoanRepaidData memory d = abi.decode(log.data, (LoanRepaidData));
        assertEq(d.amountWithInterest, keeperBefore - token0.balanceOf(keeper), "the cash the keeper paid");
        assertGt(d.amountWithInterest, d.amount, "interest accrued");
        assertEq(token0.balanceOf(signer), signerBefore, "the signer paid nothing");
    }

    function test_lendCollateral_token1Loan_emitsTheToken1SideAndTheToken0Escrow() public {
        LoanId other = _openLoan(stranger, false, 4);
        LoanId loanId = _openLoan(signer, false, 4);

        vm.recordLogs();
        vm.prank(signer);
        pair.lendCollateral(loanId);

        Vm.Log memory log = _onlyLog(vm.getRecordedLogs(), IUniPoolPairCore.CollateralLendToggled.selector);
        assertEq(uint256(log.topics[1]), LoanId.unwrap(loanId), "loanId topic");
        ToggledEvt memory t = abi.decode(log.data, (ToggledEvt));
        assertFalse(t.isToken0, "the loan's borrowed side is token1");
        assertTrue(t.isLent, "opted in");
        (, uint128 escrow,,, uint128 lentCollatTotal,) = _views().getSideLedger(true);
        assertEq(t.collateralBalanceAfter, escrow, "the token0 escrow after the toggle");
        assertEq(
            escrow,
            _views().getLoan(loanId).collateral + _views().getLoan(other).collateral,
            "which holds both token1 loans"
        );
        assertEq(t.lentCollatTotalAfter, lentCollatTotal, "the token0 lent occupancy after the toggle");
        assertGt(lentCollatTotal, 0, "the opt-in booked occupancy");
    }

    function test_unlendCollateral_token1Loan_emitsTheToken1SideAndTheToken0EscrowAfterTheOptOut() public {
        LoanId other = _openLoan(stranger, false, 4);
        LoanId loanId = _openLoan(signer, false, 4);
        vm.prank(signer);
        pair.lendCollateral(loanId);

        vm.recordLogs();
        vm.prank(signer);
        pair.unlendCollateral(loanId);

        Vm.Log memory log = _onlyLog(vm.getRecordedLogs(), IUniPoolPairCore.CollateralLendToggled.selector);
        ToggledEvt memory t = abi.decode(log.data, (ToggledEvt));
        assertFalse(t.isToken0, "the loan's borrowed side is token1");
        assertFalse(t.isLent, "opted out");
        (, uint128 escrow,,, uint128 lentCollatTotal,) = _views().getSideLedger(true);
        assertEq(t.collateralBalanceAfter, escrow, "the token0 escrow after the opt-out");
        assertEq(escrow, t.collateral + _views().getLoan(other).collateral, "which holds both loans' custody");
        assertEq(t.collateral, _views().getLoan(loanId).collateral, "the loan's custody after the opt-out");
        assertEq(t.lentCollatTotalAfter, lentCollatTotal, "the token0 lent occupancy after the opt-out");
        assertEq(lentCollatTotal, 0, "released");
    }

    function _assertAmountWithInterestIsTheCashCharged(bool debtIsToken0, bool isPartial) internal {
        LoanId loanId = _openLoan(signer, debtIsToken0, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        LoanInfo memory loan = _views().getLoan(loanId);
        uint128 amount = isPartial ? loan.amount / 2 : loan.amount;
        uint256 before = (debtIsToken0 ? token0 : token1).balanceOf(signer);

        vm.recordLogs();
        vm.prank(signer);
        pair.repay(_repayParams(loanId, amount, vm.getBlockTimestamp() + 1));

        Vm.Log memory log = _onlyLog(vm.getRecordedLogs(), IUniPoolPairCore.LoanRepaid.selector);
        assertEq(log.topics[1], bytes32(uint256(uint160(signer))), "owner topic");
        assertEq(log.topics[3], bytes32(uint256(uint160(signer))), "caller topic");
        LoanRepaidData memory d = abi.decode(log.data, (LoanRepaidData));
        assertEq(d.amountWithInterest, before - (debtIsToken0 ? token0 : token1).balanceOf(signer), "the cash charged");
        assertGt(d.amountWithInterest, d.amount, "interest accrued");
        assertLe(d.amount, amount, "the principal written off is at most the request");
    }

    function _onlyLog(Vm.Log[] memory logs, bytes32 selector) internal view returns (Vm.Log memory log_) {
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                log_ = logs[i];
                ++found;
            }
        }
        assertEq(found, 1, "exactly one such event");
    }
}
