// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairLoanBatchFixture } from "./UniPoolPairLoanBatchFixture.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairLoanBatchMoneyFixture is UniPoolPairLoanBatchFixture, BackingSurplusOracle {
    struct Sums {
        uint256 loans;
        uint256 amount;
        uint256 collateral;
        uint256 scaledDebt;
        uint256 shares;
        uint256 lent;
    }

    LoanId[] internal _ids;
    uint256[] internal _keys;
    mapping(uint256 => bool) internal _keySeen;
    int24[] internal _ticks;
    mapping(int24 => bool) internal _tickSeen;
    uint256 internal _checks;
    uint256 internal _maxWedge;
    uint256 internal _splits;
    uint256 internal _liquidations;
    uint256 internal _closes;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = UniPoolPairFillHarness(address(pair));
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _r(uint256 seed, uint256 n) internal pure returns (uint256 r_) {
        r_ = uint256(keccak256(abi.encode(seed, n)));
    }

    function _openMoney(uint256 seed) internal returns (bool seasoned_) {
        _open(_cell(seed));
        if ((seed >> 36) & 1 == 1) seasoned_ = _trySeason();
        _checkMoney("after the cell opened");
    }

    function _detailOf(LoanId id) internal view returns (bytes memory batch_) {
        batch_ = LoanBook.batchOf(LoanBook.EVENTS, address(pair), id);
    }

    function _do(address who, bytes memory data) internal returns (bool ok_, bytes memory ret_) {
        vm.recordLogs();
        vm.prank(who);
        (ok_, ret_) = address(pair).call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok_) return (ok_, ret_);
        LoanBook.ingest(LoanBook.EVENTS, address(pair), logs);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 2) continue;
            bytes32 topic = logs[i].topics[0];
            uint256 id;
            if (topic == IUniPoolPairCore.Loan.selector) {
                id = uint256(logs[i].topics[3]);
                _ids.push(LoanId.wrap(id));
            } else if (
                topic == IUniPoolPairCore.LoanRepaid.selector || topic == IUniPoolPairCore.LoanTickMoved.selector
            ) {
                id = uint256(logs[i].topics[2]);
            } else if (
                topic == IUniPoolPairCore.CollateralLendToggled.selector
                    || topic == IUniPoolPairCore.LoanOwnershipTransferred.selector
            ) {
                id = uint256(logs[i].topics[1]);
            } else {
                continue;
            }
            _track(LoanId.wrap(id));
        }
    }

    function _track(LoanId id) internal {
        uint256 key = LoanBook.keyOf(LoanBook.EVENTS, address(pair), id);
        if (!_keySeen[key]) {
            _keySeen[key] = true;
            _keys.push(key);
        }
        LoanInfo memory loan = pair.getLoan(LoanBook.batchAt(LoanBook.EVENTS, address(pair), key), id);
        if (loan.owner != address(0) && !_tickSeen[loan.tick]) {
            _tickSeen[loan.tick] = true;
            _ticks.push(loan.tick);
        }
    }

    function _assertReturned(bytes memory batch, string memory where) internal view {
        if (batch.length == 0) return;
        bytes memory rebuilt = LoanBook.batchAt(LoanBook.EVENTS, address(pair), _key(batch));
        assertEq(keccak256(rebuilt), keccak256(batch), string.concat("the events rebuild the returned detail @", where));
    }

    function _checkMoney(string memory where) internal {
        ++_checks;
        _check(where);
        LoanInfo[] memory live = _liveLoans(where);
        Sums[2] memory side;
        Sums[2] memory collateralSide;
        for (uint256 i; i < live.length; ++i) {
            LoanInfo memory loan = live[i];
            if (loan.collateralWedge > _maxWedge) _maxWedge = loan.collateralWedge;
            Sums memory b = side[loan.isToken0 ? 0 : 1];
            b.amount += loan.amount;
            b.scaledDebt += loan.scaledDebt;
            Sums memory c = collateralSide[loan.isToken0 ? 1 : 0];
            c.collateral += loan.collateral;
            if (loan.isLent) c.lent += loan.collateral - loan.collateralWedge;
        }
        for (uint256 t; t < _ticks.length; ++t) {
            _assertTick(_ticks[t], true, live, where);
            _assertTick(_ticks[t], false, live, where);
        }
        _assertSide(true, side[0], collateralSide[0], where);
        _assertSide(false, side[1], collateralSide[1], where);
    }

    function _liveLoans(string memory where) internal view returns (LoanInfo[] memory live_) {
        uint256 cap;
        for (uint256 k; k < _keys.length; ++k) {
            cap += _count(LoanBook.batchAt(LoanBook.EVENTS, address(pair), _keys[k]));
        }
        live_ = new LoanInfo[](cap);
        uint256 n;
        for (uint256 k; k < _keys.length; ++k) {
            uint256 key = _keys[k];
            bytes memory batch = LoanBook.batchAt(LoanBook.EVENTS, address(pair), key);
            bytes32 stored = pair.getLoanBatch(key);
            if (stored != 0) {
                assertEq(keccak256(batch), stored, string.concat("the events rebuild the record @", where));
            }
            uint256 base = key & ~SPLIT;
            for (uint256 e; e < _count(batch); ++e) {
                if (stored == 0) {
                    assertEq(
                        uint128(_word(batch, 3 + 3 * e)),
                        0,
                        string.concat("a deleted record held no open loan @", where)
                    );
                    continue;
                }
                LoanInfo memory loan = pair.getLoan(batch, LoanId.wrap(base + e));
                if (loan.owner == address(0)) continue;
                if (loan.tickVersion != pair.getTickVersion(loan.tick, loan.isToken0)) continue;
                live_[n++] = loan;
            }
        }
        assembly ("memory-safe") {
            mstore(live_, n)
        }
    }

    function _assertTick(int24 tick, bool isToken0, LoanInfo[] memory live, string memory where) internal view {
        Sums memory sums;
        for (uint256 i; i < live.length; ++i) {
            LoanInfo memory loan = live[i];
            if (loan.isToken0 != isToken0 || loan.tick != tick) continue;
            sums.loans += 1;
            sums.amount += loan.amount;
            sums.collateral += loan.collateral;
            sums.scaledDebt += loan.scaledDebt;
            sums.shares += loan.collateralShares;
            if (loan.isLent) sums.lent += loan.collateral - loan.collateralWedge;
        }
        uint232 version = pair.getTickVersion(tick, isToken0);
        TickData memory data = isToken0 ? pair.getTickData0(tick, version) : pair.getTickData1(tick, version);
        assertEq(data.loans, sums.loans, string.concat("a tick counts its live loans @", where));
        assertEq(data.amount, sums.amount, string.concat("a tick's principal is its live loans' @", where));
        assertEq(data.collateral, sums.collateral, string.concat("a tick's collateral is its live loans' @", where));
        assertEq(data.scaledDebt, sums.scaledDebt, string.concat("a tick's scaled debt is its live loans' @", where));
        assertEq(data.collateralShares, sums.shares, string.concat("a tick's shares are its live loans' @", where));
        assertEq(data.lentCollateral, sums.lent, string.concat("a tick's lent collateral is its loans' @", where));
    }

    function _assertSide(bool isToken0, Sums memory borrowed, Sums memory posted, string memory where) internal view {
        Ledger memory l = isToken0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        string memory label = isToken0 ? " (token0) @" : " (token1) @";
        assertEq(l.totalBorrowed, borrowed.amount, string.concat("borrowed is its live loans' principal", label, where));
        assertEq(l.scaledBorrow, borrowed.scaledDebt, string.concat("scaled debt is its live loans'", label, where));
        assertEq(l.collateralBalance, posted.collateral, string.concat("collateral is its live loans'", label, where));
        assertEq(l.lentCollatTotal, posted.lent, string.concat("lent collateral is its live loans'", label, where));
    }

    function _owner(LoanId id) internal view returns (address owner_) {
        owner_ = pair.getLoan(_detailOf(id), id).owner;
    }

    function _who(uint256 r) internal view returns (address who_) {
        address[3] memory who = [alice, bob, carol];
        who_ = who[r % 3];
    }

    function _moneyStep(uint256 seed, uint256 n) internal {
        uint256 kind = _r(seed, n) % 12;
        if (kind <= 1 || _ids.length == 0) _stepBorrow(seed, n);
        else if (kind == 10) _stepSwap(seed, n, 400);
        else if (kind == 11) _stepCrash(seed, n);
        else _stepLoan(kind, seed, n, _ids[_r(seed, n + 1) % _ids.length]);
        _checkMoney(string.concat("step ", vm.toString(n)));
    }

    function _stepLoan(uint256 kind, uint256 seed, uint256 n, LoanId id) internal {
        address owner_ = _owner(id);
        if (owner_ == address(0)) return;
        if (kind <= 3) _stepRepay(seed, n, id, owner_);
        else if (kind <= 5) _stepToggle(id, owner_);
        else if (kind == 6) _stepMove(seed, n, id, owner_);
        else if (kind == 7) _stepTransfer(seed, n, id, owner_);
        else if (kind == 8) _stepSelfBatch(seed, n, id, owner_);
        else _stepWarp(seed, n);
    }

    function _stepBorrow(uint256 seed, uint256 n) internal {
        address borrower = _who(_r(seed, n + 1));
        bool isToken0 = _r(seed, n + 2) % 2 == 0;
        LoanParams[] memory loans = _ladder(isToken0, 1 + _r(seed, n + 3) % 9, int16(int256(10 + _r(seed, n + 4) % 40)));
        bytes memory data = loans.length == 1 && _r(seed, n + 5) % 2 == 0
            ? abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128),address,address,bytes))",
                BorrowParams({
                    isToken0: isToken0, loanParams: loans[0], owner: borrower, to: borrower, callbackData: ""
                })
            )
            : abi.encodeWithSignature(
                    "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                    BorrowMultipleParams({
                        isToken0: isToken0, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
                    })
                );
        (bool ok, bytes memory ret) = _do(borrower, data);
        if (!ok) return;
        bytes memory batch;
        if (loans.length == 1 && _r(seed, n + 5) % 2 == 0) (,, batch) = abi.decode(ret, (LoanId, uint128, bytes));
        else (,, batch) = abi.decode(ret, (LoanId[], uint128, bytes));
        _assertReturned(batch, "borrow");
    }

    function _stepRepay(uint256 seed, uint256 n, LoanId id, address owner_) internal {
        uint128 debt = pair.getLoan(_detailOf(id), id).amount;
        uint256 pick = _r(seed, n + 2) % 4;
        RepayParams memory params =
            _repayParams(id, pick == 0 ? debt : uint128(uint256(debt) * (1 + _r(seed, n + 3) % 95) / 100));
        params.requireCash = pick == 3;
        (bool ok, bytes memory ret) = _do(owner_, abi.encodeCall(IUniPoolPairCore.repay, (params, _detailOf(id))));
        if (!ok) return;
        (bool success,, bytes memory batch) = abi.decode(ret, (bool, uint256, bytes));
        if (success && params.amount == debt) ++_closes;
        _assertReturned(batch, "repay");
    }

    function _stepToggle(LoanId id, address owner_) internal {
        bytes memory batch = _detailOf(id);
        (bool ok, bytes memory ret) = _do(
            owner_,
            pair.getLoan(batch, id).isLent
                ? abi.encodeCall(IUniPoolPairCore.unlendCollateral, (id, batch))
                : abi.encodeCall(IUniPoolPairCore.lendCollateral, (id, batch))
        );
        if (ok) _assertReturned(abi.decode(ret, (bytes)), "toggle");
    }

    function _stepMove(uint256 seed, uint256 n, LoanId id, address owner_) internal {
        bytes memory batch = _detailOf(id);
        int24 tick = pair.getLoan(batch, id).tick + int24(int256(_r(seed, n + 2) % 21)) - 10;
        (bool ok, bytes memory ret) =
            _do(owner_, abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(id, tick), batch)));
        if (!ok) return;
        (, batch) = abi.decode(ret, (uint128, bytes));
        _assertReturned(batch, "move");
    }

    function _stepTransfer(uint256 seed, uint256 n, LoanId id, address owner_) internal {
        address to = _r(seed, n + 2) % 3 == 0 ? owner_ : _who(_r(seed, n + 3));
        bytes memory before = _detailOf(id);
        LoanInfo memory was = pair.getLoan(before, id);
        Sums memory b = _recordSums(before);
        (bool ok, bytes memory ret) = _do(owner_, abi.encodeCall(IUniPoolPairCore.transferLoan, (id, to, before)));
        if (!ok) return;
        (bytes memory source, bytes memory moved) = abi.decode(ret, (bytes, bytes));
        _assertReturned(source, "transfer source");
        _assertReturned(moved, "transfer moved");
        _assertTransferConserves(id, to, was, b, source, moved);
    }

    function _assertTransferConserves(
        LoanId id,
        address to,
        LoanInfo memory was,
        Sums memory b,
        bytes memory source,
        bytes memory moved
    ) internal {
        LoanInfo memory is_ = pair.getLoan(moved.length == 0 ? source : moved, id);
        was.owner = to;
        _assertSame(is_, was, "the loan crosses over exactly, owner aside");
        assertEq(is_.owner, to, "the loan has its new owner");
        Sums memory a = _recordSums(source);
        Sums memory m = _recordSums(moved);
        if (moved.length == 0) {
            assertEq(_count(source), 1, "only a one-loan record moves in place");
        } else {
            ++_splits;
            assertEq(_count(moved), 1, "the moved record holds one loan");
        }
        assertEq(a.loans + m.loans, b.loans, "a transfer conserves the loans");
        assertEq(a.amount + m.amount, b.amount, "a transfer conserves the principal");
        assertEq(a.collateral + m.collateral, b.collateral, "a transfer conserves the collateral");
        assertEq(a.scaledDebt + m.scaledDebt, b.scaledDebt, "a transfer conserves the scaled debt");
        assertEq(a.shares + m.shares, b.shares, "a transfer conserves the shares");
        assertEq(a.lent + m.lent, b.lent, "a transfer conserves the lent collateral");
    }

    function _recordSums(bytes memory batch) internal view returns (Sums memory sums_) {
        if (batch.length == 0) return sums_;
        uint256 base = _key(batch) & ~SPLIT;
        for (uint256 e; e < _count(batch); ++e) {
            LoanInfo memory loan = pair.getLoan(batch, LoanId.wrap(base + e));
            if (loan.owner == address(0)) continue;
            sums_.loans += 1;
            sums_.amount += loan.amount;
            sums_.collateral += loan.collateral;
            sums_.scaledDebt += loan.scaledDebt;
            sums_.shares += loan.collateralShares;
            if (loan.isLent) sums_.lent += loan.collateral - loan.collateralWedge;
        }
    }

    function _stepSelfBatch(uint256 seed, uint256 n, LoanId id, address owner_) internal {
        Delegation memory d = _selfActions(_r(seed, n + 3) % 3, id, _ids[_r(seed, n + 2) % _ids.length], owner_);
        bytes[] memory batches = LoanBook.batchesFor(LoanBook.EVENTS, address(pair), d);
        (bool ok, bytes memory ret) = _do(owner_, abi.encodeCall(IUniPoolPairCore.executeFor, (owner_, d, "", batches)));
        if (!ok) return;
        bytes[] memory out = abi.decode(ret, (bytes[]));
        for (uint256 i; i < out.length; ++i) {
            _assertReturned(out[i], "executeFor");
        }
    }

    function _selfActions(uint256 shape, LoanId id, LoanId other, address owner_)
        internal
        view
        returns (Delegation memory d_)
    {
        d_.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
        if (shape == 2) {
            LoanId[] memory both = new LoanId[](2);
            (both[0], both[1]) = (id, other);
            d_.actions = new Action[](1);
            d_.actions[0] =
                Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS), data: abi.encode(both) });
            return d_;
        }
        d_.actions = new Action[](3);
        if (shape == 0) {
            d_.actions[0] =
                Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(id, owner_) });
            d_.actions[1] =
                Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(other) });
            d_.actions[2] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
                data: abi.encode(_repayParams(id, pair.getLoan(_detailOf(id), id).amount / 2))
            });
        } else {
            d_.actions[0] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
                data: abi.encode(_repayParams(other, pair.getLoan(_detailOf(other), other).amount))
            });
            d_.actions[1] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(id) });
            d_.actions[2] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK),
                data: abi.encode(_moveParams(id, pair.getLoan(_detailOf(id), id).tick + 3))
            });
        }
    }

    function _stepSwap(uint256 seed, uint256 n, uint256 spread) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        bool isToken0Out = _r(seed, n + 2) % 2 == 0;
        uint128 amountIn = uint128((isToken0Out ? r1 : r0) / (20 + _r(seed, n + 3) % spread));
        _do(
            taker,
            abi.encodeWithSignature(
                "swap((uint128,uint128,bool,address,bytes))",
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
            )
        );
    }

    function _stepCrash(uint256 seed, uint256 n) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        bool isToken0Out = _r(seed, n + 2) % 2 == 0;
        _do(
            taker,
            abi.encodeWithSignature(
                "swap((uint128,uint128,bool,address,bytes))",
                SwapParams({
                    amountIn: uint128((isToken0Out ? r1 : r0) / 3),
                    amountOut: 0,
                    isToken0Out: isToken0Out,
                    to: taker,
                    callBackData: ""
                })
            )
        );
        _stepWarp(seed, n);
    }

    function _stepWarp(uint256 seed, uint256 n) internal {
        vm.warp(vm.getBlockTimestamp() + 1 hours + _r(seed, n + 4) % 3 days);
        uint256 dead = _deadCount();
        _do(taker, abi.encodeWithSignature("liquidate()"));
        _liquidations += _deadCount() - dead;
    }

    function _deadCount() internal view returns (uint256 dead_) {
        for (uint256 k; k < _keys.length; ++k) {
            uint256 key = _keys[k];
            if (pair.getLoanBatch(key) == 0) continue;
            bytes memory batch = LoanBook.batchAt(LoanBook.EVENTS, address(pair), key);
            uint256 base = key & ~SPLIT;
            for (uint256 e; e < _count(batch); ++e) {
                LoanInfo memory loan = pair.getLoan(batch, LoanId.wrap(base + e));
                if (loan.owner != address(0) && loan.tickVersion != pair.getTickVersion(loan.tick, loan.isToken0)) {
                    ++dead_;
                }
            }
        }
    }

    function _runMoney(uint256 seed, uint256 steps) internal returns (bool seasoned_) {
        seasoned_ = _openMoney(seed);
        for (uint256 n; n < steps; ++n) {
            _moneyStep(seed, n * 8);
        }
    }
}
