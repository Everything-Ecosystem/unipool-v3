// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FillTickParams, OrderValue } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentOrderGateNeverBlocksFillsTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant WALL = 20_000e18;

    address internal filler = address(0xF177);

    function _placeLent(int24 tick) internal returns (uint256 id_) {
        token0.mint(maker, WALL);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = IUniPoolPairCore(address(pair)).placeOrderTracked(true, tick, WALL, true, address(0));
        vm.stopPrank();
    }

    function _shrinkGate(uint32 factor, int24 tick) internal {
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setLentOrderFactor(factor, only);
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        assertEq(onTick, 0, "the shrunken gate admits nothing more on the tick");
        assertEq(inRange, 0, "the shrunken gate admits nothing more in the range");

        token0.mint(maker, 1e18);
        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, tick, 1e18, 0)
        );
        pair.placeOrder(true, tick, 1e18, true, address(0));
    }

    function _collect(uint256 id) internal returns (uint256 collected_) {
        OrderValue memory owed = IUniPoolPairViews(address(pair)).getOrderValue(id);
        assertGt(owed.yieldOutput, 0, "the lent order owes filled output");
        uint256 before = token1.balanceOf(maker);
        vm.prank(maker);
        uint256 claimed;
        (collected_, claimed) = pair.collectOrder(id, address(0));
        assertEq(claimed, 0, "the collect pays real tokens");
        assertEq(collected_, owed.yieldOutput, "the collect pays what the order owed");
        assertEq(token1.balanceOf(maker) - before, collected_, "the maker received the collected output");
    }

    function _restFillAndCollectUnder(uint32 factor) internal {
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, tickGrid);
        uint256 id = _placeLent(tick);
        _shrinkGate(factor, tick);

        token1.mint(filler, 5000e18);
        vm.prank(filler);
        token1.approve(address(pair), type(uint256).max);
        (uint128 quotedOut, uint128 quotedIn) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, 5000e18);
        vm.prank(filler);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 5000e18, amountOut: 0, to: filler })
        );
        assertGt(out, 0, "the resting lent order fills under the shrunken gate");
        assertLt(out, WALL, "the fill took part of the order");
        assertEq(out, quotedOut, "the fill delivers its quote");
        assertEq(used, quotedIn, "the fill charges its quote");

        uint256 firstCollect = _collect(id);

        _swapToken0Out(150_000e18);
        OrderValue memory afterSwap = IUniPoolPairViews(address(pair)).getOrderValue(id);
        assertTrue(afterSwap.closed, "the swap consumed the rest of the order");
        assertEq(afterSwap.principal, 0, "nothing of the order rests");
        assertEq(pair.ledger0().lentOrderTotal, 0, "the lent occupancy is released");

        uint256 secondCollect = _collect(id);
        assertApproxEqRel(
            firstCollect + secondCollect, uint256(WALL).fullMulDiv(WAD, b), 1e9, "the maker was paid the order at B"
        );
    }

    function test_fillTickSwapAndCollect_aRestingLentOrderUnderAZeroFactor() public {
        _restFillAndCollectUnder(0);
    }

    function test_fillTickSwapAndCollect_aRestingLentOrderUnderAShrunkenFactor() public {
        _restFillAndCollectUnder(1);
    }
}
