// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_COLLATERAL_RAW_UNITS } from "../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayResidualFixture } from "./UniPoolPairRepayResidualFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairRepaySubFloorCollateralResidueTest is UniPoolPairRepayResidualFixture {
    LoanId internal id;
    LoanInfo internal loan;
    uint128 internal min0;

    function setUp() public override {
        super.setUp();
        _deployPair(18, 6, 1_000_000_000, 1000);
        (min0,) = ipair.getMinTokenAmounts();
        (id, loan) = _borrow(true, 1e22, 100);
        assertGe(loan.collateral, MIN_COLLATERAL_RAW_UNITS, "the loan opened over the collateral floor");
    }

    function test_partialRepay_lopsidedDecimals_leavesOneRawUnitOfCollateral() public {
        _repay(borrower, id, loan.amount - min0);

        LoanInfo memory survivor = ipair.getLoan(id);
        assertEq(survivor.amount, min0, "the survivor keeps the minimum principal");
        assertEq(survivor.collateral, 1, "the pro-rata release leaves one raw unit of collateral");
        assertLt(survivor.collateral, MIN_COLLATERAL_RAW_UNITS, "the residue sits under the borrow's collateral floor");
    }

    function test_lendCollateral_subFloorResidue_revertsInvalidAmount() public {
        _repay(borrower, id, loan.amount - min0);
        (LoanId whole,) = _borrow(true, 1e22, 100);
        _accrueToken1SupplyIndex();

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        ipair.lendCollateral(id);

        vm.prank(borrower);
        ipair.lendCollateral(whole);
        assertTrue(ipair.getLoan(whole).isLent, "a loan over the floor opts in at the same index");
    }

    function test_repay_subFloorResidue_fullRepayReturnsTheUnit() public {
        _repay(borrower, id, loan.amount - min0);
        uint256 balanceBefore = token1.balanceOf(borrower);
        uint256 custodyBefore = pair.ledger1().collateralBalance;

        _repay(borrower, id, min0);

        assertEq(token1.balanceOf(borrower) - balanceBefore, 1, "the close returns the last raw unit");
        assertEq(custodyBefore - pair.ledger1().collateralBalance, 1, "the custody ledger releases it");
        assertEq(ipair.getLoan(id).owner, address(0), "the close deletes the loan");
    }

    function test_liquidate_subFloorResidue_seizesTheLoanWithoutAPanic() public {
        _repay(borrower, id, loan.amount - min0);
        uint256 custodyBefore = pair.ledger1().collateralBalance;
        pair.forceInterestMultiplier(true, 100 * RAY);

        pair.liquidate();

        assertFalse(ipair.getIsLoanActive(id), "the residue loan is liquidated");
        assertEq(custodyBefore - pair.ledger1().collateralBalance, 1, "the seizure takes the last raw unit");
        RepayParams memory rp = _repayParams(id, min0);
        vm.prank(borrower);
        (bool ok,) = ipair.repay(rp);
        assertFalse(ok, "a repay of the liquidated residue reports it instead of reverting");
    }

    function test_transferLoan_subFloorResidue_movesTheLoanAndTheHeirClosesIt() public {
        _repay(borrower, id, loan.amount - min0);

        vm.prank(borrower);
        ipair.transferLoan(id, heir);
        assertEq(ipair.getLoan(id).owner, heir, "the residue loan changes hands");

        uint256 balanceBefore = token1.balanceOf(heir);
        _repay(heir, id, min0);
        assertEq(token1.balanceOf(heir) - balanceBefore, 1, "the heir's close returns the last raw unit");
    }

    function _accrueToken1SupplyIndex() internal {
        (LoanId token1Loan,) = _borrow(false, 1e6, 100);
        assertTrue(ipair.getIsLoanActive(token1Loan), "a token1 debt accrues the token1 supply index");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        assertGt(pair.ledger1().supplyIndex, RAY, "the collateral side's supply index has grown past RAY");
    }
}
