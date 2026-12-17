// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, FeeParams, LoanParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairSwapMaxInputTest is UniPoolPairFillFixture {
    uint24 internal constant OUT_LP_PIPS = 85_000;
    uint64 internal constant FEE_GAMMA = 23e14;
    uint24 internal constant UTIL_MAX_PIPS = 50_000;
    uint128 internal constant MAX_IN = type(uint128).max;

    function setUp() public override {
        super.setUp();
        _openToken1Loan(borrower, 60_000e18, 6);
        _openToken0Loan(120_000e18, 6);
        int24 spot = _spotTick();
        _placeWall(true, spot - 3, 100_000e18);
        _placeWall(false, spot + 3, 50_000e18);
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.fees.lpSwapOutFeePips = OUT_LP_PIPS;
        config_.fees.swapFeeGamma = FEE_GAMMA;
        config_.fees.utilizationFeeMaxPips = UTIL_MAX_PIPS;
    }

    function _openToken0Loan(uint128 amount, int24 margin) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 tick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _placeWall(bool inputIsToken0, int24 tick, uint128 amount) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory st_) {
        (uint128 r0, uint128 r1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        st_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _fullDepletionMean(uint256 reserve, uint256 free, uint16 startBps) internal pure returns (uint256) {
        uint256 before = Availability._utilizationFeePipsAt(reserve - free, reserve, startBps, UTIL_MAX_PIPS);
        return (before + UTIL_MAX_PIPS + 1) / 2;
    }

    function _swapMax(bool isToken0Out) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, MAX_IN);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: MAX_IN, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_swapFeePips_maxInputResolvesTheOutBoundPlusTheFullDepletionMean() public view {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        (,, FeeParams memory fees) = IUniPoolPair(address(pair)).getReservesAndFees();
        assertLt(fees.freeReserve0, curve.reserve0, "setup: token0 debt");
        assertLt(fees.freeReserve1, curve.reserve1, "setup: token1 debt");
        uint256 base = uint256(OUT_LP_PIPS) + DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        assertEq(
            FeesLib._totalSwapFeePips(curve, 1, MAX_IN, fees),
            base + _fullDepletionMean(curve.reserve0, fees.freeReserve0, fees.utilizationStartBps),
            "token0-out: the out bound plus the mean to full depletion"
        );
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, MAX_IN, fees),
            base + _fullDepletionMean(curve.reserve1, fees.freeReserve1, fees.utilizationStartBps),
            "token1-out: the out bound plus the mean to full depletion"
        );
    }

    function test_swap_maxInputRevertsTypedToken0Out() public {
        _swapMax(true);
    }

    function test_swap_maxInputRevertsTypedToken1Out() public {
        _swapMax(false);
    }

    function test_quoteAmountOut_maxInputRevertsTypedBothDirections() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(true, MAX_IN);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(false, MAX_IN);
    }

    function test_quoteSwapPlan_maxInputRevertsTypedBothDirections() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteSwapPlan(true, MAX_IN);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteSwapPlan(false, MAX_IN);
    }
}
