// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { InterestParams, PairCreationConfig, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MAX_A, MAX_FEE_GAMMA, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { BPS, PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryCreationBoundsTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    uint64 internal constant ONE_UNDER_WAD = 1e18 - 1;

    function _create(PairCreationConfig memory config) internal returns (IUniPoolPair created_) {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (created_,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
    }

    function _expectCreateRevert(PairCreationConfig memory config, bytes4 selector) internal {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        vm.expectRevert(selector);
        factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
    }

    function _everyUpperBound() internal pure returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.fees.lpSwapFeePips = 199_999;
        config_.fees.protocolSwapFeePips = 100_000;
        config_.fees.burnFeePips = FactoryConstants.MAX_BURN_FEE_PIPS;
        config_.fees.lpSwapOutFeePips = 199_999;
        config_.fees.swapFeeGamma = uint64(MAX_FEE_GAMMA);
        config_.fees.makerFeeLentPips = uint24(PIPS);
        config_.fees.makerFeeNonLentPips = uint24(PIPS);
        config_.fees.utilizationFeeMaxPips = 100_000;
        config_.fees.utilizationKinkBps = type(uint16).max;
        config_.fees.protocolLoanFeePips = FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS;
        config_.fees.protocolFeeThresholdDigit0 = 127;
        config_.fees.protocolFeeThresholdExponent0 = 31;
        config_.fees.protocolFeeThresholdDigit1 = 127;
        config_.fees.protocolFeeThresholdExponent1 = 31;
        config_.interest.protocolInterestFeePips = FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS;
        config_.interest.optimalPointBps = uint16(BPS) - 1;
        config_.interest.interestRateBaseBps = 1;
        config_.interest.interestRateOptimalBps = 2;
        config_.interest.interestRateAddBps = FactoryConstants.MAX_INTEREST_RATE_BPS - 3;
        config_.interest.lendFactorBps = PairConstants.MAX_LEND_FACTOR_BPS;
        config_.borrowRisk.borrowLimitBps = uint16(BPS) - 1;
        config_.borrowRisk.lendBorrowBps = uint16(BPS);
        config_.borrowRisk.liquidationPenaltyBps = FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS;
        config_.borrowRisk.maxBorrowPerTickBps = FactoryConstants.MAX_BORROW_PER_TICK_BPS;
        config_.borrowRisk.maxBorrowPerTickRangeBps = FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS;
        config_.borrowRisk.tickBuffer = type(int16).max;
        config_.borrowRisk.tickRangeSize = 255;
        config_.curve.swapPriceToleranceBps = type(uint16).max - 1;
        config_.curve.ann = uint64(MAX_A);
        config_.curve.gamma = uint64(MAX_GAMMA);
        config_.curve.allowedExtraProfit = ONE_UNDER_WAD;
        config_.curve.adjustmentStep = ONE_UNDER_WAD;
        config_.curve.maTime = uint64(FactoryConstants.MAX_MA_TIME);
        config_.curve.priceDecay = FactoryConstants.MAX_PRICE_DECAY;
        config_.orders.minTokenAmountValue = type(uint128).max;
        config_.orders.maxFillTicks = PairConstants.HARD_MAX_FILL_TICKS;
    }

    function _everyLowerBound() internal pure returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.fees.lpSwapFeePips = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
        config_.fees.protocolSwapFeePips = 0;
        config_.fees.burnFeePips = 0;
        config_.fees.lpSwapOutFeePips = 0;
        config_.fees.swapFeeGamma = 0;
        config_.fees.makerFeeLentPips = 0;
        config_.fees.makerFeeNonLentPips = 0;
        config_.fees.utilizationFeeMaxPips = 0;
        config_.fees.utilizationKinkBps = uint16(BPS);
        config_.fees.protocolLoanFeePips = 0;
        config_.interest.protocolInterestFeePips = 0;
        config_.interest.optimalPointBps = 1;
        config_.interest.interestRateBaseBps = 0;
        config_.interest.interestRateOptimalBps = 0;
        config_.interest.interestRateAddBps = 0;
        config_.interest.lendFactorBps = 0;
        config_.borrowRisk.borrowLimitBps = 0;
        config_.borrowRisk.lendBorrowBps = 0;
        config_.borrowRisk.liquidationPenaltyBps = 1;
        config_.borrowRisk.maxBorrowPerTickBps = 0;
        config_.borrowRisk.maxBorrowPerTickRangeBps = 0;
        config_.borrowRisk.tickBuffer = 2;
        config_.borrowRisk.tickRangeSize = 1;
        config_.curve.swapPriceToleranceBps = FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS;
        config_.curve.ann = uint64(MIN_A);
        config_.curve.gamma = uint64(MIN_GAMMA);
        config_.curve.allowedExtraProfit = 0;
        config_.curve.adjustmentStep = 0;
        config_.curve.maTime = uint64(FactoryConstants.MIN_MA_TIME);
        config_.curve.priceDecay = 1;
        config_.orders.minTokenAmountValue = FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
        config_.orders.maxFillTicks = 1;
    }

    function _assertFeesWired(IUniPoolPair created, PairCreationConfig memory config) internal view {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = created.getFeesPips();
        assertEq(lpSwapFeePips, config.fees.lpSwapFeePips, "lpSwapFeePips");
        assertEq(protocolSwapFeePips, config.fees.protocolSwapFeePips, "protocolSwapFeePips");
        assertEq(burnFeePips, config.fees.burnFeePips, "burnFeePips");
        (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = created.getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, config.fees.lpSwapOutFeePips, "lpSwapOutFeePips");
        assertEq(swapFeeGamma, config.fees.swapFeeGamma, "swapFeeGamma");
        (uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) = created.getMakerFeesPips();
        assertEq(makerFeeLentPips, config.fees.makerFeeLentPips, "makerFeeLentPips");
        assertEq(makerFeeNonLentPips, config.fees.makerFeeNonLentPips, "makerFeeNonLentPips");
        (uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) = created.getUtilizationFee();
        assertEq(utilizationFeeMaxPips, config.fees.utilizationFeeMaxPips, "utilizationFeeMaxPips");
        assertEq(utilizationKinkBps, config.fees.utilizationKinkBps, "utilizationKinkBps");
    }

    function _assertSideFeesWired(IUniPoolPair created, PairCreationConfig memory config) internal view {
        (uint24 loanFee0, uint24 loanFee1) = created.getProtocolLoanFeesPips();
        assertEq(loanFee0, config.fees.protocolLoanFeePips, "protocolLoanFeePips of token0");
        assertEq(loanFee1, config.fees.protocolLoanFeePips, "protocolLoanFeePips of token1");
        (uint256 threshold0, uint256 threshold1) = created.getProtocolFeeThresholds();
        assertEq(
            threshold0,
            uint256(config.fees.protocolFeeThresholdDigit0) * 10 ** config.fees.protocolFeeThresholdExponent0,
            "token0 fee threshold"
        );
        assertEq(
            threshold1,
            uint256(config.fees.protocolFeeThresholdDigit1) * 10 ** config.fees.protocolFeeThresholdExponent1,
            "token1 fee threshold"
        );
    }

    function _assertRatesWired(InterestParams memory params, PairCreationConfig memory config) internal pure {
        assertEq(params.protocolInterestFeePips, config.interest.protocolInterestFeePips, "protocolInterestFeePips");
        assertEq(params.optimalPointBps, config.interest.optimalPointBps, "optimalPointBps");
        assertEq(params.interestRateBaseBps, config.interest.interestRateBaseBps, "interestRateBaseBps");
        assertEq(params.interestRateOptimalBps, config.interest.interestRateOptimalBps, "interestRateOptimalBps");
        assertEq(params.interestRateAddBps, config.interest.interestRateAddBps, "interestRateAddBps");
    }

    function _assertInterestAndRiskWired(IUniPoolPair created, PairCreationConfig memory config) internal view {
        (InterestParams memory params0, InterestParams memory params1) = created.getInterestParams();
        _assertRatesWired(params0, config);
        _assertRatesWired(params1, config);
        assertEq(created.getLendFactor(true), config.interest.lendFactorBps, "lendFactorBps of token0");
        assertEq(created.getLendFactor(false), config.interest.lendFactorBps, "lendFactorBps of token1");
        assertEq(created.getBorrowLimitBps(), config.borrowRisk.borrowLimitBps, "borrowLimitBps");
        assertEq(created.getLendBorrowBps(), config.borrowRisk.lendBorrowBps, "lendBorrowBps");
        assertEq(created.getLiquidationPenaltyBps(), config.borrowRisk.liquidationPenaltyBps, "liquidationPenaltyBps");
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = created.getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, config.borrowRisk.maxBorrowPerTickBps, "maxBorrowPerTickBps");
        assertEq(maxBorrowPerTickRangeBps, config.borrowRisk.maxBorrowPerTickRangeBps, "maxBorrowPerTickRangeBps");
        assertEq(created.getTickBuffer(), config.borrowRisk.tickBuffer, "tickBuffer");
        (,,, uint16 tickRangeSize) = created.getTickGrid();
        assertEq(tickRangeSize, config.borrowRisk.tickRangeSize, "tickRangeSize");
    }

    function _assertCurveAndOrdersWired(IUniPoolPair created, PairCreationConfig memory config) internal view {
        assertEq(created.getSwapPriceToleranceBps(), config.curve.swapPriceToleranceBps, "swapPriceToleranceBps");
        (uint64 ann, uint64 gamma,,,,) = created.getCurveParams();
        assertEq(ann, config.curve.ann, "ann");
        assertEq(gamma, config.curve.gamma, "gamma");
        (uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) = created.getRepegParams();
        assertEq(allowedExtraProfit, config.curve.allowedExtraProfit, "allowedExtraProfit");
        assertEq(adjustmentStep, config.curve.adjustmentStep, "adjustmentStep");
        assertEq(maTime, config.curve.maTime, "maTime");
        assertEq(created.getPriceDecay(), config.curve.priceDecay, "priceDecay");
        (uint128 minTokenAmount0, uint128 minTokenAmount1) = created.getMinTokenAmounts();
        assertEq(minTokenAmount0, config.orders.minTokenAmountValue, "minTokenAmount of token0");
        assertEq(minTokenAmount1, config.orders.minTokenAmountValue, "minTokenAmount of token1");
        (uint16 minFillTicks, uint16 maxFillTicks) = created.getFillTicks();
        assertEq(minFillTicks, 0, "minFillTicks");
        assertEq(maxFillTicks, config.orders.maxFillTicks, "maxFillTicks");
    }

    function _assertWired(IUniPoolPair created, PairCreationConfig memory config) internal view {
        _assertFeesWired(created, config);
        _assertSideFeesWired(created, config);
        _assertInterestAndRiskWired(created, config);
        _assertCurveAndOrdersWired(created, config);
        assertEq(created.getPausedMask(), PairConstants.PAUSE_ALL, "born paused");
        (uint256 reserve0, uint256 reserve1) = created.getReserves();
        assertEq(reserve0, GENESIS, "token0 genesis reserve");
        assertEq(reserve1, GENESIS, "token1 genesis reserve");
    }

    function test_createPairWithConfig_acceptsEveryUpperBoundExactly() public {
        PairCreationConfig memory config = _everyUpperBound();
        assertEq(
            uint256(config.fees.lpSwapOutFeePips) + config.fees.protocolSwapFeePips + config.fees.utilizationFeeMaxPips,
            uint256(FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS) - 1,
            "the worst-case fee sits one pip under the penalty and the combined cap"
        );

        _assertWired(_create(config), config);
    }

    function test_createPairWithConfig_acceptsEveryLowerBoundExactly() public {
        PairCreationConfig memory config = _everyLowerBound();
        assertEq(
            factory.minTickBuffer(OnePercentGrid.TIER, config),
            uint256(uint16(config.borrowRisk.tickBuffer)),
            "the buffer sits exactly on its minimum"
        );

        _assertWired(_create(config), config);
    }

    function test_createPairWithConfig_refusesOnePastEachBoundOfTheExtremeConfigs() public {
        PairCreationConfig memory config = _everyUpperBound();
        config.fees.utilizationFeeMaxPips += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);

        config = _everyUpperBound();
        config.interest.interestRateAddBps += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxInterest.selector);

        config = _everyUpperBound();
        config.fees.lpSwapOutFeePips -= 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);

        config = _everyUpperBound();
        config.curve.allowedExtraProfit += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);

        config = _everyUpperBound();
        config.curve.adjustmentStep += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);

        config = _everyUpperBound();
        config.curve.maTime += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);

        config = _everyUpperBound();
        config.curve.priceDecay += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidPriceDecay.selector);

        config = _everyUpperBound();
        config.interest.lendFactorBps += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config = _everyUpperBound();
        config.borrowRisk.lendBorrowBps += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config = _everyUpperBound();
        config.borrowRisk.borrowLimitBps += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config = _everyUpperBound();
        config.interest.optimalPointBps += 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config = _everyLowerBound();
        config.interest.optimalPointBps = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolZeroOptimalPoint.selector);

        config = _everyLowerBound();
        config.borrowRisk.tickBuffer -= 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);

        config = _everyLowerBound();
        config.borrowRisk.liquidationPenaltyBps = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);

        config = _everyLowerBound();
        config.curve.swapPriceToleranceBps -= 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidSwapPriceTolerance.selector);

        config = _everyLowerBound();
        config.fees.utilizationKinkBps -= 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap.selector);
    }

    function test_createPairWithConfig_revertsTypedWhenTheRateLegsCarryPastUint32() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.interest.interestRateBaseBps = type(uint32).max;
        config.interest.interestRateOptimalBps = type(uint32).max;
        config.interest.interestRateAddBps = type(uint32).max;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxInterest.selector);

        config.interest.interestRateOptimalBps = 1;
        config.interest.interestRateAddBps = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxInterest.selector);

        config.interest.interestRateBaseBps = 0;
        config.interest.interestRateOptimalBps = type(uint32).max;
        config.interest.interestRateAddBps = 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxInterest.selector);
    }

    function test_setInterestRates_revertsTypedWhenTheRateLegsCarryPastUint32() public {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        InterestParams memory params = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: 9000,
            interestRateBaseBps: type(uint32).max,
            interestRateOptimalBps: type(uint32).max,
            interestRateAddBps: type(uint32).max
        });
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxInterest.selector);
        factory.setInterestRates(params, tokens);

        params.interestRateOptimalBps = 1;
        params.interestRateAddBps = 0;
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxInterest.selector);
        factory.setInterestRates(params, tokens);

        params.interestRateBaseBps = 0;
        params.interestRateOptimalBps = type(uint32).max;
        params.interestRateAddBps = 1;
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxInterest.selector);
        factory.setInterestRates(params, tokens);

        (InterestParams memory stored,) = IUniPoolPair(address(pair)).getInterestParams();
        assertEq(stored.interestRateBaseBps, 0, "a refused curve leaves the base rate");
        assertEq(stored.interestRateOptimalBps, 1500, "a refused curve leaves the optimal rate");
        assertEq(stored.interestRateAddBps, 18_500, "a refused curve leaves the add rate");
    }
}
