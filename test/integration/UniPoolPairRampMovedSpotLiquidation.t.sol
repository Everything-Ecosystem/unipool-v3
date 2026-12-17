// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LiquidationResult, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairRampMovedSpotLiquidationTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant VALUE_SPLIT = 0.485e18;
    int24 internal constant TICKS_PAST_THE_BUFFER = 2;
    uint128 internal constant LOAN = 5e18;

    struct Outcome {
        uint256 spotBefore;
        uint256 spotAfter;
        uint256 liveLoans;
        uint256 liquidatedTicks;
    }

    function setUp() public override {
        super.setUp();
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _only() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _valueSplitWad() internal view returns (uint256 split_) {
        (,, uint256 priceScale,,,) = _views().getCurveParams();
        uint256 value1 = uint256(pair.ledger1().pricingReserve).fullMulDiv(priceScale, WAD);
        split_ = value1.fullMulDiv(WAD, pair.ledger0().pricingReserve);
    }

    function _imbalanceToValueSplit(uint256 targetWad) internal {
        uint128 lo;
        uint128 hi = 5000e18;
        for (uint256 i; i < 40; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snapshot = vm.snapshotState();
            _swap(mid, false);
            uint256 split = _valueSplitWad();
            vm.revertToState(snapshot);
            if (split > targetWad) lo = mid;
            else hi = mid;
        }
        _swap(hi, false);
        assertApproxEqRel(_valueSplitWad(), targetWad, 0.01e18, "token1 holds 0.485 of token0's value");
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
    }

    function _openToken1LoanJustPastTheBuffer() internal returns (LoanId loanId_) {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _only());
        uint256 spot = pair.spotWadUp();
        uint256 multiplier = _views().getInterestMultiplier1();
        uint256 accumulator = _views().previewYieldAccumulator(false);
        int24 liquidationTick = _views().calcTickAtPrice(spot, multiplier, accumulator, true) + _views().getTickBuffer()
            + TICKS_PAST_THE_BUFFER;
        assertGt(
            _views().calcPriceAtTick(liquidationTick, multiplier, accumulator, false),
            spot * 105 / 100,
            "the loan is liquidated more than 5% above the spot"
        );
        token0.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: LOAN, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        (, uint256 live1) = LiveLoans.count(_views());
        assertEq(live1, 1, "the token1 loan is open");
    }

    function _aDayLater(uint256 annNumerator, uint256 gammaNumerator, uint256 denominator)
        internal
        returns (Outcome memory outcome_)
    {
        uint256 snapshot = vm.snapshotState();
        (uint256 reserve0, uint256 reserve1) = _views().getReserves();
        outcome_.spotBefore = pair.spotWadUp();
        if (denominator != 0) {
            (uint64 ann, uint64 gamma,,,,) = _views().getCurveParams();
            factory.rampAGamma(
                uint64(uint256(ann) * annNumerator / denominator),
                uint64(uint256(gamma) * gammaNumerator / denominator),
                uint64(vm.getBlockTimestamp() + 1 days),
                _only()
            );
        }
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (uint256 reserve0After, uint256 reserve1After) = _views().getReserves();
        assertEq(reserve0After, reserve0, "no trade moved token0");
        assertEq(reserve1After, reserve1, "no trade moved token1");
        outcome_.spotAfter = pair.spotWadUp();
        LiquidationResult memory result = pair.liquidate(type(uint256).max);
        outcome_.liquidatedTicks = result.liquidatedTicks0 + result.liquidatedTicks1;
        (, outcome_.liveLoans) = LiveLoans.count(_views());
        vm.revertToState(snapshot);
    }

    function _seed() internal {
        _imbalanceToValueSplit(VALUE_SPLIT);
        _openToken1LoanJustPastTheBuffer();
    }

    function test_withoutARamp_theLoanSurvivesTheDay() public {
        _seed();

        Outcome memory idle = _aDayLater(0, 0, 0);

        assertEq(idle.spotAfter, idle.spotBefore, "the spot moved with no trade and no ramp");
        assertEq(idle.liquidatedTicks, 0, "the idle day liquidated a tick");
        assertEq(idle.liveLoans, 1, "the loan did not survive an idle day");
    }

    function test_rampAGamma_aGammaRampDownOnAnImbalancedPoolLiquidatesALoanTheMarketNeverReached() public {
        _seed();

        Outcome memory ramped = _aDayLater(10, 1, 10);

        assertGt(ramped.spotAfter, ramped.spotBefore * 105 / 100, "the ramp moved the spot away from the peg");
        assertEq(ramped.liquidatedTicks, 1, "the ramp-moved spot liquidated the loan's tick");
        assertEq(ramped.liveLoans, 0, "the loan survived a spot the ramp moved past it");
    }

    function test_rampAGamma_anAnnRampDownOnAnImbalancedPoolLiquidatesALoanTheMarketNeverReached() public {
        _seed();

        Outcome memory ramped = _aDayLater(1, 10, 10);

        assertGt(ramped.spotAfter, ramped.spotBefore * 105 / 100, "the ramp moved the spot away from the peg");
        assertEq(ramped.liquidatedTicks, 1, "the ramp-moved spot liquidated the loan's tick");
        assertEq(ramped.liveLoans, 0, "the loan survived a spot the ramp moved past it");
    }

    function test_rampAGamma_aRampUpMovesTheSpotTowardThePegAndSparesTheLoan() public {
        _seed();

        Outcome memory ramped = _aDayLater(20, 20, 10);

        assertLt(ramped.spotAfter, ramped.spotBefore, "a ramp up moved the spot away from the peg");
        assertEq(ramped.liquidatedTicks, 0);
        assertEq(ramped.liveLoans, 1, "a ramp toward the peg liquidated the loan");
    }
}
