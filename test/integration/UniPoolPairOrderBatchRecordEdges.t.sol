// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Order, OrderExit } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairOrderBatchFixture } from "./UniPoolPairOrderBatchFixture.sol";

contract UniPoolPairOrderBatchRecordEdgesTest is UniPoolPairOrderBatchFixture {
    function setUp() public override {
        super.setUp();
        _open(_defaultCell(100));
    }

    function _prefix(bytes memory data, uint256 n) internal pure returns (bytes memory out_) {
        out_ = new bytes(n);
        for (uint256 i; i < n; ++i) {
            out_[i] = data[i];
        }
    }

    function _cancelExit(uint256 id) internal pure returns (OrderExit memory exit_) {
        exit_ = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), orderId: id, amount: 0, requireCash: false, tick: 0
        });
    }

    function _expectDoorsRevert(address who, uint256 id, bytes memory batch, bytes4 selector) internal {
        vm.prank(who);
        vm.expectRevert(selector);
        pair.cancelOrder(id, 0, false, address(0), batch);
        vm.prank(who);
        vm.expectRevert(selector);
        pair.collectOrder(id, address(0), batch);
        vm.prank(who);
        vm.expectRevert(selector);
        pair.transferOrder(id, carol, "", batch);
    }

    function _expectAbsent(address who, uint256 id, bytes memory batch, string memory label) internal {
        _expectDoorsRevert(who, id, batch, IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        Order memory empty;
        assertEq(
            keccak256(abi.encode(pair.getOrder(batch, id))),
            keccak256(abi.encode(empty)),
            string.concat(label, ": the view reads an absent order")
        );
        assertEq(pair.getOrderValue(batch, id).principal, 0, string.concat(label, ": an absent order is worth nothing"));
    }

    function _expectMismatch(address who, uint256 id, bytes memory batch) internal {
        _expectDoorsRevert(who, id, batch, IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        pair.getOrder(batch, id);
    }

    function test_placeOrders_tenAndTwentyOrders_writeOneAndTwoFullRecords() public {
        uint256[2] memory sizes = [uint256(10), 20];
        for (uint256 k; k < sizes.length; ++k) {
            uint256 next = pair.getNextOrderId();
            Grid memory g = _place(alice, sizes[k], 0);
            assertEq(g.firstId, next, "the batch's first order takes the next id");
            assertEq(pair.getNextOrderId(), next + sizes[k], "the next id advances by the count");
            assertEq(g.batches.length, sizes[k] / MAX_ORDERS, "one detail per ten orders, no empty one past them");
            for (uint256 j; j < g.batches.length; ++j) {
                uint256 key = (g.firstId + j * MAX_ORDERS) | ORDER;
                assertEq(_key(g.batches[j]), key, "each record keyed by its first id");
                assertEq(g.batches[j].length, HEAD + ENTRY * MAX_ORDERS, "each detail is a full record of ten");
                assertEq(_record(key), keccak256(g.batches[j]), "each record hashes its detail");
                assertTrue(_hasOpen(g.batches[j]), "each record holds open orders");
            }
            assertEq(_record((g.firstId + sizes[k]) | ORDER), bytes32(0), "no record keyed past the last order");
            _assertGrid(g, sizes[k] == 10 ? "ten orders" : "twenty orders");
            _exitAll(alice, g);
            for (uint256 j; j < g.batches.length; ++j) {
                assertEq(_record(_key(g.batches[j])), bytes32(0), "every full record is deleted once its orders left");
            }
            _assertGrid(g, sizes[k] == 10 ? "ten orders exited" : "twenty orders exited");
        }
    }

    function test_doors_takeADetailShorterThanOneWord_asAnAbsentOrder() public {
        Grid memory g = _place(alice, 3, 0);
        bytes32 record = _record(_key(g.batches[0]));
        uint256[2] memory lengths = [uint256(1), 31];
        for (uint256 i; i < lengths.length; ++i) {
            bytes memory short = _prefix(g.batches[0], lengths[i]);
            _expectAbsent(alice, g.firstId, short, string.concat(vm.toString(lengths[i]), " bytes"));
        }
        _expectAbsent(alice, g.firstId, bytes.concat(bytes1(0xff), _prefix(g.batches[0], 30)), "a forged 31 bytes");
        assertEq(_record(_key(g.batches[0])), record, "the record is untouched");
        _assertGrid(g, "short details");
    }

    function _setNextOrderId(uint256 id) internal {
        vm.record();
        pair.getNextOrderId();
        (bytes32[] memory reads,) = vm.accesses(address(pair));
        for (uint256 i; i < reads.length; ++i) {
            uint256 snap = vm.snapshotState();
            vm.store(address(pair), reads[i], bytes32(id));
            try pair.getNextOrderId() returns (uint256 next) {
                if (next == id) return;
            } catch { }
            vm.revertToState(snap);
        }
        revert("setup: no slot holds the next order id");
    }

    function test_doors_takeASubWordDetail_asAnAbsentOrder_whenItsZeroPaddedWordIsALiveKey() public {
        _setNextOrderId(256);
        Grid memory g = _place(alice, 3, 0);
        assertEq(g.firstId, 256, "setup: the batch's first id ends in a zero byte");
        bytes memory short = _prefix(g.batches[0], 31);
        assertEq(
            uint256(bytes32(bytes.concat(short, bytes1(0)))),
            _key(g.batches[0]),
            "setup: the zero-padded word is the live record's key"
        );
        _expectAbsent(alice, g.firstId, short, "31 bytes of a live key");
        assertEq(_record(_key(g.batches[0])), keccak256(g.batches[0]), "the record is untouched");
        _assertGrid(g, "sub-word detail of a live key");
    }

    function test_doors_readADetailOfOneWordToItsHead_byItsKey() public {
        Grid memory g = _place(alice, 3, 0);
        bytes32 record = _record(_key(g.batches[0]));
        uint256[3] memory lengths = [uint256(32), 33, 63];
        for (uint256 i; i < lengths.length; ++i) {
            bytes memory head = _prefix(g.batches[0], lengths[i]);
            _expectMismatch(alice, g.firstId, head);
            bytes memory unknown = _withWord(head, 0, (g.firstId + 100) | ORDER);
            _expectAbsent(alice, g.firstId, unknown, string.concat(vm.toString(lengths[i]), " bytes, unknown key"));
        }
        assertEq(_record(_key(g.batches[0])), record, "the record is untouched");
        _assertGrid(g, "head-short details");
    }

    function test_exitOrders_detailShorterThanItsHead_isSkippedWithoutAPanic() public {
        Grid memory g = _place(alice, 3, 0);
        uint256[5] memory lengths = [uint256(1), 31, 32, 33, 63];
        OrderExit[] memory one = new OrderExit[](1);
        one[0] = _cancelExit(g.firstId);
        for (uint256 i; i < lengths.length; ++i) {
            bytes[] memory alone = new bytes[](1);
            alone[0] = _prefix(g.batches[0], lengths[i]);
            vm.prank(alice);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
            pair.exitOrders(one, address(0), alone);
        }
        bytes[] memory batches = new bytes[](lengths.length + 1);
        for (uint256 i; i < lengths.length; ++i) {
            batches[i] = _prefix(g.batches[0], lengths[i]);
        }
        batches[lengths.length] = g.batches[0];
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = _cancelExit(g.firstId + 2);
        exits[1] = _cancelExit(g.firstId);
        vm.recordLogs();
        vm.prank(alice);
        bytes[] memory out = pair.exitOrders(exits, address(0), batches);
        _ingest();
        OrderBook.keepAll(address(pair), out);
        assertEq(out.length, batches.length, "every detail comes back");
        for (uint256 i; i < lengths.length; ++i) {
            assertEq(out[i].length, lengths[i], "a skipped short detail comes back as handed in");
            assertEq(keccak256(out[i]), keccak256(_prefix(g.batches[0], lengths[i])), "its bytes unchanged");
        }
        bytes memory kept = out[lengths.length];
        assertEq(_record(_key(kept)), keccak256(kept), "the genuine detail past the short ones is read and stored");
        assertEq(pair.getOrder(kept, g.firstId).owner, address(0), "the first exit found its order");
        assertEq(pair.getOrder(kept, g.firstId + 2).owner, address(0), "the second exit found its order");
        assertEq(pair.getOrder(kept, g.firstId + 1).owner, alice, "the order no exit names rests");
        _assertGrid(g, "exits past short details");
    }
}
