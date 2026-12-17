// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLendBorrowCapFixture } from "./UniPoolPairLendBorrowCap.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

abstract contract UniPoolPairLentExitDeadBandFixture is UniPoolPairLendBorrowCapFixture {
    function _repayFull(LoanInfo memory loan) internal returns (bool reverted, bytes4 sel) {
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(borrower, Repay._calcAmountToRepay(loan.scaledDebt, m0) + 100e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        RepayParams memory lbRepay1 = RepayParams({
            loanId: loans[0],
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay1, LoanBook.batchOf(address(pair), lbRepay1.loanId)) returns (
            bool, uint256, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
        } catch (bytes memory err) {
            reverted = true;
            if (err.length >= 4) sel = bytes4(err);
        }
        vm.stopPrank();
    }

    function _backingExcess(bool isT0) internal view returns (int256) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        uint256 assets = (isT0 ? token0 : token1).balanceOf(address(pair)) + uint256(l.totalBorrowed) + l.frontedYield;
        uint256 claims = uint256(l.pricingReserve) + l.orderBalance + l.collateralBalance + l.supplyBalance
            + IUniPoolPair(address(pair)).getRealizedFeeReserve(isT0) + l.fillClaimsOwed;
        return int256(assets) - int256(claims);
    }

    function _forcePastCap(bool isToken0) internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        for (uint16 bps = 8500; bps >= 600; bps -= 300) {
            vm.prank(factory.owner());
            try factory.setBorrowLimitBps(bps, ps) { } catch { }
            Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
            if (uint256(l.totalBorrowed) + l.frontedYield > IUniPoolPair(address(pair)).getSideCap(isToken0)) {
                return;
            }
        }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitDeadBandTest is UniPoolPairLentExitDeadBandFixture {
    function test_lentCollateralRepay_pastTheCap_rehomesInFullAndNeverReverts() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, growth);
        uint256 over = ((uint256(loan.collateral) * LB) / BPS_D) / 4;
        _ladderT1Toward(pair.ledger1().totalBorrowed + growth + over);

        uint256 balBefore = token1.balanceOf(borrower);
        (bool reverted,) = _repayFull(loan);

        assertFalse(reverted, "past the cap the repay always closes");
        assertEq(token1.balanceOf(borrower), balBefore, "no collateral cash leaves the pair");
        (uint128 posRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, loan.collateral, "the whole released principal re-homes");
    }

    function test_lentCollateralRepay_withEnvelopeCoveringTheGrowth_paysAllCash() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        uint256 grown = (uint256(loan.collateralShares) * pair.ledger1().supplyIndex) / 1e27;
        _ladderToPostDebitEnvelope(loan, growth);

        uint256 balBefore = token1.balanceOf(borrower);
        (bool reverted,) = _repayFull(loan);

        assertFalse(reverted, "an envelope covering the growth funds the whole cash exit");
        assertEq(token1.balanceOf(borrower) - balBefore, grown, "the borrower is paid the grown value");
        (uint128 posRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, 0, "nothing re-homes when the cash leg funds");
    }

    function test_lentCollateralRepay_shortfallBeyondTheEnvelope_rehomesWhole() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        uint256 grown = (uint256(loan.collateralShares) * pair.ledger1().supplyIndex) / 1e27;
        _ladderToPostDebitEnvelope(loan, (growth * 4) / 5);

        uint256 balBefore = token1.balanceOf(borrower);
        (bool reverted, bytes4 sel) = _repayFull(loan);

        assertFalse(reverted, "the old dead band now closes");
        assertEq(sel, bytes4(0), "no revert selector");
        assertEq(IUniPoolPair(address(pair)).getLoan(loans[0]).owner, address(0), "the loan closed");

        (uint128 posRaw, uint128 posShares, uint256 posValue) =
            IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(token1.balanceOf(borrower), balBefore, "ALL-OR-NOTHING: no cash leg at all");
        assertEq(posRaw, loan.collateral, "the whole released principal comes back as a position");
        assertEq(posShares, loan.collateralShares, "carrying the loan's whole share stack");
        assertEq(posValue, grown, "the re-homed valuation is the grown collateral, to the wei");
    }

    function test_lentCollateralRepay_bothSidesOfTheOldBoundaryNowFund() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        uint256 snap = vm.snapshotState();

        _ladderToPostDebitEnvelope(loan, growth - 1);
        (bool revertedJustBelow,) = _repayFull(loan);
        vm.revertToState(snap);
        snap = vm.snapshotState();

        _ladderToPostDebitEnvelope(loan, growth);
        (bool revertedAt,) = _repayFull(loan);
        vm.revertToState(snap);

        assertFalse(revertedJustBelow, "one wei below the growth the repay now funds");
        assertFalse(revertedAt, "at exactly the growth it still funds");
    }

    function testFuzz_lentCollateralRepay_neverRevertsAtAnyEnvelope(uint16 envSeed) public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        uint256 envelopeWanted = (growth * uint256(envSeed)) / type(uint16).max;
        _ladderToPostDebitEnvelope(loan, envelopeWanted);

        (bool reverted, bytes4 sel) = _repayFull(loan);

        assertFalse(reverted, "a borrower must always be able to kill their debt");
        assertEq(sel, bytes4(0), "no revert selector");
    }

    function testFuzz_lentCollateralRepay_valueIsConservedAtAnyEnvelope(uint16 envSeed) public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        uint256 grown = (uint256(loan.collateralShares) * pair.ledger1().supplyIndex) / 1e27;
        _ladderToPostDebitEnvelope(loan, (growth * uint256(envSeed)) / type(uint16).max);

        uint256 balBefore = token1.balanceOf(borrower);
        (bool reverted,) = _repayFull(loan);
        assertFalse(reverted, "a lent-collateral repay never reverts");

        uint256 cash = token1.balanceOf(borrower) - balBefore;
        (,, uint256 posValue) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(cash + posValue, grown, "cash plus re-homed valuation must equal the grown collateral, to the wei");
    }

    function test_wholeRehomeOnRepay_conservesTheBackingExcess() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * 4) / 5);

        int256 beforeT0 = _backingExcess(true);
        int256 beforeT1 = _backingExcess(false);
        uint256 balBefore = token1.balanceOf(borrower);

        (bool reverted,) = _repayFull(loan);
        assertFalse(reverted, "the repay reaches the re-home regime");

        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(token1.balanceOf(borrower), balBefore, "no cash leg");
        assertEq(posRaw, loan.collateral, "the whole release is the re-home leg");
        (, address supplyToken1) = IUniPoolPair(address(pair)).getSupplyTokens();
        assertEq(IERC20(supplyToken1).balanceOf(borrower), posShares, "the re-homed stack is a satellite balance");

        assertEq(_backingExcess(false), beforeT1, "collateral side: a re-home must not spend the backing");
        assertGe(_backingExcess(true), beforeT0, "borrowed side: the backing must not fall");
    }

    function testFuzz_lentRepayAtAnyEnvelope_conservesTheBackingExcess(uint16 envSeed) public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth * uint256(envSeed)) / type(uint16).max);

        int256 beforeT1 = _backingExcess(false);
        (bool reverted,) = _repayFull(loan);
        assertFalse(reverted, "a lent-collateral repay never reverts");
        assertEq(_backingExcess(false), beforeT1, "no envelope may let an exit spend the backing");
    }

    function test_zeroShareSlice_pastTheCap_stillCloses() public {
        (LoanInfo memory loan,) = _agedLentCollateralLoan();
        _forcePastCap(false);

        Ledger memory l1 = pair.ledger1();
        assertGt(
            uint256(l1.totalBorrowed) + l1.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(false),
            "setup: the collateral side must actually be past its two-bucket cap"
        );

        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(borrower, Repay._calcAmountToRepay(loan.scaledDebt, m0) + 100e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);

        uint256 zeroShareSlicesClosed;
        uint256 window = uint256(loan.amount) / uint256(loan.collateralShares);
        for (uint256 a = 1; a <= window && a < 3000; a++) {
            uint256 snap = vm.snapshotState();
            LoanInfo memory pre = IUniPoolPair(address(pair)).getLoan(loans[0]);
            uint256 sharesCut = (a * uint256(pre.collateralShares)) / uint256(pre.amount);
            if (sharesCut == 0) {
                pair.repay(
                    RepayParams({
                        loanId: loans[0],
                        amount: uint128(a),
                        to: address(0),
                        deadline: uint40(vm.getBlockTimestamp() + 1),
                        requireCash: false,
                        callbackData: ""
                    })
                );
                zeroShareSlicesClosed++;
            }
            vm.revertToState(snap);
        }
        vm.stopPrank();

        assertGt(zeroShareSlicesClosed, 0, "the zero-share regime must be reachable for this test to mean anything");
    }
}
