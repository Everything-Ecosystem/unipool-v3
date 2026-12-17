// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, InterestParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactorySettlesAtTheOldValueTest is UniPoolPairFillFixture {
    uint256 internal constant WINDOW = 30 days;
    int16 internal constant FAR_OFFSET = 40;

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _token1Side() internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: _views(), isToken0: false });
    }

    function _openToken1LoanAndLetAWindowPass() internal {
        BorrowParams memory params = _token1BorrowParams(borrower, 1, FAR_OFFSET);
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(params.loanParams.liquidationTick, false);
        uint128 amount = uint128(FixedPointMathLib.min(onTick, inRange) / 2);
        (, uint128 minTokenAmount1) = _views().getMinTokenAmounts();
        assertGt(amount, minTokenAmount1, "the tick admits a loan");
        _openToken1Loan(borrower, amount, FAR_OFFSET);
        vm.warp(vm.getBlockTimestamp() + WINDOW);
    }

    function _multiplierAWindowLaterWithoutAChange() internal returns (uint256 multiplier_) {
        uint256 snapshot = vm.snapshotState();
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + WINDOW);
        multiplier_ = _views().previewInterestMultiplier1(vm.getBlockTimestamp());
        vm.revertToState(snapshot);
    }

    function _bandAfterAnUpdate(uint256 wait) internal returns (uint256 priceBuy_, uint256 priceSell_) {
        uint256 snapshot = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + wait);
        pair.updateState();
        (priceBuy_, priceSell_) = _views().getPriceBand();
        vm.revertToState(snapshot);
    }

    function _pushTheSpotAndWaitHalfTheDecayWindow() internal {
        _swapToken0Out(40_000e18);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY / 2);
    }

    function test_setInterestRates_chargesTheElapsedWindowAtTheOldRates() public {
        _openToken1LoanAndLetAWindowPass();
        uint256 settled = _views().previewInterestMultiplier1(vm.getBlockTimestamp());
        assertGt(settled, RAY, "the old rates charged the window");
        uint256 oldPath = _multiplierAWindowLaterWithoutAChange();

        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
                optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                interestRateBaseBps: 5000,
                interestRateOptimalBps: 15_000,
                interestRateAddBps: 60_000
            }),
            _token1Side()
        );

        assertEq(_views().getInterestMultiplier1(), settled, "the elapsed window is charged at the old rates");
        assertEq(_views().getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the window is settled");
        assertEq(_views().getInterestMultiplier0(), RAY, "the side without a loan does not move");

        vm.warp(vm.getBlockTimestamp() + WINDOW);
        assertGt(
            _views().previewInterestMultiplier1(vm.getBlockTimestamp()), oldPath, "the new rates apply from the change"
        );
    }

    function test_setInterestRates_aCutChargesTheElapsedWindowAtTheOldRates() public {
        _openToken1LoanAndLetAWindowPass();
        uint256 settled = _views().previewInterestMultiplier1(vm.getBlockTimestamp());
        uint256 oldPath = _multiplierAWindowLaterWithoutAChange();

        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
                optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                interestRateBaseBps: 0,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            _token1Side()
        );

        assertEq(_views().getInterestMultiplier1(), settled, "a cut does not refund the elapsed window");
        vm.warp(vm.getBlockTimestamp() + WINDOW);
        uint256 later = _views().previewInterestMultiplier1(vm.getBlockTimestamp());
        assertEq(later, settled, "a zero curve charges nothing from the change");
        assertLt(later, oldPath, "where the old rates would have kept charging");
    }

    function test_setBorrowLimitBps_chargesTheElapsedWindowAtTheOldLimit() public {
        _openToken1LoanAndLetAWindowPass();
        uint256 settled = _views().previewInterestMultiplier1(vm.getBlockTimestamp());
        assertGt(settled, RAY, "the old limit priced the window");
        uint256 oldPath = _multiplierAWindowLaterWithoutAChange();
        pair.updateState();
        uint256 rateBefore = _views().calcVariableInterestRate1();

        factory.setBorrowLimitBps(1000, _pairs());

        assertEq(_views().getInterestMultiplier1(), settled, "the elapsed window is charged at the old limit");
        assertGt(_views().calcVariableInterestRate1(), rateBefore, "the tighter limit raises the rate");

        vm.warp(vm.getBlockTimestamp() + WINDOW);
        assertGt(
            _views().previewInterestMultiplier1(vm.getBlockTimestamp()),
            oldPath,
            "the new limit applies from the change"
        );
    }

    function test_setBorrowLimitBps_settlesTheWindowItselfBeforeItWrites() public {
        _openToken1LoanAndLetAWindowPass();
        uint256 settled = _views().previewInterestMultiplier1(vm.getBlockTimestamp());
        assertGt(settled, _views().getInterestMultiplier1(), "the window is still pending");

        factory.setBorrowLimitBps(1000, _pairs());

        assertEq(_views().getInterestMultiplier1(), settled, "the setter settles the pending window");
        assertEq(_views().getLastUpdateTimestamp(), vm.getBlockTimestamp(), "at the block of the change");
    }

    function test_setPriceDecay_aShorterWindowSettlesTheBandAtTheOldWindowFirst() public {
        factory.setTickBuffer(21, _pairs());
        _pushTheSpotAndWaitHalfTheDecayWindow();
        (uint256 buyHalfWay, uint256 sellHalfWay) = _bandAfterAnUpdate(0);
        (uint256 buyClosed, uint256 sellClosed) = _bandAfterAnUpdate(DefaultPairConfig.PRICE_DECAY);
        assertGt(buyHalfWay, buyClosed, "half the old window leaves the upper anchor short of the spot");

        factory.setPriceDecay(1, _pairs());

        (uint256 priceBuy, uint256 priceSell) = _views().getPriceBand();
        assertEq(priceBuy, buyHalfWay, "the upper anchor settled over the old window");
        assertEq(priceSell, sellHalfWay, "the lower anchor settled over the old window");
        assertEq(_views().getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the window is settled");

        vm.warp(vm.getBlockTimestamp() + 1);
        pair.updateState();
        (priceBuy, priceSell) = _views().getPriceBand();
        assertEq(priceBuy, buyClosed, "one second of the new window closes the upper anchor");
        assertEq(priceSell, sellClosed, "and the lower one");
    }

    function test_setPriceDecay_aLongerWindowSettlesTheBandAtTheOldWindowFirst() public {
        _pushTheSpotAndWaitHalfTheDecayWindow();
        (uint256 buyStart,) = _views().getPriceBand();
        (uint256 buyHalfWay, uint256 sellHalfWay) = _bandAfterAnUpdate(0);
        (uint256 buyOldWindow,) = _bandAfterAnUpdate(DefaultPairConfig.PRICE_DECAY / 2);
        assertLt(buyHalfWay, buyStart, "half the old window moved the upper anchor");

        factory.setPriceDecay(FactoryConstants.MAX_PRICE_DECAY, _pairs());

        (uint256 priceBuy, uint256 priceSell) = _views().getPriceBand();
        assertEq(priceBuy, buyHalfWay, "the upper anchor settled over the old window");
        assertEq(priceSell, sellHalfWay, "the lower anchor settled over the old window");

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY / 2);
        pair.updateState();
        (priceBuy,) = _views().getPriceBand();
        assertGt(priceBuy, buyOldWindow, "the longer window closes the rest of the way more slowly");
        assertLt(priceBuy, buyHalfWay, "but still moves");
    }
}
