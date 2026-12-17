// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairAccumulatorQuantumTest is RegisteredWeightFixture {
    address internal whale = address(0x7A1E);

    function test_fillTick_dustOnTheDeepestLiveLentFactor_advancesTheAccumulator_sixDecimalProceeds() public {
        _deploy(6, 18, 3e15, 1e24);
        assertEq(_spotTick(), 804, "spot tick");
        int16 tick = 810;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint256 idA = _placeToken1(makerA, 5e21, tick, true);
        uint256 cost = (5e21 - 1.2e16) * b / WAD / 1e12;
        _fillToken1Wall(tick, uint128(cost - 1));
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucket(tick, false);
        assertEq(bucket.scale, 0, "the fill stopped above the rescale floor");
        assertLt(bucket.remainingFactor, 3e21, "factor under 3e-6");
        assertGt(bucket.remainingFactor, ExecMath.RESCALE_FLOOR, "factor above the rescale floor");
        vm.prank(makerA);
        pair.collectOrder(idA, address(0));
        uint256 potBefore = IUniPoolPair(address(pair)).getExecBucket(tick, false).outputOwed;
        uint256 idW = _placeToken1(whale, 5e21, tick, true);
        bucket = IUniPoolPair(address(pair)).getExecBucket(tick, false);
        uint256 rayQuantum = bucket.orderNormShares / RAY;
        assertGt(rayQuantum, 1, "a RAY-scaled accumulator would skip every fill below its quantum");
        assertEq(
            bucket.orderNormShares / ACC_SCALE, 0, "under ACC_SCALE every raw USDC of proceeds advances the accumulator"
        );
        uint256 acc = bucket.yieldFillAcc;
        for (uint256 i; i < 10; ++i) {
            _fillToken1Wall(tick, uint128(rayQuantum));
            uint256 next = IUniPoolPair(address(pair)).getExecBucket(tick, false).yieldFillAcc;
            assertGt(next, acc, "each dust fill advances the accumulator");
            acc = next;
        }
        bucket = IUniPoolPair(address(pair)).getExecBucket(tick, false);
        uint256 reserved = bucket.outputOwed - potBefore;
        assertLe(reserved, 10 * rayQuantum, "ten fills' proceeds reserved in the pot, never above the paid flow");
        assertGe(reserved + 10, 10 * rayQuantum, "each fill reserves the floor of its value");
        uint256 usdcBefore = token0.balanceOf(whale);
        vm.prank(whale);
        pair.collectOrder(idW, address(0));
        uint256 whaleDraw = token0.balanceOf(whale) - usdcBefore;
        Order memory w = IUniPoolPair(address(pair)).getOrder(idW);
        uint256 fair = reserved * (uint256(w.inputShares) * RAY / w.entryFactor) / bucket.orderNormShares;
        assertLe(whaleDraw, fair, "the whale never draws above its pro-rata share");
        assertGe(whaleDraw + 10, fair, "the whale draws its pro-rata share to within one floor per fill");
        bucket = IUniPoolPair(address(pair)).getExecBucket(tick, false);
        assertEq(bucket.outputOwed - potBefore, reserved - whaleDraw, "the residue is what the floors left");
    }

    function _placeToken1(address who, uint128 amount, int16 tick, bool lent) internal returns (uint256 id_) {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(false, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fillToken1Wall(int16 tick, uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }
}
