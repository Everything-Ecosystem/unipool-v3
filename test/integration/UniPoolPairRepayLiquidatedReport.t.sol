// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Test.sol";

import { Action, Delegation, LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairRepayLiquidatedReportTest is UniPoolPairFillFixture {
    struct Balances {
        uint256 caller0;
        uint256 caller1;
        uint256 owner0;
        uint256 owner1;
        uint256 pair0;
        uint256 pair1;
    }

    uint256 internal constant SIGNER_PK = 0x5161E;

    address internal stranger = address(0xBAD);
    address internal keeper = address(0x5EED);

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function test_repay_liquidatedLoan_strangerWithAnExpiredZeroRepay_getsTheReportAndMovesNoToken() public {
        LoanId loanId = _liquidatedLoan(borrower);
        _assertReportedAndInert(
            stranger,
            loanId,
            RepayParams({
                loanId: loanId,
                amount: 0,
                to: stranger,
                deadline: uint40(vm.getBlockTimestamp() - 1),
                requireCash: true,
                callbackData: ""
            })
        );
    }

    function test_repay_liquidatedLoan_eachInvalidInputAlone_getsTheReport() public {
        LoanId loanId = _liquidatedLoan(borrower);
        LoanInfo memory loan = _views().getLoan(loanId);
        uint40 live = uint40(vm.getBlockTimestamp() + 1);
        uint40 expired = uint40(vm.getBlockTimestamp() - 1);

        _assertReportedAndInert(stranger, loanId, _params(loanId, loan.amount, live));
        _assertReportedAndInert(borrower, loanId, _params(loanId, loan.amount, expired));
        _assertReportedAndInert(borrower, loanId, _params(loanId, 0, live));
        _assertReportedAndInert(borrower, loanId, _params(loanId, loan.amount + 1, live));
        _assertReportedAndInert(borrower, loanId, _params(loanId, loan.amount, live));
    }

    function test_executeFor_repay_liquidatedLoanWithAnExpiredZeroRepay_revertsLoanLiquidated() public {
        address signer = vm.addr(SIGNER_PK);
        LoanId loanId = _liquidatedLoan(signer);
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_params(loanId, 0, uint40(vm.getBlockTimestamp() - 1)))
        });
        Delegation memory delegation = Delegation({
            actions: actions,
            executor: keeper,
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _views().hashDelegation(signer, delegation));

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.executeFor(signer, delegation, abi.encodePacked(r, s, v));
    }

    function _liquidatedLoan(address who) internal returns (LoanId loanId_) {
        (loanId_,) = _openToken1Loan(who, 8000e18, 1);
        _crashAndLiquidate();
        LoanInfo memory loan = _views().getLoan(loanId_);
        assertGt(
            _tickVersion(loan.tick, loan.isToken0), loan.tickVersion, "the loan's tick was liquidated after it opened"
        );
    }

    function _assertReportedAndInert(address caller, LoanId loanId, RepayParams memory params) internal {
        _fundAndApprove(caller);
        LoanInfo memory loanBefore = _views().getLoan(loanId);
        Balances memory before = _balances(caller, loanBefore.owner);

        vm.recordLogs();
        vm.prank(caller);
        (bool success, uint256 remaining) = pair.repay(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(success, "the liquidated loan is reported");
        assertEq(remaining, 0, "with no remaining size");
        _assertBalancesEqual(before, _balances(caller, loanBefore.owner));
        LoanInfo memory loanAfter = _views().getLoan(loanId);
        assertEq(loanAfter.owner, loanBefore.owner, "owner kept");
        assertEq(loanAfter.amount, loanBefore.amount, "principal kept");
        assertEq(loanAfter.collateral, loanBefore.collateral, "collateral kept");
        assertEq(loanAfter.tickVersion, loanBefore.tickVersion, "the dead stamp kept");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].emitter != address(token0), "no token0 moved");
            assertTrue(logs[i].emitter != address(token1), "no token1 moved");
            assertTrue(logs[i].topics[0] != IUniPoolPairCore.LoanRepaid.selector, "no repay recorded");
        }
    }

    function _params(LoanId loanId, uint128 amount, uint40 deadline) internal pure returns (RepayParams memory p_) {
        p_ = RepayParams({
            loanId: loanId, amount: amount, to: address(0), deadline: deadline, requireCash: false, callbackData: ""
        });
    }

    function _fundAndApprove(address who) internal {
        token0.mint(who, 10_000_000e18);
        token1.mint(who, 10_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _balances(address caller, address loanOwner) internal view returns (Balances memory b_) {
        b_.caller0 = token0.balanceOf(caller);
        b_.caller1 = token1.balanceOf(caller);
        b_.owner0 = token0.balanceOf(loanOwner);
        b_.owner1 = token1.balanceOf(loanOwner);
        b_.pair0 = token0.balanceOf(address(pair));
        b_.pair1 = token1.balanceOf(address(pair));
    }

    function _assertBalancesEqual(Balances memory a, Balances memory b) internal pure {
        assertEq(a.caller0, b.caller0, "caller token0 unchanged");
        assertEq(a.caller1, b.caller1, "caller token1 unchanged");
        assertEq(a.owner0, b.owner0, "owner token0 unchanged");
        assertEq(a.owner1, b.owner1, "owner token1 unchanged");
        assertEq(a.pair0, b.pair0, "pair token0 unchanged");
        assertEq(a.pair1, b.pair1, "pair token1 unchanged");
    }

    function _tickVersion(int24 tick, bool isToken0) internal view returns (uint256 version_) {
        version_ = _views().getTickVersion(tick, isToken0);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }
}
