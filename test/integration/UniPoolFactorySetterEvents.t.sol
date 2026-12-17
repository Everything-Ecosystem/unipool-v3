// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { InterestParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolCapacityModelCurve } from "../../src/models/UniPoolCapacityModelCurve.sol";
import { deployUniPoolCapacityModelCurve } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactorySetterEventsTest is UniPoolPairFillFixture {
    address internal next = address(0xC011EC7);

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _side(bool isToken0) internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: _views(), isToken0: isToken0 });
    }

    function _bothSides() internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](2);
        tokens_[0] = PairToken({ pair: _views(), isToken0: true });
        tokens_[1] = PairToken({ pair: _views(), isToken0: false });
    }

    function _expectPairEvent() internal {
        vm.expectEmit(true, true, true, true, address(pair));
    }

    function _rates(uint24 fee, uint16 optimalPoint, uint32 base, uint32 optimal, uint32 add)
        internal
        pure
        returns (InterestParams memory params_)
    {
        params_ = InterestParams({
            protocolInterestFeePips: fee,
            optimalPointBps: optimalPoint,
            interestRateBaseBps: base,
            interestRateOptimalBps: optimal,
            interestRateAddBps: add
        });
    }

    function _startRamp(uint64 futureAnn, uint64 futureGamma) internal returns (uint64 futureTime_) {
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        futureTime_ = uint64(vm.getBlockTimestamp() + 2 days);
        factory.rampAGamma(futureAnn, futureGamma, futureTime_, _pairs());
    }

    function test_setFees_emitsTheThreeFeesAndEachSidesThreshold() public {
        _expectPairEvent();
        emit IUniPoolPairCore.FeesUpdated(40_000, 6000, 2500);
        _expectPairEvent();
        emit IUniPoolPairCore.ProtocolFeeThresholdsUpdated(3e5, 7e9);
        factory.setFees(40_000, 6000, 2500, 3, 5, 7, 9, _pairs());
    }

    function test_setProtocolLoanFeePips_emitsTheFeeUnderTheTokenOfEachListedSide() public {
        _expectPairEvent();
        emit IUniPoolPairCore.LoanFeeUpdated(address(token0), 900);
        _expectPairEvent();
        emit IUniPoolPairCore.LoanFeeUpdated(address(token1), 900);
        factory.setProtocolLoanFeePips(900, _bothSides());

        _expectPairEvent();
        emit IUniPoolPairCore.LoanFeeUpdated(address(token1), 450);
        factory.setProtocolLoanFeePips(450, _side(false));

        (uint24 loanFee0, uint24 loanFee1) = _views().getProtocolLoanFeesPips();
        assertEq(loanFee0, 900, "token0 keeps the fee of the first call");
        assertEq(loanFee1, 450, "token1 takes the fee of its own call");
    }

    function test_setInterestRates_emitsEveryRateUnderTheTokenOfTheSide() public {
        _expectPairEvent();
        emit IUniPoolPairCore.InterestRatesUpdated(address(token1), 123_456, 7777, 11, 2222, 33_333);
        factory.setInterestRates(_rates(123_456, 7777, 11, 2222, 33_333), _side(false));

        _expectPairEvent();
        emit IUniPoolPairCore.InterestRatesUpdated(address(token0), 654_321, 4444, 22, 3333, 44_444);
        factory.setInterestRates(_rates(654_321, 4444, 22, 3333, 44_444), _side(true));

        (InterestParams memory params0, InterestParams memory params1) = _views().getInterestParams();
        assertEq(params0.protocolInterestFeePips, 654_321, "token0 fee");
        assertEq(params0.interestRateAddBps, 44_444, "token0 add rate");
        assertEq(params1.protocolInterestFeePips, 123_456, "token1 fee");
        assertEq(params1.interestRateAddBps, 33_333, "token1 add rate");
    }

    function test_setBorrowLimitBps_emitsTheLimit() public {
        _expectPairEvent();
        emit IUniPoolPairCore.BorrowLimitBpsUpdated(7123);
        factory.setBorrowLimitBps(7123, _pairs());
    }

    function test_setLiquidationPenaltyBps_emitsThePenalty() public {
        _expectPairEvent();
        emit IUniPoolPairCore.LiquidationPenaltyBpsUpdated(1234);
        factory.setLiquidationPenaltyBps(1234, _pairs());
    }

    function test_setMaxBorrowPerTickAndRange_emitsTheTickCapThenTheRangeCap() public {
        _expectPairEvent();
        emit IUniPoolPairCore.MaxBorrowPerTickAndRangeUpdated(12_345, 6789);
        factory.setMaxBorrowPerTickAndRange(12_345, 6789, _pairs());
    }

    function test_setTickBuffer_emitsTheBuffer() public {
        _expectPairEvent();
        emit IUniPoolPairCore.TickBufferUpdated(13);
        factory.setTickBuffer(13, _pairs());
    }

    function test_setSwapPriceToleranceBps_emitsTheTolerance() public {
        _expectPairEvent();
        emit IUniPoolPairCore.SwapPriceToleranceBpsUpdated(1123);
        factory.setSwapPriceToleranceBps(1123, _pairs());
    }

    function test_rampAGamma_emitsTheLiveCurveItStartsFromAndItsTarget() public {
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        uint64 futureTime = uint64(vm.getBlockTimestamp() + 2 days);

        _expectPairEvent();
        emit IUniPoolPairCore.AGammaRampStarted(
            DefaultPairConfig.ANN,
            DefaultPairConfig.GAMMA,
            DefaultPairConfig.ANN * 2,
            DefaultPairConfig.GAMMA / 2,
            futureTime
        );
        factory.rampAGamma(DefaultPairConfig.ANN * 2, DefaultPairConfig.GAMMA / 2, futureTime, _pairs());

        (
            uint64 initialAnn,
            uint64 initialGamma,
            uint64 futureAnn,
            uint64 futureGamma,
            uint64 initialTime,
            uint64 futureAGammaTime
        ) = _views().getAGammaRampState();
        assertEq(initialAnn, DefaultPairConfig.ANN, "initial ann");
        assertEq(initialGamma, DefaultPairConfig.GAMMA, "initial gamma");
        assertEq(futureAnn, DefaultPairConfig.ANN * 2, "future ann");
        assertEq(futureGamma, DefaultPairConfig.GAMMA / 2, "future gamma");
        assertEq(initialTime, vm.getBlockTimestamp(), "start time");
        assertEq(futureAGammaTime, futureTime, "end time");
    }

    function test_rampAGamma_aRedirectEmitsTheInterpolatedCurveAsItsStart() public {
        _startRamp(DefaultPairConfig.ANN * 2, DefaultPairConfig.GAMMA / 2);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (uint64 annNow, uint64 gammaNow,,,,) = _views().getCurveParams();
        assertEq(annNow, DefaultPairConfig.ANN * 3 / 2, "half way on ann");
        assertEq(gammaNow, DefaultPairConfig.GAMMA * 3 / 4, "half way on gamma");
        uint64 futureTime = uint64(vm.getBlockTimestamp() + 3 days);

        _expectPairEvent();
        emit IUniPoolPairCore.AGammaRampStarted(annNow, gammaNow, DefaultPairConfig.ANN, gammaNow, futureTime);
        factory.rampAGamma(DefaultPairConfig.ANN, gammaNow, futureTime, _pairs());
    }

    function test_stopRampAGamma_emitsTheCurveItFreezesAt() public {
        _startRamp(DefaultPairConfig.ANN * 2, DefaultPairConfig.GAMMA / 2);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        (uint64 annNow, uint64 gammaNow,,,,) = _views().getCurveParams();
        assertEq(annNow, DefaultPairConfig.ANN * 5 / 4, "a quarter of the way on ann");
        assertEq(gammaNow, DefaultPairConfig.GAMMA * 7 / 8, "a quarter of the way on gamma");

        _expectPairEvent();
        emit IUniPoolPairCore.AGammaRampStopped(annNow, gammaNow);
        factory.stopRampAGamma(_pairs());

        vm.warp(vm.getBlockTimestamp() + 2 days);
        (uint64 annLater, uint64 gammaLater,,,,) = _views().getCurveParams();
        assertEq(annLater, annNow, "ann stays where the stop froze it");
        assertEq(gammaLater, gammaNow, "gamma stays where the stop froze it");
    }

    function test_announceParams_emitsEveryParameterAtItsStoredValueInSetterOrder() public {
        UniPoolCapacityModelCurve model = deployUniPoolCapacityModelCurve();
        IUniPoolPair[] memory pairs = _pairs();
        factory.setCapacityModel(address(model), pairs);
        factory.setFeeCollector(next, pairs);
        factory.setTickBuffer(30, pairs);
        factory.setFees(40_000, 6000, 2500, 3, 5, 7, 9, pairs);
        factory.setDynamicFee(55_000, 2.3e14, pairs);
        factory.setMakerFees(100_700, 901_100, pairs);
        factory.setUtilizationFee(1700, 10_009, pairs);
        factory.setProtocolLoanFeePips(111, _side(true));
        factory.setProtocolLoanFeePips(222, _side(false));
        factory.setInterestRates(_rates(100_001, 8001, 1, 1501, 18_501), _side(true));
        factory.setInterestRates(_rates(200_002, 7002, 2, 2502, 28_502), _side(false));
        factory.setLendFactor(11_000, _side(true));
        factory.setLendFactor(12_000, _side(false));
        factory.setBorrowLimitBps(8001, pairs);
        factory.setLendBorrowBps(9007, pairs);
        factory.setLiquidationPenaltyBps(2000, pairs);
        factory.setMaxBorrowPerTickAndRange(20_017, 5261, pairs);
        factory.setTickRangeSize(23, pairs);
        factory.setSwapPriceToleranceBps(1013, pairs);
        factory.setRepegParams(1e12, 1e15, 433, pairs);
        factory.setPriceDecay(240, pairs);
        factory.setMinTokenAmount(true, 3e15, pairs);
        factory.setMinTokenAmount(false, 4e15, pairs);
        factory.setLentOrderFactor(7000, pairs);
        factory.setFillTicks(2, 23, pairs);
        factory.pause(PairConstants.PAUSE_SWAP, pairs);

        _expectPairEvent();
        emit IUniPoolPairCore.TickGridSet(OnePercentGrid.LN_BASE, OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK);
        _expectPairEvent();
        emit IUniPoolPairCore.CapacityModelUpdated(address(model));
        _expectPairEvent();
        emit IUniPoolPairCore.FeeCollectorUpdated(next);
        _expectPairEvent();
        emit IUniPoolPairCore.FeesUpdated(40_000, 6000, 2500);
        _expectPairEvent();
        emit IUniPoolPairCore.ProtocolFeeThresholdsUpdated(3e5, 7e9);
        _expectPairEvent();
        emit IUniPoolPairCore.DynamicFeeUpdated(55_000, 2.3e14);
        _expectPairEvent();
        emit IUniPoolPairCore.MakerFeesUpdated(100_700, 901_100);
        _expectPairEvent();
        emit IUniPoolPairCore.UtilizationFeeUpdated(1700, 10_009);
        _expectPairEvent();
        emit IUniPoolPairCore.LoanFeeUpdated(address(token0), 111);
        _expectPairEvent();
        emit IUniPoolPairCore.LoanFeeUpdated(address(token1), 222);
        _expectPairEvent();
        emit IUniPoolPairCore.InterestRatesUpdated(address(token0), 100_001, 8001, 1, 1501, 18_501);
        _expectPairEvent();
        emit IUniPoolPairCore.InterestRatesUpdated(address(token1), 200_002, 7002, 2, 2502, 28_502);
        _expectPairEvent();
        emit IUniPoolPairCore.LendFactorUpdated(true, 11_000);
        _expectPairEvent();
        emit IUniPoolPairCore.LendFactorUpdated(false, 12_000);
        _expectPairEvent();
        emit IUniPoolPairCore.BorrowLimitBpsUpdated(8001);
        _expectPairEvent();
        emit IUniPoolPairCore.LendBorrowBpsUpdated(9007);
        _expectPairEvent();
        emit IUniPoolPairCore.LiquidationPenaltyBpsUpdated(2000);
        _expectPairEvent();
        emit IUniPoolPairCore.MaxBorrowPerTickAndRangeUpdated(20_017, 5261);
        _expectPairEvent();
        emit IUniPoolPairCore.TickBufferUpdated(30);
        _expectPairEvent();
        emit IUniPoolPairCore.TickRangeSizeUpdated(23);
        _expectPairEvent();
        emit IUniPoolPairCore.SwapPriceToleranceBpsUpdated(1013);
        _expectPairEvent();
        emit IUniPoolPairCore.AGammaRampStopped(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        _expectPairEvent();
        emit IUniPoolPairCore.RepegParamsUpdated(1e12, 1e15, 433);
        _expectPairEvent();
        emit IUniPoolPairCore.PriceDecayUpdated(240);
        _expectPairEvent();
        emit IUniPoolPairCore.MinTokenAmountUpdated(true, 3e15);
        _expectPairEvent();
        emit IUniPoolPairCore.MinTokenAmountUpdated(false, 4e15);
        _expectPairEvent();
        emit IUniPoolPairCore.LentOrderFactorUpdated(7000);
        _expectPairEvent();
        emit IUniPoolPairCore.FillTicksUpdated(2, 23);
        _expectPairEvent();
        emit IUniPoolPairCore.PausedMaskUpdated(PairConstants.PAUSE_SWAP);
        vm.prank(address(factory));
        _views().announceParams();

        vm.recordLogs();
        vm.prank(address(factory));
        _views().announceParams();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 29, "the baseline holds these events and no other");
    }

    function test_announceParams_emitsTheRampTargetOnceARampHasRun() public {
        _startRamp(DefaultPairConfig.ANN * 2, DefaultPairConfig.GAMMA / 2);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        factory.stopRampAGamma(_pairs());
        (uint64 annNow, uint64 gammaNow,,,,) = _views().getCurveParams();

        _expectPairEvent();
        emit IUniPoolPairCore.AGammaRampStopped(annNow, gammaNow);
        vm.prank(address(factory));
        _views().announceParams();
    }
}
