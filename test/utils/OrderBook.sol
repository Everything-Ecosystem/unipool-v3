// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    Delegation,
    Order,
    OrderCancelledData,
    OrderCollectedData,
    OrderExit,
    OrderPlacedData,
    OrderPlacement,
    OrderValue,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";

library OrderBook {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal constant BOOK = address(uint160(uint256(keccak256("unipool-v3.test.order-book"))));
    address internal constant EVENTS = address(uint160(uint256(keccak256("unipool-v3.test.order-book.events"))));
    address internal constant KEEPER = address(uint160(uint256(keccak256("unipool-v3.test.order-book.keeper"))));
    uint256 internal constant SPLIT = 1 << 255;
    uint256 internal constant ORDER = 1 << 254;
    uint256 internal constant HEAD = 64;
    uint256 internal constant ENTRY = 96;

    function placeOrderTracked(
        IUniPoolPairCore pair,
        bool inputIsToken0,
        int24 tick,
        uint128 inputAmount,
        bool isLent,
        address owner
    ) internal returns (uint256 orderId_, uint128 inputAmount_) {
        bytes memory batch;
        (orderId_, inputAmount_, batch) = pair.placeOrder(inputIsToken0, tick, inputAmount, isLent, owner);
        keep(BOOK, address(pair), batch);
    }

    function placeOrdersTracked(IUniPoolPairCore pair, OrderPlacement[] memory orders, address owner)
        internal
        returns (uint256 firstOrderId_)
    {
        bytes[] memory batches;
        (firstOrderId_, batches) = pair.placeOrders(orders, owner);
        keepAll(address(pair), batches);
    }

    function cancelOrder(IUniPoolPairCore pair, uint256 orderId, uint256 amountOut, bool requireCash, address to)
        internal
        returns (uint256 cancelled_)
    {
        bytes memory batch = batchOf(address(pair), orderId);
        (cancelled_, batch) = pair.cancelOrder(orderId, amountOut, requireCash, to, batch);
        keep(BOOK, address(pair), batch);
    }

    function collectOrder(IUniPoolPairCore pair, uint256 orderId, address to)
        internal
        returns (uint256 collectedOutput_, uint256 claimedOutput_)
    {
        bytes memory batch = batchOf(address(pair), orderId);
        (collectedOutput_, claimedOutput_, batch) = pair.collectOrder(orderId, to, batch);
        keep(BOOK, address(pair), batch);
    }

    function transferOrder(IUniPoolPairCore pair, uint256 orderId, address to, bytes memory data) internal {
        (bytes memory batch, bytes memory moved) =
            pair.transferOrder(orderId, to, data, batchOf(address(pair), orderId));
        keep(BOOK, address(pair), batch);
        keep(BOOK, address(pair), moved);
    }

    function exitOrders(IUniPoolPairCore pair, OrderExit[] memory exits, address to) internal {
        keepAll(address(pair), pair.exitOrders(exits, to, batchesFor(address(pair), exits)));
    }

    function keepReturned(address pair, bytes memory data, bytes memory ret) internal {
        if (data.length < 4 || ret.length == 0) return;
        bytes4 selector = bytes4(data);
        if (selector == IUniPoolPairCore.placeOrder.selector) {
            (,, bytes memory batch) = abi.decode(ret, (uint256, uint128, bytes));
            keep(BOOK, pair, batch);
        } else if (selector == IUniPoolPairCore.placeOrders.selector) {
            (, bytes[] memory batches) = abi.decode(ret, (uint256, bytes[]));
            keepAll(pair, batches);
        } else if (selector == IUniPoolPairCore.cancelOrder.selector) {
            (, bytes memory batch) = abi.decode(ret, (uint256, bytes));
            keep(BOOK, pair, batch);
        } else if (selector == IUniPoolPairCore.collectOrder.selector) {
            (,, bytes memory batch) = abi.decode(ret, (uint256, uint256, bytes));
            keep(BOOK, pair, batch);
        } else if (selector == IUniPoolPairCore.transferOrder.selector) {
            (bytes memory batch, bytes memory moved) = abi.decode(ret, (bytes, bytes));
            keep(BOOK, pair, batch);
            keep(BOOK, pair, moved);
        } else if (selector == IUniPoolPairCore.exitOrders.selector) {
            keepAll(pair, abi.decode(ret, (bytes[])));
        }
    }

    function routerExecute(IUniPoolRouter router, bytes memory commands, bytes[] memory inputs) internal {
        routerExecute(router, commands, inputs, 0);
    }

    function routerExecute(IUniPoolRouter router, bytes memory commands, bytes[] memory inputs, uint256 value)
        internal
    {
        VM.recordLogs();
        router.execute{ value: value }(commands, inputs);
        ingestRecorded(BOOK, address(0));
    }

    function getOrder(IUniPoolPairViews pair, uint256 orderId) internal view returns (Order memory order_) {
        uint256 key = keyOf(BOOK, address(pair), orderId);
        order_ = pair.getOrder(batchAt(BOOK, address(pair), key), orderId);
        if (key == 0) _requireUnplaced(pair, orderId);
    }

    function getOrderValue(IUniPoolPairViews pair, uint256 orderId) internal view returns (OrderValue memory value_) {
        uint256 key = keyOf(BOOK, address(pair), orderId);
        value_ = pair.getOrderValue(batchAt(BOOK, address(pair), key), orderId);
        if (key == 0) _requireUnplaced(pair, orderId);
    }

    function _requireUnplaced(IUniPoolPairViews pair, uint256 orderId) private view {
        require(orderId == 0 || orderId >= pair.getNextOrderId(), "OrderBook: an order placed untracked");
    }

    function batchOf(address pair, uint256 orderId) internal view returns (bytes memory batch_) {
        batch_ = batchOf(BOOK, pair, orderId);
    }

    function batchOf(address book, address pair, uint256 orderId) internal view returns (bytes memory batch_) {
        batch_ = batchAt(book, pair, keyOf(book, pair, orderId));
    }

    function batchesFor(address pair, OrderExit[] memory exits) internal view returns (bytes[] memory batches_) {
        batches_ = batchesFor(BOOK, pair, exits);
    }

    function batchesFor(address book, address pair, OrderExit[] memory exits)
        internal
        view
        returns (bytes[] memory batches_)
    {
        uint256[] memory ids = new uint256[](exits.length);
        for (uint256 i; i < exits.length; ++i) {
            if (exits[i].kind != uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) ids[i] = exits[i].orderId;
        }
        batches_ = batchesOf(book, pair, ids);
    }

    function batchesFor(address pair, Delegation memory delegation) internal view returns (bytes[] memory batches_) {
        batches_ = batchesFor(BOOK, pair, delegation);
    }

    function batchesFor(address book, address pair, Delegation memory delegation)
        internal
        view
        returns (bytes[] memory batches_)
    {
        uint256 n;
        for (uint256 i; i < delegation.actions.length; ++i) {
            n += _actionOrders(delegation.actions[i]).length;
        }
        uint256[] memory ids = new uint256[](n);
        n = 0;
        for (uint256 i; i < delegation.actions.length; ++i) {
            uint256[] memory some = _actionOrders(delegation.actions[i]);
            for (uint256 j; j < some.length; ++j) {
                ids[n++] = some[j];
            }
        }
        batches_ = batchesOf(book, pair, ids);
    }

    function batchesOf(address book, address pair, uint256[] memory ids)
        internal
        view
        returns (bytes[] memory batches_)
    {
        uint256[] memory keys = new uint256[](ids.length);
        uint256 n;
        for (uint256 i; i < ids.length; ++i) {
            if (ids[i] == 0) continue;
            uint256 key = keyOf(book, pair, ids[i]);
            if (key == 0) continue;
            bool seen;
            for (uint256 k; k < n; ++k) {
                if (keys[k] == key) seen = true;
            }
            if (!seen) keys[n++] = key;
        }
        batches_ = new bytes[](n);
        for (uint256 k; k < n; ++k) {
            batches_[k] = batchAt(book, pair, keys[k]);
        }
    }

    function keepAll(address pair, bytes[] memory batches) internal {
        for (uint256 i; i < batches.length; ++i) {
            if (batches[i].length >= HEAD && _word(batches[i], 0) & ORDER != 0) keep(BOOK, pair, batches[i]);
        }
    }

    function keep(address book, address pair, bytes memory batch) internal {
        if (batch.length < HEAD) return;
        uint256 key = _word(batch, 0);
        uint256 base = key & ~(SPLIT | ORDER);
        uint256 count = (batch.length - HEAD) / ENTRY;
        for (uint256 i; i < count; ++i) {
            if (uint128(_word(batch, 3 + 3 * i)) != 0) VM.store(book, _keySlot(pair, base + i), bytes32(key));
        }
        bytes32 slot = _batchSlot(pair, key);
        VM.store(book, slot, bytes32(batch.length));
        for (uint256 w; w < batch.length / 32; ++w) {
            VM.store(book, bytes32(uint256(slot) + 1 + w), bytes32(_word(batch, w)));
        }
    }

    function keyOf(address book, address pair, uint256 orderId) internal view returns (uint256 key_) {
        key_ = uint256(VM.load(book, _keySlot(pair, orderId)));
    }

    function batchAt(address book, address pair, uint256 key) internal view returns (bytes memory batch_) {
        if (key == 0) return batch_;
        bytes32 slot = _batchSlot(pair, key);
        batch_ = new bytes(uint256(VM.load(book, slot)));
        for (uint256 w; w < batch_.length / 32; ++w) {
            bytes32 word = VM.load(book, bytes32(uint256(slot) + 1 + w));
            assembly ("memory-safe") {
                mstore(add(add(batch_, 0x20), mul(w, 0x20)), word)
            }
        }
    }

    function ingest(address book, address pair, Vm.Log[] memory logs) internal {
        _keeper().ingest(book, pair, logs);
    }

    function ingestRecorded(address book, address pair) internal {
        _keeper().ingestRecorded(book, pair);
    }

    function _keeper() private returns (OrderBookKeeper keeper_) {
        if (KEEPER.code.length == 0) VM.etch(KEEPER, type(OrderBookKeeper).runtimeCode);
        keeper_ = OrderBookKeeper(KEEPER);
    }

    function _ingestRecorded(address book, address pair) internal {
        _ingest(book, pair, VM.getRecordedLogs());
    }

    function _ingest(address book, address pair, Vm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if ((pair != address(0) && log.emitter != pair) || log.topics.length == 0) continue;
            bytes32 topic = log.topics[0];
            if (topic == IUniPoolPairCore.OrderPlaced.selector) {
                _placed(book, log);
            } else if (topic == IUniPoolPairCore.OrderCollected.selector) {
                OrderCollectedData memory d = abi.decode(log.data, (OrderCollectedData));
                _rewrite(book, log.emitter, uint256(log.topics[2]), d);
            } else if (topic == IUniPoolPairCore.OrderCancelled.selector) {
                OrderCancelledData memory d = abi.decode(log.data, (OrderCancelledData));
                if (d.pruned) _close(book, log.emitter, uint256(log.topics[2]));
            } else if (topic == IUniPoolPairCore.OrderOwnershipTransferred.selector) {
                _transferred(book, log.emitter, uint256(log.topics[1]), address(uint160(uint256(log.topics[3]))));
            }
        }
    }

    function _placed(address book, Vm.Log memory log) private {
        uint256 id = uint256(log.topics[2]);
        OrderPlacedData memory d = abi.decode(log.data, (OrderPlacedData));
        uint256 key = d.batchKey;
        uint256 index = id - (key & ~(SPLIT | ORDER));
        bytes memory stored = batchAt(book, log.emitter, key);
        uint256 count = stored.length < HEAD ? 0 : (stored.length - HEAD) / ENTRY;
        bytes memory batch = new bytes(HEAD + ENTRY * (index + 1 > count ? index + 1 : count));
        for (uint256 w; w < stored.length / 32; ++w) {
            _setWord(batch, w, _word(stored, w));
        }
        _setWord(batch, 0, key);
        _setWord(batch, 1, uint256(uint160(uint256(log.topics[1]))));
        uint256 raw = TickId.unwrap(d.bucketTickId);
        uint256 w0 = (raw >> 232) | (d.inputIsToken0 ? uint256(1) << 24 : 0) | (d.isLent ? uint256(1) << 25 : 0)
            | (uint256(uint56(uint232(raw))) << 32) | (d.entryScale << 88) | (d.inputShares << 128);
        _put(batch, 2 + 3 * index, w0, uint256(d.inputAmount) | (d.entryFactor << 128), d.yieldAccEntry);
        keep(book, log.emitter, batch);
    }

    function _rewrite(address book, address pair, uint256 id, OrderCollectedData memory d) private {
        if (d.pruned) return _close(book, pair, id);
        uint256 key = keyOf(book, pair, id);
        if (key == 0) return;
        bytes memory batch = batchAt(book, pair, key);
        uint256 at = 2 + 3 * (id - (key & ~(SPLIT | ORDER)));
        uint256 w0 = uint256(uint128(_word(batch, at))) | (d.newInputShares << 128);
        _put(batch, at, w0, uint256(d.newInputAmount) | (d.newEntryFactor << 128), d.newYieldAccEntry);
        keep(book, pair, batch);
    }

    function _close(address book, address pair, uint256 id) private {
        uint256 key = keyOf(book, pair, id);
        if (key == 0) return;
        bytes memory batch = batchAt(book, pair, key);
        _put(batch, 2 + 3 * (id - (key & ~(SPLIT | ORDER))), 0, 0, 0);
        keep(book, pair, batch);
    }

    function _transferred(address book, address pair, uint256 id, address to) private {
        uint256 key = keyOf(book, pair, id);
        if (key == 0) return;
        bytes memory batch = batchAt(book, pair, key);
        if ((batch.length - HEAD) / ENTRY == 1) {
            _setWord(batch, 1, uint256(uint160(to)));
        } else {
            uint256 at = 2 + 3 * (id - (key & ~(SPLIT | ORDER)));
            bytes memory moved = new bytes(HEAD + ENTRY);
            _setWord(moved, 0, id | SPLIT | ORDER);
            _setWord(moved, 1, uint256(uint160(to)));
            _put(moved, 2, _word(batch, at), _word(batch, at + 1), _word(batch, at + 2));
            _put(batch, at, 0, 0, 0);
            keep(book, pair, moved);
        }
        keep(book, pair, batch);
    }

    function _actionOrders(Action memory action) private pure returns (uint256[] memory ids_) {
        bytes memory data = action.data;
        uint8 kind = action.kind;
        if (
            kind == uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER)
                || kind == uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER)
                || kind == uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER)
        ) {
            if (data.length < 32) return ids_;
            ids_ = new uint256[](1);
            ids_[0] = _word(data, 0);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS)) {
            if (data.length < 64) return ids_;
            (OrderExit[] memory exits,) = abi.decode(data, (OrderExit[], address));
            ids_ = new uint256[](exits.length);
            for (uint256 i; i < exits.length; ++i) {
                if (exits[i].kind != uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) ids_[i] = exits[i].orderId;
            }
        }
    }

    function _keySlot(address pair, uint256 id) private pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(pair, id, "order-key"));
    }

    function _batchSlot(address pair, uint256 key) private pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(pair, key, "order-batch"));
    }

    function _word(bytes memory data, uint256 index) private pure returns (uint256 word_) {
        assembly ("memory-safe") {
            word_ := mload(add(add(data, 0x20), mul(index, 0x20)))
        }
    }

    function _setWord(bytes memory data, uint256 index, uint256 word) private pure {
        assembly ("memory-safe") {
            mstore(add(add(data, 0x20), mul(index, 0x20)), word)
        }
    }

    function _put(bytes memory batch, uint256 at, uint256 w0, uint256 w1, uint256 w2) private pure {
        _setWord(batch, at, w0);
        _setWord(batch, at + 1, w1);
        _setWord(batch, at + 2, w2);
    }
}

contract OrderBookKeeper {
    function ingest(address book, address pair, Vm.Log[] memory logs) external {
        OrderBook._ingest(book, pair, logs);
    }

    function ingestRecorded(address book, address pair) external {
        OrderBook._ingestRecorded(book, pair);
    }
}
