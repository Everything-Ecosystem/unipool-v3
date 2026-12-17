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
    RepayParams,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLoanBatchMoneyFixture } from "./UniPoolPairLoanBatchMoneyFixture.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairLoanBatchTamper is UniPoolPairLoanBatchMoneyFixture {
    uint256 internal constant DOORS = 12;
    uint256 internal constant MUTATIONS = 8;

    struct Stage {
        LoanId[] ids;
        LoanId lent;
        LoanId target;
        bytes stale;
        bytes theirs;
        LoanId theirLoan;
    }

    function openTamper(uint256 seed) external returns (Stage memory st_) {
        require(msg.sender == address(this), "self");
        _openMoney(seed);
        (st_.ids,) = _borrowTracked(alice, true, 6);
        (LoanId[] memory theirs,) = _borrowTracked(bob, true, 3);
        st_.theirLoan = theirs[1];
        st_.theirs = _detailOf(theirs[1]);
        st_.lent = st_.ids[1];
        (bool ok,) = _do(alice, abi.encodeCall(IUniPoolPairCore.lendCollateral, (st_.lent, _detailOf(st_.lent))));
        require(ok, "tamper: the lend lands");
        st_.stale = _detailOf(st_.ids[0]);
        RepayParams memory half = _repayParams(st_.ids[4], pair.getLoan(st_.stale, st_.ids[4]).amount / 2);
        (ok,) = _do(alice, abi.encodeCall(IUniPoolPairCore.repay, (half, _detailOf(st_.ids[4]))));
        require(ok, "tamper: the partial repay lands");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        st_.target = st_.ids[3];
    }

    function _borrowTracked(address who, bool isToken0, uint256 n)
        internal
        returns (LoanId[] memory ids_, bytes memory batch_)
    {
        LoanParams[] memory loans = _ladder(isToken0, n, 20);
        (bool ok, bytes memory ret) = _do(
            who,
            abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                BorrowMultipleParams({ isToken0: isToken0, loanParams: loans, owner: who, to: who, callbackData: "" })
            )
        );
        require(ok, "tamper: the batch opens");
        (ids_,, batch_) = abi.decode(ret, (LoanId[], uint128, bytes));
    }

    function _mutate(bytes memory batch, Stage memory st, uint256 mutation, uint256 where)
        internal
        pure
        returns (bytes memory out_)
    {
        uint256 m = mutation % MUTATIONS;
        if (m == 0) {
            out_ = bytes.concat(batch);
            uint256 bit = where % (8 * batch.length);
            out_[bit / 8] = out_[bit / 8] ^ bytes1(uint8(1 << (bit % 8)));
        } else if (m == 1) {
            uint256 w = where % (batch.length / 32);
            out_ = _withWord(batch, w, _word(batch, w) ^ uint256(keccak256(abi.encode(where))) | 1);
        } else if (m == 2) {
            out_ = new bytes(where % batch.length);
            for (uint256 i; i < out_.length; ++i) {
                out_[i] = batch[i];
            }
        } else if (m == 3) {
            out_ = bytes.concat(batch, abi.encodePacked(keccak256(abi.encode(where))));
            assembly ("memory-safe") {
                mstore(out_, add(mload(batch), add(1, mod(where, 32))))
            }
        } else if (m == 4) {
            out_ = _swapEntries(batch, where);
        } else if (m == 5) {
            out_ = st.stale;
        } else if (m == 6) {
            out_ = st.theirs;
        } else {
            out_ = _withWord(batch, 0, _key(st.theirs));
        }
        if (keccak256(out_) == keccak256(batch)) out_ = _withWord(batch, 1, _word(batch, 1) ^ (1 << 200));
    }

    function _swapEntries(bytes memory batch, uint256 where) internal pure returns (bytes memory out_) {
        out_ = bytes.concat(batch);
        uint256 n = _count(batch);
        uint256 a = where % n;
        uint256 b = (a + 1 + (where >> 8) % (n - 1)) % n;
        for (uint256 k; k < 3; ++k) {
            out_ = _withWord(out_, 2 + 3 * a + k, _word(batch, 2 + 3 * b + k));
            out_ = _withWord(out_, 2 + 3 * b + k, _word(batch, 2 + 3 * a + k));
        }
    }

    function _doorCall(uint256 door, Stage memory st, bytes memory batch) internal view returns (bytes memory data_) {
        uint256 d = door % DOORS;
        LoanId target = d == 3 || d == 8 ? st.lent : st.target;
        LoanInfo memory loan = pair.getLoan(_detailOf(target), target);
        if (d == 0) return abi.encodeCall(IUniPoolPairCore.repay, (_repayParams(target, loan.amount), batch));
        if (d == 1) return abi.encodeCall(IUniPoolPairCore.repay, (_repayParams(target, loan.amount / 3), batch));
        if (d == 2) return abi.encodeCall(IUniPoolPairCore.lendCollateral, (target, batch));
        if (d == 3) return abi.encodeCall(IUniPoolPairCore.unlendCollateral, (target, batch));
        if (d == 4) return abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(target, loan.tick + 2), batch));
        if (d == 5) return abi.encodeCall(IUniPoolPairCore.transferLoan, (target, bob, batch));
        Delegation memory dl;
        dl.actions = new Action[](1);
        dl.actions[0] = _doorAction(d, target, loan, st.ids[5]);
        dl.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
        bytes[] memory batches = new bytes[](1);
        batches[0] = batch;
        data_ = abi.encodeCall(IUniPoolPairCore.executeFor, (alice, dl, "", batches));
    }

    function _doorAction(uint256 d, LoanId target, LoanInfo memory loan, LoanId other)
        internal
        view
        returns (Action memory action_)
    {
        if (d == 6) {
            return Action({
                kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(_repayParams(target, loan.amount / 2))
            });
        }
        if (d == 7) {
            return Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(target) });
        }
        if (d == 8) {
            return Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(target) });
        }
        if (d == 9) {
            return Action({
                kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK),
                data: abi.encode(_moveParams(target, loan.tick + 2))
            });
        }
        if (d == 10) {
            return Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(target, bob) });
        }
        LoanId[] memory list = new LoanId[](2);
        (list[0], list[1]) = (target, other);
        action_ = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS), data: abi.encode(list) });
    }

    function _fingerprint(Stage memory st) internal view returns (bytes32 fp_) {
        Ledger memory l0 = _oraclePair().ledger0();
        Ledger memory l1 = _oraclePair().ledger1();
        fp_ = keccak256(
            abi.encode(
                keccak256(abi.encode(l0)),
                keccak256(abi.encode(l1)),
                token0.balanceOf(alice),
                token1.balanceOf(alice),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair)),
                pair.getLoanBatch(_key(_detailOf(st.target))),
                pair.getLoanBatch(_key(st.theirs))
            )
        );
    }

    function _assertRefused(Stage memory st, uint256 door, uint256 mutation, uint256 where)
        internal
        returns (bool ran_)
    {
        (bytes memory genuineCall, bytes memory forgedCall, bytes memory forged) = _calls(st, door, mutation, where);
        if (!_lands(genuineCall)) return false;
        bytes32 before = _fingerprint(st);
        vm.prank(alice);
        (bool ok,) = address(pair).call(forgedCall);
        assertFalse(ok, "a mutated detail is refused");
        assertEq(_fingerprint(st), before, "nothing moved");
        _assertReadsAsNoLoan(forged, st.target);
        ran_ = true;
    }

    function _calls(Stage memory st, uint256 door, uint256 mutation, uint256 where)
        internal
        view
        returns (bytes memory genuineCall_, bytes memory forgedCall_, bytes memory forged_)
    {
        bytes memory genuine = _detailOf(door % DOORS == 3 || door % DOORS == 8 ? st.lent : st.target);
        forged_ = _mutate(genuine, st, mutation, where);
        genuineCall_ = _doorCall(door, st, genuine);
        forgedCall_ = _doorCall(door, st, forged_);
    }

    function _lands(bytes memory data) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (ok_,) = address(pair).call(data);
        vm.revertToState(snap);
    }

    function _assertReadsAsNoLoan(bytes memory forged, LoanId target) internal view {
        try pair.getLoan(forged, target) returns (LoanInfo memory read) {
            assertEq(read.owner, address(0), "a mutated detail reads as no loan or reverts");
        } catch { }
    }
}

contract UniPoolPairLoanBatchMoneyTest is UniPoolPairLoanBatchTamper {
    uint256 internal constant STEPS = 36;

    function _runCell(uint256 seed, bool seasoned) internal {
        assertEq(_runMoney(seed, STEPS), seasoned, "the cell leaves genesis exactly when asked");
        assertGt(_checks, STEPS, "every step was checked");
        assertGt(_ids.length, 0, "the script opened loans");
        console.log("loans", _ids.length, "records", _keys.length);
        console.log("splits", _splits, "liquidated", _liquidations);
        console.log("full closes", _closes, "largest wedge", _maxWedge);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t17_maxCurve_18_18_curveModel_dynamicFee() public {
        _runCell(470_884_354_308, false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t100_minCurve_6_18_curveModel_dynamicFee_seasoned() public {
        _runCell(109_821_696_217, true);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t500_a1000Curve_18_6_curveModel_surcharge() public {
        _runCell(611_933_372_264, false);
    }

    function test_noMoneyLost_t1000_maxACurve_8_18_curveModel_defaultFee() public {
        _runCell(585_712_836_837, false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t3000_defaultCurve_6_6_curveModel_allFees_seasoned() public {
        _runCell(393_594_077_404, true);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t10000_a1000Curve_18_18_curveModel_surcharge_seasoned() public {
        _runCell(369_988_097_597, true);
    }

    function test_noMoneyLost_t17_a1000Curve_18_6_curveModel_dynamicFee() public {
        _runCell(419_586_525_966, false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t100_maxACurve_8_18_curveModel_defaultFee() public {
        _runCell(277_060_861_933, false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t500_minAMaxGammaCurve_6_6_curveModel_allFees() public {
        _runCell(33_170_373_650, false);
    }

    function test_noMoneyLost_t1000_a10Curve_6_18_curveModel_dynamicFee_seasoned() public {
        _runCell(401_076_509_109, true);
    }

    function test_noMoneyLost_t3000_maxCurve_18_6_curveModel_surcharge_lendsNothing() public {
        assertFalse(_runMoney(956_928_680_878, STEPS), "the ceiling curve seasons no loan on a 30 bp grid");
        assertEq(_ids.length, 0, "the ceiling curve lends at no tick past its tick buffer");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_t10000_defaultCurve_8_18_curveModel_defaultFee_seasoned() public {
        _runCell(776_687_376_401, true);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noMoneyLost_seasonedLends_carryWedgesAndStayBacked() public {
        _open(_defaultCell(100));
        _season();
        (LoanId[] memory ids,) = _borrowTracked(alice, true, 9);
        for (uint256 i; i < ids.length; ++i) {
            _do(alice, abi.encodeCall(IUniPoolPairCore.lendCollateral, (ids[i], _detailOf(ids[i]))));
            _checkMoney("seasoned lend");
        }
        assertGt(_maxWedge, 0, "a seasoned index leaves wedges");
        for (uint256 n; n < 24; ++n) {
            _moneyStep(7, n * 8);
        }
    }

    function test_transferLoan_outOfABatch_conservesEveryTotalExactly() public {
        _open(_defaultCell(100));
        _season();
        (LoanId[] memory ids,) = _borrowTracked(alice, true, 5);
        _do(alice, abi.encodeCall(IUniPoolPairCore.lendCollateral, (ids[2], _detailOf(ids[2]))));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        _checkMoney("before the splits");
        LoanInfo memory lent = pair.getLoan(_detailOf(ids[2]), ids[2]);
        assertGt(lent.collateralShares, 0, "the moved loan is lent");
        Ledger memory l0 = _oraclePair().ledger0();
        Ledger memory l1 = _oraclePair().ledger1();
        TickData memory tick = pair.getTickData0(lent.tick, pair.getTickVersion(lent.tick, true));
        _stepTransfer(0, 0, ids[2], alice);
        _stepTransfer(3, 3, ids[0], alice);
        assertEq(_splits, 2, "both loans left their batch");
        assertEq(keccak256(abi.encode(_oraclePair().ledger0())), keccak256(abi.encode(l0)), "token0 ledger unchanged");
        assertEq(keccak256(abi.encode(_oraclePair().ledger1())), keccak256(abi.encode(l1)), "token1 ledger unchanged");
        TickData memory after_ = pair.getTickData0(lent.tick, pair.getTickVersion(lent.tick, true));
        assertEq(keccak256(abi.encode(after_)), keccak256(abi.encode(tick)), "the tick is unchanged");
        _checkMoney("after the splits");
    }

    function _crowdedTick(bool split) internal returns (int24 tick_, LoanId[] memory crowd_) {
        tick_ = _liquidationTick(true, 25);
        LoanParams[] memory a = new LoanParams[](3);
        LoanParams[] memory c = new LoanParams[](2);
        uint128 unit = _unit(true);
        a[0] = LoanParams({ amountOut: unit * 3, liquidationTick: tick_, maxCollateralIn: type(uint128).max });
        a[1] = LoanParams({ amountOut: unit * 2, liquidationTick: tick_ + 1, maxCollateralIn: type(uint128).max });
        a[2] = LoanParams({ amountOut: unit * 4, liquidationTick: tick_, maxCollateralIn: type(uint128).max });
        c[0] = LoanParams({ amountOut: unit * 5, liquidationTick: tick_, maxCollateralIn: type(uint128).max });
        c[1] = LoanParams({ amountOut: unit, liquidationTick: tick_ + 2, maxCollateralIn: type(uint128).max });
        crowd_ = new LoanId[](4);
        LoanId[] memory ids = _borrowWith(alice, a);
        (crowd_[0], crowd_[1]) = (ids[0], ids[2]);
        crowd_[2] = _borrowWith(bob, _one(unit * 2, tick_))[0];
        crowd_[3] = _borrowWith(carol, c)[0];
        (bool ok,) = _do(alice, abi.encodeCall(IUniPoolPairCore.lendCollateral, (crowd_[1], _detailOf(crowd_[1]))));
        require(ok, "the lend lands");
        if (split) {
            _do(alice, abi.encodeCall(IUniPoolPairCore.transferLoan, (crowd_[0], alice, _detailOf(crowd_[0]))));
            _do(alice, abi.encodeCall(IUniPoolPairCore.transferLoan, (crowd_[1], alice, _detailOf(crowd_[1]))));
            _do(carol, abi.encodeCall(IUniPoolPairCore.transferLoan, (crowd_[3], carol, _detailOf(crowd_[3]))));
            for (uint256 i; i < crowd_.length; ++i) {
                assertEq(_count(_detailOf(crowd_[i])), 1, "every crowd loan sits in a record of its own");
            }
        } else {
            assertGt(_count(_detailOf(crowd_[0])), 1, "the crowd shares batches");
        }
        _checkMoney("the crowded tick");
    }

    function _borrowWith(address who, LoanParams[] memory loans) internal returns (LoanId[] memory ids_) {
        (bool ok, bytes memory ret) = _do(
            who,
            abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: who, to: who, callbackData: "" })
            )
        );
        require(ok, "the batch opens");
        (ids_,,) = abi.decode(ret, (LoanId[], uint128, bytes));
    }

    function _one(uint128 amount, int24 tick) internal pure returns (LoanParams[] memory loans_) {
        loans_ = new LoanParams[](1);
        loans_[0] = LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max });
    }

    function _liquidate(int24 tick) internal returns (bytes32 logs_) {
        uint232 version = pair.getTickVersion(tick, true);
        vm.recordLogs();
        for (uint256 i; i < 12 && pair.getTickVersion(tick, true) == version; ++i) {
            (, uint256 r1) = pair.getReserves();
            vm.prank(taker);
            (bool swapped,) = address(pair).call(_swapIn(uint128(r1 / 4)));
            swapped;
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            vm.prank(taker);
            pair.liquidate();
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].emitter == address(pair)) logs_ = keccak256(abi.encode(logs_, logs[k].topics, logs[k].data));
        }
        assertGt(pair.getTickVersion(tick, true), version, "the crowded tick was liquidated");
    }

    function _swapIn(uint128 amountIn) internal view returns (bytes memory data_) {
        data_ = abi.encodeWithSignature(
            "swap((uint128,uint128,bool,address,bytes))",
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        );
    }

    function _outcome(int24 tick, LoanId[] memory crowd) internal returns (bytes32 state_, bytes32 doors_) {
        state_ = _stateHash(tick);
        for (uint256 i; i < crowd.length; ++i) {
            doors_ = keccak256(abi.encode(doors_, _liquidatedDoors(crowd[i])));
        }
    }

    function _stateHash(int24 tick) internal view returns (bytes32 state_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        state_ = keccak256(
            abi.encode(
                keccak256(abi.encode(_oraclePair().ledger0(), _oraclePair().ledger1(), r0, r1)),
                pair.getTickVersion(tick, true),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair)),
                token1.balanceOf(taker),
                token0.balanceOf(taker)
            )
        );
    }

    function _liquidatedDoors(LoanId id) internal returns (bytes32 doors_) {
        bytes memory batch = _detailOf(id);
        assertFalse(pair.getIsLoanActive(batch, id), "a liquidated loan reads as dead");
        bytes[5] memory calls = [
            abi.encodeCall(IUniPoolPairCore.repay, (_repayParams(id, 1), batch)),
            abi.encodeCall(IUniPoolPairCore.lendCollateral, (id, batch)),
            abi.encodeCall(IUniPoolPairCore.unlendCollateral, (id, batch)),
            abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(id, pair.getLoan(batch, id).tick + 5), batch)),
            abi.encodeCall(IUniPoolPairCore.transferLoan, (id, bob, batch))
        ];
        for (uint256 k; k < calls.length; ++k) {
            doors_ = keccak256(abi.encode(doors_, _liquidatedDoor(k, calls[k], id, batch)));
        }
        _assertDelegatedRepayRefused(id, batch);
    }

    function _liquidatedDoor(uint256 k, bytes memory data, LoanId id, bytes memory batch)
        internal
        returns (bytes32 outcome_)
    {
        bytes32 record = pair.getLoanBatch(_key(batch));
        address owner_ = pair.getLoan(batch, id).owner;
        uint256 snap = vm.snapshotState();
        vm.prank(owner_);
        (bool ok, bytes memory ret) = address(pair).call(data);
        if (k == 0) {
            assertTrue(ok, "a repay of a liquidated loan reports it");
            (bool success, uint256 remaining,) = abi.decode(ret, (bool, uint256, bytes));
            assertFalse(success, "reported as liquidated");
            assertEq(remaining, 0, "nothing remains");
        } else {
            assertFalse(ok, "every other door refuses a liquidated loan");
            assertTrue(
                bytes4(ret) == IUniPoolPairCore.UniPoolPairLoanLiquidated.selector
                    || bytes4(ret) == IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector,
                "refused as liquidated"
            );
        }
        assertEq(pair.getLoanBatch(_key(batch)), record, "the record is untouched");
        outcome_ = keccak256(abi.encode(ok, ret.length > 4 ? bytes32(0) : keccak256(ret)));
        vm.revertToState(snap);
    }

    function _assertDelegatedRepayRefused(LoanId id, bytes memory batch) internal {
        address owner_ = pair.getLoan(batch, id).owner;
        Delegation memory d;
        d.actions = new Action[](1);
        d.actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(_repayParams(id, 1)) });
        d.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
        bytes[] memory batches = new bytes[](1);
        batches[0] = batch;
        vm.prank(owner_);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.executeFor(owner_, d, "", batches);
    }

    function test_liquidation_aTickOfSeveralBatches_paysAsOneLoanRecordsDo() public {
        _open(_defaultCell(100));
        _liquidationEquivalence();
    }

    function test_liquidation_aSeasonedTickOfSeveralBatches_paysAsOneLoanRecordsDo() public {
        _open(_defaultCell(1000));
        _season();
        _liquidationEquivalence();
    }

    function _liquidationEquivalence() internal {
        uint256 root = vm.snapshotState();
        (int24 tick, LoanId[] memory crowd) = _crowdedTick(false);
        bytes32 logsShared = _liquidate(tick);
        (bytes32 stateShared, bytes32 doorsShared) = _outcome(tick, crowd);
        _checkMoney("after liquidating shared batches");
        vm.revertToState(root);
        (tick, crowd) = _crowdedTick(true);
        bytes32 logsOwn = _liquidate(tick);
        (bytes32 stateOwn, bytes32 doorsOwn) = _outcome(tick, crowd);
        _checkMoney("after liquidating own records");
        assertEq(logsShared, logsOwn, "the same liquidation events: seized collateral, penalty, version");
        assertEq(stateShared, stateOwn, "the same ledgers, reserves, balances and tick version");
        assertEq(doorsShared, doorsOwn, "a liquidated loan is reported or refused alike");
    }

    function test_liquidation_readsAndWritesNoLoanRecord() public {
        _open(_defaultCell(100));
        (int24 tick,) = _crowdedTick(false);
        bytes32[] memory slots = new bytes32[](_keys.length);
        for (uint256 k; k < _keys.length; ++k) {
            bytes32 record = pair.getLoanBatch(_keys[k]);
            assertTrue(record != 0, "a live record");
            vm.record();
            pair.getLoanBatch(_keys[k]);
            (bytes32[] memory reads,) = vm.accesses(address(pair));
            for (uint256 i; i < reads.length; ++i) {
                if (vm.load(address(pair), reads[i]) == record) slots[k] = reads[i];
            }
            assertTrue(slots[k] != 0, "the record's slot is found");
        }
        (, uint256 r1) = pair.getReserves();
        vm.prank(taker);
        (bool swapped,) = address(pair).call(_swapIn(uint128(r1 / 2)));
        assertTrue(swapped, "the price moves");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint232 version = pair.getTickVersion(tick, true);
        vm.record();
        vm.prank(taker);
        pair.liquidate();
        (bytes32[] memory read, bytes32[] memory written) = vm.accesses(address(pair));
        assertGt(pair.getTickVersion(tick, true), version, "the crowded tick was liquidated");
        for (uint256 k; k < slots.length; ++k) {
            for (uint256 i; i < read.length; ++i) {
                assertTrue(read[i] != slots[k], "liquidation reads no loan record");
            }
            for (uint256 i; i < written.length; ++i) {
                assertTrue(written[i] != slots[k], "liquidation writes no loan record");
            }
        }
        _checkMoney("after the liquidation");
    }

    function _tamperEveryDoor(uint256 seed) internal {
        Stage memory st = this.openTamper(seed);
        uint256 ran;
        for (uint256 door; door < DOORS; ++door) {
            for (uint256 m; m < MUTATIONS; ++m) {
                if (_assertRefused(st, door, m, uint256(keccak256(abi.encode(seed, door, m))))) ++ran;
            }
        }
        assertGe(ran, (DOORS - 2) * MUTATIONS, "almost every door ran with its genuine detail");
        _checkMoney("after the forgeries");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_doors_refuseAFlipInEveryWord_onEveryDoor() public {
        Stage memory st = this.openTamper(401_076_509_109);
        uint256 words = _detailOf(st.target).length / 32;
        uint256 ran;
        for (uint256 door; door < DOORS; ++door) {
            for (uint256 w; w < words; ++w) {
                uint256 bit = 8 * (32 * w + 31 - (w * 7) % 32) + (w * 3) % 8;
                if (_assertRefused(st, door, 0, bit)) ++ran;
            }
        }
        assertGe(ran, (DOORS - 2) * words, "almost every door ran with its genuine detail");
        _checkMoney("after the flips");
    }

    function test_doors_refuseEveryMutation_t1000_maxACurve_curveModel() public {
        _tamperEveryDoor(585_712_836_837);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_doors_refuseEveryMutation_t3000_seasoned() public {
        _tamperEveryDoor(393_594_077_404);
    }

    function test_doors_refuseEveryMutation_t500_curveModel_18_6() public {
        _tamperEveryDoor(611_933_372_264);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_noMoneyLost_aRandomLifecycleOnARandomCell(uint256 seed) public {
        _runMoney(seed, 30);
        assertGt(_checks, 30, "every step was checked");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_doors_refuseAnyMutationOfTheDetail_onEveryDoor(
        uint256 seed,
        uint256 door,
        uint256 mutation,
        uint256 where
    ) public {
        try this.openTamper(seed) returns (Stage memory st) {
            vm.assume(_assertRefused(st, door, mutation, where));
        } catch {
            vm.assume(false);
        }
    }
}
