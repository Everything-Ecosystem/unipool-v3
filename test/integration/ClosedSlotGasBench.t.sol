// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";

import { FillTickParams, OrderExit, OrderFilledData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;

contract ClosedSlotGasBenchTest is UniPoolPairLiquidityPositionFixture {
    uint8 internal constant LENT = 0;
    uint8 internal constant DEAD = 1;
    uint8 internal constant ALTERNATING = 2;

    uint256[] internal ids;

    function setUp() public override {
        super.setUp();
        _openToken1Loan(borrower, 5000e18, 200);
        _swapDir(true, 30_000e18);
        _swapDir(false, 70_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        _swapDir(true, 5000e18);
        vm.warp(vm.getBlockTimestamp() + 90);
        vm.roll(vm.getBlockNumber() + 30);
        pair.updateState();
        factory.setFillTicks(0, 64, _pairs());
        address[4] memory who = [maker, alice, bob, taker];
        for (uint256 i; i < who.length; ++i) {
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _log(string memory label, uint256 gas) internal pure {
        console2.log(string.concat("bench ", label), gas);
    }

    function _lastGas() internal view returns (uint256 gas_) {
        Vm.Gas memory g = vm.lastCallGas();
        uint256 refund = g.gasRefunded > 0 ? uint256(uint64(g.gasRefunded)) : 0;
        gas_ = g.gasTotalUsed - (refund < g.gasTotalUsed / 5 ? refund : g.gasTotalUsed / 5);
    }

    function _place(address who, uint128 size, int24 tick, bool lent) internal returns (uint256 id_) {
        token0.mint(who, size);
        vm.prank(who);
        (id_,) = pair.placeOrderTracked(true, tick, size, lent, address(0));
        ids.push(id_);
    }

    function _wall(uint256 i, uint8 kind) internal view returns (bool lent_) {
        lent_ = kind == LENT || (kind == ALTERNATING && i % 2 == 0);
    }

    function _book(uint256 n, uint8 kind) internal {
        int24 st = _spotTick();
        for (uint256 i; i < n; ++i) {
            _place(i % 2 == 0 ? maker : alice, 20_000e18, st - int24(int256(i)), _wall(i, kind));
        }
    }

    function _fills(Vm.Log[] memory logs) internal view returns (uint256 fills_, uint256 closes_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            fills_++;
            if (abi.decode(logs[i].data, (OrderFilledData)).remainingFactorAfter == 0) closes_++;
        }
    }

    function _swapHinted(uint128 amountIn) internal returns (uint256 gas_, uint256 fills_, uint256 closes_) {
        token1.mint(taker, amountIn);
        uint16 k = _views().quoteSwapPlan(true, amountIn);
        SwapParams memory p =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" });
        vm.recordLogs();
        vm.prank(taker);
        pair.swapWithHint(p, k);
        gas_ = _lastGas();
        (fills_, closes_) = _fills(vm.getRecordedLogs());
    }

    function _benchSwap(uint256 n, uint8 kind, bool through) internal {
        _book(n, kind);
        vm.warp(vm.getBlockTimestamp() + 600);
        vm.roll(vm.getBlockNumber() + 50);
        uint128 amountIn = through ? (n > 10 ? 3_000_000e18 : 1_500_000e18) : _midBook(n);
        (uint256 gas, uint256 fills, uint256 closes) = _swapHinted(amountIn);
        if (through) assertEq(closes, n, "every wall closed");
        else assertLt(closes, n, "the swap stopped inside the book");
        string memory k = kind == LENT ? "lent" : kind == DEAD ? "dead" : "alt";
        _log(
            string.concat(
                "swapWithHint ",
                k,
                " walls ",
                vm.toString(n),
                through ? " through" : " mid-book",
                " fills ",
                vm.toString(fills),
                " closes ",
                vm.toString(closes)
            ),
            gas
        );
    }

    function _midBook(uint256 n) internal view returns (uint128 amountIn_) {
        amountIn_ = 20_000e18;
        while (_views().quoteSwapPlan(true, amountIn_) < (n + 1) / 2) {
            amountIn_ = amountIn_ * 5 / 4;
        }
    }

    function test_gas_swap_lent_1_through() public {
        _benchSwap(1, LENT, true);
    }

    function test_gas_swap_lent_3_through() public {
        _benchSwap(3, LENT, true);
    }

    function test_gas_swap_lent_8_through() public {
        _benchSwap(8, LENT, true);
    }

    function test_gas_swap_lent_10_through() public {
        _benchSwap(10, LENT, true);
    }

    function test_gas_swap_lent_20_through() public {
        _benchSwap(20, LENT, true);
    }

    function test_gas_swap_dead_1_through() public {
        _benchSwap(1, DEAD, true);
    }

    function test_gas_swap_dead_3_through() public {
        _benchSwap(3, DEAD, true);
    }

    function test_gas_swap_dead_8_through() public {
        _benchSwap(8, DEAD, true);
    }

    function test_gas_swap_dead_10_through() public {
        _benchSwap(10, DEAD, true);
    }

    function test_gas_swap_dead_20_through() public {
        _benchSwap(20, DEAD, true);
    }

    function test_gas_swap_alt_1_through() public {
        _benchSwap(1, ALTERNATING, true);
    }

    function test_gas_swap_alt_3_through() public {
        _benchSwap(3, ALTERNATING, true);
    }

    function test_gas_swap_alt_8_through() public {
        _benchSwap(8, ALTERNATING, true);
    }

    function test_gas_swap_alt_10_through() public {
        _benchSwap(10, ALTERNATING, true);
    }

    function test_gas_swap_alt_20_through() public {
        _benchSwap(20, ALTERNATING, true);
    }

    function test_gas_swap_lent_3_midBook() public {
        _benchSwap(3, LENT, false);
    }

    function test_gas_swap_lent_8_midBook() public {
        _benchSwap(8, LENT, false);
    }

    function test_gas_swap_lent_10_midBook() public {
        _benchSwap(10, LENT, false);
    }

    function test_gas_swap_lent_20_midBook() public {
        _benchSwap(20, LENT, false);
    }

    function test_gas_swap_dead_3_midBook() public {
        _benchSwap(3, DEAD, false);
    }

    function test_gas_swap_dead_8_midBook() public {
        _benchSwap(8, DEAD, false);
    }

    function test_gas_swap_dead_10_midBook() public {
        _benchSwap(10, DEAD, false);
    }

    function test_gas_swap_dead_20_midBook() public {
        _benchSwap(20, DEAD, false);
    }

    function test_gas_swap_alt_8_midBook() public {
        _benchSwap(8, ALTERNATING, false);
    }

    function test_gas_swap_alt_20_midBook() public {
        _benchSwap(20, ALTERNATING, false);
    }

    function _cells(uint256 n) internal {
        int24 st = _spotTick();
        for (uint256 i; i < n; ++i) {
            token0.mint(maker, 20_000e18);
            vm.prank(maker);
            pair.placeLiquidity(st - int24(int256(i)), 20_000e18, 0, 0, address(0));
        }
    }

    function _swapUp(uint128 amountIn) internal returns (uint256 gas_) {
        token0.mint(taker, amountIn);
        uint16 k = _views().quoteSwapPlan(false, amountIn);
        SwapParams memory p =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" });
        vm.prank(taker);
        pair.swapWithHint(p, k);
        gas_ = _lastGas();
    }

    function _benchCells(uint256 n) internal {
        _cells(n);
        uint128 amountIn = n > 10 ? 3_000_000e18 : 1_500_000e18;
        (uint256 down,,) = _swapHinted(amountIn);
        uint256 up = _swapUp(amountIn * 3);
        (uint256 again,,) = _swapHinted(amountIn);
        _log(string.concat("cells ", vm.toString(n), " first cross"), down);
        _log(string.concat("cells ", vm.toString(n), " re-cross back"), up);
        _log(string.concat("cells ", vm.toString(n), " re-cross again"), again);
    }

    function test_gas_cells_1_recrossed() public {
        _benchCells(1);
    }

    function test_gas_cells_8_recrossed() public {
        _benchCells(8);
    }

    function test_gas_cells_20_recrossed() public {
        _benchCells(20);
    }

    function _fillTickGas(int24 tick, uint128 amountIn) internal returns (uint256 gas_) {
        token1.mint(taker, amountIn);
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        gas_ = _lastGas();
    }

    function test_gas_fillTick_closesADeadWall() public {
        int24 tick = _spotTick() - 1;
        _place(maker, 20_000e18, tick, false);
        _log("fillTick closes a dead wall", _fillTickGas(tick, 1_000_000e18));
    }

    function test_gas_fillTick_closesALentWall() public {
        int24 tick = _spotTick() - 1;
        _place(maker, 20_000e18, tick, true);
        _log("fillTick closes a lent wall", _fillTickGas(tick, 1_000_000e18));
    }

    function test_gas_fillTick_partialDeadWall() public {
        int24 tick = _spotTick() - 1;
        _place(maker, 20_000e18, tick, false);
        _log("fillTick partial dead wall", _fillTickGas(tick, 2000e18));
    }

    function test_gas_fillTick_drainsACell() public {
        int24 tick = _spotTick() - 1;
        token0.mint(maker, 20_000e18);
        vm.prank(maker);
        pair.placeLiquidity(tick, 20_000e18, 0, 0, address(0));
        _log("fillTick drains a cell", _fillTickGas(tick, 1_000_000e18));
    }

    function test_gas_swap_wallsOutOfReach() public {
        int24 st = _spotTick();
        for (uint256 i; i < 8; ++i) {
            _place(maker, 20_000e18, st - 40 - int24(int256(i)), false);
        }
        (uint256 gas, uint256 fills,) = _swapHinted(50_000e18);
        assertEq(fills, 0, "no wall reached");
        _log("swapWithHint 8 walls out of reach", gas);
    }

    function test_gas_swap_noWall() public {
        (uint256 gas,,) = _swapHinted(50_000e18);
        _log("swapWithHint no wall", gas);
    }

    function _closedPair(bool lent) internal returns (uint256 a_, uint256 b_) {
        int24 st = _spotTick();
        a_ = _place(maker, 20_000e18, st, lent);
        b_ = _place(alice, 9000e18, st, lent);
        _swapHinted(1_000_000e18);
        assertTrue(_views().getOrderValue(a_).closed, "closed");
    }

    function _collect(address who, uint256 id) internal returns (uint256 gas_) {
        vm.prank(who);
        pair.collectOrder(id, address(0));
        gas_ = _lastGas();
    }

    function _cancel(address who, uint256 id) internal returns (uint256 gas_) {
        vm.prank(who);
        pair.cancelOrder(id, 0, false, address(0));
        gas_ = _lastGas();
    }

    function test_gas_collectClosed_dead() public {
        (uint256 a, uint256 b) = _closedPair(false);
        _log("collect closed dead first", _collect(maker, a));
        _log("collect closed dead last", _collect(alice, b));
    }

    function test_gas_collectClosed_lent() public {
        (uint256 a, uint256 b) = _closedPair(true);
        _log("collect closed lent first", _collect(maker, a));
        _log("collect closed lent last", _collect(alice, b));
    }

    function test_gas_cancelClosed_dead() public {
        (uint256 a, uint256 b) = _closedPair(false);
        _log("cancel closed dead first", _cancel(maker, a));
        _log("cancel closed dead last", _cancel(alice, b));
    }

    function test_gas_cancelClosed_lent() public {
        (uint256 a, uint256 b) = _closedPair(true);
        _log("cancel closed lent first", _cancel(maker, a));
        _log("cancel closed lent last", _cancel(alice, b));
    }

    function _openPair(bool lent, bool partial_) internal returns (uint256 a_, uint256 b_) {
        int24 st = _spotTick();
        a_ = _place(maker, 20_000e18, st - 1, lent);
        b_ = _place(alice, 9000e18, st - 1, lent);
        if (partial_) {
            token1.mint(taker, 3000e18);
            vm.prank(taker);
            pair.fillTick(
                FillTickParams({ isToken0Out: true, tick: st - 1, amountIn: 3000e18, amountOut: 0, to: taker })
            );
        }
    }

    function test_gas_cancelOpen_dead_unfilled() public {
        (uint256 a, uint256 b) = _openPair(false, false);
        _log("cancel open dead unfilled", _cancel(maker, a));
        _log("cancel open dead unfilled last", _cancel(alice, b));
    }

    function test_gas_cancelOpen_lent_unfilled() public {
        (uint256 a, uint256 b) = _openPair(true, false);
        _log("cancel open lent unfilled", _cancel(maker, a));
        _log("cancel open lent unfilled last", _cancel(alice, b));
    }

    function test_gas_cancelOpen_dead_partiallyFilled() public {
        (uint256 a, uint256 b) = _openPair(false, true);
        _log("cancel open dead partial", _cancel(maker, a));
        _log("cancel open dead partial last", _cancel(alice, b));
    }

    function test_gas_cancelOpen_lent_partiallyFilled() public {
        (uint256 a, uint256 b) = _openPair(true, true);
        _log("cancel open lent partial", _cancel(maker, a));
        _log("cancel open lent partial last", _cancel(alice, b));
    }

    function test_gas_collectOpen_partiallyFilled() public {
        (uint256 a,) = _openPair(false, true);
        _log("collect open dead partial", _collect(maker, a));
    }

    function test_gas_collectOpen_lent_partiallyFilled() public {
        (uint256 a,) = _openPair(true, true);
        _log("collect open lent partial", _collect(maker, a));
    }

    function test_gas_exitOrders_threeClosedAndOneOpen() public {
        int24 st = _spotTick();
        uint256 first = _views().getNextOrderId();
        _place(maker, 20_000e18, st, false);
        _place(maker, 9000e18, st, true);
        _place(maker, 7000e18, st - 1, false);
        _swapHinted(1_000_000e18);
        _place(maker, 5000e18, _spotTick() - 30, false);
        OrderExit[] memory exits = new OrderExit[](4);
        for (uint256 j; j < 4; ++j) {
            exits[j] = OrderExit({
                kind: uint8(
                    j == 0 ? IUniPoolPairCore.ActionKind.CANCEL_ORDER : IUniPoolPairCore.ActionKind.COLLECT_ORDER
                ),
                orderId: first + 3 - j,
                amount: 0,
                requireCash: false,
                tick: 0
            });
        }
        vm.prank(maker);
        pair.exitOrders(exits, address(0));
        _log("exitOrders 3 closed + 1 open", _lastGas());
    }

    function test_gas_transferOrder_closedAndOpen() public {
        (uint256 a,) = _closedPair(false);
        uint256 o = _place(maker, 5000e18, _spotTick() - 30, false);
        vm.prank(maker);
        pair.transferOrder(a, bob, "");
        _log("transferOrder closed", _lastGas());
        vm.prank(maker);
        pair.transferOrder(o, bob, "");
        _log("transferOrder open", _lastGas());
        _log("collect closed after transfer", _collect(bob, a));
    }
}
