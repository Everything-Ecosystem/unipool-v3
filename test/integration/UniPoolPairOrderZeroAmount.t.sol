// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairOrderZeroAmountTest is UniPoolPairFillFixture {
    function setUp() public override {
        super.setUp();
        token0.mint(maker, 1_000_000e18);
        token1.mint(maker, 1_000_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_placeOrder_zeroAmountRevertsInvalidAmount() public {
        _expectZeroOrderRefused(true, false);
        _expectZeroOrderRefused(true, true);
        _expectZeroOrderRefused(false, false);
        _expectZeroOrderRefused(false, true);
    }

    function test_placeOrder_minimumAmountAtTheSameTickPlaces() public {
        _assertMinimumOrderPlaces(true);
        _assertMinimumOrderPlaces(false);
    }

    function test_placeOrder_zeroAmountAtAnUnstorableTickRevertsInvalidAmount() public {
        int24 ceiling = TickMath._maxTick(tickGrid);
        int24 belowFloor = TickMath._minTick(tickGrid) - 1;
        vm.startPrank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrder(true, ceiling, 0, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrder(false, belowFloor, 0, true, address(0));
        vm.stopPrank();
    }

    function test_placeOrder_oneWeiReachesTheTickCheckThenTheMinimumCheck() public {
        int24 ceiling = TickMath._maxTick(tickGrid);
        int24 resting = _restingTick(true);
        vm.startPrank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrder(true, ceiling, 1, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrder(true, resting, 1, false, address(0));
        vm.stopPrank();
    }

    function test_placeOrders_zeroAmountOrderEntryRevertsInvalidAmount() public {
        _expectZeroEntryRefused(true, false);
        _expectZeroEntryRefused(true, true);
        _expectZeroEntryRefused(false, false);
        _expectZeroEntryRefused(false, true);
    }

    function test_placeOrders_loneZeroAmountOrderEntryRevertsInvalidAmount() public {
        OrderPlacement[] memory entries = new OrderPlacement[](1);
        entries[0] = _order(true, _restingTick(true), 0, false);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrders(entries, address(0));
    }

    function test_placeOrders_sameBatchWithTheMinimumAmountPlaces() public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 nextBefore = IUniPoolPair(address(pair)).getNextOrderId();
        OrderPlacement[] memory entries = _validThen(_order(true, _restingTick(true), min0, false));
        vm.prank(maker);
        (uint256 firstId,) = pair.placeOrders(entries, address(0));
        assertEq(firstId, nextBefore, "the batch took the next id");
        assertEq(IUniPoolPair(address(pair)).getNextOrderId(), nextBefore + 2, "both entries were placed");
    }

    function test_placeOrders_zeroAmountEntryAtAnUnstorableTickRevertsInvalidAmount() public {
        OrderPlacement[] memory entries = _validThen(_order(true, TickMath._maxTick(tickGrid), 0, false));
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrders(entries, address(0));
    }

    function test_placeOrders_oneWeiEntryReachesTheTickCheckThenTheMinimumCheck() public {
        OrderPlacement[] memory entries = _validThen(_order(true, TickMath._maxTick(tickGrid), 1, false));
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrders(entries, address(0));

        entries[1] = _order(true, _restingTick(true), 1, false);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrders(entries, address(0));
    }

    function test_placeOrders_zeroAmountEntryIsReportedBeforeAnEarlierEntrysCrossedTick() public {
        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _order(true, _restingTick(false), 1000e18, false);
        entries[1] = _order(true, _restingTick(true), 1000e18, false);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrders(entries, address(0));

        entries[1].inputAmount = 0;
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrders(entries, address(0));
    }

    function _expectZeroOrderRefused(bool isToken0, bool isLent) internal {
        int24 tick = _restingTick(isToken0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrder(isToken0, tick, 0, isLent, address(0));
    }

    function _expectZeroEntryRefused(bool isToken0, bool isLent) internal {
        OrderPlacement[] memory entries = _validThen(_order(isToken0, _restingTick(isToken0), 0, isLent));
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrders(entries, address(0));
    }

    function _assertMinimumOrderPlaces(bool isToken0) internal {
        (uint128 min0, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        int24 tick = _restingTick(isToken0);
        uint256 nextBefore = IUniPoolPair(address(pair)).getNextOrderId();
        vm.prank(maker);
        (uint256 orderId,,) = pair.placeOrder(isToken0, tick, isToken0 ? min0 : min1, false, address(0));
        assertEq(orderId, nextBefore, "the minimum order took the next id");
    }

    function _restingTick(bool isToken0) internal view returns (int24 tick_) {
        tick_ = isToken0 ? _spotTick() - 5 : _spotTick() + 5;
    }

    function _validThen(OrderPlacement memory second) internal view returns (OrderPlacement[] memory entries_) {
        entries_ = new OrderPlacement[](2);
        entries_[0] = _order(true, _restingTick(true) - 1, 1000e18, false);
        entries_[1] = second;
    }

    function _order(bool isToken0, int24 tick, uint128 amount, bool isLent)
        internal
        pure
        returns (OrderPlacement memory entry_)
    {
        entry_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: isLent,
            tick: tick,
            inputAmount: amount,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }
}
