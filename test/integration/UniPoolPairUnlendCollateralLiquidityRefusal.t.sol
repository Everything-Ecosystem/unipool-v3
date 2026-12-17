// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

abstract contract UniPoolPairLentCollateralExitFixture is UniPoolPairAvailabilityFixture {
    uint256 internal constant LENT_BUCKET_BPS = 9000;
    uint256 internal constant BPS_D = 10_000;

    address internal ladderBorrower = address(0xB0B2);

    LoanId[] internal t1Loans;

    function extBorrowT1(uint128 amount, int16 margin) external returns (LoanId id) {
        require(msg.sender == address(this), "self");
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp = BorrowParams({
            isToken0: false, loanParams: lpar, owner: ladderBorrower, to: ladderBorrower, callbackData: ""
        });
        token0.mint(ladderBorrower, 100_000_000e18);
        vm.startPrank(ladderBorrower);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _openRegime() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);
    }

    function _ladderT1Toward(uint256 target) internal {
        for (uint256 j; j < 200; ++j) {
            uint256 have = pair.ledger1().totalBorrowed;
            if (have >= target) break;
            uint256 remaining = target - have;
            uint128 chunk = uint128(remaining < 25e18 ? remaining : 25e18);
            try this.extBorrowT1(chunk, int16(int256(6 + j / 2))) returns (LoanId id) {
                t1Loans.push(id);
            } catch { }
        }
    }

    function _agedLentCollateralLoan() internal returns (LoanInfo memory loan, uint256 growth) {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertGt(loan.collateralShares, 0, "setup: the loan owns collateral shares");
        _ladderT1Toward((IUniPoolPair(address(pair)).getSideCap(false) * 70) / 100);
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        growth = SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex) + loan.collateralWedge
            - loan.collateral;
        assertGt(growth, 0, "setup: the lent collateral accrued yield");
    }

    function _ladderToPostDebitEnvelope(LoanInfo memory loan, uint256 envelopeWanted) internal {
        uint256 debitedCap = (uint256(loan.collateral) * LENT_BUCKET_BPS) / BPS_D;
        uint256 capNow = IUniPoolPair(address(pair)).getSideCap(false);
        _ladderT1Toward(capNow - debitedCap - envelopeWanted);
    }

    function _repayLadder() internal {
        for (uint256 j = t1Loans.length; j > 0; j--) {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(t1Loans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
            token1.mint(ladderBorrower, Repay._calcAmountToRepay(loan.scaledDebt, m1) + 1e18);
            vm.startPrank(ladderBorrower);
            token1.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: t1Loans[j - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
    }

    function _repay(LoanInfo memory loan, bool requireCash) internal returns (bool reverted, bytes4 sel) {
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(borrower, Repay._calcAmountToRepay(loan.scaledDebt, m0) + 100e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        RepayParams memory params = RepayParams({
            loanId: loans[0],
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: requireCash,
            callbackData: ""
        });
        try pair.repay(params, LoanBook.batchOf(address(pair), params.loanId)) returns (
            bool, uint256, bytes memory batch
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            reverted = true;
            if (err.length >= 4) sel = bytes4(err);
        }
        vm.stopPrank();
    }

    function _unlendCollateral() internal returns (bool reverted, bytes4 sel) {
        vm.prank(borrower);
        try pair.unlendCollateral(loans[0], LoanBook.batchOf(address(pair), loans[0])) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            reverted = true;
            if (err.length >= 4) sel = bytes4(err);
        }
    }

    function _rehomedRaw() internal view returns (uint128 raw_) {
        (raw_,,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairUnlendCollateralLiquidityRefusalTest is UniPoolPairLentCollateralExitFixture {
    function test_unlendCollateral_refusedForLiquidity_succeedsAfterTheLadderRepaysAndBooksTheGrowth() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * 4) / 5);
        (bool refused, bytes4 sel) = _unlendCollateral();
        assertTrue(refused, "setup: the opt-out is refused");
        assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "setup: for liquidity");

        _repayLadder();
        Ledger memory before = pair.ledger1();
        uint256 grown = SupplyIndex._toUnderlying(loan.collateralShares, before.supplyIndex) + loan.collateralWedge;
        (bool reverted,) = _unlendCollateral();

        assertFalse(reverted, "the same opt-out lands once the inflow arrived");
        LoanInfo memory live = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertFalse(live.isLent, "the loan is no longer lent");
        assertEq(live.collateralShares, 0, "its shares are burned");
        assertEq(live.collateralWedge, 0, "no wedge is left");
        assertEq(live.collateral, grown, "the custody is the grown value");
        assertGe(live.collateral, loan.collateral + growth, "the accrued growth is booked into the collateral");
        assertEq(live.amount, loan.amount, "the debt is untouched");
        Ledger memory afterLedger = pair.ledger1();
        assertEq(
            before.lentCollatTotal - afterLedger.lentCollatTotal,
            loan.collateral - loan.collateralWedge,
            "the lent principal left the lent bucket"
        );
        assertEq(
            afterLedger.collateralBalance,
            before.collateralBalance - loan.collateral + grown,
            "the escrow holds the grown value"
        );
        assertEq(before.totalSupplyShares - afterLedger.totalSupplyShares, loan.collateralShares, "the shares burn");
    }

    function test_repay_requireCash_refusedForLiquidity_paysCashAfterTheLadderRepays() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * 4) / 5);
        (bool refused, bytes4 sel) = _repay(loan, true);
        assertTrue(refused, "setup: the cash-required close is refused");
        assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "setup: for liquidity");

        _repayLadder();
        uint256 grown =
            SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex) + loan.collateralWedge;
        uint256 cashBefore = token1.balanceOf(borrower);
        (bool reverted,) = _repay(loan, true);

        assertFalse(reverted, "the same cash-required close lands once the inflow arrived");
        assertEq(IUniPoolPair(address(pair)).getLoan(loans[0]).owner, address(0), "the loan closed");
        assertEq(token1.balanceOf(borrower) - cashBefore, grown, "the grown value is paid as cash");
        assertGe(grown, loan.collateral + growth, "growth included");
        assertEq(_rehomedRaw(), 0, "nothing re-homed");
    }

    function test_unlendCollateral_refusedForLiquidity_succeedsAfterACashInflow() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * 4) / 5);
        (bool refused, bytes4 sel) = _unlendCollateral();
        assertTrue(refused, "setup: the opt-out is refused");
        assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "setup: for liquidity");
        uint256 debt = pair.ledger1().totalBorrowed;

        token1.mint(address(pair), growth);
        uint256 grown =
            SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex) + loan.collateralWedge;
        (bool reverted,) = _unlendCollateral();

        assertFalse(reverted, "the same opt-out lands once cash arrived");
        assertEq(pair.ledger1().totalBorrowed, debt, "no repayment was needed");
        LoanInfo memory live = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertFalse(live.isLent, "the loan is no longer lent");
        assertEq(live.collateral, grown, "the custody is the grown value");
    }
}
