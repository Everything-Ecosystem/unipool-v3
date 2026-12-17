// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairRepayLowestTickTest is UniPoolPairMoveLoanTickFixture {
    int24 internal constant HIGHER = 6;

    LoanId internal aliceLoan;
    LoanId internal bobLoan;
    LoanId internal carolLoan;
    int24 internal lowTick;
    int24 internal highTick;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _twoLoansLowOneLoanHigh() internal {
        (aliceLoan,) = _openToken1Loan(alice, AMOUNT, 10);
        lowTick = _v().getLoan(aliceLoan).tick;
        highTick = lowTick + HIGHER;
        bobLoan = _borrowToken1At(bob, lowTick, AMOUNT);
        carolLoan = _borrowToken1At(carol, highTick, AMOUNT);
        assertEq(_v().getLoan(bobLoan).tick, lowTick, "setup: bob shares the low tick");
        assertEq(_tick1(lowTick).loans, 2, "setup: two loans on the low tick");
        assertEq(_tick1(highTick).loans, 1, "setup: one loan on the high tick");
        assertEq(_v().getLowestTick1(), lowTick, "setup: the low tick is the lowest");
        _assertLowestSetBit(lowTick, "setup");
    }

    function _assertLowestSetBit(int24 expected, string memory label) internal view {
        (int24 lowest, int24 lowestSet) = pair.loanPresence(false);
        assertEq(lowestSet, expected, string.concat(label, ": lowest set bit"));
        assertEq(lowest, lowestSet, string.concat(label, ": lowestTick agrees with the bitmap"));
    }

    function test_repay_oneOfTwoLoansOnTheLowestTick_keepsItsBitAndTheLowestTick() public {
        _twoLoansLowOneLoanHigh();

        _repayToken1InFull(alice, aliceLoan);

        assertFalse(_v().getIsLoanActive(aliceLoan), "the repaid loan is closed");
        assertEq(_tick1(lowTick).loans, 1, "the low tick keeps bob's loan");
        assertEq(_v().getLowestTick1(), lowTick, "the low tick stays the lowest");
        _assertLowestSetBit(lowTick, "one of two repaid");
        _check("one of two repaid");
    }

    function test_repay_partialOfTheOnlyLoanOnTheLowestTick_keepsItsBitAndTheLowestTick() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;

        _repayToken1(alice, id, AMOUNT / 2);

        assertTrue(_v().getIsLoanActive(id), "the partially repaid loan stays open");
        assertEq(_tick1(tick).loans, 1, "a partial repay keeps the loan on its tick");
        assertEq(_v().getLowestTick1(), tick, "a partial repay keeps the lowest tick");
        _assertLowestSetBit(tick, "partial repay");
        _check("partial repay");
    }

    function test_repay_lastLoanOfTheLowestTick_resumesAtTheNextPopulatedTick() public {
        _twoLoansLowOneLoanHigh();

        _repayToken1InFull(alice, aliceLoan);
        _repayToken1InFull(bob, bobLoan);

        assertEq(_tick1(lowTick).loans, 0, "the low tick is empty");
        assertEq(_v().getLowestTick1(), highTick, "the lowest tick resumes at the next populated one");
        _assertLowestSetBit(highTick, "low tick emptied");
        _check("low tick emptied");
    }

    function test_repay_lastLoanOfTheLowestTick_aLaterCrashStillLiquidatesTheNextTick() public {
        _twoLoansLowOneLoanHigh();
        _repayToken1InFull(alice, aliceLoan);
        _repayToken1InFull(bob, bobLoan);
        LoanInfo memory survivor = _v().getLoan(carolLoan);

        while (_spotTick() < highTick + 6) {
            _crashToken0In(5000e18);
        }
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        assertFalse(_v().getIsLoanActive(carolLoan), "the next populated tick is liquidated");
        assertGt(
            _v().getTickVersion(highTick, false), survivor.tickVersion, "the liquidation bumped the high tick's version"
        );
        assertEq(_v().getLowestTick1(), type(int24).max, "no token1 loan is left");
        _check("liquidated after the low tick emptied");
    }

    function test_repay_lastLoanOfAHigherTick_clearsItsBitAndKeepsTheLowestTick() public {
        _twoLoansLowOneLoanHigh();

        _repayToken1InFull(carol, carolLoan);

        assertEq(_tick1(highTick).loans, 0, "the high tick is empty");
        assertEq(_v().getLowestTick1(), lowTick, "the lowest tick is untouched");
        _assertLowestSetBit(lowTick, "high tick emptied");

        _repayToken1InFull(alice, aliceLoan);
        _repayToken1InFull(bob, bobLoan);

        assertEq(_v().getLowestTick1(), type(int24).max, "the high tick's bit was cleared with its last loan");
        _assertLowestSetBit(type(int24).max, "every loan repaid");
        _check("every loan repaid");
    }
}
