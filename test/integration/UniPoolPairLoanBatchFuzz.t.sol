// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanInfo,
    LoanParams,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLoanBatchFixture } from "./UniPoolPairLoanBatchFixture.sol";

contract UniPoolPairLoanBatchFuzzTest is UniPoolPairLoanBatchFixture {
    LoanId[] internal _ids;
    uint256[] internal _keysSeen;
    int24[] internal _ticks;

    function _logCell(Cell memory cell) internal pure {
        console.log("tier", cell.tier);
        console.log("ann", cell.ann);
        console.log("gamma", cell.gamma);
        console.log("fee kind", cell.fees);
        console.log("decimals", cell.decimals0, cell.decimals1);
    }

    function openFor(uint256 seed) external returns (LoanId[] memory ids_, bytes memory batch_) {
        require(msg.sender == address(this), "self");
        _open(_cell(seed));
        (ids_, batch_) = _borrowBatch(alice, seed % 3 != 0, 2 + seed % 8);
    }

    function testFuzz_doors_refuseAnyTamperedWord_recordUntouched(uint256 seed, uint256 wordSeed, uint256 mask) public {
        vm.assume(mask != 0);
        _logCell(_cell(seed));
        try this.openFor(seed) returns (LoanId[] memory ids, bytes memory batch) {
            uint256 w = 1 + wordSeed % (batch.length / 32 - 1);
            bytes memory forged = _withWord(batch, w, _word(batch, w) ^ mask);
            uint256 key = _key(batch);
            bytes32 record = pair.getLoanBatch(key);
            LoanId target = ids[wordSeed % ids.length];
            vm.startPrank(alice);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
            pair.repay(_repayParams(target, 1), forged);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
            pair.lendCollateral(target, forged);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
            pair.moveLoanTick(_moveParams(target, 0), forged);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
            pair.transferLoan(target, bob, forged);
            vm.stopPrank();
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanBatchMismatch.selector);
            pair.getLoan(forged, target);
            assertEq(pair.getLoanBatch(key), record, "the record is untouched");
        } catch {
            vm.assume(false);
        }
    }

    function _r(uint256 seed, uint256 n) internal pure returns (uint256 r_) {
        r_ = uint256(keccak256(abi.encode(seed, n)));
    }

    function _pick(uint256 seed, uint256 n) internal view returns (LoanId id_, bytes memory batch_, address owner_) {
        id_ = _ids[_r(seed, n) % _ids.length];
        batch_ = LoanBook.batchOf(address(pair), id_);
        owner_ = pair.getLoan(batch_, id_).owner;
    }

    function _call(address who, bytes memory data) internal returns (bool ok_, bytes memory ret_) {
        vm.recordLogs();
        vm.prank(who);
        (ok_, ret_) = address(pair).call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (ok_) LoanBook.ingest(LoanBook.EVENTS, address(pair), logs);
    }

    function _step(uint256 seed, uint256 n) internal {
        uint256 kind = _r(seed, n) % 9;
        if (kind == 0 || _ids.length == 0) return _stepBorrow(seed, n);
        if (kind == 7) return _stepSwap(seed, n);
        if (kind == 8) {
            vm.warp(vm.getBlockTimestamp() + 1 hours + _r(seed, n + 2) % 2 days);
            _call(taker, abi.encodeWithSignature("liquidate()"));
            return;
        }
        (LoanId id, bytes memory batch, address owner_) = _pick(seed, n + 1);
        if (owner_ == address(0)) return;
        if (kind <= 2) _stepRepay(seed, n, id, batch, owner_);
        else if (kind == 3) _stepToggle(id, batch, owner_);
        else if (kind == 4) _stepMove(seed, n, id, batch, owner_);
        else if (kind == 5) _stepTransfer(seed, n, id, batch, owner_);
        else _stepBatch(id, batch, owner_);
    }

    function _stepBorrow(uint256 seed, uint256 n) internal {
        address[3] memory who = [alice, bob, carol];
        address borrower = who[_r(seed, n + 1) % 3];
        bool isToken0 = _r(seed, n + 2) % 2 == 0;
        LoanParams[] memory loans = _ladder(isToken0, 1 + _r(seed, n + 3) % 9, int16(int256(10 + _r(seed, n + 4) % 40)));
        (bool ok, bytes memory ret) = _call(
            borrower,
            abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                BorrowMultipleParams({
                    isToken0: isToken0, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
                })
            )
        );
        if (!ok) return;
        (LoanId[] memory ids,, bytes memory batch) = abi.decode(ret, (LoanId[], uint128, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        _keysSeen.push(_key(batch));
        for (uint256 i; i < ids.length; ++i) {
            _ids.push(ids[i]);
            _ticks.push(pair.getLoan(batch, ids[i]).tick);
        }
    }

    function _stepSwap(uint256 seed, uint256 n) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        bool isToken0Out = _r(seed, n + 2) % 2 == 0;
        uint128 amountIn = uint128((isToken0Out ? r1 : r0) / (20 + _r(seed, n + 3) % 400));
        _call(
            taker,
            abi.encodeWithSignature(
                "swap((uint128,uint128,bool,address,bytes))",
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
            )
        );
    }

    function _stepRepay(uint256 seed, uint256 n, LoanId id, bytes memory batch, address owner_) internal {
        uint128 debt = pair.getLoan(batch, id).amount;
        uint128 amount = _r(seed, n + 2) % 3 == 0 ? debt : uint128(uint256(debt) * (1 + _r(seed, n + 3) % 90) / 100);
        (bool ok, bytes memory ret) =
            _call(owner_, abi.encodeCall(IUniPoolPairCore.repay, (_repayParams(id, amount), batch)));
        if (!ok) return;
        (,, batch) = abi.decode(ret, (bool, uint256, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
    }

    function _stepToggle(LoanId id, bytes memory batch, address owner_) internal {
        (bool ok, bytes memory ret) = _call(
            owner_,
            pair.getLoan(batch, id).isLent
                ? abi.encodeCall(IUniPoolPairCore.unlendCollateral, (id, batch))
                : abi.encodeCall(IUniPoolPairCore.lendCollateral, (id, batch))
        );
        if (ok) LoanBook.keep(LoanBook.BOOK, address(pair), abi.decode(ret, (bytes)));
    }

    function _stepMove(uint256 seed, uint256 n, LoanId id, bytes memory batch, address owner_) internal {
        int24 tick = pair.getLoan(batch, id).tick + int24(int256(_r(seed, n + 2) % 11)) - 5;
        _ticks.push(tick);
        (bool ok, bytes memory ret) =
            _call(owner_, abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(id, tick), batch)));
        if (!ok) return;
        (, batch) = abi.decode(ret, (uint128, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
    }

    function _stepTransfer(uint256 seed, uint256 n, LoanId id, bytes memory batch, address owner_) internal {
        address[3] memory who = [alice, bob, carol];
        (bool ok, bytes memory ret) =
            _call(owner_, abi.encodeCall(IUniPoolPairCore.transferLoan, (id, who[_r(seed, n + 2) % 3], batch)));
        if (!ok) return;
        (bytes memory source, bytes memory moved) = abi.decode(ret, (bytes, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), source);
        if (moved.length == 0) return;
        LoanBook.keep(LoanBook.BOOK, address(pair), moved);
        _keysSeen.push(_key(moved));
    }

    function _stepBatch(LoanId id, bytes memory batch, address owner_) internal {
        Delegation memory d;
        d.actions = new Action[](2);
        d.actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(id) });
        d.actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(_repayParams(id, pair.getLoan(batch, id).amount / 2))
        });
        d.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
        bytes[] memory batches = new bytes[](1);
        batches[0] = batch;
        (bool ok, bytes memory ret) =
            _call(owner_, abi.encodeCall(IUniPoolPairCore.executeFor, (owner_, d, "", batches)));
        if (ok) LoanBook.keep(LoanBook.BOOK, address(pair), abi.decode(ret, (bytes[]))[0]);
    }

    function _assertRecords() internal view {
        for (uint256 i; i < _keysSeen.length; ++i) {
            uint256 key = _keysSeen[i];
            bytes memory kept = LoanBook.batchAt(LoanBook.BOOK, address(pair), key);
            bytes memory rebuilt = LoanBook.batchAt(LoanBook.EVENTS, address(pair), key);
            assertEq(keccak256(rebuilt), keccak256(kept), "the events rebuild the detail the doors returned");
            bytes32 stored = pair.getLoanBatch(key);
            if (stored != 0) assertEq(stored, keccak256(kept), "the record hashes the detail");
        }
    }

    function _assertTicks() internal view {
        for (uint256 t; t < _ticks.length; ++t) {
            for (uint256 side; side < 2; ++side) {
                bool isToken0 = side == 0;
                uint232 version = pair.getTickVersion(_ticks[t], isToken0);
                uint256 amount;
                uint256 collateral;
                uint256 scaledDebt;
                uint256 shares;
                uint256 loans;
                for (uint256 i; i < _ids.length; ++i) {
                    LoanInfo memory loan = pair.getLoan(LoanBook.batchOf(address(pair), _ids[i]), _ids[i]);
                    if (loan.owner == address(0) || loan.isToken0 != isToken0 || loan.tick != _ticks[t]) continue;
                    if (loan.tickVersion != version) continue;
                    amount += loan.amount;
                    collateral += loan.collateral;
                    scaledDebt += loan.scaledDebt;
                    shares += loan.collateralShares;
                    ++loans;
                }
                TickData memory data =
                    isToken0 ? pair.getTickData0(_ticks[t], version) : pair.getTickData1(_ticks[t], version);
                assertEq(data.loans, loans, "a tick counts exactly its live loans");
                assertEq(data.amount, amount, "a tick's principal is its live loans'");
                assertEq(data.collateral, collateral, "a tick's collateral is its live loans'");
                assertEq(data.scaledDebt, scaledDebt, "a tick's scaled debt is its live loans'");
                assertEq(data.collateralShares, shares, "a tick's collateral shares are its live loans'");
            }
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lifecycle_recordsMatchTheirEventsAndTheirTicks(uint256 seed) public {
        Cell memory cell = _cell(seed);
        _logCell(cell);
        _open(cell);
        if ((seed >> 36) & 1 == 1) _trySeason();
        for (uint256 n; n < 40; ++n) {
            _step(seed, n * 8);
        }
        _assertRecords();
        _assertTicks();
    }
}
