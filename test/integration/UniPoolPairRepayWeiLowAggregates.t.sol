// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    RepayAggregateDriftHarness,
    deployRepayAggregateDriftHarness
} from "../harness/RepayAggregateDriftHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairRepayWeiLowAggregatesTest is UniPoolPairMoveLoanTickFixture {
    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployRepayAggregateDriftHarness()));
    }

    function test_repay_weiLowBorrowedAggregatesAndEscrow_stillClosesTheLastLoan() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        LoanInfo memory loan = _v().getLoan(id);
        assertEq(pair.ledger1().totalBorrowed, loan.amount, "the loan is the side's only principal");
        assertEq(pair.ledger1().scaledBorrow, loan.scaledDebt, "the loan is the side's only scaled debt");
        assertEq(pair.ledger0().collateralBalance, collateral, "the loan is the side's only escrow");

        _drift().forceTotalBorrowed(false, loan.amount - 1);
        _drift().forceScaledBorrow(false, loan.scaledDebt - 1);
        _drift().forceCollateralBalance(true, collateral - 1);
        uint256 wallet = token0.balanceOf(alice);

        (bool repaid, uint256 remaining) = _repayInFull(alice, id, loan.amount);

        assertTrue(repaid, "the close lands");
        assertEq(remaining, 0, "nothing is left open");
        assertEq(pair.ledger1().totalBorrowed, 0, "the principal mirror floors at zero");
        assertEq(pair.ledger1().scaledBorrow, 0, "the scaled debt floors at zero");
        assertEq(pair.ledger0().collateralBalance, 0, "the escrow floors at zero");
        assertEq(token0.balanceOf(alice) - wallet, collateral, "the collateral comes back whole");
    }

    function test_repay_weiLowLentCollateralTotal_stillClosesTheLentLoan() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10, true);
        LoanInfo memory loan = _v().getLoan(id);
        assertTrue(loan.isLent, "the collateral is lent");
        uint128 lent = uint128(loan.collateral - loan.collateralWedge);
        Ledger memory side = pair.ledger0();
        assertEq(side.lentCollatTotal, lent, "the loan is the side's only lent collateral");
        assertEq(side.collateralBalance, collateral, "the loan is the side's only escrow");

        _drift().forceLentCollatTotal(true, lent - 1);
        _drift().forceCollateralBalance(true, collateral - 1);

        (bool repaid, uint256 remaining) = _repayInFull(alice, id, loan.amount);

        assertTrue(repaid, "the close lands");
        assertEq(remaining, 0, "nothing is left open");
        assertEq(pair.ledger0().lentCollatTotal, 0, "the lent bucket floors at zero");
        assertEq(pair.ledger0().collateralBalance, 0, "the escrow floors at zero");
    }

    function test_moveLoanTick_up_weiLowTotalBorrowed_movesAndKeepsTheMirror() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        LoanInfo memory before = _v().getLoan(id);
        _drift().forceTotalBorrowed(false, before.amount - 1);

        _move(alice, id, before.tick + 7);

        assertEq(_v().getLoan(id).tick, before.tick + 7, "the loan moved");
        assertEq(pair.ledger1().totalBorrowed, before.amount - 1, "the move hands the mirror back as it found it");
    }

    function test_moveLoanTick_down_weiLowTotalBorrowed_movesAndKeepsTheMirror() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        LoanInfo memory before = _v().getLoan(id);
        _drift().forceTotalBorrowed(false, before.amount - 1);

        _move(alice, id, before.tick - 20);

        assertEq(_v().getLoan(id).tick, before.tick - 20, "the loan moved");
        assertEq(pair.ledger1().totalBorrowed, before.amount - 1, "the move hands the mirror back as it found it");
    }

    function test_moveLoanTick_down_escrowUnderTheRelease_floorsAtZeroAndPaysTheRelease() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick - 20;
        uint256 snapshot = vm.snapshotState();
        uint128 kept = _move(alice, id, dest);
        uint128 release = collateral - kept;
        vm.revertToState(snapshot);

        _drift().forceCollateralBalance(true, release - 1);
        uint256 wallet = token0.balanceOf(alice);

        assertEq(_move(alice, id, dest), kept, "the drifted escrow moves the loan the same way");

        assertEq(pair.ledger0().collateralBalance, 0, "the escrow floors at zero");
        assertEq(token0.balanceOf(alice) - wallet, release, "the release is paid whole");
    }

    function _repayInFull(address who, LoanId id, uint128 amount) internal returns (bool repaid_, uint256 remaining_) {
        token1.mint(who, 2 * uint256(amount));
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (repaid_, remaining_) = pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _drift() internal view returns (RepayAggregateDriftHarness harness_) {
        harness_ = RepayAggregateDriftHarness(address(pair));
    }
}
