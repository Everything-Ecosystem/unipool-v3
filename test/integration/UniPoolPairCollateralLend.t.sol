// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

/// @title collateral binary lend-factor: opt-in yield+capacity, phantom kill, all-or-nothing admission revert,
/// and the mixed-collateral liquidation seizure (mint only the non-lent portion, wedge holds). token1 loans post
/// token0 collateral, so the COLLATERAL side under test is token0.
contract UniPoolPairCollateralLendTest is UniPoolPairFillFixture {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _setLendFactor0(uint32 factorBps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, factorBps);
    }

    function _fullRepayToken1(LoanId id) internal returns (uint128 collatBack) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 amt = Repay._calcAmountToRepay(loan.scaledDebt, m1);
        token1.mint(loan.owner, amt + 1e18);
        uint256 balBefore = token0.balanceOf(loan.owner);
        vm.startPrank(loan.owner);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        collatBack = uint128(token0.balanceOf(loan.owner) - balBefore);
    }

    /// @notice A NON-LENT loan's collateral books ZERO shares (kills the phantom double-pay), adds NO capacity, and
    /// earns NO yield: after a year of accrual it repays for EXACTLY the deposited collateral.
    function test_nonLentCollateral_noSharesNoCapacityNoYield() public {
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, false);
        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent, "non-lent flag frozen");
        assertEq(
            pair.ledger0().totalSupplyShares, sharesBefore, "non-lent collateral books ZERO shares (phantom killed)"
        );
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), capBefore, "non-lent collateral adds NO capacity");
        assertEq(pair.ledger0().lentCollatTotal, 0, "lentCollatTotal untouched");

        // a year of accrual earns the non-lent collateral NOTHING: the returned collateral == the exact deposit.
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertEq(_fullRepayToken1(id), collateral, "non-lent collateral repays for EXACTLY the deposit (0 yield)");
    }

    /// @notice A LENT loan's collateral books shares (earns L_c), joins the side's capacity at lendBorrowBps (90%),
    /// and occupies the shared budget.
    function test_lentCollateral_sharesCapacityBudget() public {
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, true);
        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent, "lent flag frozen");
        assertEq(pair.ledger0().lentCollatTotal, collateral, "lentCollatTotal == the admitted collateral");
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true) - capBefore,
            uint256(collateral) * 9000 / 10_000,
            "lent collateral adds lendBorrowBps (90%) of its amount as capacity"
        );
        assertEq(
            pair.ledger0().totalSupplyShares - sharesBefore,
            collateral,
            "lent collateral books shares (L==RAY at genesis)"
        );
        _assertWedgeBoth();
    }

    /// @notice ALL-OR-NOTHING admission: a lent opt-in whose collateral exceeds the shared budget REVERTS
    /// {UniPoolPairLendBudgetExhausted} — no silent partial admission. The BORROW is unaffected: it admits pure
    /// custody, so the loan survives the refused opt-in as a non-lent loan.
    function test_lentCollateral_fcfsRevertsWhenBudgetExhausted() public {
        _setLendFactor0(5); // budget = 5·pricingReserve0(2_000_000e18)/BPS == 1000e18
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        BorrowParams memory bp = _token1BorrowParams(borrower, 5000e18, 6);
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (LoanId id, uint128 collateral) = pair.borrowTracked(bp);
        assertGt(collateral, 1000e18, "the collateral this loan posts genuinely overflows the 1000e18 budget");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.lendCollateral(id);
        vm.stopPrank();
        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent, "no silent partial admission");
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), capBefore, "the refused opt-in added no capacity");
        assertEq(pair.ledger0().lentCollatTotal, 0, "no budget occupied");
    }

    /// @notice Liquidation of a MIXED tick (one lent-collateral loan + one non-lent) seizes both, MINTS
    /// `totalSupplyShares` only for the non-lent portion (the lent already had shares from its opt-in), releases
    /// the lent budget occupancy, and the solvency wedge holds on BOTH sides — the liquidation-mint correctness pin.
    function test_liquidation_mixedCollateral_wedgeHolds() public {
        (LoanId lentId,) = _openToken1Loan(borrower, 5000e18, 6, true);
        (LoanId deadId,) = _openToken1Loan(maker, 5000e18, 7, false); // adjacent tick (avoids the per-tick cap)
        assertTrue(IUniPoolPair(address(pair)).getLoan(lentId).isLent, "lent loan");
        assertFalse(IUniPoolPair(address(pair)).getLoan(deadId).isLent, "non-lent loan (same tick)");
        assertGt(pair.ledger0().lentCollatTotal, 0, "the lent collateral occupies the budget");

        _crashAndLiquidate();

        assertEq(pair.ledger0().totalBorrowed, 0, "both loans liquidated (token1 debt unwound)");
        assertEq(pair.ledger0().lentCollatTotal, 0, "the lent collateral budget released on liquidation");
        // reserveShares·L/RAY >= pricingReserve on BOTH sides after the mixed seizure (the non-lent mint kept
        // reserveShares a subset of totalSupplyShares; the wedge is the solvency-critical check).
        _assertWedgeBoth();
    }

    function _openThenLiquidate(bool collateralLent) internal returns (LoanId id_) {
        _setLendFactor0(10_000);
        (id_,) = _openToken1Loan(borrower, 5000e18, 6, collateralLent);
        _crashAndLiquidate();
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(id_));
        assertEq(IUniPoolPair(address(pair)).getLoan(id_).isLent, collateralLent);
    }

    function test_lendCollateral_admitsSharesBudgetCapacity() public {
        _setLendFactor0(10_000);
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, false);
        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent);

        pair.updateState();
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 lentBefore = pair.ledger0().lentCollatTotal;
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;

        vm.prank(borrower);
        pair.lendCollateral(id);

        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent);
        assertEq(pair.ledger0().lentCollatTotal - lentBefore, collateral);
        assertEq(IUniPoolPair(address(pair)).getSideCap(true) - capBefore, uint256(collateral) * 9000 / 10_000);
        assertGt(pair.ledger0().totalSupplyShares, sharesBefore);
        _assertWedgeBoth();
    }

    function test_lendCollateral_revertsBudgetExhausted() public {
        _setLendFactor0(1);
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, false);
        assertGt(collateral, uint256(2_000_000e18) / 10_000);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.lendCollateral(id);
    }

    function test_lendCollateral_subShareCustodyRevertsInvalidAmountOnAFullBudget() public {
        _setLendFactor0(10_000);
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, false);
        token0.mint(taker, 1000e18);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 1000e18, address(0));
        vm.stopPrank();
        _setLendFactor0(1);
        pair.forceSupplyIndex(true, (uint256(collateral) + 1) * RAY);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.lendCollateral(id);
    }

    function test_lendCollateral_revertsWhenNotOwner() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, false);

        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNotLoanOwner.selector);
        pair.lendCollateral(id);
    }

    function test_lendCollateral_revertsWhenAlreadyLent() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);
        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector);
        pair.lendCollateral(id);
    }

    function test_unlendCollateral_releasesSharesBudget() public {
        _setLendFactor0(10_000);
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, true);

        pair.updateState();
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 lentBefore = pair.ledger0().lentCollatTotal;
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;

        vm.prank(borrower);
        pair.unlendCollateral(id);

        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent);
        assertEq(lentBefore - pair.ledger0().lentCollatTotal, collateral);
        assertEq(capBefore - IUniPoolPair(address(pair)).getSideCap(true), uint256(collateral) * 9000 / 10_000);
        assertLt(pair.ledger0().totalSupplyShares, sharesBefore);
        assertEq(pair.ledger0().collateralBalance, collateral);
        _assertWedgeBoth();
    }

    function test_unlendCollateral_revertsWhenNotLent() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, false);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector);
        pair.unlendCollateral(id);
    }

    function test_lendCollateral_revertsLiquidatedOnDeadLentLoan() public {
        LoanId id = _openThenLiquidate(true);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.lendCollateral(id);
    }

    function test_lendCollateral_revertsLiquidatedOnDeadNonLentLoan() public {
        LoanId id = _openThenLiquidate(false);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.lendCollateral(id);
    }

    function test_unlendCollateral_revertsLiquidatedOnDeadLentLoan() public {
        LoanId id = _openThenLiquidate(true);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.unlendCollateral(id);
    }

    function test_unlendCollateral_revertsLiquidatedOnDeadNonLentLoan() public {
        LoanId id = _openThenLiquidate(false);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.unlendCollateral(id);
    }

    function test_lendThenUnlendCollateral_roundTripWedgeHolds() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, false);
        uint256 lentBaseline = pair.ledger0().lentCollatTotal;

        vm.prank(borrower);
        pair.lendCollateral(id);
        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent);
        _assertWedgeBoth();

        vm.prank(borrower);
        pair.unlendCollateral(id);
        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent);
        assertEq(pair.ledger0().lentCollatTotal, lentBaseline);
        _assertWedgeBoth();
    }

    function test_lendCollateral_succeedsWhenBorrowPaused() public {
        _setLendFactor0(10_000);
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, false);

        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_BORROW_GROUP, true);

        uint256 lentBefore = pair.ledger0().lentCollatTotal;
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        vm.prank(borrower);
        pair.lendCollateral(id);

        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent);
        assertEq(pair.ledger0().lentCollatTotal - lentBefore, collateral);
        assertGt(pair.ledger0().totalSupplyShares, sharesBefore);
        _assertWedgeBoth();
    }

    function test_unlendCollateral_allowedWhenBorrowPaused() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);

        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_BORROW_GROUP, true);

        vm.prank(borrower);
        pair.unlendCollateral(id);
        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent);
        _assertWedgeBoth();
    }

    function test_lendThenLiquidate_cascadeSplitConsistentWedgeHolds() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, false);
        vm.prank(borrower);
        pair.lendCollateral(id);
        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent);

        _crashAndLiquidate();

        assertLe(pair.ledger0().reserveShares, pair.ledger0().totalSupplyShares);
        assertLe(pair.ledger1().reserveShares, pair.ledger1().totalSupplyShares);
        _assertWedgeBoth();
    }

    function test_unlendThenLiquidate_cascadeSplitConsistentWedgeHolds() public {
        _setLendFactor0(10_000);
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);
        vm.prank(borrower);
        pair.unlendCollateral(id);
        assertFalse(IUniPoolPair(address(pair)).getLoan(id).isLent);

        _crashAndLiquidate();

        assertLe(pair.ledger0().reserveShares, pair.ledger0().totalSupplyShares);
        assertLe(pair.ledger1().reserveShares, pair.ledger1().totalSupplyShares);
        _assertWedgeBoth();
    }
}
