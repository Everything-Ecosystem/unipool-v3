// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairSwapQuoteRefusalsTest is UniPoolPairFillFixture {
    uint128 internal constant DUST_CEILING = 1e12;
    uint128 internal constant HUGE_WALL = 3e38;
    uint128 internal constant PAST_NET = 2e38;

    error SwapDelivered(uint256 amountOut);

    function test_quoteAmountOut_oneWeiRevertsInsufficientOutputLikeTheSwap() public {
        _assertZeroOutputRefusedLikeTheSwap(true, 1);
        _assertZeroOutputRefusedLikeTheSwap(false, 1);
    }

    function test_quoteAmountOut_dustRefusesWithTheSwapsOwnErrorUntilTheFirstPayingInput() public {
        _assertDustParity(true);
        _assertDustParity(false);
    }

    function test_quoteAmountIn_aWallBudgetPastTheUint128InputDomainRevertsInsufficientSwapLiquidity() public {
        int24 tick = _spotTick() + 2;
        uint256 price = TickMath._calcPriceAtTick(tick, tickGrid);
        _placeWall(false, HUGE_WALL, tick);

        uint128 pastGross = uint128(uint256(type(uint128).max) * 97 / 100 * WAD / price);
        uint128 insideGross = uint128(uint256(type(uint128).max) * 90 / 100 * WAD / price);
        assertLt(pastGross, HUGE_WALL, "the wall alone can deliver every target");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _view().quoteAmountIn(false, PAST_NET);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _view().quoteAmountIn(false, pastGross);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _view().quoteAmountIn(false, pastGross, type(uint16).max);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        _view().quoteAmountIn(false, insideGross);
    }

    function _placeWall(bool isToken0Out, uint256 amount, int24 tick) internal {
        MockERC20 tokenOut = isToken0Out ? token0 : token1;
        tokenOut.mint(maker, amount);
        vm.startPrank(maker);
        tokenOut.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(isToken0Out, tick, uint128(amount), false, address(0));
        vm.stopPrank();
    }

    function _assertDustParity(bool isToken0Out) internal {
        uint256 refused;
        uint128 paying;
        for (uint128 amountIn = 1; amountIn <= DUST_CEILING && paying == 0; amountIn = amountIn * 3 / 2 + 1) {
            (bool quoted, uint128 quotedOut, bytes4 quoteError) = _quote(isToken0Out, amountIn);
            (bool swapped, uint256 swappedOut, bytes4 swapError) = _swapProbe(isToken0Out, amountIn);
            assertEq(quoted, swapped, "the quote answers exactly where the swap executes");
            if (quoted) {
                assertEq(quotedOut, swappedOut, "the paying swap delivers its quote");
                paying = amountIn;
            } else {
                assertEq(quoteError, swapError, "the quote refuses with the swap's own error");
                if (amountIn == 1) {
                    assertEq(
                        quoteError,
                        IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                        "one wei nets nothing and is refused for its zero output"
                    );
                }
                ++refused;
            }
        }
        assertGt(refused, 0, "the scan starts inside the refused dust");
        assertGt(paying, 0, "the scan reaches a paying input");
    }

    function swapProbe(bool isToken0Out, uint128 amountIn) external {
        revert SwapDelivered(_swapAs(address(this), isToken0Out, amountIn));
    }

    function _swapProbe(bool isToken0Out, uint128 amountIn)
        internal
        returns (bool swapped_, uint256 out_, bytes4 error_)
    {
        try this.swapProbe(isToken0Out, amountIn) { }
        catch (bytes memory reason) {
            error_ = bytes4(reason);
            if (error_ == SwapDelivered.selector) {
                swapped_ = true;
                out_ = abi.decode(_tail(reason), (uint256));
                error_ = bytes4(0);
            }
        }
    }

    function _quote(bool isToken0Out, uint128 amountIn)
        internal
        view
        returns (bool quoted_, uint128 out_, bytes4 error_)
    {
        try _view().quoteAmountOut(isToken0Out, amountIn) returns (uint128 out, uint256, uint256, uint256) {
            (quoted_, out_) = (true, out);
        } catch (bytes memory reason) {
            error_ = bytes4(reason);
        }
    }

    function _tail(bytes memory reason) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(reason.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = reason[i + 4];
        }
    }

    function _assertZeroOutputRefusedLikeTheSwap(bool isToken0Out, uint128 amountIn) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _view().quoteAmountOut(isToken0Out, amountIn);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _view().quoteAmountOut(isToken0Out, amountIn, 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _view().quoteSwapPlan(isToken0Out, amountIn);

        _fund(taker, isToken0Out, amountIn);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.swap(_params(isToken0Out, amountIn));
    }

    function _swapAs(address who, bool isToken0Out, uint128 amountIn) internal returns (uint256 out_) {
        MockERC20 tokenOut = isToken0Out ? token0 : token1;
        _fund(who, isToken0Out, amountIn);
        uint256 before = tokenOut.balanceOf(who);
        SwapParams memory params = _params(isToken0Out, amountIn);
        params.to = who;
        vm.prank(who);
        pair.swap(params);
        out_ = tokenOut.balanceOf(who) - before;
    }

    function _fund(address who, bool isToken0Out, uint256 amount) internal {
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        tokenIn.mint(who, amount);
        vm.prank(who);
        tokenIn.approve(address(pair), type(uint256).max);
    }

    function _params(bool isToken0Out, uint128 amountIn) internal view returns (SwapParams memory params_) {
        params_ =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" });
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }
}
