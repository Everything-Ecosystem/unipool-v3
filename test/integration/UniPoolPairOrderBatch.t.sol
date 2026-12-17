// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Action, Delegation, LoanId, Order, OrderExit, OrderPlacement, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairOrderBatchFixture } from "./UniPoolPairOrderBatchFixture.sol";

contract UniPoolPairOrderBatchTest is UniPoolPairOrderBatchFixture {
    function setUp() public override {
        super.setUp();
        _open(_defaultCell(100));
    }

    function _assertSameOrder(Order memory a, Order memory b, string memory label) internal pure {
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), label);
    }

    function _cancelExit(uint256 id) internal pure returns (OrderExit memory exit_) {
        exit_ = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), orderId: id, amount: 0, requireCash: false, tick: 0
        });
    }

    function _expectMismatch(address who, uint256 id, bytes memory batch) internal {
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        pair.cancelOrder(id, 0, false, address(0), batch);
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        pair.collectOrder(id, address(0), batch);
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        pair.transferOrder(id, carol, "", batch);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        pair.getOrder(batch, id);
    }

    function _expectRefused(address who, uint256 id, bytes memory batch) internal {
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(id, 0, false, address(0), batch);
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.collectOrder(id, address(0), batch);
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.transferOrder(id, carol, "", batch);
    }

    function _expectAbsent(address who, uint256 id, bytes memory batch) internal {
        _expectRefused(who, id, batch);
        Order memory empty;
        _assertSameOrder(pair.getOrder(batch, id), empty, "the view reads an absent order");
        assertEq(pair.getOrderValue(batch, id).principal, 0, "an absent order is worth nothing");
    }

    function test_placeOrder_returnsADetailOfOneItsRecordHashes() public {
        (uint256 id, bytes memory batch) = _placeOne(alice, true);
        assertEq(_key(batch), id | ORDER, "the record is keyed by the order's id");
        assertEq(_count(batch), 1, "a single placement is a batch of one");
        assertEq(_record(id | ORDER), keccak256(batch), "the record hashes the detail");
        Order memory order = pair.getOrder(batch, id);
        assertEq(order.owner, alice, "the detail holds the owner");
        assertTrue(order.inputIsToken0, "the detail holds the side");
        _assertRecordOf(id, "single placement");
        _check("single placement");
    }

    function test_placeOrders_returnsOneDetailPerTenOrders() public {
        Grid memory g = _place(alice, 23, 0);
        assertEq(g.batches.length, 3, "23 orders are three records");
        for (uint256 k; k < 3; ++k) {
            assertEq(_key(g.batches[k]), (g.firstId + k * MAX_ORDERS) | ORDER, "each record keyed by its first id");
            assertEq(_count(g.batches[k]), k < 2 ? MAX_ORDERS : 3, "ten orders a record, the rest in the last");
            assertEq(_record(_key(g.batches[k])), keccak256(g.batches[k]), "each record hashes its detail");
        }
        for (uint256 i; i < g.count; ++i) {
            assertEq(OrderBook.getOrder(pair, g.firstId + i).owner, alice, "every order is the owner's");
        }
        _assertGrid(g, "23 orders");
    }

    function test_placeOrders_withDepositsOnly_writesNoRecord() public {
        int24 tick = _levelTick(0, _spotTickNow());
        OrderPlacement[] memory entries = new OrderPlacement[](1);
        entries[0] = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: _unit(true),
            amount1Max: 0,
            minShares: 0
        });
        uint256 next = pair.getNextOrderId();
        vm.prank(alice);
        (uint256 firstId, bytes[] memory batches) = pair.placeOrders(entries, address(0));
        assertEq(firstId, next, "no order id taken");
        assertEq(batches.length, 0, "no record");
        assertEq(_record(next | ORDER), bytes32(0), "nothing stored");
    }

    function test_doors_returnTheDetailTheirRecordNowHashes() public {
        Grid memory g = _place(alice, 6, 0);
        _fillLevel(g, 0, 5000);
        bytes memory collected = _collect(alice, g.firstId);
        assertEq(_record(_key(collected)), keccak256(collected), "collect");
        bytes memory sliced = _cancel(alice, g.firstId + 2, _unit(true) / 2);
        assertEq(_record(_key(sliced)), keccak256(sliced), "slice");
        bytes memory whole = _cancel(alice, g.firstId + 1, 0);
        assertEq(_record(_key(whole)), keccak256(whole), "whole cancel");
        Order memory empty;
        _assertSameOrder(pair.getOrder(whole, g.firstId + 1), empty, "a cancelled order's entry is closed");
        _assertGrid(g, "after the doors");
    }

    function test_collectOrder_resnapsTheAccumulatorTheRecordHolds() public {
        Grid memory g = _place(alice, 3, 0);
        _fillLevel(g, 0, 5000);
        bytes memory collected = _collect(alice, g.firstId);
        Order memory order = pair.getOrder(collected, g.firstId);
        assertEq(order.yieldAccEntry, pair.getExecBucketDead(order.tick, true).yieldFillAcc, "the re-snapped basis");
        assertGt(order.yieldAccEntry, 0, "the fill moved the accumulator");
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(g.firstId, address(0), collected);
        _assertGrid(g, "after the collect");
    }

    function test_doors_refuseAForgedTruncatedExtendedOrSwappedDetail_recordUntouched() public {
        Grid memory g = _place(alice, 4, 0);
        bytes memory batch = g.batches[0];
        bytes32 record = _record(_key(batch));
        uint256 id = g.firstId + 1;
        _expectMismatch(alice, id, _withWord(batch, 5, _word(batch, 5) + 1));
        bytes memory truncated = new bytes(batch.length - 32);
        for (uint256 w; w < truncated.length / 32; ++w) {
            truncated = _withWord(truncated, w, _word(batch, w));
        }
        _expectMismatch(alice, id, truncated);
        _expectMismatch(alice, id, bytes.concat(batch, bytes32(0)));
        bytes memory swapped = _withWord(_withWord(batch, 2, _word(batch, 5)), 5, _word(batch, 2));
        swapped = _withWord(_withWord(swapped, 3, _word(batch, 6)), 6, _word(batch, 3));
        swapped = _withWord(_withWord(swapped, 4, _word(batch, 7)), 7, _word(batch, 4));
        _expectMismatch(alice, id, swapped);
        _expectMismatch(alice, id, _withWord(batch, 1, uint256(uint160(bob))));
        assertEq(_record(_key(batch)), record, "the record is untouched");
    }

    function test_doors_refuseAStaleDetail_recordUntouched() public {
        Grid memory g = _place(alice, 3, 0);
        bytes memory stale = g.batches[0];
        _cancel(alice, g.firstId, 0);
        bytes32 record = _record(_key(stale));
        _expectMismatch(alice, g.firstId + 1, stale);
        assertEq(_record(_key(stale)), record, "the record is untouched");
    }

    function test_doors_refuseAnotherRecordsDetailUnderItsKey() public {
        Grid memory a = _place(alice, 2, 0);
        Grid memory b = _place(bob, 2, 0);
        bytes memory forged = _withWord(b.batches[0], 0, _key(a.batches[0]));
        _expectMismatch(alice, a.firstId, forged);
    }

    function test_doors_takeAnotherOwnersGenuineDetail_asSomeoneElsesOrder() public {
        Grid memory g = _place(alice, 2, 0);
        _expectRefused(bob, g.firstId, g.batches[0]);
        assertEq(pair.getOrder(g.batches[0], g.firstId).owner, alice, "the view reads the owner's order");
        assertEq(_record(_key(g.batches[0])), keccak256(g.batches[0]), "the record is untouched");
    }

    function test_doors_takeAnEmptyOrUnknownDetail_asAnAbsentOrder() public {
        Grid memory g = _place(alice, 2, 0);
        _expectAbsent(alice, g.firstId, "");
        _expectAbsent(alice, g.firstId, _withWord(g.batches[0], 0, (g.firstId + 100) | ORDER));
        _expectAbsent(alice, g.firstId, _withWord(g.batches[0], 0, g.firstId));
        _expectAbsent(alice, 0, "");
    }

    function test_doors_readAnOrderOutsideItsDetail_asAnAbsentOrder() public {
        Grid memory a = _place(alice, 2, 0);
        Grid memory b = _place(alice, 2, 0);
        _expectAbsent(alice, b.firstId, a.batches[0]);
        _expectAbsent(alice, a.firstId + 5, a.batches[0]);
    }

    function test_doors_readAClosedEntry_asAnAbsentOrder() public {
        Grid memory g = _place(alice, 3, 0);
        bytes memory batch = _cancel(alice, g.firstId + 1, 0);
        _expectAbsent(alice, g.firstId + 1, batch);
    }

    function test_cancel_everyOrder_deletesTheRecord() public {
        Grid memory g = _place(alice, 3, 0);
        uint256 key = _key(g.batches[0]);
        _cancel(alice, g.firstId, 0);
        _cancel(alice, g.firstId + 1, 0);
        assertEq(_record(key), keccak256(_detail(g.firstId + 2)), "a record with an open order stays");
        bytes memory last = _cancel(alice, g.firstId + 2, 0);
        assertEq(_record(key), bytes32(0), "the last close deletes the record");
        assertFalse(_hasOpen(last), "the returned detail holds no open order");
        _expectAbsent(alice, g.firstId, last);
        _assertGrid(g, "all cancelled");
    }

    function test_transferOrder_onlyOrderOfItsRecord_movesInPlace() public {
        (uint256 id, bytes memory batch) = _placeOne(alice, true);
        (bytes memory kept, bytes memory moved) = _transfer(alice, id, bob);
        assertEq(moved.length, 0, "no record moved");
        assertEq(_key(kept), _key(batch), "the same record");
        assertEq(pair.getOrder(kept, id).owner, bob, "the new owner");
        _expectRefused(alice, id, kept);
        _cancel(bob, id, 0);
        _check("transfer in place");
    }

    function test_transferOrder_outOfABatchOfSeveral_movesItToItsOwnRecord() public {
        Grid memory g = _place(alice, 4, 0);
        uint256 id = g.firstId + 2;
        Order memory before = pair.getOrder(g.batches[0], id);
        (bytes memory kept, bytes memory moved) = _transfer(alice, id, bob);
        assertEq(_key(moved), id | ORDER | (1 << 255), "the moved order's own record");
        assertEq(_count(moved), 1, "one order");
        assertEq(_record(_key(moved)), keccak256(moved), "the moved record hashes its detail");
        assertEq(_record(_key(kept)), keccak256(kept), "the source record hashes its detail");
        Order memory after_ = pair.getOrder(moved, id);
        before.owner = bob;
        _assertSameOrder(after_, before, "the moved order keeps every field but its owner");
        Order memory empty;
        _assertSameOrder(pair.getOrder(kept, id), empty, "the source entry is closed");
        _expectRefused(alice, id, moved);
        _expectMismatch(alice, g.firstId, g.batches[0]);
        _cancel(bob, id, 0);
        _assertGrid(g, "transfer out");
    }

    function test_exitOrders_findsEachOrderInItsDetail_inAnyOrder() public {
        Grid memory a = _place(alice, 3, 0);
        Grid memory b = _place(alice, 2, 0);
        OrderExit[] memory exits = new OrderExit[](4);
        exits[0] = _cancelExit(b.firstId + 1);
        exits[1] = _cancelExit(a.firstId);
        exits[2] = _cancelExit(b.firstId);
        exits[3] = _cancelExit(a.firstId + 2);
        bytes[] memory batches = new bytes[](3);
        batches[0] = b.batches[0];
        batches[1] = _withWord(a.batches[0], 0, 1);
        batches[2] = a.batches[0];
        vm.recordLogs();
        vm.prank(alice);
        bytes[] memory out = pair.exitOrders(exits, address(0), batches);
        _ingest();
        OrderBook.keepAll(address(pair), out);
        assertEq(out.length, 3, "the same details back");
        assertEq(keccak256(out[1]), keccak256(batches[1]), "a detail no exit reads comes back as handed in");
        assertEq(_record(_key(b.batches[0])), bytes32(0), "a fully exited record is deleted");
        assertEq(_record(_key(a.batches[0])), keccak256(out[2]), "a partly exited record hashes its detail");
        assertEq(pair.getOrder(out[2], a.firstId + 1).owner, alice, "the untouched order rests");
        _assertGrid(a, "exit a");
        _assertGrid(b, "exit b");
    }

    function test_exitOrders_missingDetail_readsTheOrderAsAbsent() public {
        Grid memory a = _place(alice, 2, 0);
        Grid memory b = _place(alice, 2, 0);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = _cancelExit(a.firstId);
        bytes[] memory batches = new bytes[](1);
        batches[0] = b.batches[0];
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.exitOrders(exits, address(0), batches);
    }

    function test_executeFor_findsLoanAndOrderDetailsInOneList() public {
        Grid memory g = _place(alice, 3, 0);
        (LoanId loanId, bytes memory loanBatch) = _borrowOne(alice, true);
        Action[] memory actions = new Action[](3);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            data: abi.encode(g.firstId + 1, uint256(0), false, address(0))
        });
        actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_repayParams(loanId, pair.getLoan(loanBatch, loanId).amount))
        });
        actions[2] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER), data: abi.encode(g.firstId, bob, bytes(""))
        });
        Delegation memory d = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: type(uint40).max, reusable: false
        });
        bytes[] memory batches = new bytes[](2);
        batches[0] = g.batches[0];
        batches[1] = loanBatch;
        vm.recordLogs();
        vm.prank(alice);
        bytes[] memory out = pair.executeFor(alice, d, "", batches);
        _ingest();
        OrderBook.keepAll(address(pair), out);
        assertEq(out.length, 3, "the two details, then the moved order's record");
        assertEq(_record(_key(out[0])), keccak256(out[0]), "the order record hashes its detail");
        assertEq(pair.getLoanBatch(_key(out[1])), bytes32(0), "the loan record, repaid in full, is deleted");
        assertEq(_key(out[2]), g.firstId | ORDER | (1 << 255), "the transferred order's own record");
        assertEq(pair.getOrder(out[2], g.firstId).owner, bob, "the transferred order is bob's");
        _assertGrid(g, "executeFor");
    }

    function test_loanAndOrderDoors_readTheOthersDetailAsAbsent() public {
        Grid memory g = _place(alice, 2, 0);
        (LoanId loanId, bytes memory loanBatch) = _borrowOne(alice, true);
        _expectAbsent(alice, LoanId.unwrap(loanId), loanBatch);
        RepayParams memory params = _repayParams(LoanId.wrap(g.firstId), 1);
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(params, g.batches[0]);
        assertEq(pair.getLoan(g.batches[0], LoanId.wrap(g.firstId)).owner, address(0), "no loan in an order detail");
    }

    function test_events_rebuildEveryRecord_throughFillsSlicesTransfersAndExits() public {
        Grid memory g = _place(alice, 14, 0x2A);
        _fillLevel(g, 0, 5000);
        _fillLevel(g, 1, 5000);
        _fillLevel(g, 2, 20_000);
        _collect(alice, g.firstId);
        _cancel(alice, g.firstId + 4, _unit(true) / 3);
        _transfer(alice, g.firstId + 6, bob);
        _transfer(alice, g.firstId + 11, carol);
        _cancel(carol, g.firstId + 11, 0);
        _assertGrid(g, "mid life");
        _exitAll(alice, g);
        _exitAll(bob, g);
        _assertGrid(g, "after the exits");
    }
}
