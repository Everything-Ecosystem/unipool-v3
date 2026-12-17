// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairGridBottomTickWallBase is UniPoolPairFillFixture {
    uint128 internal constant WALL = 1000e18;

    address internal filler = address(0xF177);

    function _placeToken0(int24 tick) internal returns (uint256 id_) {
        token0.mint(maker, WALL);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = IUniPoolPairCore(address(pair)).placeOrderTracked(true, tick, WALL, false, address(0));
        vm.stopPrank();
    }

    function _swapAsQuoted(uint128 amountIn) internal {
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertGt(quoted, 0, "the token0-out swap quotes");
        assertEq(token0.balanceOf(taker) - before, quoted, "the token0-out swap delivers its quote");
    }

    function _fillParams(bool isToken0Out, int24 tick, uint128 amountIn)
        internal
        view
        returns (FillTickParams memory params_)
    {
        params_ = FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: filler });
    }

    function test_swap_token0WallsOnTheGridsBottomTicks_neverRevertTheFallingWalkAndCancelInFull() public {
        int24 minTick = TickMath._minTick(tickGrid);
        uint256 atMin = _placeToken0(minTick);
        uint256 aboveMin = _placeToken0(minTick + 1);
        assertEq(pair.ledger0().orderBalance, 2 * WALL, "both bottom walls rest");

        _swapAsQuoted(1000e18);
        _swapAsQuoted(10_000e18);
        _swapAsQuoted(50_000e18);
        assertEq(pair.ledger0().orderBalance, 2 * WALL, "the swaps walked past the bottom walls without filling them");

        uint256 before = token0.balanceOf(maker);
        vm.startPrank(maker);
        uint256 cancelledAtMin = pair.cancelOrder(atMin, 0, false, address(0));
        uint256 cancelledAboveMin = pair.cancelOrder(aboveMin, 0, false, address(0));
        vm.stopPrank();
        assertEq(cancelledAtMin, WALL, "the wall on the bottom tick cancels in full");
        assertEq(cancelledAboveMin, WALL, "the wall one tick above the bottom cancels in full");
        assertEq(token0.balanceOf(maker) - before, 2 * WALL, "the maker got both walls back");
        assertEq(pair.ledger0().orderBalance, 0, "nothing rests on the token0 grid");
    }

    function test_fillTick_onTheGridsBottomTick_fillsAsQuoted() public {
        int24 minTick = TickMath._minTick(tickGrid);
        _placeToken0(minTick);
        token1.mint(filler, 1000e18);
        vm.prank(filler);
        token1.approve(address(pair), type(uint256).max);

        (uint128 quotedOut, uint128 quotedIn) = IUniPoolPair(address(pair)).quoteFillTick(true, minTick, 1000e18);
        vm.prank(filler);
        (uint128 out, uint128 used) = pair.fillTick(_fillParams(true, minTick, 1000e18));
        assertGt(out, 0, "the bottom-tick wall fills");
        assertEq(out, quotedOut, "the bottom-tick fill delivers its quote");
        assertEq(used, quotedIn, "the bottom-tick fill charges its quote");
        assertEq(pair.ledger0().orderBalance, WALL - out, "the rest of the bottom wall still rests");
    }

    function test_fillTick_onTheGridsTopTick_revertsInsufficientOutputOnEitherSide() public {
        int24 maxTick = TickMath._maxTick(tickGrid);
        _placeToken0(TickMath._minTick(tickGrid));
        token0.mint(filler, 1000e18);
        token1.mint(filler, 1000e18);
        vm.startPrank(filler);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(_fillParams(true, maxTick, 1000e18));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(_fillParams(false, maxTick, 1000e18));
        vm.stopPrank();
    }
}

contract UniPoolPairGridBottomTickWallOnePercentTest is UniPoolPairGridBottomTickWallBase { }

contract UniPoolPairGridBottomTickWallFinestTest is UniPoolPairGridBottomTickWallBase {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }
}
