// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { PIPS } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairBorrow as Borrow } from "../../../src/libraries/UniPoolPairBorrow.sol";

contract LoanFeeRoundingTest is Test {
    function test_calcLoanFee_aTenthOfAPercentOnOneThousandFiveUnits_borrowerPaysTwo_protocolBooksOne() public pure {
        (uint128 paid, uint128 booked) = Borrow._calcLoanFee(1005, 1000, 1e18, 1, 1);
        assertEq(paid, 2, "the borrower pays the exact fee of 1.005 rounded up");
        assertEq(booked, 1, "the protocol books the exact fee of 1.005 rounded down");
    }

    function test_calcLoanFee_anExactFee_borrowerAndProtocolBothGetIt() public pure {
        (uint128 paid, uint128 booked) = Borrow._calcLoanFee(2000, 1000, 1e18, 1, 1);
        assertEq(paid, 2, "an exact fee is paid as is");
        assertEq(booked, 2, "an exact fee is booked whole");
    }

    function test_calcLoanFee_aZeroRate_chargesAndBooksNothing() public pure {
        (uint128 paid, uint128 booked) = Borrow._calcLoanFee(1e24, 0, 3e18, 1e12, 1);
        assertEq(paid + booked, 0, "a zero rate charges nothing");
    }

    function test_calcLoanFee_aDustLoanAtOnePip_borrowerPaysOneUnit_protocolBooksNone() public pure {
        (uint128 paid, uint128 booked) = Borrow._calcLoanFee(1, 1, 1e18, 1, 1);
        assertEq(paid, 1, "a nonzero rate charges at least one unit");
        assertEq(booked, 0, "the protocol books nothing of a fee under one unit");
    }

    function testFuzz_calcLoanFee_protocolBooksAtMostTheExactFee_borrowerPaysAtLeastIt_oneUnitApartAtMost(
        uint128 amountOut,
        uint24 feePips,
        uint256 lendingPrice,
        uint256 precisionPick
    ) public pure {
        feePips = uint24(bound(feePips, 1, FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS));
        lendingPrice = bound(lendingPrice, 1, 1e36);
        uint256[4] memory precisions = [uint256(1), 1e10, 1e12, 1e18];
        uint256 precisionBorrowed = precisions[precisionPick % 4];
        uint256 precisionCollateral = precisions[(precisionPick >> 8) % 4];
        uint256 scaledFee = uint256(amountOut) * feePips * precisionBorrowed;
        uint256 divisor = PIPS * 1e18 * precisionCollateral;
        vm.assume(scaledFee == 0 || lendingPrice <= type(uint256).max / scaledFee);
        vm.assume(scaledFee * lendingPrice / divisor < type(uint128).max);
        (uint128 paid, uint128 booked) =
            Borrow._calcLoanFee(amountOut, feePips, lendingPrice, precisionBorrowed, precisionCollateral);
        uint256 exactTimesDivisor = scaledFee * lendingPrice;
        assertLe(uint256(booked) * divisor, exactTimesDivisor, "the protocol books at most the exact fee");
        assertGe(uint256(paid) * divisor, exactTimesDivisor, "the borrower pays at least the exact fee");
        assertLe(paid - booked, 1, "the two roundings are at most one unit apart");
        assertEq(paid == booked, exactTimesDivisor % divisor == 0, "they part only on an inexact fee");
    }
}
