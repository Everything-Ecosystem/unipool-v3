// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, Delegation, FillTickParams, OrderExit, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { CurvePresets } from "./fixtures/CurvePresets.sol";
import { GasBenchCurves } from "./fixtures/GasBenchCurves.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";
import { GasBenchGrids } from "./fixtures/GasBenchGrids.sol";

using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;

contract LimitOrderGasBenchTest is GasBenchFixture {
    uint8 internal constant CANCEL = uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER);
    uint8 internal constant CLOSE = uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY);

    function _measurePlace(string memory id, string memory variant, address who, int24 tick, bool isLent)
        internal
        returns (uint256 orderId_)
    {
        uint128 amount = isLent ? _lentSize(true, tick, WALL_SIZE) : WALL_SIZE;
        orderId_ = _measurePlaceOrder(id, variant, who, tick, amount, isLent);
    }

    function _place(address who, int24 tick, uint128 amount, bool isLent) internal returns (uint256 orderId_) {
        vm.prank(who);
        (orderId_,) = pair.placeOrderTracked(true, tick, amount, isLent, address(0));
    }

    function _fillTick(int24 tick, uint128 amountIn) internal {
        vm.prank(taker2);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker2 }));
    }

    function _measureCancel(
        string memory id,
        string memory variant,
        uint256 orderId,
        uint256 amountOut,
        bool requireCash
    ) internal {
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.cancelOrder,
            (orderId, amountOut, requireCash, address(0), OrderBook.batchOf(address(pair), orderId))
        );
        OrderBook.keepReturned(address(pair), data, _recordCallAs(id, variant, maker, address(pair), data));
    }

    function _measureCollect(string memory id, string memory variant, uint256 orderId) internal {
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.collectOrder, (orderId, address(0), OrderBook.batchOf(address(pair), orderId))
        );
        OrderBook.keepReturned(address(pair), data, _recordCallAs(id, variant, maker, address(pair), data));
    }

    function _firstOnATick(State state) internal {
        int24 tick = _spotTick() - 2;
        _enterState(state);
        _measurePlace("ORDER-01", "unlent", maker, tick, false);
    }

    function test_gas_placeOrder_firstOnATick_empty() public {
        _firstOnATick(State.Empty);
    }

    function test_gas_placeOrder_firstOnATick_loans() public {
        _firstOnATick(State.Loans);
    }

    function test_gas_placeOrder_sameTickAgain_empty() public {
        int24 tick = _spotTick() - 2;
        _place(maker, tick, WALL_SIZE, false);
        _place(maker, tick, WALL_SIZE, true);
        uint256 root = vm.snapshotState();
        _measurePlace("ORDER-02", "unlent, same maker", maker, tick, false);
        vm.revertToState(root);
        _measurePlace("ORDER-02", "unlent, other maker", maker2, tick, false);
        vm.revertToState(root);
        _measurePlace("ORDER-02", "lent, same maker", maker, tick, true);
        vm.revertToState(root);
        _measurePlace("ORDER-02", "lent, other maker", maker2, tick, true);
    }

    function test_gas_placeOrder_newTickNearOrFar_empty() public {
        int24 st = _spotTick();
        _place(maker, st - 2, WALL_SIZE, false);
        uint256 root = vm.snapshotState();
        _measurePlace("ORDER-03", "unlent, adjacent tick", maker, st - 3, false);
        vm.revertToState(root);
        _measurePlace("ORDER-03", "lent, adjacent tick", maker, st - 3, true);
        vm.revertToState(root);
        _measurePlace("ORDER-03", "unlent, tick in a new bitmap word", maker, st - 300, false);
    }

    function _lentPlacements(State state) internal {
        int24 tick = _spotTick() - 3;
        _enterState(state);
        uint256 root = vm.snapshotState();
        _measurePlace("ORDER-04", "lent, direct", maker, tick, true);
        vm.revertToState(root);
        _actorPlacements(tick);
        vm.revertToState(root);
    }

    function _lentPlacementData(int24 tick) internal returns (bytes memory data_) {
        data_ = _lentPlacementData(tick, _lentSize(true, tick, WALL_SIZE));
    }

    function _lentPlacementData(int24 tick, uint128 amount) internal pure returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, tick, amount, true, address(0)));
    }

    function _actorPlacements(int24 tick) internal {
        (uint256 none, uint256 fresh) =
            _unhintedThenHinted("ORDER-04 lent", _orderHint(_captureOrderCtx(true, tick)), _lentPlacementData(tick));
        _record("ORDER-04", "lent, through an actor, no hint", none);
        _record("ORDER-04", "lent, through an actor, fresh hint", fresh);
    }

    function _lentTwin(string memory id, string memory variant, int24 tick) internal {
        _hintedVsUnhinted(id, variant, _orderHint(_captureOrderCtx(true, tick)), _lentPlacementData(tick));
    }

    function test_gas_placeOrder_lent_empty() public {
        _lentPlacements(State.Empty);
    }

    function test_gas_placeOrder_lent_loans() public {
        _lentPlacements(State.Loans);
    }

    function test_gas_placeOrder_lentAfterAPriceMove_moved() public {
        _enterState(State.Moved);
        int24 tick = _spotTick() - 3;
        uint256 root = vm.snapshotState();
        _measurePlace("ORDER-04", "lent, direct", maker, tick, true);
        vm.revertToState(root);
        _actorPlacements(tick);
    }

    function test_gas_placeOrderHinted_sameTickAgain_empty() public {
        int24 tick = _spotTick() - 2;
        uint256 root = vm.snapshotState();
        _place(maker, tick, WALL_SIZE, false);
        _place(maker, tick, WALL_SIZE, true);
        _lentTwin("ORDER-17", "lent, other maker", tick);
        vm.revertToState(root);
        _place(address(hintActor), tick, WALL_SIZE, false);
        _place(address(hintActor), tick, WALL_SIZE, true);
        _lentTwin("ORDER-17", "lent, same maker", tick);
    }

    function test_gas_placeOrderHinted_adjacentTick_empty() public {
        int24 st = _spotTick();
        _place(maker, st - 2, WALL_SIZE, false);
        _lentTwin("ORDER-18", "lent, adjacent tick", st - 3);
    }

    function _placements(uint8 kind, uint256 n) internal view returns (OrderPlacement[] memory orders_) {
        int24 st = _spotTick();
        orders_ = new OrderPlacement[](n);
        for (uint256 i; i < n; ++i) {
            int24 tick = st - 2 - int24(int256(i));
            orders_[i] = OrderPlacement({
                isLiquidity: kind == LIQUIDITY,
                inputIsToken0: true,
                isLent: kind == LENT,
                tick: tick,
                inputAmount: kind == LIQUIDITY ? 0 : 1000e18,
                amount0Max: kind == LIQUIDITY ? 1000e18 : 0,
                amount1Max: 0,
                minShares: 0
            });
        }
    }

    function _batch(uint8 kind, string memory label, uint256 n, State state) internal {
        uint256 root = vm.snapshotState();
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeOrders, (_placements(kind, n), address(0)));
        _enterState(state);
        vm.prank(maker);
        (uint256 used,) = _measureCall(address(pair), data);
        _record("ORDER-06", string.concat(label, " x", vm.toString(n)), used);
        vm.revertToState(root);
    }

    function _batches(State state) internal {
        uint256[3] memory ns = [uint256(1), 8, 32];
        for (uint256 i; i < ns.length; ++i) {
            _batch(UNLENT, "unlent", ns[i], state);
            _batch(LENT, "lent", ns[i], state);
            _batch(LIQUIDITY, "liquidity", ns[i], state);
        }
    }

    function test_gas_placeOrders_batches_empty() public {
        _batches(State.Empty);
    }

    function test_gas_placeOrders_batches_loans() public {
        _batches(State.Loans);
    }

    function _lentBatchHinted(uint256 n, State state) internal {
        uint256 root = vm.snapshotState();
        OrderPlacement[] memory orders = _placements(LENT, n);
        _enterState(state);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](n);
        for (uint256 i; i < n; ++i) {
            hints[i] = _orderHint(_captureOrderCtx(true, orders[i].tick))[0];
        }
        _hintedVsUnhinted(
            "ORDER-19",
            string.concat("lent x", vm.toString(n)),
            hints,
            abi.encodeCall(IUniPoolPairCore.placeOrders, (orders, address(0)))
        );
        assertEq(_restingOrdersOf(address(hintActor)), n, "ORDER-19: every lent order rests");
        vm.revertToState(root);
    }

    function _lentBatchesHinted(State state) internal {
        uint256[3] memory ns = [uint256(1), 8, 32];
        for (uint256 i; i < ns.length; ++i) {
            _lentBatchHinted(ns[i], state);
        }
    }

    function test_gas_placeOrdersHinted_lentBatches_empty() public {
        _lentBatchesHinted(State.Empty);
    }

    function test_gas_placeOrdersHinted_lentBatches_loans() public {
        _lentBatchesHinted(State.Loans);
    }

    function _midRangeTick() internal view returns (int24 tick_) {
        tick_ = _midRangeTickFrom(_spotTick() - 3);
    }

    function _midRangeTickFrom(int24 start) internal pure returns (int24 tick_) {
        tick_ = start;
        while (((tick_ % 10) + 10) % 10 < 3 || ((tick_ % 10) + 10) % 10 > 6) {
            tick_ -= 1;
        }
    }

    function _lentAt(
        string memory variant,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        int24 tick,
        uint256 amount
    ) internal returns (uint256 unhinted_, uint256 hinted_) {
        string memory row = _rowName("ORDER-20", variant);
        (unhinted_, hinted_) = _unhintedThenHinted(row, hints, _lentPlacementData(tick, uint128(amount)));
        assertEq(_restingOrdersOf(address(hintActor)), 1, string.concat(row, ": the order rests"));
    }

    function _lentAtTheMax(uint24 tier, int16 span, string memory grid) internal {
        _onTier(tier);
        if (_capacityHintsRefused()) vm.skip(true);
        int24 tick = _spotTick() - 20 * span;
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _orderHint(_captureOrderCtx(true, tick));
        (uint256 exact, uint256 certified) = _orderMaxes(tick, true, hints[0].legs);
        string memory variant = string.concat("lent, ", grid, " grid, at the ");
        _logCertifiedShare(string.concat("ORDER-20 ", variant, "Max"), exact, certified);
        uint256 root = vm.snapshotState();
        (uint256 unhinted, uint256 hinted) = _lentAt(string.concat(variant, "exact Max"), hints, tick, exact);
        _record("ORDER-20", string.concat(variant, "exact Max/unhinted"), unhinted);
        _record("ORDER-20", string.concat(variant, "exact Max/hinted"), hinted);
        vm.revertToState(root);
        (, hinted) = _lentAt(string.concat(variant, "certified Max"), hints, tick, certified);
        _record("ORDER-20", string.concat(variant, "certified Max/hinted"), hinted);
    }

    function test_gas_placeOrderHinted_lentAtTheMaxOnePercentGrid_empty() public {
        _lentAtTheMax(OnePercentGrid.TIER, 1, "1 %");
    }

    function test_gas_placeOrderHinted_lentAtTheMaxBasisPointGrid_empty() public {
        _lentAtTheMax(BASIS_POINT_TIER, 10, "1 bp");
    }

    function test_gas_placeOrderHinted_lentAtTheMaxFinestGrid_empty() public {
        _lentAtTheMax(FINEST_TIER, 50, "0.17 bp");
    }

    function test_gas_placeOrder_lentWithAStaleHint_loans() public {
        int24 tick = _midRangeTick();
        _enterState(State.Loans);
        int24 afterTheSwap = _spotTickAfterSwap(true, 50_000e18);
        if (afterTheSwap <= tick) tick = _midRangeTickFrom(afterTheSwap - 3);
        ICapacityModel.OrderCapacityContext memory ctx = _captureOrderCtx(true, tick);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _orderHint(ctx);
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.placeOrder, (true, tick, _lentSize(true, tick, WALL_SIZE), true, address(0))
        );
        IUniPoolCapacityModelCurve.CapacityHint[] memory none;
        uint256 root = vm.snapshotState();
        _record("ORDER-07", "lent/unhinted", _callWithHints(none, data));
        vm.revertToState(root);
        uint256 legs = hints[0].legs;
        hints[0].legs = (legs & ((uint256(1) << 192) - 1)) | (((legs >> 128) & type(uint64).max) << 192);
        assertTrue(hints[0].legs != legs, "the fourth leg is wrong");
        _record("ORDER-07", "lent, fourth leg wrong/hinted", _callWithHints(hints, data));
        vm.revertToState(root);
        hints[0].legs = legs;
        _swap(taker2, true, 50_000e18);
        uint256 swapped = vm.snapshotState();
        _record("ORDER-07", "lent, after a 50k swap/unhinted", _callWithHints(none, data));
        vm.revertToState(swapped);
        _record("ORDER-07", "lent, after a 50k swap/hinted", _callWithHints(hints, data));
    }

    function _unfilled(State state) internal {
        uint256 id = _place(maker, _spotTick() - 2, WALL_SIZE, false);
        _enterState(state);
        _measureCancel("ORDER-08", "unlent, whole", id, 0, false);
    }

    function test_gas_cancelOrder_unfilled_empty() public {
        _unfilled(State.Empty);
    }

    function test_gas_cancelOrder_unfilled_loans() public {
        _unfilled(State.Loans);
    }

    function _afterFill(string memory id, string memory variant, bool isLent, uint128 fillIn, bool collect) internal {
        uint256 root = vm.snapshotState();
        int24 tick = _spotTick() - 2;
        uint256 orderId = _place(maker, tick, WALL_SIZE, isLent);
        if (fillIn == type(uint128).max) {
            (, uint128 all) = pair.quoteFillTick(true, tick, 100_000e18);
            _fillTick(tick, all - all / 10_000_000);
        } else {
            _fillTick(tick, fillIn);
        }
        if (collect) _measureCollect(id, variant, orderId);
        else _measureCancel(id, variant, orderId, 0, false);
        vm.revertToState(root);
    }

    function test_gas_cancelOrder_partlyFilled_empty() public {
        _onReferenceOnly();
        _afterFill("ORDER-09", "unlent, half filled", false, 5000e18, false);
        _afterFill("ORDER-09", "lent, half filled", true, 5000e18, false);
    }

    function test_gas_cancelOrder_filled_empty() public {
        _onReferenceOnly();
        _afterFill("ORDER-10", "unlent, fully filled", false, 100_000e18, false);
        _afterFill("ORDER-10", "unlent, after a deep fill", false, type(uint128).max, false);
    }

    function test_gas_cancelOrder_sliceOrWhole_empty() public {
        uint256 id = _place(maker, _spotTick() - 2, WALL_SIZE, false);
        uint256 root = vm.snapshotState();
        _measureCancel("ORDER-11", "unlent, slice of 1000", id, 1000e18, false);
        vm.revertToState(root);
        _measureCancel("ORDER-11", "unlent, whole", id, 0, false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_cancelOrder_lentRequireCash_loans() public {
        _onReferenceOnly();
        uint256 id = _place(maker, _spotTick() - 2, WALL_SIZE, true);
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _measureCancel("ORDER-12", "lent, requireCash", id, 0, true);
        vm.revertToState(root);
        _measureCancel("ORDER-12", "lent, shares allowed", id, 0, false);
    }

    function test_gas_orderOps_withDueTicks_due() public {
        int24 st = _spotTick();
        uint256 resting = _place(maker, st - 10, WALL_SIZE, false);
        uint256 filled = _place(maker, st - 12, WALL_SIZE, false);
        _fillTick(st - 12, 5000e18);
        _enterState(State.Due);
        uint256 root = vm.snapshotState();
        _measurePlace("ORDER-01", "unlent", maker2, st - 14, false);
        vm.revertToState(root);
        _measurePlace("ORDER-04", "lent, direct", maker2, st - 14, true);
        vm.revertToState(root);
        _actorPlacements(st - 14);
        vm.revertToState(root);
        _measureCancel("ORDER-08", "unlent, whole", resting, 0, false);
        vm.revertToState(root);
        _measureCancel("ORDER-11", "unlent, slice of 1000", resting, 1000e18, false);
        vm.revertToState(root);
        _measureCollect("ORDER-13", "unlent, half filled", filled);
    }

    function test_gas_collectOrder_filled_empty() public {
        _afterFill("ORDER-13", "unlent, half filled", false, 5000e18, true);
        _afterFill("ORDER-13", "unlent, after a deep fill", false, type(uint128).max, true);
        _afterFill("ORDER-13", "unlent, fully filled", false, 100_000e18, true);
    }

    function test_gas_transferOrder_newOrExistingOwner_empty() public {
        _onReferenceOnly();
        uint256 id = _place(maker, _spotTick() - 2, WALL_SIZE, false);
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.transferOrder, (id, maker2, "", OrderBook.batchOf(address(pair), id)));
        uint256 root = vm.snapshotState();
        _recordCallAs("ORDER-14", "to a new owner", maker, address(pair), data);
        vm.revertToState(root);
        _place(maker2, _spotTick() - 3, WALL_SIZE, false);
        _recordCallAs("ORDER-14", "to an owner with orders", maker, address(pair), data);
    }

    function _exits(string memory label, uint256 n, uint8 shape) internal {
        _exits(label, n, shape, State.Empty);
    }

    function _exits(string memory label, uint256 n, uint8 shape, State state) internal {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        uint256 first = pair.getNextOrderId();
        OrderExit[] memory exits = new OrderExit[](n);
        uint256 orders;
        for (uint256 i; i < n; ++i) {
            int24 tick = st - 2 - int24(int256(i));
            bool liquidity = shape == LIQUIDITY || (shape == (UNLENT | LIQUIDITY) && i % 2 == 1);
            _placeWall(true, tick, liquidity ? LIQUIDITY : UNLENT, 1000e18);
            if (liquidity) {
                exits[i] = OrderExit({ kind: CLOSE, orderId: 0, amount: 1e18, requireCash: false, tick: tick });
            } else {
                exits[i] = OrderExit({ kind: CANCEL, orderId: first + orders, amount: 0, requireCash: false, tick: 0 });
                orders++;
            }
        }
        OrderExit[] memory reversed = new OrderExit[](n);
        for (uint256 i; i < n; ++i) {
            reversed[i] = exits[n - 1 - i];
        }
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.exitOrders, (reversed, address(0), OrderBook.batchesFor(address(pair), reversed))
        );
        _enterState(state);
        vm.prank(maker);
        (uint256 used,) = _measureCall(address(pair), data);
        _record("ORDER-15", string.concat(label, " x", vm.toString(n)), used);
        vm.revertToState(root);
    }

    function test_gas_exitOrders_withLoans_loans() public {
        _onReferenceOnly();
        _exits("unlent", 10, UNLENT, State.Loans);
        _exits("liquidity", 10, LIQUIDITY, State.Loans);
    }

    function _closesThroughExecuteFor(uint256 n) internal {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        Delegation memory d;
        d.actions = new Action[](n);
        for (uint256 i; i < n; ++i) {
            int24 tick = st - 2 - int24(int256(i));
            _placeWall(true, tick, LIQUIDITY, 1000e18);
            d.actions[n - 1 - i] = Action({ kind: CLOSE, data: abi.encode(tick, uint256(1e18), address(0)) });
        }
        bytes memory data = abi.encodeCall(IUniPoolPairCore.executeFor, (maker, d, "", new bytes[](0)));
        vm.prank(maker);
        (uint256 used,) = _measureCall(address(pair), data);
        _record("ORDER-15", string.concat("liquidity x", vm.toString(n), ", executeFor self-batch of closes"), used);
        assertEq(pair.getLiquidityPosition(maker, st - 2).shares, 0, "ORDER-15: the positions closed");
        vm.revertToState(root);
    }

    function test_gas_exitOrders_versusExecuteFor_empty() public {
        _onReferenceOnly();
        _closesThroughExecuteFor(5);
        _closesThroughExecuteFor(10);
    }

    function test_gas_exitOrders_batches_empty() public {
        _onReferenceOnly();
        _exits("unlent", 5, UNLENT);
        _exits("unlent", 10, UNLENT);
        _exits("liquidity", 5, LIQUIDITY);
        _exits("liquidity", 10, LIQUIDITY);
        _exits("unlent and liquidity", 10, UNLENT | LIQUIDITY);
    }

    function test_gas_cancelOrCollect_onAMixedTickAfterAPartialFill_empty() public {
        _onReferenceOnly();
        int24 tick = _spotTick() - 2;
        uint256 id = pair.getNextOrderId();
        _placeWall(true, tick, UNLENT | LENT | LIQUIDITY, WALL_SIZE);
        _fillTick(tick, 10_000e18);
        uint256 root = vm.snapshotState();
        _measureCancel("ORDER-16", "unlent on an all-three tick, cancel", id, 0, false);
        vm.revertToState(root);
        _measureCollect("ORDER-16", "unlent on an all-three tick, collect", id);
    }
}

contract LimitOrderGasBenchCurvesTest is GasBenchCurves {
    function _curveLentPlacement() internal {
        int24 tick = _spotTick() - 3;
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(tick, true);
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, tick, WALL_SIZE, true, address(0)));
        if ((onTick < inRange ? onTick : inRange) >= WALL_SIZE) {
            uint256 root = vm.snapshotState();
            _recordCallAs("ORDER-04", "lent, direct", maker, address(pair), data);
            vm.revertToState(root);
            (uint256 none, uint256 fresh) =
                _unhintedThenHinted("ORDER-04 lent", _orderHint(_captureOrderCtx(true, tick)), data);
            _record("ORDER-04", "lent, through an actor, no hint", none);
            _record("ORDER-04", "lent, through an actor, fresh hint", fresh);
            return;
        }
        vm.prank(maker);
        (bool ok, uint256 used, bytes memory err) = _tryMeasureCall(address(pair), 0, data);
        assertFalse(ok, "ORDER-04: the lent placement goes through above the lent-order room");
        _recordRevert("ORDER-04", "lent, direct", bytes4(err), used);
        _recordSkip("ORDER-04", "lent, through an actor, no hint", "the direct placement reverts");
        _recordSkip("ORDER-04", "lent, through an actor, fresh hint", "the direct placement reverts");
    }

    function test_gas_placeLentOrder_onEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _curveLentPlacement);
    }
}

contract LimitOrderGasBenchGridsTest is GasBenchGrids {
    function _lentOrderSize(int24 tick) internal view returns (uint128 amount_) {
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(tick, true);
        uint256 room = (onTick < inRange ? onTick : inRange) / 2;
        (uint128 min0,) = pair.getMinTokenAmounts();
        amount_ = room < WALL_SIZE ? uint128(room) : WALL_SIZE;
        if (amount_ < min0) amount_ = 0;
    }

    function _actorLentRows(int24 tick, uint128 amount) internal {
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, tick, amount, true, address(0)));
        (uint256 none, uint256 fresh) =
            _unhintedThenHinted("ORDER-04 lent", _orderHint(_captureOrderCtx(true, tick)), data);
        _record("ORDER-04", _at("lent, through an actor, no hint"), none);
        _record("ORDER-04", _at("lent, through an actor, fresh hint"), fresh);
    }

    function _gridLentPlacements() internal {
        int24 tick = _spotTick() - 3;
        uint128 amount = _lentOrderSize(tick);
        if (amount == 0) {
            string memory reason = "no lent-order room for an order of the minimum size";
            _recordSkip("ORDER-04", _at("lent, direct"), reason);
            _recordSkip("ORDER-04", _at("lent, through an actor, no hint"), reason);
            _recordSkip("ORDER-04", _at("lent, through an actor, fresh hint"), reason);
            return;
        }
        uint256 root = vm.snapshotState();
        _measurePlaceOrder("ORDER-04", _at("lent, direct"), maker, tick, amount, true);
        vm.revertToState(root);
        _actorLentRows(tick, amount);
    }

    function _gridPlacesAndExits() internal {
        int24 tick = _spotTick() - 2;
        uint256 root = vm.snapshotState();
        _measurePlaceOrder("ORDER-01", _at("unlent"), maker, tick, WALL_SIZE, false);
        vm.revertToState(root);
        _gridLentPlacements();
        vm.revertToState(root);
        vm.prank(maker);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, WALL_SIZE, false, address(0));
        _recordCallAs(
            "ORDER-08",
            _at("unlent, whole"),
            maker,
            address(pair),
            abi.encodeCall(
                IUniPoolPairCore.cancelOrder, (orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId))
            )
        );
    }

    function test_gas_placeAndCancelOrder_onEveryCurveOnTheFinestGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FINEST_TIER, _gridPlacesAndExits);
    }

    function test_gas_placeAndCancelOrder_onEveryCurveOnTheOneBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), BASIS_POINT_TIER, _gridPlacesAndExits);
    }

    function test_gas_placeAndCancelOrder_onEveryCurveOnTheFiveBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FIVE_BASIS_POINTS_TIER, _gridPlacesAndExits);
    }

    function test_gas_placeAndCancelOrder_onEveryCurveOnTheTenBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), TEN_BASIS_POINTS_TIER, _gridPlacesAndExits);
    }

    function test_gas_placeAndCancelOrder_onEveryCurveOnTheThirtyBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), THIRTY_BASIS_POINTS_TIER, _gridPlacesAndExits);
    }
}
