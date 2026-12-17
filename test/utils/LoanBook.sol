// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    LoanData,
    LoanId,
    LoanInfo,
    LoanRepaidData,
    LoanTickMovedData,
    MoveLoanTickParams,
    RepayParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { OrderBook } from "./OrderBook.sol";

library LoanBook {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal constant BOOK = address(uint160(uint256(keccak256("unipool-v3.test.loan-book"))));
    address internal constant EVENTS = address(uint160(uint256(keccak256("unipool-v3.test.loan-book.events"))));
    address internal constant KEEPER = address(uint160(uint256(keccak256("unipool-v3.test.loan-book.keeper"))));
    uint256 internal constant SPLIT = 1 << 255;
    uint256 internal constant HEAD = 64;
    uint256 internal constant ENTRY = 96;

    function borrowTracked(IUniPoolPairCore pair, BorrowParams memory params)
        internal
        returns (LoanId loanId_, uint128 collateral_)
    {
        bytes memory batch;
        (loanId_, collateral_, batch) = pair.borrow(params);
        keep(BOOK, address(pair), batch);
    }

    function borrowTracked(IUniPoolPairCore pair, BorrowMultipleParams memory params)
        internal
        returns (LoanId[] memory loanIds_, uint128 collateral_)
    {
        bytes memory batch;
        (loanIds_, collateral_, batch) = pair.borrow(params);
        keep(BOOK, address(pair), batch);
    }

    function repay(IUniPoolPairCore pair, RepayParams memory params)
        internal
        returns (bool success_, uint256 remainingAmount_)
    {
        bytes memory batch = batchOf(address(pair), params.loanId);
        (success_, remainingAmount_, batch) = pair.repay(params, batch);
        keep(BOOK, address(pair), batch);
    }

    function lendCollateral(IUniPoolPairCore pair, LoanId loanId) internal {
        keep(BOOK, address(pair), pair.lendCollateral(loanId, batchOf(address(pair), loanId)));
    }

    function unlendCollateral(IUniPoolPairCore pair, LoanId loanId) internal {
        keep(BOOK, address(pair), pair.unlendCollateral(loanId, batchOf(address(pair), loanId)));
    }

    function transferLoan(IUniPoolPairCore pair, LoanId loanId, address to) internal {
        (bytes memory batch, bytes memory moved) = pair.transferLoan(loanId, to, batchOf(address(pair), loanId));
        keep(BOOK, address(pair), batch);
        keep(BOOK, address(pair), moved);
    }

    function moveLoanTick(IUniPoolPairCore pair, MoveLoanTickParams memory params)
        internal
        returns (uint128 collateral_)
    {
        bytes memory batch = batchOf(address(pair), params.loanId);
        (collateral_, batch) = pair.moveLoanTick(params, batch);
        keep(BOOK, address(pair), batch);
    }

    function executeFor(IUniPoolPairCore pair, address signer, Delegation memory delegation, bytes memory signature)
        internal
    {
        bytes[] memory batches = batchesFor(address(pair), delegation);
        keepAll(address(pair), pair.executeFor(signer, delegation, signature, batches));
    }

    function routerExecute(IUniPoolRouter router, bytes memory commands, bytes[] memory inputs) internal {
        routerExecute(router, commands, inputs, 0);
    }

    function routerExecute(IUniPoolRouter router, bytes memory commands, bytes[] memory inputs, uint256 value)
        internal
    {
        VM.recordLogs();
        router.execute{ value: value }(commands, inputs);
        _keeper().ingestRecordedWithOrders(BOOK, address(0));
    }

    function getLoan(IUniPoolPairViews pair, LoanId loanId) internal view returns (LoanInfo memory info_) {
        uint256 key = keyOf(BOOK, address(pair), loanId);
        info_ = pair.getLoan(batchAt(BOOK, address(pair), key), loanId);
        if (key == 0) _requireUnopened(pair, loanId);
    }

    function getIsLoanActive(IUniPoolPairViews pair, LoanId loanId) internal view returns (bool active_) {
        uint256 key = keyOf(BOOK, address(pair), loanId);
        active_ = pair.getIsLoanActive(batchAt(BOOK, address(pair), key), loanId);
        if (key == 0) _requireUnopened(pair, loanId);
    }

    function _requireUnopened(IUniPoolPairViews pair, LoanId loanId) private view {
        require(LoanId.unwrap(loanId) >= LoanId.unwrap(pair.getNextLoanId()), "LoanBook: a loan opened untracked");
    }

    function batchOf(address pair, LoanId loanId) internal view returns (bytes memory batch_) {
        batch_ = batchOf(BOOK, pair, loanId);
    }

    function batchOf(address book, address pair, LoanId loanId) internal view returns (bytes memory batch_) {
        batch_ = batchAt(book, pair, keyOf(book, pair, loanId));
    }

    function batchesFor(address pair, Delegation memory delegation) internal view returns (bytes[] memory batches_) {
        bytes[] memory loans = batchesFor(BOOK, pair, delegation);
        bytes[] memory orders = OrderBook.batchesFor(pair, delegation);
        batches_ = new bytes[](loans.length + orders.length);
        for (uint256 i; i < loans.length; ++i) {
            batches_[i] = loans[i];
        }
        for (uint256 i; i < orders.length; ++i) {
            batches_[loans.length + i] = orders[i];
        }
    }

    function batchesFor(address book, address pair, Delegation memory delegation)
        internal
        view
        returns (bytes[] memory batches_)
    {
        uint256[] memory keys = new uint256[](_loanCount(delegation));
        uint256 n;
        for (uint256 i; i < delegation.actions.length; ++i) {
            LoanId[] memory ids = _actionLoans(delegation.actions[i]);
            for (uint256 j; j < ids.length; ++j) {
                uint256 key = keyOf(book, pair, ids[j]);
                if (key == 0) continue;
                bool seen;
                for (uint256 k; k < n; ++k) {
                    if (keys[k] == key) seen = true;
                }
                if (!seen) keys[n++] = key;
            }
        }
        batches_ = new bytes[](n);
        for (uint256 k; k < n; ++k) {
            batches_[k] = batchAt(book, pair, keys[k]);
        }
    }

    function keepAll(address pair, bytes[] memory batches) internal {
        for (uint256 i; i < batches.length; ++i) {
            if (batches[i].length >= HEAD && _word(batches[i], 0) & OrderBook.ORDER != 0) {
                OrderBook.keep(OrderBook.BOOK, pair, batches[i]);
            } else {
                keep(BOOK, pair, batches[i]);
            }
        }
    }

    function keep(address book, address pair, bytes memory batch) internal {
        if (batch.length < HEAD) return;
        uint256 key = _word(batch, 0);
        uint256 base = key & ~SPLIT;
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

    function keyOf(address book, address pair, LoanId loanId) internal view returns (uint256 key_) {
        key_ = uint256(VM.load(book, _keySlot(pair, LoanId.unwrap(loanId))));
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

    function _keeper() private returns (LoanBookKeeper keeper_) {
        if (KEEPER.code.length == 0) VM.etch(KEEPER, type(LoanBookKeeper).runtimeCode);
        keeper_ = LoanBookKeeper(KEEPER);
    }

    function _ingestRecorded(address book, address pair) internal {
        _ingest(book, pair, VM.getRecordedLogs());
    }

    function _ingestRecordedWithOrders(address book, address pair) internal {
        Vm.Log[] memory logs = VM.getRecordedLogs();
        _ingest(book, pair, logs);
        OrderBook.ingest(OrderBook.BOOK, pair, logs);
    }

    function _ingest(address book, address pair, Vm.Log[] memory logs) internal {
        uint256[] memory pending = new uint256[](logs.length);
        address[] memory pendingPair = new address[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if ((pair != address(0) && log.emitter != pair) || log.topics.length == 0) continue;
            bytes32 topic = log.topics[0];
            if (topic == IUniPoolPairCore.Loan.selector) {
                pendingPair[n] = log.emitter;
                pending[n++] = _stage(book, log.emitter, log);
            } else if (topic == IUniPoolPairCore.MultiLoans.selector) {
                (LoanId[] memory ids,) = abi.decode(log.data, (LoanId[], uint128));
                _flush(book, log.emitter, LoanId.unwrap(ids[0]), ids.length);
                n = _drop(pending, pendingPair, n, log.emitter, LoanId.unwrap(ids[0]), ids.length);
            } else if (
                topic == IUniPoolPairCore.LoanRepaid.selector || topic == IUniPoolPairCore.LoanTickMoved.selector
                    || topic == IUniPoolPairCore.CollateralLendToggled.selector
                    || topic == IUniPoolPairCore.LoanOwnershipTransferred.selector
            ) {
                uint256 id = uint256(
                    topic == IUniPoolPairCore.LoanRepaid.selector || topic == IUniPoolPairCore.LoanTickMoved.selector
                        ? log.topics[2]
                        : log.topics[1]
                );
                n = _flushPending(book, pending, pendingPair, n);
                _apply(book, log.emitter, topic, id, log);
            }
        }
        _flushPending(book, pending, pendingPair, n);
    }

    function _apply(address book, address pair, bytes32 topic, uint256 id, Vm.Log memory log) private {
        uint256 key = keyOf(book, pair, LoanId.wrap(id));
        bytes memory batch = batchAt(book, pair, key);
        uint256 at = 2 + 3 * (id - (key & ~SPLIT));
        if (topic == IUniPoolPairCore.LoanRepaid.selector) {
            LoanRepaidData memory d = abi.decode(log.data, (LoanRepaidData));
            if (d.remainingAmount == 0) {
                _put(batch, at, 0, 0, 0);
            } else {
                uint256 w0 = _word(batch, at);
                uint256 wedge = (w0 >> 128) - d.collateralWedgeWithdrawn;
                uint256 shares = (_word(batch, at + 2) >> 128) - d.collateralSharesWithdrawn;
                _put(
                    batch,
                    at,
                    (w0 & type(uint128).max) | (wedge << 128),
                    uint256(d.remainingAmount) | (uint256(d.remainingCollateral) << 128),
                    uint256(d.remainingScaledDebt) | (shares << 128)
                );
            }
        } else if (topic == IUniPoolPairCore.LoanTickMoved.selector) {
            LoanTickMovedData memory d = abi.decode(log.data, (LoanTickMovedData));
            uint256 w0 = (_word(batch, at) & ~uint256(type(uint80).max)) | _tickWord(d.toTickId);
            uint256 w1 = uint256(uint128(_word(batch, at + 1))) | (uint256(d.collateralAfter) << 128);
            _put(batch, at, w0, w1, _word(batch, at + 2));
        } else if (topic == IUniPoolPairCore.CollateralLendToggled.selector) {
            (, bool isLent, uint128 collateral, uint128 shares,,,,, uint256 wedge) =
                abi.decode(log.data, (bool, bool, uint128, uint128, uint128, uint128, uint128, uint128, uint256));
            uint256 w0 = (_word(batch, at) & type(uint80).max) | (isLent ? uint256(1) << 80 : 0) | (wedge << 128);
            uint256 w1 = uint256(uint128(_word(batch, at + 1))) | (uint256(collateral) << 128);
            uint256 w2 = uint256(uint128(_word(batch, at + 2))) | (uint256(shares) << 128);
            _put(batch, at, w0, w1, w2);
        } else {
            address to = address(uint160(uint256(log.topics[3])));
            uint256 head = (_word(batch, 1) & ~uint256(type(uint160).max)) | uint256(uint160(to));
            if ((batch.length - HEAD) / ENTRY == 1) {
                _setWord(batch, 1, head);
            } else {
                bytes memory moved = new bytes(HEAD + ENTRY);
                _setWord(moved, 0, id | SPLIT);
                _setWord(moved, 1, head);
                _put(moved, 2, _word(batch, at), _word(batch, at + 1), _word(batch, at + 2));
                _put(batch, at, 0, 0, 0);
                keep(book, pair, moved);
            }
        }
        keep(book, pair, batch);
    }

    function _stage(address book, address pair, Vm.Log memory log) private returns (uint256 id_) {
        id_ = uint256(log.topics[3]);
        LoanData memory d = abi.decode(log.data, (LoanData));
        bytes memory entry = new bytes(HEAD + ENTRY);
        _setWord(entry, 0, id_);
        _setWord(entry, 1, uint256(uint160(uint256(log.topics[1]))) | (d.isToken0 ? uint256(1) << 160 : 0));
        _put(
            entry,
            2,
            _tickWord(d.tickId) | (d.isLent ? uint256(1) << 80 : 0),
            uint256(d.amount) | (uint256(d.collateral) << 128),
            uint256(d.scaledDebt) | (uint256(d.collateralShares) << 128)
        );
        bytes32 slot = _pendingSlot(pair, id_);
        for (uint256 w; w < 5; ++w) {
            VM.store(book, bytes32(uint256(slot) + w), bytes32(_word(entry, w)));
        }
    }

    function _flush(address book, address pair, uint256 first, uint256 count) private {
        bytes memory batch = new bytes(HEAD + ENTRY * count);
        _setWord(batch, 0, first);
        _setWord(batch, 1, uint256(VM.load(book, bytes32(uint256(_pendingSlot(pair, first)) + 1))));
        for (uint256 k; k < count; ++k) {
            bytes32 slot = _pendingSlot(pair, first + k);
            for (uint256 w; w < 3; ++w) {
                _setWord(batch, 2 + 3 * k + w, uint256(VM.load(book, bytes32(uint256(slot) + 2 + w))));
            }
        }
        keep(book, pair, batch);
    }

    function _flushPending(address book, uint256[] memory pending, address[] memory pendingPair, uint256 n)
        private
        returns (uint256 n_)
    {
        for (uint256 i; i < n; ++i) {
            _flush(book, pendingPair[i], pending[i], 1);
        }
        n_ = 0;
    }

    function _drop(
        uint256[] memory pending,
        address[] memory pendingPair,
        uint256 n,
        address pair,
        uint256 first,
        uint256 count
    ) private pure returns (uint256 n_) {
        for (uint256 i; i < n; ++i) {
            if (pendingPair[i] != pair || pending[i] < first || pending[i] >= first + count) {
                pendingPair[n_] = pendingPair[i];
                pending[n_++] = pending[i];
            }
        }
    }

    function _tickWord(TickId tickId) private pure returns (uint256 word_) {
        uint256 raw = TickId.unwrap(tickId);
        word_ = (raw >> 232) | (uint256(uint56(uint232(raw))) << 24);
    }

    function _loanCount(Delegation memory delegation) private pure returns (uint256 count_) {
        for (uint256 i; i < delegation.actions.length; ++i) {
            count_ += _actionLoans(delegation.actions[i]).length;
        }
    }

    function _actionLoans(Action memory action) private pure returns (LoanId[] memory ids_) {
        bytes memory data = action.data;
        uint8 kind = action.kind;
        if (
            kind == uint8(IUniPoolPairCore.ActionKind.REPAY)
                || kind == uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK)
        ) {
            if (data.length < 64) return ids_;
            ids_ = new LoanId[](1);
            ids_[0] = LoanId.wrap(_word(data, 1));
        } else if (
            kind == uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN)
                || kind == uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL)
                || kind == uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL)
        ) {
            if (data.length < 32) return ids_;
            ids_ = new LoanId[](1);
            ids_[0] = LoanId.wrap(_word(data, 0));
        } else if (
            kind == uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS)
                || kind == uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERALS)
        ) {
            if (data.length < 64) return ids_;
            uint256 count = _word(data, 1);
            if (data.length < 64 + 32 * count) return ids_;
            ids_ = new LoanId[](count);
            for (uint256 i; i < count; ++i) {
                ids_[i] = LoanId.wrap(_word(data, 2 + i));
            }
        }
    }

    function _keySlot(address pair, uint256 id) private pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(pair, id, "key"));
    }

    function _batchSlot(address pair, uint256 key) private pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(pair, key, "batch"));
    }

    function _pendingSlot(address pair, uint256 id) private pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(pair, id, "pending"));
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

contract LoanBookKeeper {
    function ingest(address book, address pair, Vm.Log[] memory logs) external {
        LoanBook._ingest(book, pair, logs);
    }

    function ingestRecorded(address book, address pair) external {
        LoanBook._ingestRecorded(book, pair);
    }

    function ingestRecordedWithOrders(address book, address pair) external {
        LoanBook._ingestRecordedWithOrders(book, pair);
    }
}
