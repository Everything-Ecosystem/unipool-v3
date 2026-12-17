// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_FEE_GAMMA,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MAX_RAMP_TIME,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, PIPS } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../../src/libraries/UniPoolPairConstants.sol";

contract FactoryConstantsLiteralsTest is Test {
    function test_factoryConstants_feeCapsMatchTheParameterGuide() public pure {
        assertEq(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 1, "lpSwapFeePips: at least 1");
        assertEq(FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS, 400_000, "LP + protocol: at most 400000");
        assertEq(FactoryConstants.MAX_BURN_FEE_PIPS, 200_000, "burnFeePips: at most 200000");
        assertEq(FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS, 100_000, "protocolLoanFeePips: at most 100000");
        assertEq(PIPS, 1_000_000, "maker shares: at most 1000000 each");
        assertEq(MAX_FEE_GAMMA, 1e18, "swapFeeGamma: at most 1e18");
        assertEq(BPS, 10_000, "utilizationKinkBps: at least 10000");
        assertEq(PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT, 127, "threshold digit: at most 127");
        assertEq(PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT, 31, "threshold exponent: at most 31");
    }

    function test_factoryConstants_interestCapsMatchTheParameterGuide() public pure {
        assertEq(FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS, 900_000, "protocolInterestFeePips: at most 900000");
        assertEq(FactoryConstants.MAX_INTEREST_RATE_BPS, 100_000, "sum of the three rates: at most 100000");
        assertEq(PairConstants.MAX_LEND_FACTOR_BPS, 1_000_000, "lendFactorBps: at most 1000000");
    }

    function test_factoryConstants_borrowRiskCapsMatchTheParameterGuide() public pure {
        assertEq(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, 4000, "liquidationPenaltyBps: at most 4000");
        assertEq(FactoryConstants.MAX_BORROW_PER_TICK_BPS, 200_000, "maxBorrowPerTickBps: at most 200000");
        assertEq(FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS, 100_000, "maxBorrowPerTickRangeBps: at most 100000");
        assertEq(TickMath.MAX_RANGE_SIZE, 255, "tickRangeSize: 1 to 255");
        assertEq(FactoryConstants.MIN_CORRECTION_DELAY, 1, "correctionDelay: at least 1 s");
    }

    function test_factoryConstants_curveAndBandBoundsMatchTheParameterGuide() public pure {
        assertEq(MIN_A, 4000, "A: at least 0.1, in units of A times 40000");
        assertEq(MAX_A, 400_000_000, "A: at most 10000, in units of A times 40000");
        assertEq(MIN_GAMMA, 1e10, "gamma: at least 1e10");
        assertEq(MAX_GAMMA, 2e17, "gamma: at most 2e17");
        assertEq(MIN_RAMP_TIME, 86_400, "a ramp lasts, and waits, at least a day");
        assertEq(MAX_RAMP_TIME, 157_680_000, "a ramp lasts at most five years");
        assertEq(MAX_A_CHANGE, 10, "a ramp moves A by at most ten times");
        assertEq(MAX_GAMMA_CHANGE, 10, "a ramp moves gamma by at most ten times");
        assertEq(FactoryConstants.MIN_MA_TIME, 1, "maTime: at least 1 s");
        assertEq(FactoryConstants.MAX_MA_TIME, 604_800, "maTime: at most 7 days");
        assertEq(FactoryConstants.MAX_PRICE_DECAY, 3600, "priceDecay and correctionDelay: at most 3600 s");
        assertEq(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, 100, "swapPriceToleranceBps: at least 100");
    }

    function test_factoryConstants_orderBoundsMatchTheParameterGuide() public pure {
        assertEq(FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, 1e12, "minTokenAmountValue: at least 1e12");
        assertEq(FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS, 1000, "minTokenAmount: at least 1000 raw units");
        assertEq(FactoryConstants.MIN_TOKEN_DECIMALS, 6, "token decimals: at least 6");
        assertEq(FactoryConstants.MAX_TOKEN_DECIMALS, 18, "token decimals: at most 18");
        assertEq(PairConstants.HARD_MAX_FILL_TICKS, 64, "maxFillTicks: at most 64");
        assertEq(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, 100_000, "lentOrderFactorBps: at most 100000");
        assertEq(FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS, 10_000, "lentOrderFactorBps: 10000 at creation");
    }

    function test_factoryConstants_theAdminDelayIsOneDay() public pure {
        assertEq(FactoryConstants.DEFAULT_ADMIN_DELAY, 86_400, "the default admin transfer waits a day");
    }
}
