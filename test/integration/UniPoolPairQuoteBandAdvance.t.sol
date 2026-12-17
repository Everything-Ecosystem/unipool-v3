// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { FeeParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { amountOutMargin } from "../utils/QuoterMargin.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairQuoteBandAdvanceTest is UniPoolPairFillFixture {
    UniPoolQuoter internal quoter;

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(address(this), address(factory));
    }

    function _views() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _tokens(bool isToken0Out) internal view returns (address tokenIn_, address tokenOut_) {
        (tokenIn_, tokenOut_) = isToken0Out ? (address(token1), address(token0)) : (address(token0), address(token1));
    }

    function _assertBandAdvanceIsPending() internal {
        (uint256 storedBuy, uint256 storedSell) = _views().getPriceBand();
        uint256 snap = vm.snapshotState();
        pair.updateState();
        (uint256 buy, uint256 sell) = _views().getPriceBand();
        vm.revertToState(snap);
        assertTrue(buy != storedBuy || sell != storedSell, "setup: no band advance is pending");
    }

    function _displaceAgainstAndAge(bool isToken0Out, uint256 elapsed) internal {
        if (isToken0Out) {
            _crashToken0In(400_000e18);
        } else {
            _swapToken0Out(200_000e18);
        }
        vm.warp(vm.getBlockTimestamp() + elapsed);
        _assertBandAdvanceIsPending();
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal returns (uint256 out_) {
        (MockERC20 tokenIn, MockERC20 tokenOut) = isToken0Out ? (token1, token0) : (token0, token1);
        tokenIn.mint(taker, amountIn);
        uint256 balBefore = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out_ = tokenOut.balanceOf(taker) - balBefore;
    }

    function _trySwap(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, bytes4 selector_) {
        (MockERC20 tokenIn,) = isToken0Out ? (token1, token0) : (token0, token1);
        tokenIn.mint(taker, amountIn);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
    }

    function _assertQuoterGetAmountOutFloorsTheSwap(bool isToken0Out, uint128 amountIn) internal {
        (address tokenIn,) = _tokens(isToken0Out);
        uint128 quoted = quoter.getAmountOut(address(pair), tokenIn, amountIn);
        _assertWithinTheFloorMargin(tokenIn, quoted, _swap(isToken0Out, amountIn));
    }

    function _assertWithinTheFloorMargin(address tokenIn, uint128 floor, uint256 delivered) internal view {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);
        assertLe(floor, delivered, "Quoter.getAmountOut missed the band the swap priced on: above the swap");
        assertLe(
            delivered - floor,
            amountOutMargin(info.curve, info.isToken0Out, info.fees),
            "Quoter.getAmountOut missed the band the swap priced on: more than the margin under the swap"
        );
    }

    function _assertQuoterGetAmountInIsInertToTheBandAdvance(bool isToken0Out, uint128 amountOut) internal {
        (address tokenIn,) = _tokens(isToken0Out);
        uint128 quoted = quoter.getAmountIn(address(pair), tokenIn, amountOut);
        pair.updateState();
        assertEq(quoter.getAmountIn(address(pair), tokenIn, amountOut), quoted, "getAmountIn moved across the advance");
        assertGe(_swap(isToken0Out, quoted), amountOut, "the swap of the quoted input fell short");
    }

    function _assertQuoteAmountOutMatchesTheSwap(bool isToken0Out, uint128 amountIn) internal {
        (uint128 quoted,,,) = _views().quoteAmountOut(isToken0Out, amountIn);
        assertEq(_swap(isToken0Out, amountIn), quoted, "quoteAmountOut missed the band the swap priced on");
    }

    function _assertQuoteAmountInMatchesTheSwap(bool isToken0Out, uint128 amountOut) internal {
        (uint128 amountIn, uint128 delivered) = _views().quoteAmountIn(isToken0Out, amountOut);
        uint256 snap = vm.snapshotState();
        pair.updateState();
        (uint128 settledIn, uint128 settledDelivered) = _views().quoteAmountIn(isToken0Out, amountOut);
        vm.revertToState(snap);
        assertEq(amountIn, settledIn, "quoteAmountIn input moved across the advance");
        assertEq(delivered, settledDelivered, "quoteAmountIn output moved across the advance");
        assertEq(_swap(isToken0Out, amountIn), delivered, "the swap of the quoted input delivered another amount");
    }

    function test_getReservesAndFees_carriesTheBandTheNextSwapPrices() public {
        _displaceAgainstAndAge(false, 1000);
        (,, FeeParams memory fees) = _views().getReservesAndFees();
        pair.updateState();
        (uint256 buy, uint256 sell) = _views().getPriceBand();
        assertEq(fees.priceBuy, buy, "fees.priceBuy is not the advanced anchor");
        assertEq(fees.priceSell, sell, "fees.priceSell is not the advanced anchor");
    }

    function test_getAmountOut_floorsTheSwapWithinItsMarginAcrossAPendingBandAdvance_token0In() public {
        _displaceAgainstAndAge(false, 1000);
        _assertQuoterGetAmountOutFloorsTheSwap(false, 10_000e18);
    }

    function test_getAmountOut_floorsTheSwapWithinItsMarginAcrossAPendingBandAdvance_token1In() public {
        _displaceAgainstAndAge(true, 1000);
        _assertQuoterGetAmountOutFloorsTheSwap(true, 10_000e18);
    }

    function test_getAmountIn_isInertToAPendingBandAdvance_token0In() public {
        _displaceAgainstAndAge(false, 1000);
        _assertQuoterGetAmountInIsInertToTheBandAdvance(false, 5000e18);
    }

    function test_getAmountIn_isInertToAPendingBandAdvance_token1In() public {
        _displaceAgainstAndAge(true, 1000);
        _assertQuoterGetAmountInIsInertToTheBandAdvance(true, 10_000e18);
    }

    function test_quoteAmountOut_matchesTheSwapAcrossAPendingBandAdvance_token0In() public {
        _displaceAgainstAndAge(false, 1000);
        _assertQuoteAmountOutMatchesTheSwap(false, 10_000e18);
    }

    function test_quoteAmountOut_matchesTheSwapAcrossAPendingBandAdvance_token1In() public {
        _displaceAgainstAndAge(true, 1000);
        _assertQuoteAmountOutMatchesTheSwap(true, 10_000e18);
    }

    function test_quoteAmountIn_matchesTheSwapAcrossAPendingBandAdvance_token0In() public {
        _displaceAgainstAndAge(false, 1000);
        _assertQuoteAmountInMatchesTheSwap(false, 5000e18);
    }

    function test_quoteAmountIn_matchesTheSwapAcrossAPendingBandAdvance_token1In() public {
        _displaceAgainstAndAge(true, 1000);
        _assertQuoteAmountInMatchesTheSwap(true, 10_000e18);
    }

    function test_quoteAmountOut_refusesOnSpreadExactlyWhereANonRepeggingSwapDoes() public {
        _displaceAgainstAndAge(false, 1000);
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = _views();
        factory.setTickBuffer(DefaultPairConfig.TICK_BUFFER, only);
        factory.setSwapPriceToleranceBps(1000, only);
        (uint64 allowedExtraProfit,, uint64 maTime) = _views().getRepegParams();
        factory.setRepegParams(allowedExtraProfit, 1e18 - 1, maTime, only);
        _assertBandAdvanceIsPending();
        uint256 admitted;
        uint256 refused;
        for (uint256 k; k <= 30; ++k) {
            uint128 amountIn = uint128(640_000e18 + k * 2000e18);
            bool quoteOk;
            bytes4 quoteSelector;
            try _views().quoteAmountOut(false, amountIn) returns (uint128, uint256, uint256, uint256) {
                quoteOk = true;
            } catch (bytes memory err) {
                quoteSelector = bytes4(err);
            }
            uint256 snap = vm.snapshotState();
            (bool swapOk, bytes4 swapSelector) = _trySwap(false, amountIn);
            vm.revertToState(snap);
            assertEq(quoteOk, swapOk, "quoteAmountOut and swap disagree on admission");
            assertEq(quoteSelector, swapSelector, "quoteAmountOut and swap refuse with different errors");
            if (swapOk) {
                ++admitted;
            } else {
                assertEq(swapSelector, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
                ++refused;
            }
        }
        assertGt(admitted, 0, "the probe never admits: the boundary is not bracketed");
        assertGt(refused, 0, "the probe never refuses: the boundary is not bracketed");
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_quoteAmountOut_matchesTheSwapAcrossAnyPendingBandAdvance(
        uint128 amountIn,
        uint256 elapsed,
        bool isToken0Out
    ) public {
        _displaceAgainstAndAge(isToken0Out, bound(elapsed, 1, 2 * uint256(_views().getPriceDecay())));
        amountIn = uint128(bound(amountIn, 1e18, 300_000e18));
        (address tokenIn,) = _tokens(isToken0Out);
        uint128 quoterOut = quoter.getAmountOut(address(pair), tokenIn, amountIn);
        (uint128 quoted,,,) = _views().quoteAmountOut(isToken0Out, amountIn);
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);
        uint256 delivered = _swap(isToken0Out, amountIn);
        assertEq(delivered, quoted, "quoteAmountOut missed the band the swap priced on");
        assertLe(quoterOut, delivered, "Quoter.getAmountOut missed the band the swap priced on: above the swap");
        assertLe(
            delivered - quoterOut,
            amountOutMargin(info.curve, info.isToken0Out, info.fees),
            "Quoter.getAmountOut missed the band the swap priced on: more than the margin under the swap"
        );
    }
}
