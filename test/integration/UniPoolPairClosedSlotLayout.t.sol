// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { Action, Delegation, ExecBucket, LoanId, OrderExit, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSlot as SlotLib } from "../../src/libraries/UniPoolPairSlot.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairClosedSlotFixture } from "./UniPoolPairClosedSlotFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract ClosedSlotFlashActor is IUniPoolFlashBorrower {
    UniPoolPairFillHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;
    uint256 public paidInside;

    constructor(UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_) {
        pair = pair_;
        token0 = token0_;
        token1 = token1_;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function flash(address token, uint256 amount, bytes calldata data) external {
        pair.flashLoan(token, amount, data);
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata data) external {
        (bool isToken0Out, uint128 amountIn, uint256[] memory ids) = abi.decode(data, (bool, uint128, uint256[]));
        (isToken0Out ? token1 : token0).mint(address(this), amountIn);
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
        for (uint256 i; i < ids.length; ++i) {
            uint256 before = token1.balanceOf(address(this));
            if (i % 2 == 0) pair.collectOrder(ids[i], address(0));
            else pair.cancelOrder(ids[i], 0, false, address(0));
            paidInside += token1.balanceOf(address(this)) - before;
        }
    }
}

contract UniPoolPairClosedSlotLayoutTest is UniPoolPairClosedSlotFixture {
    uint256[6] internal door;

    struct World {
        uint256[] paid;
        uint256[] owed;
        uint256 claims0;
        uint256 claims1;
        uint256 orderBalance0;
        uint256 orderBalance1;
    }

    function _closeBySwap(uint256[] memory ids, bool isToken0Out, uint128 amountIn, uint256 fills, string memory where)
        internal
        returns (Vm.Log[] memory logs_)
    {
        Slot memory s = _slotOf(ids[0]);
        ExecBucket memory pre = _raw(s);
        logs_ = _swapHinted(isToken0Out, amountIn);
        _assertCloseReported(_closingFill(logs_, s), s, pre, ids.length, where);
        _assertMembersShareThePot(ids, fills, where);
        for (uint256 i; i < ids.length; ++i) {
            _assertClosedValue(ids[i], where);
        }
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _closeByFillTick(uint256[] memory ids, uint128 amountIn, uint256 fills, string memory where) internal {
        Slot memory s = _slotOf(ids[0]);
        ExecBucket memory pre = _raw(s);
        Vm.Log[] memory logs = _fillTickLogged(s.isToken0, s.tick, amountIn);
        _assertCloseReported(_closingFill(logs, s), s, pre, ids.length, where);
        _assertMembersShareThePot(ids, fills, where);
    }

    function _members(bool isToken0, bool lent, int24 tick, uint256 n) internal returns (uint256[] memory ids_) {
        ids_ = new uint256[](n);
        address[3] memory who = [maker, alice, bob];
        uint128[3] memory size = [uint128(20_000e18 + 7), 7000e18 + 3, 3100e18 + 1];
        for (uint256 i; i < n; ++i) {
            ids_[i] = _place(who[i], isToken0, size[i], tick, lent);
        }
    }

    function _wallTick(bool isToken0, uint256 offset) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = isToken0 ? st - int24(int256(offset)) : st + 1 + int24(int256(offset));
    }

    function _through(bool isToken0) internal pure returns (uint128 amountIn_) {
        amountIn_ = isToken0 ? 1_000_000e18 : 1_500_000e18;
    }

    function _oneToThreeMembers(bool isToken0, bool lent) internal {
        _leaveGenesis();
        for (uint256 n = 1; n <= 3; ++n) {
            uint256[] memory ids = _members(isToken0, lent, _wallTick(isToken0, 0), n);
            if (isToken0 || !lent) _warp(600);
            _closeBySwap(ids, isToken0, _through(isToken0), 1, string.concat("members ", vm.toString(n)));
            _collectClosed(ids[0], "first claimant collects");
            if (n > 1) _cancelClosed(ids[1], "second claimant cancels");
            if (n > 2) _collectClosed(ids[2], "last claimant collects");
            _swapDir(!isToken0, _through(!isToken0));
        }
    }

    function test_closedSlot_oneToThreeMembers_lentToken0Grid() public {
        _oneToThreeMembers(true, true);
    }

    function test_closedSlot_oneToThreeMembers_deadToken0Grid() public {
        _oneToThreeMembers(true, false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_closedSlot_oneToThreeMembers_lentToken1Grid() public {
        _oneToThreeMembers(false, true);
    }

    function test_closedSlot_oneToThreeMembers_deadToken1Grid() public {
        _oneToThreeMembers(false, false);
    }

    function test_closedSlot_partialFillThenClose_bothLegs() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 0);
        uint256[] memory dead = _members(true, false, tick, 2);
        uint256 lent = _place(carol, true, 15_000e18 + 13, tick, true);
        _fillTickLogged(true, tick, 4000e18 + 9);
        vm.prank(maker);
        pair.collectOrder(dead[0], address(0));
        _checkAll("mid collect");
        _warp(900);
        _fillTickLogged(true, tick, 3000e18 + 11);
        ExecBucket memory preLent = _raw(_slotOf(lent));
        Vm.Log[] memory logs = _closeBySwap(dead, true, 250_000e18, 3, "dead after partials");
        _assertCloseReported(_closingFill(logs, _slotOf(lent)), _slotOf(lent), preLent, 1, "lent");
        _assertMembersShareThePot(_ids(lent), 3, "lent after partials");
        _collectClosed(dead[0], "partial dead first");
        _collectClosed(dead[1], "partial dead last");
        _cancelClosed(lent, "partial lent");
    }

    function _clampFill(int24 tick) internal {
        (, uint128 fullIn) = _views().quoteFillTick(true, tick, type(uint128).max);
        _fillTickLogged(true, tick, fullIn - fullIn / 1e9);
    }

    function test_closedSlot_rescaledThenClosed_viaFillTick() public {
        _leaveGenesis();
        int24 deadTick = _wallTick(true, 0);
        int24 lentTick = _wallTick(true, 1);
        uint256 a = _place(maker, true, 20_000e18 + 7, deadTick, false);
        uint256 b = _place(alice, true, 20_000e18 + 19, lentTick, true);
        _clampFill(deadTick);
        _clampFill(lentTick);
        assertGt(_views().getExecBucketDead(deadTick, true).scale, 0, "the dead slot rescaled");
        assertGt(_views().getExecBucket(lentTick, true).scale, 0, "the lent slot rescaled");
        _warp(600);
        uint256 c = _place(bob, true, 5000e18 + 3, deadTick, false);
        uint256 d = _place(carol, true, 5000e18 + 29, lentTick, true);
        _clampFill(deadTick);
        _warp(600);
        _closeByFillTick(_ids(a, c), 1_000_000e18, 3, "rescaled dead");
        _closeByFillTick(_ids(b, d), 1_000_000e18, 2, "rescaled lent");
        _assertClosedValue(a, "rescaled first joiner");
        _assertClosedValue(d, "rescaled lent joiner");
        _collectClosed(c, "rescaled late joiner");
        _cancelClosed(a, "rescaled first joiner");
        _collectClosed(b, "rescaled lent member");
        _cancelClosed(d, "rescaled lent joiner");
    }

    function test_closedSlot_reopenedAtTheSameVersionAfterTheLastExit_thenClosed() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 0);
        uint256 first = _place(maker, true, 20_000e18 + 7, tick, false);
        _fillTickLogged(true, tick, 3000e18 + 11);
        uint232 version = _slotOf(first).version;
        vm.prank(maker);
        pair.cancelOrder(first, 0, false, address(0));
        _checkAll("the last member left");
        uint256[] memory ids = _members(true, false, tick, 2);
        assertEq(_slotOf(ids[0]).version, version, "the slot reopened at its version");
        assertGt(_logical(_slotOf(ids[0])).yieldFillAcc, 0, "the reopened slot kept its accumulator");
        _warp(600);
        _closeBySwap(ids, true, 250_000e18, 1, "reopened after reset");
        _collectClosed(ids[1], "reset reopen second");
        _cancelClosed(ids[0], "reset reopen first");
    }

    function test_closedSlot_aDrainedCellSlotIsNotParked_andItsReopenedCohortCloses() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 1);
        _deposit(carol, tick, 30_000e18 + 17, 0);
        _deposit(dave, tick, 10_000e18 + 5, 0);
        _trackSlotTick(tick);
        uint256 departed = _place(maker, true, 5000e18 + 3, tick, false);
        _fillTickLogged(true, tick, 2000e18 + 1);
        vm.prank(maker);
        pair.cancelOrder(departed, 0, false, address(0));
        uint232 version = _current(true, false, tick);
        _fillTickLogged(true, tick, 400_000e18);
        assertEq(_current(true, false, tick), version, "the pot-only slot drained in place");
        Slot memory drained = Slot({ isToken0: true, isLent: false, tick: tick, version: version });
        ExecBucket memory raw = _raw(drained);
        assertEq(raw.outputOwed, 0, "a drained slot releases its pot");
        assertEq(raw.filledYieldValue & SlotLib.PARKED, 0, "a drained slot carries no tag");
        assertEq(_views().getExecBucketDead(tick, true).filledYieldValue, 0, "a drained slot releases its custody");
        assertGt(raw.yieldFillAcc, 0, "a drained slot keeps its accumulator for the reopen to overwrite");
        assertGt(raw.potNorm, 0, "a drained slot keeps its pot norm word for the reopen to overwrite");
        assertEq(_views().getExecBucketDead(tick, true).orderFixedNorm, 0, "a drained slot reads empty");
        _fillTickLogged(false, tick, 400_000e18);
        uint256[] memory ids = _members(true, false, tick, 2);
        assertEq(_slotOf(ids[0]).version, version, "the cohort reopened the drained slot");
        assertEq(_logical(_slotOf(ids[0])).yieldFillAcc, 0, "the reopen starts a fresh accumulator");
        _warp(600);
        _closeByFillTick(ids, 400_000e18, 1, "drained then reopened");
        _collectClosed(ids[0], "drained cohort first");
        _cancelClosed(ids[1], "drained cohort last");
        _close(carol, tick, WAD);
        _close(dave, tick, WAD);
        _checkAll("cells closed");
    }

    function test_closedSlot_aCellPotAndItsMembersClose() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 1);
        _deposit(carol, tick, 20_000e18 + 23, 0);
        _trackSlotTick(tick);
        uint256[] memory ids = _members(true, false, tick, 3);
        _warp(600);
        _closeBySwap(ids, true, 250_000e18, 1, "cell pot and members");
        assertGt(
            _views().getFlipCell(tick).idle1 + _views().getExecBucketDead(tick, false).potNorm, 0, "the pot flipped"
        );
        _collectClosed(ids[2], "cell member third");
        _collectClosed(ids[0], "cell member first");
        _cancelClosed(ids[1], "cell member second");
        _close(carol, tick, WAD);
        _checkAll("cell closed");
    }

    function test_closedSlot_aNonLentCloseReleasesTheCustodyItsMembersLeft() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 0);
        uint256 a = _place(maker, true, 20_000e18 + 7, tick, false);
        uint256 b = _place(alice, true, 7000e18 + 3, tick, false);
        uint256 c = _place(bob, true, 3100e18 + 1, tick, false);
        _fillTickLogged(true, tick, 1234e18 + 5);
        vm.prank(alice);
        pair.cancelOrder(b, 0, false, address(0));
        _fillTickLogged(true, tick, 777e18 + 11);
        ExecBucket memory live = _views().getExecBucketDead(tick, true);
        assertGt(
            live.filledYieldValue,
            ExecMath._bucketResting(live.orderFixedNorm, live.remainingFactor),
            "the exits left custody no member owns"
        );
        _closeByFillTick(_ids(a, c), 1_000_000e18, 2, "custody residue");
        assertEq(pair.ledger0().orderBalance, 0, "the close released the custody its members left");
        _collectClosed(a, "custody residue first");
        _cancelClosed(c, "custody residue last");
        assertEq(pair.ledger0().orderBalance, 0, "no escrow is left behind");
    }

    function test_closedSlot_everyExitDoorPaysTheLogicalOutput() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 0);
        door[0] = _place(dave, true, 20_000e18 + 7, tick, false);
        door[1] = _place(dave, true, 9000e18 + 1, tick, false);
        door[2] = _place(alice, true, 7000e18 + 3, tick, false);
        door[3] = _place(bob, true, 5000e18 + 11, tick, false);
        door[4] = _place(dave, true, 12_000e18 + 13, _wallTick(true, 1), true);
        door[5] = _place(dave, true, 4000e18 + 5, _wallTick(true, 40), false);
        _warp(600);
        _closeBySwap(_ids(door[0], door[1], door[2], door[3]), true, 250_000e18, 1, "doors");
        _assertParked(_slotOf(door[4]), "doors lent");
        _doorTransfer();
        _doorBatch();
        _doorSignedCollect();
        _doorSignedBatch();
        _cancelClosed(door[3], "the last dead claimant");
    }

    function _doorTransfer() internal {
        vm.prank(alice);
        pair.transferOrder(door[2], carol, "");
        _assertClosedValue(door[2], "transferred");
        _collectClosed(door[2], "the new owner collects");
    }

    function _doorBatch() internal {
        uint256 owed = _owed(door[0]);
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = _exitOf(uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), door[5]);
        exits[1] = _exitOf(uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER), door[0]);
        uint256 before = token1.balanceOf(dave);
        vm.prank(dave);
        pair.exitOrders(exits, address(0));
        assertEq(token1.balanceOf(dave) - before, owed, "exitOrders pays the closed member's output");
        _checkAll("exitOrders");
    }

    function _doorSignedCollect() internal {
        uint256 owed = _owed(door[1]);
        Action memory action =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER), data: abi.encode(door[1], address(0)) });
        (Delegation memory dg, bytes memory sig) = _signedAction(daveKey, action, 1);
        uint256 before = token1.balanceOf(dave);
        vm.prank(taker);
        pair.executeFor(dave, dg, sig);
        assertEq(token1.balanceOf(dave) - before, owed, "executeFor pays the closed member's output");
        _checkAll("executeFor collect");
    }

    function _doorSignedBatch() internal {
        uint256 owed = _owed(door[4]);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = _exitOf(uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), door[4]);
        Action memory action =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), data: abi.encode(exits, address(0)) });
        (Delegation memory dg, bytes memory sig) = _signedAction(daveKey, action, 2);
        uint256 before = token1.balanceOf(dave);
        vm.prank(taker);
        pair.executeFor(dave, dg, sig);
        assertEq(token1.balanceOf(dave) - before, owed, "a signed exit batch pays the closed lent output");
        _checkAll("executeFor exits");
    }

    function test_closedSlot_aLiquidationInThePreambleAndItsCommitLeaveTheClosedSlotsWhole() public {
        _leaveGenesis();
        (LoanId loanId,) = _openToken1Loan(dave, 10_000e18 + 37, 2);
        int24 tick = _wallTick(false, 0);
        uint256[] memory ids = _members(false, false, tick, 3);
        uint256 lent = _place(carol, true, 12_000e18 + 13, _wallTick(true, 1), true);
        _closeBySwap(_ids(lent), true, 250_000e18, 1, "the lent wall before the crash");
        _closeBySwap(ids, false, 1_500_000e18, 1, "before the crash");
        uint256[] memory owed = new uint256[](4);
        for (uint256 i; i < 3; ++i) {
            owed[i] = _owed(ids[i]);
        }
        owed[3] = _owed(lent);
        _crashToken0In(1_000_000e18);
        _warp(1 days);
        uint256 before0 = token0.balanceOf(maker);
        vm.prank(maker);
        pair.collectOrder(ids[0], address(0));
        assertEq(token0.balanceOf(maker) - before0, owed[0], "the preamble liquidation leaves the closed output whole");
        _checkAll("preamble liquidation");
        pair.liquidate(100);
        _checkAll("liquidation commit");
        assertFalse(_views().getIsLoanActive(loanId), "the loan was liquidated");
        assertEq(_owed(ids[1]), owed[1], "the liquidation commit moves no closed output");
        _assertParked(_slotOf(ids[1]), "after the liquidation");
        _collectClosed(ids[1], "after the liquidation second");
        _cancelClosed(ids[2], "after the liquidation third");
        assertEq(_owed(lent), owed[3], "the closed lent output survives the liquidation");
        _assertParked(_slotOf(lent), "the lent wall after the liquidation");
        _collectClosed(lent, "after the liquidation lent");
    }

    function test_closedSlot_aFlashLoanSwapsClosesAndExitsClosedOrders() public {
        _leaveGenesis();
        ClosedSlotFlashActor actor = new ClosedSlotFlashActor(pair, token0, token1);
        int24 tick = _wallTick(true, 0);
        uint256[] memory ids = _members(true, false, tick, 3);
        _warp(600);
        _closeBySwap(ids, true, 250_000e18, 1, "before the flash");
        uint256 lent = _place(carol, true, 12_000e18 + 13, _wallTick(true, 2), true);
        uint256 expected = _owed(ids[0]) + _owed(ids[1]);
        uint256[] memory given = new uint256[](2);
        for (uint256 i; i < 2; ++i) {
            address who = _views().getOrder(ids[i]).owner;
            vm.prank(who);
            pair.transferOrder(ids[i], address(actor), "");
            given[i] = ids[i];
        }
        actor.flash(address(token1), token1.balanceOf(address(pair)) / 2, abi.encode(true, uint128(250_000e18), given));
        assertEq(actor.paidInside(), expected, "the flash's exits pay the closed outputs");
        assertTrue(_isClosed(_slotOf(lent)), "the flash's swap closed the lent wall");
        _checkAll("after the flash");
        _assertParked(_slotOf(lent), "closed inside the flash");
        _assertClosedValue(lent, "closed inside the flash");
        _collectClosed(ids[2], "after the flash dead");
        _collectClosed(lent, "after the flash lent");
    }

    function _closeAndOracle(Slot[] memory slots, uint256[] memory members, bool isToken0Out, uint128 amountIn)
        internal
        returns (ExecBucket[] memory main_)
    {
        ExecBucket[] memory pre = new ExecBucket[](slots.length);
        for (uint256 i; i < slots.length; ++i) {
            pre[i] = _raw(slots[i]);
        }
        Vm.Log[] memory logs = _swapHinted(isToken0Out, amountIn);
        main_ = new ExecBucket[](slots.length);
        for (uint256 i; i < slots.length; ++i) {
            Close memory c = _closingFill(logs, slots[i]);
            _assertCloseReported(c, slots[i], pre[i], members[i], "close");
            main_[i] = _mainClose(pre[i], c, slots[i].isLent);
        }
    }

    function _settleAll(uint256[] memory ids, string memory where) internal returns (World memory w_) {
        w_.paid = new uint256[](ids.length);
        w_.owed = new uint256[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            w_.owed[i] = _owed(ids[i]);
            w_.paid[i] = i % 2 == 0
                ? _collectClosed(ids[i], string.concat(where, " collect ", vm.toString(i)))
                : _cancelClosed(ids[i], string.concat(where, " cancel ", vm.toString(i)));
            assertEq(w_.paid[i], w_.owed[i], string.concat(where, ": the maker is paid what it is owed"));
        }
        w_.claims0 = pair.ledger0().fillClaimsOwed;
        w_.claims1 = pair.ledger1().fillClaimsOwed;
        w_.orderBalance0 = pair.ledger0().orderBalance;
        w_.orderBalance1 = pair.ledger1().orderBalance;
        _checkAll(where);
    }

    function _assertSameWorld(World memory parked, World memory main) internal pure {
        for (uint256 i; i < parked.paid.length; ++i) {
            assertEq(main.paid[i], parked.paid[i], "a maker of a slot closed under main's layout is paid to the wei");
            assertEq(main.owed[i], parked.owed[i], "getOrderValue reads main's layout as the parked one");
        }
        assertEq(main.claims0, parked.claims0, "the token0 reservations end equal");
        assertEq(main.claims1, parked.claims1, "the token1 reservations end equal");
        assertEq(main.orderBalance0, parked.orderBalance0, "the token0 escrow ends equal");
        assertEq(main.orderBalance1, parked.orderBalance1, "the token1 escrow ends equal");
    }

    function _toMainLayout(Slot[] memory slots, ExecBucket[] memory main) internal {
        for (uint256 i; i < slots.length; ++i) {
            ExecBucket memory parkedView = _logical(slots[i]);
            _writeMainLayout(slots[i], main[i]);
            ExecBucket memory mainView = _logical(slots[i]);
            assertEq(mainView.outputOwed, parkedView.outputOwed, "main's layout reads the parked pot");
            assertEq(mainView.yieldFillAcc, parkedView.yieldFillAcc, "main's layout reads the parked accumulator");
            assertEq(mainView.filledYieldValue, 0, "main's layout reads no custody");
        }
    }

    function test_closedSlot_upgradeInPlace_slotsClosedUnderMainsLayoutPayEveryMakerExactly() public {
        _leaveGenesis();
        int24 tickA = _wallTick(true, 0);
        int24 tickB = _wallTick(true, 1);
        _deposit(carol, tickB, 20_000e18 + 23, 0);
        _trackSlotTick(tickB);
        uint256[] memory ids = new uint256[](6);
        ids[0] = _place(maker, true, 12_345e18 + 7, tickA, false);
        ids[1] = _place(alice, true, 6789e18 + 3, tickA, false);
        ids[2] = _place(bob, true, 9876e18 + 1, tickA, true);
        ids[3] = _place(carol, true, 4321e18 + 9, tickA, true);
        ids[4] = _place(dave, true, 5555e18 + 5, tickB, false);
        ids[5] = _place(maker, true, 3333e18 + 1, tickB, false);
        _fillTickLogged(true, tickA, 1234e18 + 5);
        vm.prank(maker);
        pair.collectOrder(ids[0], address(0));
        _warp(600);
        Slot[] memory slots = new Slot[](3);
        (slots[0], slots[1], slots[2]) = (_slotOf(ids[0]), _slotOf(ids[2]), _slotOf(ids[4]));
        uint256[] memory members = new uint256[](3);
        (members[0], members[1], members[2]) = (2, 2, 2);
        ExecBucket[] memory main = _closeAndOracle(slots, members, true, 250_000e18);
        _assertMembersShareThePot(_ids(ids[0], ids[1]), 2, "dead");
        _assertMembersShareThePot(_ids(ids[2], ids[3]), 2, "lent");
        _assertMembersShareThePot(_ids(ids[4], ids[5]), 1, "beside a cell pot");

        uint256 snapshot = vm.snapshotState();
        World memory parked = _settleAll(ids, "parked");
        vm.revertToState(snapshot);
        _toMainLayout(slots, main);
        World memory mainWorld = _settleAll(ids, "main layout");
        _assertSameWorld(parked, mainWorld);
        _close(carol, tickB, WAD);
        _checkAll("cell closed");
    }

    function test_closedSlot_upgradeInPlace_aTickClosedUnderMainReopensAndClosesUnderTheTag() public {
        _leaveGenesis();
        int24 tick = _wallTick(true, 0);
        uint256[] memory ids = new uint256[](5);
        ids[0] = _place(maker, true, 11_111e18 + 3, tick, false);
        ids[1] = _place(alice, true, 7777e18 + 13, tick, true);
        ids[2] = _place(bob, true, 2222e18 + 1, tick, false);
        _fillTickLogged(true, tick, 999e18 + 7);
        _warp(600);
        Slot[] memory slots = new Slot[](2);
        (slots[0], slots[1]) = (_slotOf(ids[0]), _slotOf(ids[1]));
        uint256[] memory members = new uint256[](2);
        (members[0], members[1]) = (2, 1);
        ExecBucket[] memory main = _closeAndOracle(slots, members, true, 250_000e18);
        _assertMembersShareThePot(_ids(ids[0], ids[2]), 2, "dead");
        _assertMembersShareThePot(_ids(ids[1]), 2, "lent");

        uint256 snapshot = vm.snapshotState();
        World memory parked;
        for (uint256 pass; pass < 2; ++pass) {
            if (pass == 1) {
                vm.revertToState(snapshot);
                _toMainLayout(slots, main);
            }
            _swapDir(false, 1_500_000e18);
            ids[3] = _place(carol, true, 6543e18 + 21, tick, false);
            ids[4] = _place(dave, true, 3456e18 + 17, tick, true);
            assertGt(_slotOf(ids[3]).version, slots[0].version, "the reopened cohort joins the next version");
            _warp(600);
            Slot[] memory next = new Slot[](2);
            (next[0], next[1]) = (_slotOf(ids[3]), _slotOf(ids[4]));
            uint256[] memory nextMembers = new uint256[](2);
            (nextMembers[0], nextMembers[1]) = (1, 1);
            _closeAndOracle(next, nextMembers, true, 1_000_000e18);
            World memory w = _settleAll(ids, pass == 0 ? "parked" : "main then parked");
            if (pass == 0) parked = w;
            else _assertSameWorld(parked, w);
        }
    }
}
