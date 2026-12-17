// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import {
    PairBorrowRiskConfig,
    PairCreationConfig,
    PairCurveConfig,
    PairFeeConfig,
    PairInterestConfig,
    PairOrderConfig
} from "../../src/UniPoolTypes.sol";
import {
    A_MULTIPLIER,
    IWAD,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../src/libraries/CryptoSwapConstants.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";

library DefaultPairConfig {
    uint24 internal constant LP_SWAP_FEE_PIPS = 42_500;
    uint24 internal constant PROTOCOL_SWAP_FEE_PIPS = 7500;
    uint24 internal constant BURN_FEE_PIPS = 1000;
    uint24 internal constant LP_SWAP_OUT_FEE_PIPS = 0;
    uint64 internal constant SWAP_FEE_GAMMA = 0;
    uint24 internal constant MAKER_FEE_LENT_PIPS = 0;
    uint24 internal constant MAKER_FEE_NON_LENT_PIPS = 0;
    uint24 internal constant UTILIZATION_FEE_MAX_PIPS = 0;
    uint16 internal constant UTILIZATION_KINK_BPS = 10_000;
    uint24 internal constant PROTOCOL_LOAN_FEE_PIPS = 100;
    uint8 internal constant PROTOCOL_FEE_THRESHOLD_DIGIT = 0;
    uint8 internal constant PROTOCOL_FEE_THRESHOLD_EXPONENT = 0;

    uint24 internal constant PROTOCOL_INTEREST_FEE_PIPS = 150_000;
    uint16 internal constant OPTIMAL_POINT_BPS = 9000;
    uint32 internal constant INTEREST_RATE_BASE_BPS = 0;
    uint32 internal constant INTEREST_RATE_OPTIMAL_BPS = 1500;
    uint32 internal constant INTEREST_RATE_ADD_BPS = 18_500;
    uint32 internal constant LEND_FACTOR_BPS = 10_000;

    uint16 internal constant BORROW_LIMIT_BPS = 8500;
    uint16 internal constant LEND_BORROW_BPS = 9000;
    uint16 internal constant LIQUIDATION_PENALTY_BPS = 1500;
    uint32 internal constant MAX_BORROW_PER_TICK_BPS = 20_000;
    uint32 internal constant MAX_BORROW_PER_TICK_RANGE_BPS = 5250;
    int16 internal constant TICK_BUFFER = 12;
    int16 internal constant UNGUARDED_TICK_BUFFER = 4;
    // the factory's, not the pair's: the test factories run on 12 s blocks, the delay TICK_BUFFER is sized for
    uint64 internal constant CORRECTION_DELAY = 12;
    uint16 internal constant TICK_RANGE_SIZE = 10;

    uint16 internal constant SWAP_PRICE_TOLERANCE_BPS = 1000;
    uint64 internal constant ANN = 100 * 4 * 10_000;
    uint64 internal constant GAMMA = 1e16;
    uint64 internal constant ALLOWED_EXTRA_PROFIT = 2 * 10 ** 12;
    uint64 internal constant ADJUSTMENT_STEP = 2 * 10 ** 15;
    uint64 internal constant MA_TIME = 866;
    uint64 internal constant PRICE_DECAY = 120;

    uint128 internal constant MIN_TOKEN_AMOUNT_VALUE = 1e15;
    uint16 internal constant MAX_FILL_TICKS = 8;
}

library CurvePreset {
    uint64 internal constant GAMMA_KNEE_ANN = uint64(1000 * 4 * A_MULTIPLIER);
    uint64 internal constant GAMMA_KNEE = uint64(MAX_GAMMA_SMALL);
    uint64 internal constant PAST_GAMMA_KNEE = uint64(MAX_GAMMA_SMALL) + 1;

    uint64 internal constant CONCENTRATED_ANN = uint64(300 * 4 * A_MULTIPLIER);
    uint64 internal constant CONCENTRATED_GAMMA = 2.5e16;
    uint64 internal constant VERY_CONCENTRATED_ANN = uint64(1000 * 4 * A_MULTIPLIER);
    uint64 internal constant VERY_CONCENTRATED_GAMMA = 4.5e16;
    uint64 internal constant EXTREMELY_CONCENTRATED_ANN = uint64(3000 * 4 * A_MULTIPLIER);
    uint64 internal constant EXTREMELY_CONCENTRATED_GAMMA = 9.5e16;

    string internal constant SEED_ENV = "UNIPOOL_V3_CURVE_SEED";
}

library GridPreset {
    uint24 internal constant FINEST_TIER = 17;
    uint24 internal constant BASIS_POINT_TIER = 100;
    uint24 internal constant FIVE_BASIS_POINT_TIER = 500;
    uint24 internal constant TEN_BASIS_POINT_TIER = 1000;
    uint24 internal constant THIRTY_BASIS_POINT_TIER = 3000;
    uint24 internal constant ONE_PERCENT_TIER = 10_000;
}

function defaultPairCreationConfig() pure returns (PairCreationConfig memory config_) {
    config_ = PairCreationConfig({
        fees: PairFeeConfig({
            lpSwapFeePips: DefaultPairConfig.LP_SWAP_FEE_PIPS,
            protocolSwapFeePips: DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS,
            burnFeePips: DefaultPairConfig.BURN_FEE_PIPS,
            lpSwapOutFeePips: DefaultPairConfig.LP_SWAP_OUT_FEE_PIPS,
            swapFeeGamma: DefaultPairConfig.SWAP_FEE_GAMMA,
            makerFeeLentPips: DefaultPairConfig.MAKER_FEE_LENT_PIPS,
            makerFeeNonLentPips: DefaultPairConfig.MAKER_FEE_NON_LENT_PIPS,
            utilizationFeeMaxPips: DefaultPairConfig.UTILIZATION_FEE_MAX_PIPS,
            utilizationKinkBps: DefaultPairConfig.UTILIZATION_KINK_BPS,
            protocolLoanFeePips: DefaultPairConfig.PROTOCOL_LOAN_FEE_PIPS,
            protocolFeeThresholdDigit0: DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_DIGIT,
            protocolFeeThresholdExponent0: DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_EXPONENT,
            protocolFeeThresholdDigit1: DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_DIGIT,
            protocolFeeThresholdExponent1: DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_EXPONENT
        }),
        interest: PairInterestConfig({
            protocolInterestFeePips: DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
            optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
            interestRateBaseBps: DefaultPairConfig.INTEREST_RATE_BASE_BPS,
            interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
            interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS,
            lendFactorBps: DefaultPairConfig.LEND_FACTOR_BPS
        }),
        borrowRisk: PairBorrowRiskConfig({
            borrowLimitBps: DefaultPairConfig.BORROW_LIMIT_BPS,
            lendBorrowBps: DefaultPairConfig.LEND_BORROW_BPS,
            liquidationPenaltyBps: DefaultPairConfig.LIQUIDATION_PENALTY_BPS,
            maxBorrowPerTickBps: DefaultPairConfig.MAX_BORROW_PER_TICK_BPS,
            maxBorrowPerTickRangeBps: DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
            tickBuffer: DefaultPairConfig.TICK_BUFFER,
            tickRangeSize: DefaultPairConfig.TICK_RANGE_SIZE
        }),
        curve: PairCurveConfig({
            swapPriceToleranceBps: DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS,
            ann: DefaultPairConfig.ANN,
            gamma: DefaultPairConfig.GAMMA,
            allowedExtraProfit: DefaultPairConfig.ALLOWED_EXTRA_PROFIT,
            adjustmentStep: DefaultPairConfig.ADJUSTMENT_STEP,
            maTime: DefaultPairConfig.MA_TIME,
            priceDecay: DefaultPairConfig.PRICE_DECAY
        }),
        orders: PairOrderConfig({
            minTokenAmountValue: DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE,
            maxFillTicks: DefaultPairConfig.MAX_FILL_TICKS
        })
    });
}

function unguardedPairCreationConfig() pure returns (PairCreationConfig memory config_) {
    config_ = defaultPairCreationConfig();
    config_.curve.swapPriceToleranceBps = type(uint16).max;
    config_.borrowRisk.tickBuffer = DefaultPairConfig.UNGUARDED_TICK_BUFFER;
}

function ceilingCurvePairCreationConfig() pure returns (PairCreationConfig memory config_) {
    config_ = defaultPairCreationConfig();
    config_.curve.ann = uint64(MAX_A);
    config_.curve.gamma = uint64(MAX_GAMMA);
}

function unguardedCeilingCurvePairCreationConfig() pure returns (PairCreationConfig memory config_) {
    config_ = ceilingCurvePairCreationConfig();
    config_.curve.swapPriceToleranceBps = type(uint16).max;
    config_.borrowRisk.tickBuffer = DefaultPairConfig.UNGUARDED_TICK_BUFFER;
}

function withCurve(PairCreationConfig memory config, uint64 ann, uint64 gamma)
    pure
    returns (PairCreationConfig memory config_)
{
    config_ = config;
    config_.curve.ann = ann;
    config_.curve.gamma = gamma;
}

function logUniform(uint256 seed, uint256 lo, uint256 hi) pure returns (uint256 v_) {
    int256 lnLo = FixedPointMathLib.lnWad(SafeCastLib.toInt256(lo * WAD));
    int256 lnHi = FixedPointMathLib.lnWad(SafeCastLib.toInt256(hi * WAD));
    int256 lnV = lnLo + (lnHi - lnLo) * SafeCastLib.toInt256(seed % (WAD + 1)) / IWAD;
    v_ = FixedPointMathLib.clamp(SafeCastLib.toUint256(FixedPointMathLib.expWad(lnV)) / WAD, lo, hi);
}

function withCurveUnguarded(PairCreationConfig memory config, uint64 ann, uint64 gamma)
    pure
    returns (PairCreationConfig memory config_)
{
    config_ = withCurve(config, ann, gamma);
    config_.curve.swapPriceToleranceBps = type(uint16).max;
}

function randomTier(uint256 seed) pure returns (uint24 tier_) {
    tier_ = uint24(logUniform(seed, GridPreset.FINEST_TIER, GridPreset.ONE_PERCENT_TIER));
}

function randomCurve(uint256 seed) pure returns (uint64 ann_, uint64 gamma_) {
    ann_ = uint64(logUniform(seed, MIN_A, MAX_A));
    gamma_ = uint64(logUniform(uint256(keccak256(abi.encode(seed))), MIN_GAMMA, MAX_GAMMA));
}
