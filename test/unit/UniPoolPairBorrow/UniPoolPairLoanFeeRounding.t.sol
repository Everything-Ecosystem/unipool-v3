// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairBorrow as Borrow } from "../../../src/libraries/UniPoolPairBorrow.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract UniPoolPairLoanFeeRoundingHarness {
    function loanFee(
        uint128 amountOut,
        uint24 protocolLoanFeePips,
        uint256 lendingPrice,
        uint256 precisionBorrowed,
        uint256 precisionCollateral
    ) external pure returns (uint128 fee_) {
        (fee_,) = Borrow._calcLoanFee(
            amountOut, protocolLoanFeePips, lendingPrice, precisionBorrowed, precisionCollateral
        );
    }

    function collateral(
        uint128 amountOut,
        int24 tick,
        uint256 interestMultiplier,
        uint256 precisionBorrowed,
        uint256 precisionCollateral
    ) external pure returns (uint128 collateral_) {
        collateral_ = Borrow._calcCollateralAmount(
            amountOut, tick, interestMultiplier, RAY, 500, precisionBorrowed, precisionCollateral, OnePercentGrid.GRID
        );
    }
}

contract UniPoolPairLoanFeeRoundingTest is Test {
    uint24 internal constant MAX_PIPS = FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS;

    UniPoolPairLoanFeeRoundingHarness internal harness;

    function setUp() public {
        harness = new UniPoolPairLoanFeeRoundingHarness();
    }

    function test_calcLoanFee_aFeeUnderOneWeiAtOnePipChargesOneWei() public view {
        assertEq(harness.loanFee(1, 1, WAD, 1, 1), 1, "a millionth of a wei charges one wei");
        assertEq(harness.loanFee(999_999, 1, WAD, 1, 1), 1, "just under one wei charges one wei");
    }

    function test_calcLoanFee_anExactProductChargesNoExtraWei() public view {
        assertEq(harness.loanFee(1e6, 1, WAD, 1, 1), 1, "exactly one wei");
        assertEq(harness.loanFee(2e6, 1, WAD, 1, 1), 2, "exactly two wei");
    }

    function test_calcLoanFee_aNonDivisibleProductChargesTheFloorPlusOne() public view {
        assertEq(harness.loanFee(1e6 + 1, 1, WAD, 1, 1), 2, "one wei and a millionth charges two");
        assertEq(harness.loanFee(12_345, 1000, WAD, 1, 1), 13, "12.345 wei charges 13");
    }

    function test_calcLoanFee_aZeroRateChargesNothing() public view {
        assertEq(harness.loanFee(1, 0, WAD, 1, 1), 0, "the smallest loan at a zero rate");
        assertEq(harness.loanFee(type(uint128).max, 0, 1e36, 1e12, 1), 0, "the largest loan at a zero rate");
    }

    function test_calcLoanFee_theMaximumRateOnASixDecimalBorrowAgainstEighteenDecimalCollateral() public view {
        assertEq(harness.loanFee(1000e6, MAX_PIPS, 2e18, 1e12, 1), 200e18, "10% of 1000 at a price of 2");
        assertEq(
            harness.loanFee(1_234_567, MAX_PIPS, WAD + 1, 1e12, 1),
            123_456_700_000_000_001,
            "a fraction of a collateral wei rounds up once"
        );
    }

    function test_calcLoanFee_theMaximumRateOnAnEighteenDecimalBorrowAgainstSixDecimalCollateral() public view {
        assertEq(harness.loanFee(1000e18, MAX_PIPS, 2e18, 1, 1e12), 200e6, "10% of 1000 at a price of 2");
        assertEq(harness.loanFee(1000e18 + 1, MAX_PIPS, 2e18, 1, 1e12), 200e6 + 1, "the bridge rounds up once");
        assertEq(harness.loanFee(1, MAX_PIPS, WAD, 1, 1e12), 1, "a loan worth under a collateral wei pays one");
    }

    function test_calcCollateralAmount_atTickZeroPostsThePrincipalPlusThePenaltyRoundedUp() public view {
        assertEq(harness.collateral(1000, 0, RAY, 1, 1), 1050, "1000 at a 5% penalty");
        assertEq(harness.collateral(1001, 0, RAY, 1, 1), 1052, "1051.05 rounds up");
    }

    function test_calcCollateralAmount_bridgesThePrecisionsInsideOneCeiling() public view {
        assertEq(harness.collateral(1e6, 0, RAY, 1e12, 1), 1.05e18, "a 6-decimal loan on 18-decimal collateral");
        assertEq(harness.collateral(1e18, 0, RAY, 1, 1e12), 1.05e6, "an 18-decimal loan on 6-decimal collateral");
        assertEq(harness.collateral(1e18 + 1, 0, RAY, 1, 1e12), 1.05e6 + 1, "a fraction of a raw unit rounds up");
    }

    function test_calcCollateralAmount_aGrownMultiplierLowersTheCollateral() public view {
        assertEq(harness.collateral(1000, 0, 2 * RAY, 1, 1), 525, "the price halves at a doubled multiplier");
        assertEq(harness.collateral(1001, 0, 2 * RAY, 1, 1), 526, "525.525 rounds up");
    }

    function test_calcCollateralAmount_oneWeiAtTheGridsLowestTickPostsOneWei() public view {
        assertEq(harness.collateral(1, OnePercentGrid.MIN_TICK, RAY, 1, 1), 1, "the smallest loan posts one wei");
    }
}
