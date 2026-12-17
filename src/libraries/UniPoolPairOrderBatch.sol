// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";

/// @title Order batch records: one stored hash per batch of orders, its detail handed back by the caller.
/// @notice A batch is up to {MAX_ORDERS} orders one placement opened, in id order from its first id, or one order a
/// transfer moved out of a batch of several (its id with {SPLIT}); every key carries {ORDER}. A detail is the record's
/// key, its owner, then three words per order. Only the pair writes a record, always the hash of a detail it encoded,
/// so a detail matching it is that one.
library UniPoolPairOrderBatch {
    /// @notice The key bit of a record holding one order a transfer moved out of a batch of several.
    uint256 internal constant SPLIT = 1 << 255;

    /// @notice The key bit of every order record: a loan record's key never carries it.
    uint256 internal constant ORDER = 1 << 254;

    /// @notice A detail's leading words: its key, then its owner.
    uint256 internal constant HEAD = 64;

    /// @notice An order's words in a detail.
    uint256 internal constant ENTRY = 96;

    /// @notice A batch's most orders: a placement of more opens one record per this many.
    uint256 internal constant MAX_ORDERS = 10;

    /// @notice An order's place in its batch detail.
    /// @param orderId The order.
    /// @param index The order's entry in the detail.
    /// @param batch The detail, updated in place.
    struct Held {
        uint256 orderId;
        uint256 index;
        bytes batch;
    }

    /// @param key The record's key.
    /// @param owner The batch's owner.
    /// @param count The batch's orders.
    /// @return batch_ The detail: its head and `count` zero entries.
    function _new(uint256 key, address owner, uint256 count) internal pure returns (bytes memory batch_) {
        batch_ = new bytes(HEAD + ENTRY * count);
        // SAFETY: writes the key word inside the array just allocated
        assembly ("memory-safe") {
            mstore(add(batch_, 0x20), key)
        }
        _setOwner(batch_, owner);
    }

    /// @param firstId The placement's first order id.
    /// @param owner The orders' owner.
    /// @param count The placement's orders.
    /// @return batches_ The details of its records, each of {MAX_ORDERS} orders but the last: heads and zero entries.
    function _newAll(uint256 firstId, address owner, uint256 count) internal pure returns (bytes[] memory batches_) {
        batches_ = new bytes[]((count + MAX_ORDERS - 1) / MAX_ORDERS);
        for (uint256 i; i < batches_.length; ++i) {
            uint256 placed = i * MAX_ORDERS;
            uint256 left = count - placed;
            batches_[i] = _new(ORDER | (firstId + placed), owner, left < MAX_ORDERS ? left : MAX_ORDERS);
        }
    }

    /// @param batch The detail.
    /// @param owner The batch's owner.
    function _setOwner(bytes memory batch, address owner) internal pure {
        uint256 head = uint256(uint160(owner));
        // SAFETY: writes the owner word, inside a detail the caller read or allocated
        assembly ("memory-safe") {
            mstore(add(batch, 0x40), head)
        }
    }

    /// @notice Reads order `orderId` from `batch` once the detail matches its record; a detail with no record, an id
    /// outside the batch or a closed entry read as an all-zero order, as a deleted record did.
    /// @param s The pair's main storage.
    /// @param batch The detail.
    /// @param orderId The order.
    /// @return order_ The order.
    /// @return index_ The order's entry in the detail.
    function _load(IUniPoolPairCore.Storage storage s, bytes memory batch, uint256 orderId)
        internal
        view
        returns (Order memory order_, uint256 index_)
    {
        if (batch.length < 0x20) return (order_, 0);
        uint256 key = _key(batch);
        bytes32 stored = s.orderBatch[key];
        if (stored == 0) return (order_, 0);
        require(keccak256(batch) == stored, IUniPoolPairCore.UniPoolPairOrderBatchMismatch());
        uint256 base = key & ~(SPLIT | ORDER);
        // a stored detail is the pair's own encoding: the head and whole entries
        if (orderId < base || orderId - base >= _count(batch)) return (order_, 0);
        index_ = orderId - base;
        order_ = _read(batch, index_);
    }

    /// @notice Entry `index` of a detail the caller checked or encoded; a closed entry reads as an all-zero order.
    /// @param batch The detail.
    /// @param index The entry.
    /// @return order_ The order.
    function _read(bytes memory batch, uint256 index) internal pure returns (Order memory order_) {
        uint256 head;
        uint256 w0;
        uint256 w1;
        uint256 w2;
        // SAFETY: reads the owner word and entry `index`, inside the detail the caller checked or encoded
        assembly ("memory-safe") {
            head := mload(add(batch, 0x40))
            let e := add(add(batch, 0x60), mul(index, 0x60))
            w0 := mload(e)
            w1 := mload(add(e, 0x20))
            w2 := mload(add(e, 0x40))
        }
        if ((w1 & type(uint128).max) == 0) return order_;
        // SAFETY: each cast takes back one field {_set} packed at its own offset and width
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.owner = address(uint160(head));
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.tick = int24(uint24(w0));
        order_.inputIsToken0 = (w0 >> 24) & 1 == 1;
        order_.isLent = (w0 >> 25) & 1 == 1;
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.bucketVersion = uint56(w0 >> 32);
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.entryScale = uint32(w0 >> 88);
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.inputShares = uint128(w0 >> 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.inputAmount = uint128(w1);
        // forge-lint: disable-next-line(unsafe-typecast)
        order_.entryFactor = uint96(w1 >> 128);
        order_.yieldAccEntry = w2;
    }

    /// @param batch The detail.
    /// @param index The entry.
    /// @param order The order the entry holds.
    function _set(bytes memory batch, uint256 index, Order memory order) internal pure {
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 w0 = uint256(uint24(order.tick)) | (order.inputIsToken0 ? uint256(1) << 24 : 0)
            | (order.isLent ? uint256(1) << 25 : 0) | (uint256(order.bucketVersion) << 32)
            | (uint256(order.entryScale) << 88) | (uint256(order.inputShares) << 128);
        uint256 w1 = uint256(order.inputAmount) | (uint256(order.entryFactor) << 128);
        uint256 w2 = order.yieldAccEntry;
        // SAFETY: writes entry `index`, inside the detail the caller read or allocated
        assembly ("memory-safe") {
            let e := add(add(batch, 0x60), mul(index, 0x60))
            mstore(e, w0)
            mstore(add(e, 0x20), w1)
            mstore(add(e, 0x40), w2)
        }
    }

    /// @notice Zeroes entry `index`: the order left the batch.
    /// @param batch The detail.
    /// @param index The entry.
    function _close(bytes memory batch, uint256 index) internal pure {
        // SAFETY: zeroes entry `index`, inside the detail the caller read
        assembly ("memory-safe") {
            let e := add(add(batch, 0x60), mul(index, 0x60))
            mstore(e, 0)
            mstore(add(e, 0x20), 0)
            mstore(add(e, 0x40), 0)
        }
    }

    /// @notice Stores the detail as its record; a batch left with no open order is deleted.
    /// @param s The pair's main storage.
    /// @param batch The detail.
    function _store(IUniPoolPairCore.Storage storage s, bytes memory batch) internal {
        uint256 key = _key(batch);
        uint256 count = _count(batch);
        for (uint256 i; i < count; ++i) {
            uint256 w1;
            // SAFETY: reads entry `i`'s principal word, inside the detail
            assembly ("memory-safe") {
                w1 := mload(add(add(batch, 0x80), mul(i, 0x60)))
            }
            if ((w1 & type(uint128).max) != 0) {
                s.orderBatch[key] = keccak256(batch);
                return;
            }
        }
        delete s.orderBatch[key];
    }

    /// @param batch A detail the pair read or encoded.
    /// @return key_ Its record's key.
    function _key(bytes memory batch) internal pure returns (uint256 key_) {
        // SAFETY: reads the key word, inside a detail of at least one word
        assembly ("memory-safe") {
            key_ := mload(add(batch, 0x20))
        }
    }

    /// @param batch The detail.
    /// @return count_ The batch's entries.
    function _count(bytes memory batch) internal pure returns (uint256 count_) {
        count_ = (batch.length - HEAD) / ENTRY;
    }

    /// @notice The first order detail among `batches` holding `orderId` open; unchecked, as the door reading it checks
    /// it.
    /// @param batches The details an exit batch or a delegation's actions read.
    /// @param orderId The order.
    /// @return found_ The detail's position, `batches.length` when none holds the order open.
    function _find(bytes[] memory batches, uint256 orderId) internal pure returns (uint256 found_) {
        for (; found_ < batches.length; ++found_) {
            bytes memory batch = batches[found_];
            if (batch.length < HEAD) continue;
            uint256 key = _key(batch);
            if (key & ORDER == 0) continue;
            uint256 base = key & ~(SPLIT | ORDER);
            if (orderId < base || orderId - base >= _count(batch)) continue;
            uint256 w1;
            // SAFETY: reads entry `orderId - base`'s principal word, inside the bounds checked above
            assembly ("memory-safe") {
                w1 := mload(add(add(batch, 0x80), mul(sub(orderId, base), 0x60)))
            }
            if ((w1 & type(uint128).max) != 0) return found_;
        }
    }
}
