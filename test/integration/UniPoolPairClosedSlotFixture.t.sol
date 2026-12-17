// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    Delegation,
    ExecBucket,
    FillTickParams,
    LoanId,
    Order,
    OrderExit,
    OrderFilledData,
    OrderValue,
    RepayParams,
    SwapParams,
    TickId,
    TokenStorage
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSlot as SlotLib } from "../../src/libraries/UniPoolPairSlot.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract UniPoolPairClosedSlotFixture is UniPoolPairLiquidityPositionFixture {
    struct Slot {
        bool isToken0;
        bool isLent;
        int24 tick;
        uint232 version;
    }

    address internal dave;
    uint256 internal daveKey;
    int24[] internal slotTicks;
    mapping(uint256 => ExecBucket) internal mainSlots;
    uint256 internal mainSlotCount;
    TokenStorage internal mainInput;
    TokenStorage internal mainOutput;

    function setUp() public virtual override {
        super.setUp();
        (dave, daveKey) = makeAddrAndKey("dave");
        holders.push(dave);
        address[6] memory who = [maker, alice, bob, carol, dave, taker];
        for (uint256 i; i < who.length; ++i) {
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _leaveGenesis() internal {
        (LoanId loanId,) = _openToken1Loan(borrower, 5000e18, 200);
        _swapDir(true, 30_000e18);
        _swapDir(false, 70_000e18);
        _warp(1 days);
        _swapDir(true, 5000e18);
        _warp(90);
        pair.updateState();
        assertGt(pair.ledger1().interestMultiplier, RAY, "the token1 debt accrued interest");
        assertGt(pair.ledger1().supplyIndex, RAY, "the token1 supply index grew");
        uint128 amount = _views().getLoan(loanId).amount;
        token1.mint(borrower, 2 * amount);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertEq(pair.ledger1().totalBorrowed, 0, "the genesis loan is repaid: no debt shares the lent escrow");
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + secs / 12 + 1);
    }

    function _place(address who, bool inputIsToken0, uint128 size, int24 tick, bool lent)
        internal
        returns (uint256 id_)
    {
        (inputIsToken0 ? token0 : token1).mint(who, size);
        vm.prank(who);
        (id_,) = pair.placeOrderTracked(inputIsToken0, tick, size, lent, address(0));
        _trackSlotTick(tick);
    }

    function _trackSlotTick(int24 tick) internal {
        for (uint256 i; i < slotTicks.length; ++i) {
            if (slotTicks[i] == tick) return;
        }
        slotTicks.push(tick);
    }

    function _slotOf(uint256 id) internal view returns (Slot memory s_) {
        Order memory o = _views().getOrder(id);
        s_ = Slot({ isToken0: o.inputIsToken0, isLent: o.isLent, tick: o.tick, version: o.bucketVersion });
    }

    function _current(bool isToken0, bool isLent, int24 tick) internal view returns (uint232 version_) {
        version_ =
            isLent ? _views().getExecTickVersion(tick, isToken0) : _views().getExecTickVersionDead(tick, isToken0);
    }

    function _logical(Slot memory s) internal view returns (ExecBucket memory b_) {
        if (s.isToken0) {
            b_ = s.isLent
                ? pair.getExecBucket0AtVersion(s.tick, s.version)
                : pair.getExecBucketDead0AtVersion(s.tick, s.version);
        } else {
            b_ = s.isLent
                ? pair.getExecBucket1AtVersion(s.tick, s.version)
                : pair.getExecBucketDead1AtVersion(s.tick, s.version);
        }
    }

    function _raw(Slot memory s) internal view returns (ExecBucket memory b_) {
        b_ = pair.rawExecBucketAtVersion(s.isToken0, s.isLent, s.tick, s.version);
    }

    function _isClosed(Slot memory s) internal view returns (bool closed_) {
        closed_ = s.version < _current(s.isToken0, s.isLent, s.tick);
    }

    function _assertParked(Slot memory s, string memory where) internal view {
        ExecBucket memory raw = _raw(s);
        ExecBucket memory lv = _logical(s);
        assertTrue(_isClosed(s), string.concat("the slot is closed @", where));
        assertEq(raw.outputOwed, 0, string.concat("a closed slot keeps no live pot @", where));
        assertEq(raw.yieldFillAcc, 0, string.concat("a closed slot keeps no live accumulator @", where));
        assertEq(
            raw.filledYieldValue,
            lv.outputOwed | SlotLib.PARKED,
            string.concat("the pot is parked under the tag of the custody word @", where)
        );
        assertEq(
            s.isLent ? raw.orderNormShares : raw.orderFixedNorm,
            lv.yieldFillAcc,
            string.concat("the accumulator is parked in the norm word @", where)
        );
        assertEq(lv.filledYieldValue, 0, string.concat("a closed slot mirrors no custody @", where));
        assertEq(
            s.isLent ? lv.orderNormShares : lv.orderFixedNorm, 0, string.concat("a closed slot rests nothing @", where)
        );
        assertEq(lv.restingShares, 0, string.concat("a closed slot holds no share @", where));
    }

    function _sumPots(bool gridIsToken0) internal view returns (uint256 sum_) {
        for (uint256 i; i < slotTicks.length; ++i) {
            int24 tick = slotTicks[i];
            for (uint256 l; l < 2; ++l) {
                bool isLent = l == 1;
                uint232 cur = _current(gridIsToken0, isLent, tick);
                for (uint232 v; v <= cur; ++v) {
                    sum_ += _logical(Slot({ isToken0: gridIsToken0, isLent: isLent, tick: tick, version: v }))
                    .outputOwed;
                }
            }
        }
    }

    function _assertPotsBackTheClaims(string memory where) internal view {
        assertEq(pair.ledger1().fillClaimsOwed, _sumPots(true), string.concat("token1 claims != the pots @", where));
        assertEq(pair.ledger0().fillClaimsOwed, _sumPots(false), string.concat("token0 claims != the pots @", where));
    }

    function _checkAll(string memory where) internal {
        _ok(where);
        _assertPotsBackTheClaims(where);
    }

    function _owed(uint256 id) internal view returns (uint256 owed_) {
        OrderValue memory v = _views().getOrderValue(id);
        owed_ = v.fixedOutput + v.yieldOutput;
    }

    function _outputBalance(Slot memory s, address who) internal view returns (uint256 bal_) {
        bal_ = (s.isToken0 ? token1 : token0).balanceOf(who);
    }

    function _swapHinted(bool isToken0Out, uint128 amountIn) internal returns (Vm.Log[] memory logs_) {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        uint16 k = _views().quoteSwapPlan(isToken0Out, amountIn);
        vm.recordLogs();
        vm.prank(taker);
        pair.swapWithHint(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }), k
        );
        logs_ = vm.getRecordedLogs();
        _checkAll("hinted swap");
    }

    function _fillTickLogged(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (Vm.Log[] memory logs_) {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.recordLogs();
        vm.prank(taker);
        pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        logs_ = vm.getRecordedLogs();
        _checkAll("fillTick");
    }

    struct Close {
        bool found;
        uint256 flipped;
        OrderFilledData fill;
    }

    function _kept(Close memory c, ExecBucket memory pre) internal pure returns (uint256 kept_) {
        kept_ = c.flipped == 0 ? c.fill.makerOutput + c.fill.makerFee : c.fill.outputOwedAfter - pre.outputOwed;
    }

    function _mainClose(ExecBucket memory pre, Close memory c, bool isLent) internal returns (ExecBucket memory main_) {
        uint256 k = mainSlotCount++;
        mainSlots[k] = pre;
        SlotLib._bookFill(mainSlots[k], _kept(c, pre), isLent ? pre.filledYieldValue : c.fill.filledInput, isLent);
        if (!isLent) SlotLib._releaseResidue(mainInput, mainOutput, mainSlots[k], false);
        main_ = mainSlots[k];
    }

    function _slotBase(Slot memory s) internal returns (uint256 base_) {
        vm.record();
        pair.rawExecBucketAtVersion(s.isToken0, s.isLent, s.tick, s.version);
        (bytes32[] memory reads,) = vm.accesses(address(pair));
        for (uint256 i; i < reads.length; ++i) {
            uint256 b = uint256(reads[i]);
            uint256 found;
            for (uint256 k; k < 9; ++k) {
                for (uint256 j; j < reads.length; ++j) {
                    if (uint256(reads[j]) == b + k) {
                        ++found;
                        break;
                    }
                }
            }
            if (found == 9) return b;
        }
        revert("slot base not found");
    }

    function _writeMainLayout(Slot memory s, ExecBucket memory main) internal {
        uint256 base = _slotBase(s);
        vm.store(address(pair), bytes32(base), bytes32(main.orderNormShares));
        vm.store(address(pair), bytes32(base + 2), bytes32(main.outputOwed));
        vm.store(address(pair), bytes32(base + 3), bytes32(main.filledYieldValue));
        vm.store(address(pair), bytes32(base + 4), bytes32(main.orderFixedNorm));
        vm.store(address(pair), bytes32(base + 8), bytes32(main.yieldFillAcc));
        ExecBucket memory raw = _raw(s);
        assertEq(raw.outputOwed, main.outputOwed, "the main layout's pot is in the live word");
        assertEq(raw.yieldFillAcc, main.yieldFillAcc, "the main layout's accumulator is in the live word");
        assertEq(raw.filledYieldValue & SlotLib.PARKED, 0, "the main layout carries no tag");
    }

    function _livePot(Slot memory s) internal view returns (uint256 pot_) {
        pot_ = _logical(s).outputOwed;
    }

    function _claims(Slot memory s) internal view returns (uint256 claims_) {
        claims_ = s.isToken0 ? pair.ledger1().fillClaimsOwed : pair.ledger0().fillClaimsOwed;
    }

    function _closingFill(Vm.Log[] memory logs, Slot memory s) internal view returns (Close memory c_) {
        TickId id = Ticks._calcTickId(s.tick, s.version);
        uint256 flipped;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                (flipped,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                continue;
            }
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (
                d.inputIsToken0 == s.isToken0 && d.isLent == s.isLent
                    && TickId.unwrap(TickId.wrap(uint256(logs[i].topics[1]))) == TickId.unwrap(id)
            ) {
                (c_.found, c_.flipped, c_.fill) = (true, flipped, d);
                return c_;
            }
            flipped = 0;
        }
    }

    function _assertCloseMatchesMain(Close memory c, Slot memory s, ExecBucket memory pre, string memory where)
        internal
    {
        ExecBucket memory lv = _logical(s);
        ExecBucket memory main = _mainClose(pre, c, s.isLent);
        assertEq(lv.outputOwed, main.outputOwed, string.concat("the parked pot is the pot main books @", where));
        assertEq(lv.yieldFillAcc, main.yieldFillAcc, string.concat("the parked acc is the acc main books @", where));
        assertEq(main.filledYieldValue, 0, string.concat("main's close leaves no custody @", where));
    }

    function _assertCloseEvent(Close memory c, Slot memory s, string memory where) internal view {
        ExecBucket memory lv = _logical(s);
        assertTrue(c.found, string.concat("the slot filled @", where));
        assertTrue(c.fill.massClosed, string.concat("the slot closed @", where));
        assertEq(c.fill.outputOwedAfter, lv.outputOwed, string.concat("the close reports the parked pot @", where));
        assertEq(c.fill.yieldFillAccAfter, lv.yieldFillAcc, string.concat("the close reports the parked acc @", where));
        assertEq(c.fill.filledYieldValueAfter, 0, string.concat("the close reports no custody @", where));
        assertEq(c.fill.restingSharesAfter, 0, string.concat("the close reports no share @", where));
        assertEq(c.fill.remainingFactorAfter, 0, string.concat("the close reports no factor @", where));
    }

    function _assertCloseReported(
        Close memory c,
        Slot memory s,
        ExecBucket memory pre,
        uint256 members,
        string memory where
    ) internal {
        _assertCloseMatchesMain(c, s, pre, where);
        _assertCloseEvent(c, s, where);
        uint256 pot = _logical(s).outputOwed;
        if (members != 0) {
            assertEq(
                pot,
                pre.outputOwed + _kept(c, pre),
                string.concat("the parked pot is the live pot plus the closing fill's kept proceeds @", where)
            );
            _assertParked(s, where);
        } else {
            assertEq(pot, 0, string.concat("a memberless close releases its pot @", where));
            assertEq(_raw(s).filledYieldValue, 0, string.concat("a memberless close parks nothing @", where));
        }
    }

    function _assertMembersShareThePot(uint256[] memory ids, uint256 fills, string memory where) internal view {
        Slot memory s = _slotOf(ids[0]);
        uint256 sum;
        for (uint256 i; i < ids.length; ++i) {
            sum += _owed(ids[i]);
        }
        uint256 pot = _logical(s).outputOwed;
        assertLe(sum, pot, string.concat("the members are owed more than the pot @", where));
        assertLe(
            pot - sum, ids.length * (fills + 2) * 4 + 4, string.concat("the members miss part of the pot @", where)
        );
    }

    function _settleEvent(Vm.Log[] memory logs) internal view returns (bool found_, ClosedSlotSettledData memory d_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.ClosedSlotSettled.selector) continue;
            (,, d_.count, d_.outputOwed, d_.filledYieldValue) =
                abi.decode(logs[i].data, (bool, bool, uint256, uint256, uint256));
            found_ = true;
        }
    }

    struct ClosedSlotSettledData {
        uint256 count;
        uint256 outputOwed;
        uint256 filledYieldValue;
    }

    struct Settle {
        Slot slot;
        address who;
        uint256 owed;
        uint256 potBefore;
        uint256 claimsBefore;
        uint256 balBefore;
    }

    function _beforeSettle(uint256 id) internal view returns (Settle memory x_) {
        x_.slot = _slotOf(id);
        x_.who = _views().getOrder(id).owner;
        x_.owed = _owed(id);
        x_.potBefore = _logical(x_.slot).outputOwed;
        x_.claimsBefore = _claims(x_.slot);
        x_.balBefore = _outputBalance(x_.slot, x_.who);
    }

    function _assertSettled(Settle memory x, Vm.Log[] memory logs, string memory where) internal view {
        ExecBucket memory lv = _logical(x.slot);
        uint256 paid = _outputBalance(x.slot, x.who) - x.balBefore;
        assertEq(paid, x.owed, string.concat("the exit pays what getOrderValue reported @", where));
        (bool found, ClosedSlotSettledData memory d) = _settleEvent(logs);
        assertTrue(found, string.concat("the settle reports the closed slot @", where));
        assertEq(d.count, lv.count, string.concat("the settle reports the claimants left @", where));
        assertEq(d.outputOwed, lv.outputOwed, string.concat("the settle reports the pot left @", where));
        assertEq(d.filledYieldValue, 0, string.concat("the settle reports no custody @", where));
        uint256 residue = lv.count == 0 ? x.potBefore - paid : 0;
        assertEq(lv.outputOwed, x.potBefore - paid - residue, string.concat("the pot drops by the payout @", where));
        assertEq(
            _claims(x.slot), x.claimsBefore - paid - residue, string.concat("the claims drop with the pot @", where)
        );
        if (lv.count == 0) {
            assertEq(
                _raw(x.slot).filledYieldValue, 0, string.concat("the last claimant releases the pot word @", where)
            );
        }
    }

    function _collectClosed(uint256 id, string memory where) internal returns (uint256 paid_) {
        Settle memory x = _beforeSettle(id);
        vm.recordLogs();
        vm.prank(x.who);
        (paid_,) = pair.collectOrder(id, address(0));
        _assertSettled(x, vm.getRecordedLogs(), where);
        assertEq(_views().getOrder(id).owner, address(0), string.concat("the closed order is pruned @", where));
        _checkAll(where);
    }

    function _cancelClosed(uint256 id, string memory where) internal returns (uint256 paid_) {
        Settle memory x = _beforeSettle(id);
        vm.prank(x.who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderFilled.selector);
        pair.cancelOrder(id, 1, false, address(0));
        vm.recordLogs();
        vm.prank(x.who);
        uint256 cancelled = pair.cancelOrder(id, 0, false, address(0));
        _assertSettled(x, vm.getRecordedLogs(), where);
        assertEq(cancelled, 0, string.concat("a closed order has nothing resting @", where));
        paid_ = _outputBalance(x.slot, x.who) - x.balBefore;
        assertEq(_views().getOrder(id).owner, address(0), string.concat("the closed order is pruned @", where));
        _checkAll(where);
    }

    function _assertClosedValue(uint256 id, string memory where) internal view {
        OrderValue memory v = _views().getOrderValue(id);
        assertTrue(v.closed, string.concat("getOrderValue sees the closed slot @", where));
        assertEq(v.principal + v.shares + v.value, 0, string.concat("nothing rests on a closed slot @", where));
        Order memory o = _views().getOrder(id);
        if (o.isLent) assertEq(v.fixedOutput, 0, string.concat("a lent order has no fixed leg @", where));
        else assertEq(v.yieldOutput, 0, string.concat("a dead order has no yield leg @", where));
        assertEq(
            v.fixedOutput + v.yieldOutput,
            _min(pair.memberOutput(id), _logical(_slotOf(id)).outputOwed),
            string.concat("getOrderValue is the member's output under the parked pot @", where)
        );
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _signedAction(uint256 key, Action memory action, uint256 nonce)
        internal
        view
        returns (Delegation memory d_, bytes memory sig_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = action;
        d_ = Delegation({
            actions: actions,
            executor: address(0),
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _views().hashDelegation(vm.addr(key), d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _exitOf(uint8 kind, uint256 id) internal pure returns (OrderExit memory e_) {
        e_ = OrderExit({ kind: kind, orderId: id, amount: 0, requireCash: false, tick: 0 });
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory ids_) {
        ids_ = new uint256[](1);
        ids_[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory ids_) {
        ids_ = new uint256[](2);
        (ids_[0], ids_[1]) = (a, b);
    }

    function _ids(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory ids_) {
        ids_ = new uint256[](3);
        (ids_[0], ids_[1], ids_[2]) = (a, b, c);
    }

    function _ids(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (uint256[] memory ids_) {
        ids_ = new uint256[](4);
        (ids_[0], ids_[1], ids_[2], ids_[3]) = (a, b, c, d);
    }
}
