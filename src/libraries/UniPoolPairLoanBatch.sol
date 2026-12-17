// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";

/// @title Loan batch records: one stored hash per batch of loans, its detail handed back by the caller.
/// @notice A batch is the loans one borrow opened, in id order from its key, or one loan a transfer moved out of a
/// batch of several (its id with {SPLIT}). A detail is the record's key, its owner and side, then three words per
/// loan. Only the pair writes a record, always the hash of a detail it encoded, so a detail matching it is that one.
library UniPoolPairLoanBatch {
    using SafeCastLib for uint256;

    /// @notice The key bit of a record holding one loan a transfer moved out of a batch of several.
    uint256 internal constant SPLIT = 1 << 255;

    /// @notice A detail's leading words: its key, then its owner and side.
    uint256 internal constant HEAD = 64;

    /// @notice A loan's words in a detail.
    uint256 internal constant ENTRY = 96;

    /// @param key The record's key.
    /// @param owner The batch's owner.
    /// @param isToken0 Whether the batch borrowed token0.
    /// @param count The batch's loans.
    /// @return batch_ The detail: its head and `count` zero entries.
    function _new(uint256 key, address owner, bool isToken0, uint256 count)
        internal
        pure
        returns (bytes memory batch_)
    {
        batch_ = new bytes(HEAD + ENTRY * count);
        // SAFETY: writes the key word inside the array just allocated
        assembly ("memory-safe") {
            mstore(add(batch_, 0x20), key)
        }
        _setOwner(batch_, owner, isToken0);
    }

    /// @param batch The detail.
    /// @param owner The batch's owner.
    /// @param isToken0 Whether the batch borrowed token0.
    function _setOwner(bytes memory batch, address owner, bool isToken0) internal pure {
        uint256 head = uint256(uint160(owner)) | (isToken0 ? uint256(1) << 160 : 0);
        // SAFETY: writes the owner word, inside a detail the caller read or allocated
        assembly ("memory-safe") {
            mstore(add(batch, 0x40), head)
        }
    }

    /// @notice Reads loan `loanId` from `batch` once the detail matches its record; a detail with no record, an id
    /// outside the batch or a closed entry read as an all-zero loan, as a deleted record did.
    /// @param s The pair's main storage.
    /// @param batch The detail.
    /// @param loanId The loan.
    /// @return loan_ The loan.
    /// @return index_ The loan's entry in the detail.
    function _load(IUniPoolPairCore.Storage storage s, bytes memory batch, LoanId loanId)
        internal
        view
        returns (LoanInfo memory loan_, uint256 index_)
    {
        if (batch.length < 0x20) return (loan_, 0);
        uint256 key;
        // SAFETY: reads the key word, inside the detail's bounds checked above
        assembly ("memory-safe") {
            key := mload(add(batch, 0x20))
        }
        bytes32 stored = s.loanBatch[key];
        if (stored == 0) return (loan_, 0);
        require(keccak256(batch) == stored, IUniPoolPairCore.UniPoolPairLoanBatchMismatch());
        uint256 base = key & ~SPLIT;
        uint256 id = LoanId.unwrap(loanId);
        // a stored detail is the pair's own encoding: the head and whole entries
        if (id < base || id - base >= (batch.length - HEAD) / ENTRY) return (loan_, 0);
        index_ = id - base;
        uint256 head;
        uint256 w0;
        uint256 w1;
        uint256 w2;
        // SAFETY: reads the owner word and entry `index_`, inside the detail's bounds checked above
        assembly ("memory-safe") {
            head := mload(add(batch, 0x40))
            let e := add(add(batch, 0x60), mul(index_, 0x60))
            w0 := mload(e)
            w1 := mload(add(e, 0x20))
            w2 := mload(add(e, 0x40))
        }
        if ((w1 & type(uint128).max) == 0) return (loan_, index_);
        // SAFETY: each cast takes back one field {_set} packed at its own offset and width
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.owner = address(uint160(head));
        loan_.isToken0 = (head >> 160) & 1 == 1;
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.tick = int24(uint24(w0));
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.tickVersion = uint56(w0 >> 24);
        loan_.isLent = (w0 >> 80) & 1 == 1;
        loan_.collateralWedge = w0 >> 128;
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.amount = uint128(w1);
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.collateral = uint128(w1 >> 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.scaledDebt = uint128(w2);
        // forge-lint: disable-next-line(unsafe-typecast)
        loan_.collateralShares = uint128(w2 >> 128);
    }

    /// @param batch The detail.
    /// @param index The entry.
    /// @param loan The loan the entry holds.
    function _set(bytes memory batch, uint256 index, LoanInfo memory loan) internal pure {
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 w0 = uint256(uint24(loan.tick)) | (uint256(loan.tickVersion) << 24)
            | (loan.isLent ? uint256(1) << 80 : 0) | (uint256(loan.collateralWedge.toUint128()) << 128);
        uint256 w1 = uint256(loan.amount) | (uint256(loan.collateral) << 128);
        uint256 w2 = uint256(loan.scaledDebt) | (uint256(loan.collateralShares) << 128);
        // SAFETY: writes entry `index`, inside the detail the caller read or allocated
        assembly ("memory-safe") {
            let e := add(add(batch, 0x60), mul(index, 0x60))
            mstore(e, w0)
            mstore(add(e, 0x20), w1)
            mstore(add(e, 0x40), w2)
        }
    }

    /// @notice Zeroes entry `index`: the loan left the batch.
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

    /// @notice Stores the detail as its record; a batch left with no open loan is deleted.
    /// @param s The pair's main storage.
    /// @param batch The detail.
    function _store(IUniPoolPairCore.Storage storage s, bytes memory batch) internal {
        uint256 key;
        // SAFETY: reads the key word of a detail the pair read or encoded
        assembly ("memory-safe") {
            key := mload(add(batch, 0x20))
        }
        uint256 count = (batch.length - HEAD) / ENTRY;
        for (uint256 i; i < count; ++i) {
            uint256 w1;
            // SAFETY: reads entry `i`'s principal word, inside the detail
            assembly ("memory-safe") {
                w1 := mload(add(add(batch, 0x80), mul(i, 0x60)))
            }
            if ((w1 & type(uint128).max) != 0) {
                s.loanBatch[key] = keccak256(batch);
                return;
            }
        }
        delete s.loanBatch[key];
    }

    /// @param batch The detail.
    /// @return count_ The batch's entries.
    function _count(bytes memory batch) internal pure returns (uint256 count_) {
        count_ = (batch.length - HEAD) / ENTRY;
    }

    /// @notice The first detail among `batches` holding `loanId` open; unchecked, as the door reading it checks it.
    /// @param batches The details a delegation's actions read.
    /// @param loanId The loan.
    /// @return found_ The detail's position, `batches.length` when none holds the loan open.
    function _find(bytes[] memory batches, LoanId loanId) internal pure returns (uint256 found_) {
        uint256 id = LoanId.unwrap(loanId);
        for (; found_ < batches.length; ++found_) {
            bytes memory batch = batches[found_];
            if (batch.length < HEAD) continue;
            uint256 key;
            // SAFETY: reads the key word, inside the detail's bounds checked above
            assembly ("memory-safe") {
                key := mload(add(batch, 0x20))
            }
            uint256 base = key & ~SPLIT;
            if (id < base || id - base >= (batch.length - HEAD) / ENTRY) continue;
            uint256 w1;
            // SAFETY: reads entry `id - base`'s principal word, inside the bounds checked above
            assembly ("memory-safe") {
                w1 := mload(add(add(batch, 0x80), mul(sub(id, base), 0x60)))
            }
            if ((w1 & type(uint128).max) != 0) return found_;
        }
    }
}
