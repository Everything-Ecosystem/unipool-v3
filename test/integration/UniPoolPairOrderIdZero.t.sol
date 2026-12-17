// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Order, OrderExit } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairOrderBatchFixture } from "./UniPoolPairOrderBatchFixture.sol";

contract UniPoolPairOrderIdZeroTest is UniPoolPairOrderBatchFixture {
    function setUp() public override {
        super.setUp();
        _open(_defaultCell(100));
    }

    function _exitOfIdZero(IUniPoolPairCore.ActionKind kind) internal pure returns (OrderExit[] memory exits_) {
        exits_ = new OrderExit[](1);
        exits_[0] = OrderExit({ kind: uint8(kind), orderId: 0, amount: 0, requireCash: false, tick: 0 });
    }

    function _expectNotFound() internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
    }

    function _assertIdZeroReadsAsAbsent(address who, bytes memory batch, string memory label) internal {
        bytes[] memory batches = new bytes[](1);
        batches[0] = batch;
        vm.startPrank(who);
        _expectNotFound();
        pair.cancelOrder(0, 0, false, address(0), batch);
        _expectNotFound();
        pair.collectOrder(0, address(0), batch);
        _expectNotFound();
        pair.transferOrder(0, carol, "", batch);
        _expectNotFound();
        pair.exitOrders(_exitOfIdZero(IUniPoolPairCore.ActionKind.CANCEL_ORDER), address(0), batches);
        _expectNotFound();
        pair.exitOrders(_exitOfIdZero(IUniPoolPairCore.ActionKind.COLLECT_ORDER), address(0), batches);
        vm.stopPrank();
        Order memory empty;
        assertEq(
            keccak256(abi.encode(pair.getOrder(batch, 0))),
            keccak256(abi.encode(empty)),
            string.concat(label, ": the view reads order 0 as an absent order")
        );
        assertEq(pair.getOrderValue(batch, 0).principal, 0, string.concat(label, ": order 0 is worth nothing"));
    }

    function test_orderDoors_takeIdZeroAsAnAbsentOrder_onAPairThatHasNoOrderYet() public {
        assertEq(pair.getNextOrderId(), 1, "setup: a fresh pair has placed no order");

        _assertIdZeroReadsAsAbsent(alice, "", "no order yet");

        assertEq(pair.getNextOrderId(), 1, "no refused door took an order id");
    }

    function test_orderDoors_takeIdZeroAsAnAbsentOrder_withTheDetailOfThePairsFirstRecord() public {
        Grid memory g = _place(alice, 3, 0);
        assertEq(g.firstId, 1, "setup: the pair's first order is order 1");
        bytes32 record = _record(_key(g.batches[0]));

        _assertIdZeroReadsAsAbsent(alice, g.batches[0], "the record holding order 1");

        assertEq(_record(_key(g.batches[0])), record, "the record of order 1 is untouched");
        assertEq(OrderBook.getOrder(pair, 1).owner, alice, "order 1 is still its maker's");
        _cancel(alice, 1, 0);
        assertEq(OrderBook.getOrder(pair, 1).owner, address(0), "order 1 still exits through its own id");
    }

    function test_orderDoors_takeIdZeroAsAnAbsentOrder_withADetailRekeyedToBaseZero() public {
        Grid memory g = _place(alice, 3, 0);
        bytes memory rekeyed = _withWord(g.batches[0], 0, ORDER);
        assertEq(_record(ORDER), bytes32(0), "setup: no record is keyed at base 0");

        _assertIdZeroReadsAsAbsent(alice, rekeyed, "a detail rekeyed to base 0");

        assertEq(_record(_key(g.batches[0])), keccak256(g.batches[0]), "the live record is untouched");
        _assertGrid(g, "after the id 0 probes");
    }
}
