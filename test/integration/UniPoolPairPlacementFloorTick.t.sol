// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, Order, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairPlacementFloorTickTest is UniPoolPairFillFixture {
    uint128 internal constant DEPOSIT = 10e18;
    uint128 internal constant VALUED_TOKEN1 = 1e18;

    function test_placeOrder_aValidOfferUnderTheFloorTickRevertsInvalidTick() public {
        int24 under = TickMath._minTick(tickGrid) - 1;
        (uint128 min0, uint128 min1) = _views().getMinTokenAmounts();
        _fund(true, 2 * uint256(min0));
        _fund(false, min1);

        vm.startPrank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrder(true, under, min0, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrder(true, under, min0, true, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrder(false, under, min1, false, address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_aValidDepositUnderTheFloorTickRevertsInvalidTick() public {
        int24 floorTick = TickMath._minTick(tickGrid);
        _fund(true, DEPOSIT);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        _views().previewLiquidityDeposit(floorTick - 1, DEPOSIT, 0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeLiquidity(floorTick - 1, DEPOSIT, 0, 0, address(0));

        (uint256 previewShares,,) = _views().previewLiquidityDeposit(floorTick, DEPOSIT, 0);
        vm.prank(maker);
        (uint128 shares, uint128 pulled0, uint128 pulled1) = pair.placeLiquidity(floorTick, DEPOSIT, 0, 0, address(0));
        assertGt(shares, 0, "the same deposit lands at the floor tick");
        assertEq(shares, previewShares, "the floor tick's deposit mints its preview");
        assertEq(pulled0, DEPOSIT, "the whole token0 offer was pulled");
        assertEq(pulled1, 0, "no token1 was pulled");
    }

    function test_placeOrders_aValidEntryUnderTheFloorTickRevertsInvalidTick() public {
        int24 under = TickMath._minTick(tickGrid) - 1;
        (uint128 min0,) = _views().getMinTokenAmounts();
        _fund(true, uint256(min0) + DEPOSIT);
        OrderPlacement[] memory entries = new OrderPlacement[](1);

        entries[0] = _order(under, min0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrders(entries, address(0));

        entries[0] = _deposit(under, DEPOSIT);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrders(entries, address(0));
    }

    function test_placeOrder_aToken0SellOrderRestsAtTheFloorTickAndCancelsWhole() public {
        int24 floorTick = TickMath._minTick(tickGrid);
        (uint128 min0,) = _views().getMinTokenAmounts();
        _fund(true, min0);
        _fund(false, VALUED_TOKEN1);

        vm.prank(maker);
        (uint256 id, uint128 rested) = pair.placeOrderTracked(true, floorTick, min0, false, address(0));

        Order memory order = _views().getOrder(id);
        assertEq(rested, min0, "the whole offer rests");
        assertEq(order.owner, maker, "the record names the maker");
        assertEq(order.tick, floorTick, "the order rests at the floor tick");
        assertEq(order.inputAmount, min0, "the record holds the offer");
        ExecBucket memory bucket = _views().getExecBucketDead(floorTick, true);
        assertEq(bucket.count, 1, "the floor tick's non-lent sub-bucket holds the order");
        assertEq(pair.ledger0().orderBalance, min0, "custody holds the offer");

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrder(false, floorTick, VALUED_TOKEN1, false, address(0));

        uint256 before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - before, min0, "the cancel returns the whole offer");
        assertEq(pair.ledger0().orderBalance, 0, "custody is released");
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _fund(bool isToken0, uint256 amount) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(maker, amount);
        vm.prank(maker);
        token.approve(address(pair), type(uint256).max);
    }

    function _order(int24 tick, uint128 amount) internal pure returns (OrderPlacement memory entry_) {
        entry_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: tick,
            inputAmount: amount,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _deposit(int24 tick, uint128 amount0Max) internal pure returns (OrderPlacement memory entry_) {
        entry_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: amount0Max,
            amount1Max: 0,
            minShares: 0
        });
    }
}
