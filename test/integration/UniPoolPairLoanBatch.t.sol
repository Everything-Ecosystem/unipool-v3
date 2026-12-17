// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { Action, Delegation, LoanId, LoanInfo, RepayParams, TickData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLoanBatchFixture } from "./UniPoolPairLoanBatchFixture.sol";

contract UniPoolPairLoanBatchTest is UniPoolPairLoanBatchFixture {
    function setUp() public override {
        super.setUp();
        _open(_defaultCell(100));
    }

    function test_borrow_single_returnsTheDetailItsRecordHashes() public {
        (LoanId id, bytes memory batch) = _borrowOne(alice, true);
        assertEq(_key(batch), LoanId.unwrap(id), "a single borrow's record is keyed by its loan");
        assertEq(_count(batch), 1, "one entry");
        _assertHashes(batch, "the record hashes the detail");
        LoanInfo memory loan = pair.getLoan(batch, id);
        assertEq(loan.owner, alice, "owner");
        assertTrue(loan.isToken0, "side");
        assertEq(loan.amount, _unit(true) * 3, "principal");
        assertGt(loan.collateral, 0, "collateral");
        assertGt(loan.scaledDebt, 0, "scaled debt");
        assertTrue(pair.getIsLoanActive(batch, id), "live");
    }

    function test_borrow_multiple_returnsOneDetailForTheWholeBatch() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, false, 9);
        assertEq(_key(batch), LoanId.unwrap(ids[0]), "a batch's record is keyed by its first loan");
        assertEq(_count(batch), 9, "nine entries");
        _assertHashes(batch, "the record hashes the detail");
        for (uint256 i; i < ids.length; ++i) {
            assertEq(LoanId.unwrap(ids[i]), LoanId.unwrap(ids[0]) + i, "consecutive ids");
            LoanInfo memory loan = pair.getLoan(batch, ids[i]);
            assertEq(loan.owner, alice, "owner");
            assertEq(loan.amount, _unit(false) * uint128(1 + i % 5), "principal");
        }
        for (uint256 i = 1; i < ids.length; ++i) {
            assertEq(pair.getLoanBatch(LoanId.unwrap(ids[i])), bytes32(0), "only the first id keys a record");
        }
    }

    function test_doors_returnTheDetailTheirRecordNowHashes() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 9);
        vm.startPrank(alice);
        (,, batch) = pair.repay(_repayParams(ids[4], pair.getLoan(batch, ids[4]).amount / 2), batch);
        _assertHashes(batch, "after a partial repay");
        batch = pair.lendCollateral(ids[2], batch);
        _assertHashes(batch, "after a lend");
        assertTrue(pair.getLoan(batch, ids[2]).isLent, "lent");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        batch = pair.unlendCollateral(ids[2], batch);
        _assertHashes(batch, "after an unlend");
        int24 tick = pair.getLoan(batch, ids[6]).tick + 3;
        (, batch) = pair.moveLoanTick(_moveParams(ids[6], tick), batch);
        _assertHashes(batch, "after a move");
        assertEq(pair.getLoan(batch, ids[6]).tick, tick, "moved");
        (,, batch) = pair.repay(_repayParams(ids[8], pair.getLoan(batch, ids[8]).amount), batch);
        _assertHashes(batch, "after a full repay");
        assertEq(pair.getLoan(batch, ids[8]).owner, address(0), "a closed entry reads as no loan");
        vm.stopPrank();
    }

    function _forgeries(bytes memory batch) internal pure returns (bytes[] memory forged_) {
        uint256 words = batch.length / 32;
        forged_ = new bytes[]((words - 1) * 4 + 4);
        uint256 n;
        for (uint256 w = 1; w < words; ++w) {
            uint256 word = _word(batch, w);
            forged_[n++] = _withWord(batch, w, word + 1);
            forged_[n++] = _withWord(batch, w, word - 1);
            forged_[n++] = _withWord(batch, w, word ^ 1);
            forged_[n++] = _withWord(batch, w, word ^ (1 << 255));
        }
        forged_[n++] = bytes.concat(batch, bytes32(0));
        forged_[n++] = bytes.concat(batch, new bytes(ENTRY));
        bytes memory truncated = bytes.concat(batch);
        assembly ("memory-safe") {
            mstore(truncated, sub(mload(truncated), 0x60))
        }
        forged_[n++] = truncated;
        bytes memory swapped = bytes.concat(batch);
        for (uint256 w; w < 3; ++w) {
            swapped = _withWord(swapped, 2 + w, _word(batch, 5 + w));
            swapped = _withWord(swapped, 5 + w, _word(batch, 2 + w));
        }
        forged_[n++] = swapped;
    }

    function _assertEveryDoorRefuses(LoanId id, bytes memory forged, bytes32 record, uint256 key) internal {
        RepayParams memory full = _repayParams(id, 1);
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.repay(full, forged);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.lendCollateral(id, forged);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.unlendCollateral(id, forged);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.moveLoanTick(_moveParams(id, 1), forged);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.transferLoan(id, bob, forged);
        vm.stopPrank();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.getLoan(forged, id);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
        pair.getIsLoanActive(forged, id);
        assertEq(pair.getLoanBatch(key), record, "the record is untouched");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_toggles_onASeasonedIndex_recordWhatTheirEventsCarry() public {
        _season();
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 9);
        uint256 wedges;
        for (uint256 i; i < ids.length; ++i) {
            vm.recordLogs();
            vm.prank(alice);
            batch = pair.lendCollateral(ids[i], batch);
            wedges += _assertToggleRecorded(ids[i], batch, true);
        }
        assertGt(wedges, 0, "a seasoned index leaves a wedge on some loan");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < ids.length; i += 2) {
            vm.recordLogs();
            vm.prank(alice);
            batch = pair.unlendCollateral(ids[i], batch);
            _assertToggleRecorded(ids[i], batch, false);
        }
        _assertHashes(batch, "after the toggles");
    }

    function _assertToggleRecorded(LoanId id, bytes memory batch, bool lent) internal returns (uint256 wedge_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.CollateralLendToggled.selector) continue;
            assertEq(uint256(logs[i].topics[1]), LoanId.unwrap(id), "the toggled loan");
            (, bool isLent, uint128 collateral, uint128 shares,,,,, uint256 wedge) =
                abi.decode(logs[i].data, (bool, bool, uint128, uint128, uint128, uint128, uint128, uint128, uint256));
            LoanInfo memory loan = pair.getLoan(batch, id);
            assertEq(loan.isLent, isLent, "lent flag");
            assertEq(isLent, lent, "the toggle's direction");
            assertEq(loan.collateral, collateral, "collateral");
            assertEq(loan.collateralShares, shares, "collateral shares");
            assertEq(loan.collateralWedge, wedge, "wedge");
            wedge_ = wedge;
            found = true;
        }
        assertTrue(found, "CollateralLendToggled emitted");
    }

    function test_doors_refuseAForgedTruncatedExtendedOrSwappedDetail_recordUntouched() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 3);
        uint256 key = _key(batch);
        bytes32 record = pair.getLoanBatch(key);
        bytes[] memory forged = _forgeries(batch);
        for (uint256 i; i < forged.length; ++i) {
            _assertEveryDoorRefuses(ids[1], forged[i], record, key);
        }
        assertEq(keccak256(batch), record, "the genuine detail still matches");
    }

    function test_doors_refuseAStaleDetail_recordUntouched() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 3);
        bytes memory stale = batch;
        RepayParams memory half = _repayParams(ids[0], pair.getLoan(stale, ids[0]).amount / 2);
        vm.prank(alice);
        (,, batch) = pair.repay(half, stale);
        assertTrue(keccak256(batch) != keccak256(stale), "the repay rewrote the detail");
        _assertEveryDoorRefuses(ids[2], stale, pair.getLoanBatch(_key(batch)), _key(batch));
    }

    function test_doors_refuseAnotherRecordsDetailUnderItsKey() public {
        (LoanId[] memory mine, bytes memory batch) = _borrowBatch(alice, true, 3);
        (, bytes memory other) = _borrowBatch(bob, true, 3);
        bytes memory wrongKey = _withWord(batch, 0, _key(other));
        _assertEveryDoorRefuses(mine[0], wrongKey, pair.getLoanBatch(_key(other)), _key(other));
        assertEq(pair.getLoanBatch(_key(batch)), keccak256(batch), "alice's record is untouched");
    }

    function test_doors_takeAnotherOwnersGenuineDetail_asSomeoneElsesLoan() public {
        (LoanId[] memory mine,) = _borrowBatch(alice, true, 3);
        (LoanId[] memory theirs, bytes memory other) = _borrowBatch(bob, true, 3);
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(_repayParams(mine[0], 1), other);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.repay(_repayParams(theirs[0], 1), other);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNotLoanOwner.selector);
        pair.lendCollateral(theirs[0], other);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.transferLoan(theirs[0], alice, other);
        vm.stopPrank();
        assertEq(pair.getLoanBatch(_key(other)), keccak256(other), "bob's record is untouched");
    }

    function test_doors_takeAnEmptyOrUnknownDetail_asAnAbsentLoan() public {
        (LoanId[] memory ids,) = _borrowBatch(alice, true, 3);
        bytes[2] memory absent = [bytes(""), _withWord(new bytes(HEAD + ENTRY), 0, 1 << 200)];
        for (uint256 i; i < absent.length; ++i) {
            vm.startPrank(alice);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
            pair.repay(_repayParams(ids[0], 1), absent[i]);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
            pair.lendCollateral(ids[0], absent[i]);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
            pair.unlendCollateral(ids[0], absent[i]);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
            pair.moveLoanTick(_moveParams(ids[0], 1), absent[i]);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
            pair.transferLoan(ids[0], bob, absent[i]);
            vm.stopPrank();
            assertEq(pair.getLoan(absent[i], ids[0]).owner, address(0), "an absent loan reads as zero");
            assertFalse(pair.getIsLoanActive(absent[i], ids[0]), "and is not live");
        }
    }

    function test_doors_readALoanOutsideItsDetail_asAnAbsentLoan() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 3);
        (LoanId later,) = _borrowOne(alice, true);
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(_repayParams(later, 1), batch);
        assertEq(pair.getLoan(batch, LoanId.wrap(LoanId.unwrap(ids[0]) - 1)).owner, address(0), "before the batch");
    }

    function test_repay_everyLoanInFull_deletesTheRecord() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 3);
        uint256 key = _key(batch);
        vm.startPrank(alice);
        for (uint256 i; i < ids.length; ++i) {
            (,, batch) = pair.repay(_repayParams(ids[i], pair.getLoan(batch, ids[i]).amount), batch);
            if (i + 1 < ids.length) _assertHashes(batch, "an open loan keeps the record");
        }
        vm.stopPrank();
        assertEq(pair.getLoanBatch(key), bytes32(0), "a record with no open loan is deleted");
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(_repayParams(ids[0], 1), batch);
    }

    function test_repay_liquidatedLoan_reportsItAndLeavesTheRecord() public {
        (LoanId id, bytes memory batch) = _borrowOne(alice, true);
        uint256 key = _key(batch);
        bytes32 record = pair.getLoanBatch(key);
        for (uint256 i; i < 40 && pair.getIsLoanActive(batch, id); ++i) {
            (uint256 r0,) = pair.getReserves();
            _swap(true, uint128(r0 / 5));
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            pair.liquidate();
        }
        assertFalse(pair.getIsLoanActive(batch, id), "the loan was liquidated");
        assertEq(pair.getLoanBatch(key), record, "liquidation never writes a record");
        vm.prank(alice);
        (bool success, uint256 remaining, bytes memory after_) = pair.repay(_repayParams(id, 1), batch);
        assertFalse(success, "a liquidated loan is reported");
        assertEq(remaining, 0, "nothing remains");
        assertEq(keccak256(after_), record, "the detail comes back unchanged");
        assertEq(pair.getLoanBatch(key), record, "and so does the record");
    }

    function test_transferLoan_onlyLoanOfItsRecord_movesInPlace() public {
        (LoanId id, bytes memory batch) = _borrowOne(alice, true);
        uint256 key = _key(batch);
        vm.prank(alice);
        (bytes memory after_, bytes memory moved) = pair.transferLoan(id, bob, batch);
        assertEq(moved.length, 0, "nothing moved out");
        assertEq(_key(after_), key, "same key");
        _assertHashes(after_, "the record holds the new owner");
        assertEq(pair.getLoan(after_, id).owner, bob, "bob owns it");
        RepayParams memory full = _repayParams(id, pair.getLoan(after_, id).amount);
        vm.prank(bob);
        (bool success,,) = pair.repay(full, after_);
        assertTrue(success, "bob repays it");
    }

    function test_transferLoan_outOfABatchOfSeveral_movesItToItsOwnRecord() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 5);
        LoanInfo memory before = pair.getLoan(batch, ids[2]);
        vm.prank(alice);
        (bytes memory source, bytes memory moved) = pair.transferLoan(ids[2], bob, batch);
        assertEq(_key(source), LoanId.unwrap(ids[0]), "the source keeps its key");
        _assertHashes(source, "the source record");
        assertEq(pair.getLoan(source, ids[2]).owner, address(0), "the loan left the source");
        assertEq(_key(moved), LoanId.unwrap(ids[2]) | SPLIT, "its own record, keyed by its id and the split bit");
        _assertHashes(moved, "the moved record");
        LoanInfo memory loan = pair.getLoan(moved, ids[2]);
        before.owner = bob;
        _assertSame(loan, before, "the loan moved whole, its owner changed");
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.repay(_repayParams(ids[2], 1), moved);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(_repayParams(ids[2], 1), source);
        (,, source) = pair.repay(_repayParams(ids[3], pair.getLoan(source, ids[3]).amount), source);
        vm.stopPrank();
        _assertHashes(source, "alice keeps working on her batch");
        vm.prank(bob);
        (bytes memory again, bytes memory movedAgain) = pair.transferLoan(ids[2], carol, moved);
        assertEq(movedAgain.length, 0, "a moved loan transfers in place after");
        assertEq(_key(again), LoanId.unwrap(ids[2]) | SPLIT, "same key");
        assertEq(pair.getLoan(again, ids[2]).owner, carol, "carol owns it");
    }

    function _delegation(Action[] memory actions) internal view returns (Delegation memory d_) {
        d_.actions = actions;
        d_.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
    }

    function test_executeFor_findsEachLoanInItsDetail_inAnyOrder() public {
        (LoanId[] memory a, bytes memory batchA) = _borrowBatch(alice, true, 3);
        (LoanId[] memory b, bytes memory batchB) = _borrowBatch(alice, false, 2);
        Action[] memory actions = new Action[](4);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_repayParams(a[1], pair.getLoan(batchA, a[1]).amount / 2))
        });
        actions[1] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(b[0]) });
        actions[2] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_repayParams(a[1], pair.getLoan(batchA, a[1]).amount / 4))
        });
        LoanId[] memory both = new LoanId[](2);
        (both[0], both[1]) = (a[2], b[1]);
        actions[3] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS), data: abi.encode(both) });
        bytes[] memory batches = new bytes[](2);
        (batches[0], batches[1]) = (batchB, batchA);
        vm.prank(alice);
        bytes[] memory out = pair.executeFor(alice, _delegation(actions), "", batches);
        assertEq(out.length, 2, "one detail per record");
        _assertHashes(out[0], "batch B");
        _assertHashes(out[1], "batch A");
        assertTrue(pair.getLoan(out[0], b[0]).isLent && pair.getLoan(out[0], b[1]).isLent, "B lent");
        assertTrue(pair.getLoan(out[1], a[2]).isLent, "A2 lent");
    }

    function test_executeFor_missingDetail_readsTheLoanAsAbsent() public {
        (LoanId[] memory a,) = _borrowBatch(alice, true, 3);
        (, bytes memory batchB) = _borrowBatch(alice, false, 2);
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(a[0]) });
        bytes[] memory batches = new bytes[](1);
        batches[0] = batchB;
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.executeFor(alice, _delegation(actions), "", batches);
    }

    function test_executeFor_transferToSelfThenRepay_actsOnTheMovedRecord() public {
        (LoanId[] memory a, bytes memory batchA) = _borrowBatch(alice, true, 3);
        Action[] memory actions = new Action[](3);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(a[1], alice) });
        actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_repayParams(a[1], pair.getLoan(batchA, a[1]).amount))
        });
        actions[2] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_repayParams(a[0], pair.getLoan(batchA, a[0]).amount / 2))
        });
        bytes[] memory batches = new bytes[](1);
        batches[0] = batchA;
        vm.prank(alice);
        bytes[] memory out = pair.executeFor(alice, _delegation(actions), "", batches);
        assertEq(out.length, 2, "the moved record comes back last");
        _assertHashes(out[0], "the source");
        assertEq(_key(out[1]), LoanId.unwrap(a[1]) | SPLIT, "the moved record");
        assertEq(pair.getLoanBatch(_key(out[1])), bytes32(0), "repaid in full, then deleted");
    }

    function test_executeFor_transferAwayThenRepay_refusesTheSigner() public {
        (LoanId[] memory a, bytes memory batchA) = _borrowBatch(alice, true, 3);
        Action[] memory actions = new Action[](2);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(a[1], bob) });
        actions[1] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(_repayParams(a[1], 1)) });
        bytes[] memory batches = new bytes[](1);
        batches[0] = batchA;
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(alice, _delegation(actions), "", batches);
    }

    function test_records_onlyTheirOwnerChangesThem() public {
        (LoanId[] memory ids, bytes memory batch) = _borrowBatch(alice, true, 4);
        uint256 key = _key(batch);
        bytes32 record = pair.getLoanBatch(key);
        (LoanId[] memory theirs, bytes memory other) = _borrowBatch(bob, true, 4);
        vm.startPrank(bob);
        (,, other) = pair.repay(_repayParams(theirs[0], pair.getLoan(other, theirs[0]).amount), other);
        other = pair.lendCollateral(theirs[1], other);
        (other,) = pair.transferLoan(theirs[2], alice, other);
        vm.stopPrank();
        _swap(true, uint128(_unit(true)) * 100);
        _swap(false, uint128(_unit(false)) * 100);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        pair.liquidate();
        pair.updateState();
        assertEq(pair.getLoanBatch(key), record, "no one but alice rewrites alice's record");
        assertEq(pair.getLoan(batch, ids[0]).owner, alice, "and her detail still reads it");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_events_rebuildEveryRecord() public {
        vm.recordLogs();
        (LoanId[] memory a, bytes memory batchA) = _borrowBatch(alice, true, 5);
        (LoanId one, bytes memory single) = _borrowOne(bob, false);
        vm.startPrank(alice);
        (,, batchA) = pair.repay(_repayParams(a[0], pair.getLoan(batchA, a[0]).amount / 3), batchA);
        batchA = pair.lendCollateral(a[1], batchA);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        (,, batchA) = pair.repay(_repayParams(a[1], pair.getLoan(batchA, a[1]).amount / 2), batchA);
        (, batchA) = pair.moveLoanTick(_moveParams(a[3], pair.getLoan(batchA, a[3]).tick + 2), batchA);
        bytes memory moved;
        (batchA, moved) = pair.transferLoan(a[2], carol, batchA);
        (,, batchA) = pair.repay(_repayParams(a[4], pair.getLoan(batchA, a[4]).amount), batchA);
        vm.stopPrank();
        vm.prank(bob);
        (single,) = pair.transferLoan(one, carol, single);
        vm.prank(carol);
        moved = pair.lendCollateral(a[2], moved);
        LoanBook.ingest(LoanBook.EVENTS, address(pair), vm.getRecordedLogs());
        bytes[3] memory records = [batchA, single, moved];
        for (uint256 i; i < records.length; ++i) {
            bytes memory rebuilt = LoanBook.batchAt(LoanBook.EVENTS, address(pair), _key(records[i]));
            assertEq(keccak256(rebuilt), keccak256(records[i]), "the events rebuild the detail");
            _assertHashes(rebuilt, "and it is the record");
        }
    }

    function test_events_carryTheScaledDebtTheRecordHolds() public {
        vm.recordLogs();
        (LoanId id, bytes memory batch) = _borrowOne(alice, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.Loan.selector) continue;
            (,,,,,,,, uint128 scaledDebt) =
                abi.decode(logs[i].data, (bool, uint256, uint128, uint128, bool, uint128, uint128, uint256, uint128));
            assertEq(scaledDebt, pair.getLoan(batch, id).scaledDebt, "Loan carries the scaled debt");
            ++found;
        }
        assertEq(found, 1, "one Loan event");
        RepayParams memory half = _repayParams(id, pair.getLoan(batch, id).amount / 2);
        vm.recordLogs();
        vm.prank(alice);
        (,, batch) = pair.repay(half, batch);
        logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.LoanRepaid.selector) continue;
            (,,,,,,,,, uint128 remaining) = abi.decode(
                logs[i].data, (uint128, uint256, uint128, uint128, uint128, uint128, uint256, uint128, uint256, uint128)
            );
            assertEq(remaining, pair.getLoan(batch, id).scaledDebt, "LoanRepaid carries the remaining scaled debt");
            ++found;
        }
        assertEq(found, 2, "one LoanRepaid event");
    }

    function _assertTicksMatchTheirLoans(LoanId[] memory ids, bytes memory batch) internal view {
        for (uint256 i; i < ids.length; ++i) {
            LoanInfo memory loan = pair.getLoan(batch, ids[i]);
            if (loan.owner != address(0)) _assertTickMatchesItsLoans(ids, batch, loan);
        }
    }

    function _assertTickMatchesItsLoans(LoanId[] memory ids, bytes memory batch, LoanInfo memory loan) internal view {
        uint256[4] memory sum;
        for (uint256 j; j < ids.length; ++j) {
            LoanInfo memory other = pair.getLoan(batch, ids[j]);
            if (other.owner == address(0) || other.tick != loan.tick) continue;
            sum[0] += other.amount;
            sum[1] += other.collateral;
            sum[2] += other.scaledDebt;
            sum[3] += 1;
        }
        uint232 version = pair.getTickVersion(loan.tick, loan.isToken0);
        TickData memory data =
            loan.isToken0 ? pair.getTickData0(loan.tick, version) : pair.getTickData1(loan.tick, version);
        assertEq(data.amount, sum[0], "tick principal == its loans'");
        assertEq(data.collateral, sum[1], "tick collateral == its loans'");
        assertEq(data.scaledDebt, sum[2], "tick scaled debt == its loans'");
        assertEq(data.loans, sum[3], "tick count == its loans");
    }

    function runCell(Cell memory cell) external returns (bool ran_) {
        require(msg.sender == address(this), "self");
        _open(cell);
        try this.borrowFor(alice, cell.tier % 2 == 0) returns (LoanId[] memory ids, bytes memory batch) {
            ran_ = true;
            _assertHashes(batch, "the batch record");
            bytes32 record = pair.getLoanBatch(_key(batch));
            bytes[] memory forged = _forgeries(batch);
            for (uint256 i; i < forged.length; i += 7) {
                _assertEveryDoorRefuses(ids[1], forged[i], record, _key(batch));
            }
            RepayParams memory half = _repayParams(ids[0], pair.getLoan(batch, ids[0]).amount / 2);
            vm.prank(alice);
            (,, batch) = pair.repay(half, batch);
            _assertTicksMatchTheirLoans(ids, batch);
            vm.recordLogs();
            vm.prank(alice);
            (bytes memory source, bytes memory moved) = pair.transferLoan(ids[2], bob, batch);
            _assertHashes(source, "after the doors");
            _assertHashes(moved, "the moved loan");
            LoanBook.keep(LoanBook.EVENTS, address(pair), batch);
            LoanBook.ingest(LoanBook.EVENTS, address(pair), vm.getRecordedLogs());
            assertEq(
                keccak256(LoanBook.batchAt(LoanBook.EVENTS, address(pair), _key(moved))),
                keccak256(moved),
                "the events rebuild the moved record"
            );
        } catch { }
    }

    function borrowFor(address who, bool isToken0) external returns (LoanId[] memory ids_, bytes memory batch_) {
        require(msg.sender == address(this), "self");
        (ids_, batch_) = _borrowBatch(who, isToken0, 4);
    }

    function _matrixCell(uint256 t, uint256 p) internal pure returns (Cell memory cell_) {
        uint256 preset = [uint256(0), 3, 4, 5][p];
        (cell_.ann, cell_.gamma) = _preset(preset);
        cell_.tier = _tier(t);
        cell_.fees = uint8((t + p) % 4);
        cell_.decimals0 = [uint8(18), 6, 18, 8][p];
        cell_.decimals1 = [uint8(18), 18, 6, 18][p];
    }

    function test_records_holdAcrossTheTickTiersAndCurves() public {
        uint256 ran;
        for (uint256 t; t < 6; ++t) {
            for (uint256 p; p < 4; ++p) {
                uint256 snap = vm.snapshotState();
                if (this.runCell(_matrixCell(t, p))) ++ran;
                vm.revertToState(snap);
            }
        }
        assertGe(ran, 12, "most cells borrow");
    }
}
