// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;

contract LoanGasBenchTest is GasBenchFixture {
    uint128 internal constant LOAN = 1000e18;
    uint256 internal constant RAY = 1e27;

    function _lentLoans(uint256 n) internal returns (LoanId[] memory ids_) {
        ids_ = new LoanId[](n);
        for (uint256 i; i < n; ++i) {
            ids_[i] = _openLoan(borrower, false, LOAN, int16(int256(40 + i)));
        }
    }

    function _selfBatch(address who, Action[] memory actions) internal returns (uint256 gas_) {
        Delegation memory d;
        d.actions = actions;
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.executeFor, (who, d, "", LoanBook.batchesFor(address(pair), d)));
        vm.prank(who);
        bytes memory ret;
        (gas_, ret) = _measureCall(address(pair), data);
        LoanBook.keepAll(address(pair), abi.decode(ret, (bytes[])));
    }

    function _lendGas(LoanId loanId, bool unlend) internal returns (uint256 gas_) {
        bytes memory batch = _batchOf(loanId);
        bytes memory data = unlend
            ? abi.encodeCall(IUniPoolPairCore.unlendCollateral, (loanId, batch))
            : abi.encodeCall(IUniPoolPairCore.lendCollateral, (loanId, batch));
        vm.prank(borrower);
        bytes memory ret;
        (gas_, ret) = _measureCall(address(pair), data);
        _keep(abi.decode(ret, (bytes)));
    }

    function _transferGas(LoanId loanId, address to) internal returns (uint256 gas_) {
        bytes memory data = abi.encodeCall(IUniPoolPairCore.transferLoan, (loanId, to, _batchOf(loanId)));
        vm.prank(borrower);
        bytes memory ret;
        (gas_, ret) = _measureCall(address(pair), data);
        (bytes memory batch, bytes memory moved) = abi.decode(ret, (bytes, bytes));
        _keep(batch);
        _keep(moved);
    }

    function _loanActions(LoanId[] memory loans, IUniPoolPairCore.ActionKind kind)
        internal
        pure
        returns (Action[] memory actions_)
    {
        actions_ = new Action[](loans.length);
        for (uint256 i; i < loans.length; ++i) {
            actions_[i] = Action({ kind: uint8(kind), data: abi.encode(loans[i]) });
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_lendCollateral_oneLoan_loans() public {
        _lendCollateralOne(State.Loans);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_lendCollateral_oneLoan_seasoned() public {
        _lendCollateralOne(State.Seasoned);
    }

    function _wedgedLoan() internal returns (LoanId loanId_, uint256 wedge_) {
        uint256 index = pair.previewYieldAccumulator(false);
        assertGt(index, RAY, "COLLATERAL-03: the collateral index is seasoned");
        for (uint256 k; k < 256; ++k) {
            uint128 amount = uint128(2e18 + 7 + k * 2_003_999_999_989);
            uint256 snap = vm.snapshotState();
            LoanId id = _openLoan(borrower, false, amount, 40);
            uint256 c = pair.getLoan(id).collateral;
            vm.revertToStateAndDelete(snap);
            wedge_ = c - (c * RAY / index * index + RAY - 1) / RAY;
            if (wedge_ > 0) {
                loanId_ = _openLoan(borrower, false, amount, 40);
                return (loanId_, wedge_);
            }
        }
        revert("COLLATERAL-03: no amount leaves a wedge");
    }

    function _token0Rates(uint32 baseBps, uint32 optimalBps, uint32 addBps) internal {
        PairToken[] memory side = new PairToken[](1);
        side[0] = PairToken({ pair: pair, isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: optimalBps,
                interestRateAddBps: addBps
            }),
            side
        );
    }

    function _seasonCollateralIndex() internal {
        _token0Rates(100_000, 0, 0);
        for (uint256 j; j < 16; ++j) {
            int24 tick = _liquidationTick(true, int16(int256(400 + j)));
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, true);
            uint256 room = (onTick < inRange ? onTick : inRange) / 2;
            if (room < 1e6) continue;
            BorrowParams memory bp = _borrowParams(borrower2, true, uint128(room - 3), tick);
            vm.prank(borrower2);
            pair.borrowTracked(bp);
        }
        vm.warp(vm.getBlockTimestamp() + 30 days + 17);
        pair.updateState();
        LoanId[] memory owned = OwnedLoans.ids(pair, borrower2);
        for (uint256 n = owned.length; n > 0; --n) {
            LoanId id = owned[n - 1];
            RepayParams memory rp = RepayParams({
                loanId: id,
                amount: pair.getLoan(id).amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            });
            vm.prank(borrower2);
            pair.repay(rp);
        }
        _token0Rates(500, 1500, 18_500);
        stateName = "seasoned+30d";
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_lendCollateral_leavesAWedge_seasoned() public {
        _enterState(State.Seasoned);
        _seasonCollateralIndex();
        (LoanId loanId, uint256 wedge) = _wedgedLoan();
        assertGt(wedge, 0, "COLLATERAL-03: the opt-in leaves a wedge");
        _record("COLLATERAL-03", "lendCollateral, leaves a wedge", _lendGas(loanId, false));
        assertTrue(pair.getLoan(loanId).isLent, "COLLATERAL-03: the collateral is lent");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _record("COLLATERAL-03", "unlendCollateral of the wedged loan, 1 h later", _lendGas(loanId, true));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_loanOps_withDueTicks_due() public {
        LoanId[] memory ids = _lentLoans(2);
        vm.prank(borrower);
        pair.lendCollateral(ids[1]);
        LoanId moving = _openLoanUpTo(borrower, true, LOAN, int16(_ticksLike(80)));
        _enterState(State.Due);
        uint256 root = vm.snapshotState();
        _record("COLLATERAL-01", "lendCollateral", _lendGas(ids[0], false));
        vm.revertToState(root);
        _record("COLLATERAL-01", "unlendCollateral", _lendGas(ids[1], true));
        vm.revertToState(root);
        if (LoanId.unwrap(moving) == 0 || _liquidatedByTheBacklog(moving)) {
            _recordSkip(
                "TRANSFER-LOAN-01", "to a new owner", "no token0 loan in the curve's range outlives the due backlog"
            );
            return;
        }
        _record("TRANSFER-LOAN-01", "to a new owner", _transferGas(moving, borrower2));
    }

    function _lendCollateralOne(State state) internal {
        LoanId[] memory ids = _lentLoans(1);
        _enterState(state);
        _record("COLLATERAL-01", "lendCollateral", _lendGas(ids[0], false));
        assertTrue(pair.getLoan(ids[0]).isLent, "COLLATERAL-01: the collateral is lent");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _record("COLLATERAL-01", "unlendCollateral, 1 h later", _lendGas(ids[0], true));
    }

    function _collaterals(uint256 n, bool lend, bool batched) internal {
        uint256 root = vm.snapshotState();
        LoanId[] memory ids = _lentLoans(n);
        if (!lend) _selfBatch(borrower, _loanActions(ids, IUniPoolPairCore.ActionKind.LEND_COLLATERAL));
        _enterState(State.Loans);
        Action[] memory actions;
        if (batched) {
            actions = new Action[](1);
            actions[0] = Action({
                kind: uint8(
                    lend ? IUniPoolPairCore.ActionKind.LEND_COLLATERALS : IUniPoolPairCore.ActionKind.UNLEND_COLLATERALS
                ),
                data: abi.encode(ids)
            });
        } else {
            actions = _loanActions(
                ids, lend ? IUniPoolPairCore.ActionKind.LEND_COLLATERAL : IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL
            );
        }
        string memory variant = string.concat(
            lend ? "lend" : "unlend", " x", vm.toString(n), batched ? ", one batch action" : ", one action per loan"
        );
        _record("COLLATERAL-02", variant, _selfBatch(borrower, actions));
        assertEq(pair.getLoan(ids[n - 1]).isLent, lend, "COLLATERAL-02: every collateral moved");
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_lendCollaterals_batches_loans() public {
        _onReferenceOnly();
        uint256[4] memory ns = [uint256(1), 3, 9, 20];
        for (uint256 i; i < ns.length; ++i) {
            _collaterals(ns[i], true, true);
            _collaterals(ns[i], false, true);
        }
        _collaterals(3, true, false);
        _collaterals(9, true, false);
        _collaterals(3, false, false);
        _collaterals(9, false, false);
    }

    function _moveParams(LoanId loanId, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function _measureMove(string memory id, string memory variant, LoanId loanId, int24 tick) internal {
        bytes memory data = abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(loanId, tick), _batchOf(loanId)));
        bytes memory ret = _recordCallAs(id, variant, borrower, address(pair), data);
        (, bytes memory batch) = abi.decode(ret, (uint128, bytes));
        _keep(batch);
        assertEq(pair.getLoan(loanId).tick, tick, string.concat(id, ": the loan moved"));
    }

    function test_gas_moveLoanTick_direct_loans() public {
        LoanId loanId = _openLoan(borrower, true, LOAN, 20);
        int24 tick = pair.getLoan(loanId).tick;
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _measureMove("MOVE-LOAN-01", "up 10 ticks", loanId, tick + 10);
        vm.revertToState(root);
        _measureMove("MOVE-LOAN-01", "down 10 ticks", loanId, tick - 10);
        vm.revertToState(root);
        _measureMove("MOVE-LOAN-01", "up 1 tick", loanId, tick + 1);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_moveLoanTick_batched_loans() public {
        LoanId[] memory ladder = new LoanId[](5);
        for (uint256 i; i < ladder.length; ++i) {
            ladder[i] = _openLoan(borrower, true, LOAN, int16(int256(20 + 2 * i)));
        }
        LoanId[] memory lent = _lentLoans(1);
        vm.prank(borrower);
        pair.lendCollateral(lent[0]);
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        Action[] memory moves = new Action[](ladder.length);
        for (uint256 i; i < ladder.length; ++i) {
            moves[i] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK),
                data: abi.encode(_moveParams(ladder[i], pair.getLoan(ladder[i]).tick + 10))
            });
        }
        _record("MOVE-LOAN-02", "ladder of 5, one self-batch, +10 ticks", _selfBatch(borrower, moves));
        vm.revertToState(root);
        int24 lentTick = pair.getLoan(lent[0]).tick;
        Action[] memory lentMove = new Action[](3);
        lentMove[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(lent[0]) });
        lentMove[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK),
            data: abi.encode(_moveParams(lent[0], lentTick + 20))
        });
        lentMove[2] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(lent[0]) });
        _record("MOVE-LOAN-02", "lent loan: unlend, move +20, lend", _selfBatch(borrower, lentMove));
        assertTrue(pair.getLoan(lent[0]).isLent, "MOVE-LOAN-02: the moved loan is lent again");
    }

    function test_gas_moveLoanTick_staleHint_loans() public {
        vm.prank(address(hintActor));
        (LoanId loanId,) = pair.borrowTracked(_borrowParams(address(hintActor), true, LOAN, _liquidationTick(true, 20)));
        _enterState(State.Loans);
        int24 target = pair.getLoan(loanId).tick + 10;
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(loanId, target), _batchOf(loanId)));
        ICapacityModel.BorrowCapacityContext memory ctx = _captureBorrowCtxOf(data, target);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(ctx, _loansAt(1, LOAN, target, 1));
        IUniPoolCapacityModelCurve.CapacityHint[] memory none;
        uint256 root = vm.snapshotState();
        _record("MOVE-LOAN-03", "fresh/unhinted", _callWithHints(none, data));
        vm.revertToState(root);
        _record("MOVE-LOAN-03", "fresh/hinted", _callWithHints(hints, data));
        vm.revertToState(root);
        _swap(taker2, true, 50_000e18);
        uint256 swapped = vm.snapshotState();
        _record("MOVE-LOAN-03", "after a 50k swap/unhinted", _callWithHints(none, data));
        vm.revertToState(swapped);
        _record("MOVE-LOAN-03", "after a 50k swap/hinted", _callWithHints(hints, data));
        assertEq(pair.getLoan(loanId).tick, target, "MOVE-LOAN-03: the loan moved");
    }

    function _actorLoan(bool isToken0, int16 offset) internal returns (LoanId loanId_) {
        BorrowParams memory params =
            _borrowParams(address(hintActor), isToken0, LOAN, _liquidationTick(isToken0, offset));
        vm.prank(address(hintActor));
        (loanId_,) = pair.borrowTracked(params);
    }

    function _selfBatchData(Action[] memory actions) internal view returns (bytes memory data_) {
        Delegation memory d;
        d.actions = actions;
        data_ = abi.encodeCall(
            IUniPoolPairCore.executeFor, (address(hintActor), d, "", LoanBook.batchesFor(address(pair), d))
        );
    }

    function _moveTwin(string memory id, string memory variant, LoanId loanId, int24 target) internal {
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(loanId, target), _batchOf(loanId)));
        _hintedVsUnhinted(
            id, variant, _borrowHints(_captureBorrowCtxOf(data, target), _loansAt(1, LOAN, target, 1)), data
        );
        assertEq(pair.getLoan(loanId).tick, target, string.concat(id, ": the loan moved"));
    }

    function test_gas_moveLoanTickHinted_direct_loans() public {
        LoanId loanId = _actorLoan(true, 20);
        int24 tick = pair.getLoan(loanId).tick;
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _moveTwin("MOVE-LOAN-05", "up 10 ticks", loanId, tick + 10);
        vm.revertToState(root);
        _moveTwin("MOVE-LOAN-05", "down 10 ticks", loanId, tick - 10);
        vm.revertToState(root);
        _moveTwin("MOVE-LOAN-05", "up 1 tick", loanId, tick + 1);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_moveLoanTickHinted_batched_loans() public {
        LoanId[] memory ladder = new LoanId[](5);
        for (uint256 i; i < ladder.length; ++i) {
            ladder[i] = _actorLoan(true, int16(int256(20 + 2 * i)));
        }
        LoanId lent = _actorLoan(false, 40);
        vm.prank(address(hintActor));
        pair.lendCollateral(lent);
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        Action[] memory moves = new Action[](ladder.length);
        LoanParams[] memory targets = new LoanParams[](ladder.length);
        for (uint256 i; i < ladder.length; ++i) {
            targets[i].liquidationTick = pair.getLoan(ladder[i]).tick + 10;
            moves[i] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK),
                data: abi.encode(_moveParams(ladder[i], targets[i].liquidationTick))
            });
        }
        bytes memory data = _selfBatchData(moves);
        _hintedVsUnhinted(
            "MOVE-LOAN-06",
            "ladder of 5, one self-batch, +10 ticks",
            _borrowHints(_captureBorrowCtxOf(data, targets[0].liquidationTick), targets),
            data
        );
        assertEq(pair.getLoan(ladder[4]).tick, targets[4].liquidationTick, "MOVE-LOAN-06: the ladder moved");
        vm.revertToState(root);
        int24 lentTarget = pair.getLoan(lent).tick + 20;
        Action[] memory lentMove = new Action[](3);
        lentMove[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(lent) });
        lentMove[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(_moveParams(lent, lentTarget))
        });
        lentMove[2] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(lent) });
        data = _selfBatchData(lentMove);
        _hintedVsUnhinted(
            "MOVE-LOAN-06",
            "lent loan: unlend, move +20, lend",
            _borrowHints(_captureBorrowCtxOf(data, lentTarget), _loansAt(1, LOAN, lentTarget, 1)),
            data
        );
        assertTrue(pair.getLoan(lent).isLent, "MOVE-LOAN-06: the moved loan is lent again");
    }

    function test_gas_moveLoanTickHinted_versusRepayAndReborrow_loans() public {
        LoanId loanId = _actorLoan(true, 20);
        int24 target = pair.getLoan(loanId).tick + 20;
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _moveTwin("MOVE-LOAN-07", "moveLoanTick +20", loanId, target);
        vm.revertToState(root);
        RepayParams memory rp = RepayParams({
            loanId: loanId,
            amount: pair.getLoan(loanId).amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        vm.prank(address(hintActor));
        pair.repay(rp);
        LoanParams[] memory loan = _loansAt(1, LOAN, target, 1);
        bytes memory data = _borrowData(address(hintActor), true, loan);
        _hintedVsUnhinted(
            "MOVE-LOAN-07", "borrow at the new tick", _borrowHints(_captureBorrowCtxOf(data, target), loan), data
        );
        assertEq(OwnedLoans.countActive(pair, address(hintActor)), 1, "MOVE-LOAN-07: one loan again");
    }

    function test_gas_moveLoanTick_versusRepayAndReborrow_loans() public {
        LoanId loanId = _openLoan(borrower, true, LOAN, 20);
        int24 target = pair.getLoan(loanId).tick + 20;
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _measureMove("MOVE-LOAN-04", "moveLoanTick +20", loanId, target);
        vm.revertToState(root);
        RepayParams memory rp = RepayParams({
            loanId: loanId,
            amount: pair.getLoan(loanId).amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        bytes memory data = abi.encodeCall(IUniPoolPairCore.repay, (rp, _batchOf(loanId)));
        vm.prank(borrower);
        (uint256 repaid, bytes memory ret) = _measureCall(address(pair), data);
        (,, bytes memory batch) = abi.decode(ret, (bool, uint256, bytes));
        _keep(batch);
        data = _borrowCall(_borrowParams(borrower, true, LOAN, target));
        vm.prank(borrower);
        uint256 reborrowed;
        (reborrowed, ret) = _measureCall(address(pair), data);
        (,, batch) = abi.decode(ret, (LoanId, uint128, bytes));
        _keep(batch);
        assertEq(OwnedLoans.ids(pair, borrower).length, 1, "MOVE-LOAN-04: one loan again");
        _record("MOVE-LOAN-04", "repay in full", repaid);
        _record("MOVE-LOAN-04", "borrow at the new tick", reborrowed);
        _record("MOVE-LOAN-04", "repay and reborrow, both calls", repaid + reborrowed);
    }

    function test_gas_transferLoan_recipients_loans() public {
        LoanId loanId = _openLoan(borrower, true, LOAN, 20);
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _record("TRANSFER-LOAN-01", "to a new owner", _transferGas(loanId, borrower2));
        assertEq(pair.getLoan(loanId).owner, borrower2, "TRANSFER-LOAN-01: the loan moved");
        vm.revertToState(root);
        _openLoan(borrower2, true, LOAN, 24);
        _record("TRANSFER-LOAN-01", "to an owner with loans", _transferGas(loanId, borrower2));
    }

    function test_gas_executeFor_signedRepay_loans() public {
        _onReferenceOnly();
        (address signer, uint256 key) = makeAddrAndKey("bench signer");
        token0.mint(signer, ACTOR_BALANCE);
        token1.mint(signer, ACTOR_BALANCE);
        vm.startPrank(signer);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        LoanId loanId = _openLoan(signer, true, LOAN, 20);
        _enterState(State.Loans);
        Delegation memory d;
        d.actions = new Action[](1);
        d.actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: pair.getLoan(loanId).amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: ""
                })
            )
        });
        d.executor = taker2;
        d.nonce = 7;
        d.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, pair.hashDelegation(signer, d));
        bytes memory signature = abi.encodePacked(r, s, v);
        uint256 root = vm.snapshotState();
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.executeFor, (signer, d, signature, LoanBook.batchesFor(address(pair), d)));
        vm.prank(taker2);
        (uint256 used, bytes memory ret) = _measureCall(address(pair), data);
        _record("DELEGATE-01", "signed repay, full, relayed", used);
        LoanBook.keepAll(address(pair), abi.decode(ret, (bytes[])));
        assertEq(OwnedLoans.ids(pair, signer).length, 0, "DELEGATE-01: the loan is closed");
        vm.revertToState(root);
        _record("DELEGATE-01", "same repay, signer's own batch", _selfBatch(signer, d.actions));
    }

    function _loanDoorBatchRows(State state, int16 offset) internal {
        LoanParams[] memory loans = _loansUpTo(true, 9, LOAN, _liquidationTick(true, offset), 3);
        (uint128 min0,) = pair.getMinTokenAmounts();
        bool room = loans[0].amountOut >= min0;
        LoanId[] memory ids;
        if (room) {
            vm.prank(borrower);
            (ids,) = pair.borrowTracked(_borrowManyParams(loans));
        }
        _enterState(state);
        if (!room) {
            _loanDoorBatchSkipped("no borrow room for 9 token0 loans that far out");
            return;
        }
        if (_liquidatedByTheBacklog(ids[0])) {
            _loanDoorBatchSkipped("no token0 loan in the curve's range outlives the due backlog");
            return;
        }
        uint256 root = vm.snapshotState();
        _record("DELEGATE-03", "9 repays, full", _selfBatch(borrower, _repayAll(ids, 1, 0)));
        assertEq(OwnedLoans.countActive(pair, borrower), 0, "DELEGATE-03: every loan is closed");
        vm.revertToState(root);
        _record("DELEGATE-03", "9 repays, half", _selfBatch(borrower, _repayAll(ids, 2, 0)));
        vm.revertToState(root);
        Action[] memory transferFirst = _repayAll(ids, 1, 1);
        transferFirst[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(ids[0], borrower2) });
        _record("DELEGATE-03", "transfer, then 8 repays", _selfBatch(borrower, transferFirst));
        vm.revertToState(root);
        Action[] memory lendFirst = _repayAll(ids, 1, 1);
        lendFirst[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS), data: abi.encode(ids) });
        _record("DELEGATE-03", "lendCollaterals, then 8 repays", _selfBatch(borrower, lendFirst));
        _assertPoolNotShort("DELEGATE-03");
    }

    function _loanDoorBatchSkipped(string memory reason) internal view {
        _recordSkip("DELEGATE-03", "9 repays, full", reason);
        _recordSkip("DELEGATE-03", "9 repays, half", reason);
        _recordSkip("DELEGATE-03", "transfer, then 8 repays", reason);
        _recordSkip("DELEGATE-03", "lendCollaterals, then 8 repays", reason);
    }

    function _repayAll(LoanId[] memory ids, uint128 divisor, uint256 from)
        internal
        view
        returns (Action[] memory actions_)
    {
        actions_ = new Action[](ids.length);
        for (uint256 i = from; i < ids.length; ++i) {
            actions_[i] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
                data: abi.encode(
                    RepayParams({
                        loanId: ids[i],
                        amount: pair.getLoan(ids[i]).amount / divisor,
                        to: address(0),
                        deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                        requireCash: false,
                        callbackData: ""
                    })
                )
            });
        }
    }

    function _borrowManyParams(LoanParams[] memory loans) internal view returns (BorrowMultipleParams memory params_) {
        params_ = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_executeFor_loanDoorBatch_loans() public {
        _loanDoorBatchRows(State.Loans, 20);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_executeFor_loanDoorBatch_due() public {
        _loanDoorBatchRows(State.Due, int16(_ticksLike(90)));
    }

    function test_gas_invalidateNonces_empty() public {
        _onReferenceOnly();
        _recordCallAs(
            "DELEGATE-02",
            "first word, 8 bits",
            borrower,
            address(pair),
            abi.encodeCall(IUniPoolPairCore.invalidateNonces, (0, 0xff))
        );
    }
}

abstract contract LoanBatchGasBenchRows is GasBenchFixture {
    uint128 internal constant DEBT = 1000e18;

    function _repayData(RepayParams memory params) internal view virtual returns (bytes memory data_);
    function _toggleData(LoanId loanId, bool unlend) internal view virtual returns (bytes memory data_);
    function _moveData(MoveLoanTickParams memory params) internal view virtual returns (bytes memory data_);
    function _transferData(LoanId loanId, address to) internal view virtual returns (bytes memory data_);
    function _selfBatchData(Delegation memory delegation) internal view virtual returns (bytes memory data_);
    function _loanOf(LoanId loanId) internal view virtual returns (LoanInfo memory loan_);
    function _track(Vm.Log[] memory logs) internal virtual;

    function _call(bytes memory data) internal returns (uint256 gas_) {
        vm.recordLogs();
        vm.prank(borrower);
        (gas_,) = _measureCall(address(pair), data);
        _track(vm.getRecordedLogs());
    }

    function _open(uint256 n) internal returns (LoanId[] memory ids_) {
        LoanParams[] memory loans = _loansAt(n, DEBT, _liquidationTick(true, 40), 3);
        vm.recordLogs();
        vm.prank(borrower);
        (bool ok, bytes memory ret) = address(pair)
            .call(
                abi.encodeWithSignature(
                    "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                    BorrowMultipleParams({
                    isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
                })
                )
            );
        require(ok, "LOAN-BATCH: the batch opens");
        _track(vm.getRecordedLogs());
        (ids_,) = abi.decode(ret, (LoanId[], uint128));
    }

    function _repayParams(LoanId loanId, uint128 amount) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
    }

    function _moveParams(LoanId loanId, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function _delegation(Action[] memory actions) internal view returns (Delegation memory d_) {
        d_.actions = actions;
        d_.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
    }

    function _doors(string memory shape, LoanId target) internal {
        uint256 root = vm.snapshotState();
        LoanInfo memory loan = _loanOf(target);
        _record(
            "LOAN-BATCH-01",
            string.concat(shape, ", repay in full"),
            _call(_repayData(_repayParams(target, loan.amount)))
        );
        vm.revertToState(root);
        _record(
            "LOAN-BATCH-01",
            string.concat(shape, ", repay half"),
            _call(_repayData(_repayParams(target, loan.amount / 2)))
        );
        vm.revertToState(root);
        _record("LOAN-BATCH-02", string.concat(shape, ", lendCollateral"), _call(_toggleData(target, false)));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _record("LOAN-BATCH-02", string.concat(shape, ", unlendCollateral 1 h later"), _call(_toggleData(target, true)));
        vm.revertToState(root);
        _call(_toggleData(target, false));
        _record(
            "LOAN-BATCH-01",
            string.concat(shape, ", lent, repay in full"),
            _call(_repayData(_repayParams(target, loan.amount)))
        );
        vm.revertToState(root);
        _record(
            "LOAN-BATCH-03", string.concat(shape, ", +20 ticks"), _call(_moveData(_moveParams(target, loan.tick + 20)))
        );
        vm.revertToState(root);
        _record(
            "LOAN-BATCH-03", string.concat(shape, ", -20 ticks"), _call(_moveData(_moveParams(target, loan.tick - 20)))
        );
        vm.revertToState(root);
        _record("LOAN-BATCH-04", string.concat(shape, ", to a new owner"), _call(_transferData(target, borrower2)));
        vm.revertToState(root);
    }

    function _batchRows(LoanId[] memory ids) internal {
        uint256 root = vm.snapshotState();
        uint256 n = ids.length;
        Action[] memory full = new Action[](n);
        Action[] memory half = new Action[](n);
        for (uint256 i; i < n; ++i) {
            uint128 amount = _loanOf(ids[i]).amount;
            full[i] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(_repayParams(ids[i], amount))
            });
            half[i] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(_repayParams(ids[i], amount / 2))
            });
        }
        _record(
            "LOAN-BATCH-05",
            "9-loan batch, executeFor: repay every loan in full",
            _call(_selfBatchData(_delegation(full)))
        );
        vm.revertToState(root);
        _record(
            "LOAN-BATCH-05",
            "9-loan batch, executeFor: repay half of every loan",
            _call(_selfBatchData(_delegation(half)))
        );
        vm.revertToState(root);
        Action[] memory lends = new Action[](1);
        lends[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS), data: abi.encode(ids) });
        _record(
            "LOAN-BATCH-05",
            "9-loan batch, executeFor: lend every collateral",
            _call(_selfBatchData(_delegation(lends)))
        );
        vm.revertToState(root);
        uint256 total;
        for (uint256 i; i < n; ++i) {
            total += _call(_repayData(_repayParams(ids[i], _loanOf(ids[i]).amount)));
        }
        _record("LOAN-BATCH-06", "9-loan batch, every loan in full, one tx each (sum)", total);
        vm.revertToState(root);
        total = 0;
        for (uint256 i; i < n; ++i) {
            total += _call(_repayData(_repayParams(ids[i], _loanOf(ids[i]).amount / 2)));
        }
        _record("LOAN-BATCH-06", "9-loan batch, half of every loan, one tx each (sum)", total);
        vm.revertToState(root);
        Action[] memory four = new Action[](4);
        for (uint256 i; i < 4; ++i) {
            four[i] = full[i];
        }
        _record(
            "LOAN-BATCH-06", "9-loan batch, 4 loans in full, one executeFor", _call(_selfBatchData(_delegation(four)))
        );
        vm.revertToState(root);
        total = 0;
        for (uint256 i; i < 4; ++i) {
            total += _call(_repayData(_repayParams(ids[i], _loanOf(ids[i]).amount)));
        }
        _record("LOAN-BATCH-06", "9-loan batch, 4 loans in full, one tx each (sum)", total);
        vm.revertToState(root);
    }

    function test_gas_loanBatch_doors_loans() public {
        _enterState(State.Loans);
        LoanId[] memory one = _open(1);
        LoanId[] memory nine = _open(9);
        _doors("one-loan batch", one[0]);
        _doors("loan 5 of a 9-loan batch", nine[4]);
        _batchRows(nine);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract LoanBatchGasBenchTest is LoanBatchGasBenchRows {
    function _repayData(RepayParams memory params) internal view override returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.repay, (params, _batchOf(params.loanId)));
    }

    function _toggleData(LoanId loanId, bool unlend) internal view override returns (bytes memory data_) {
        data_ = unlend
            ? abi.encodeCall(IUniPoolPairCore.unlendCollateral, (loanId, _batchOf(loanId)))
            : abi.encodeCall(IUniPoolPairCore.lendCollateral, (loanId, _batchOf(loanId)));
    }

    function _moveData(MoveLoanTickParams memory params) internal view override returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.moveLoanTick, (params, _batchOf(params.loanId)));
    }

    function _transferData(LoanId loanId, address to) internal view override returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.transferLoan, (loanId, to, _batchOf(loanId)));
    }

    function _selfBatchData(Delegation memory delegation) internal view override returns (bytes memory data_) {
        data_ = abi.encodeCall(
            IUniPoolPairCore.executeFor, (borrower, delegation, "", LoanBook.batchesFor(address(pair), delegation))
        );
    }

    function _loanOf(LoanId loanId) internal view override returns (LoanInfo memory loan_) {
        loan_ = pair.getLoan(_batchOf(loanId), loanId);
    }

    function _track(Vm.Log[] memory logs) internal override {
        LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
    }
}
