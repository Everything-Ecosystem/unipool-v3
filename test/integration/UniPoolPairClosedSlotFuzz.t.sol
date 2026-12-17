// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { ExecBucket, OrderExit } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairClosedSlotFixture } from "./UniPoolPairClosedSlotFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairClosedSlotFuzzTest is UniPoolPairClosedSlotFixture {
    struct Case {
        bool isToken0;
        uint256 members;
        uint256 lentMask;
        uint256 partials;
        bool midCollect;
        bool cell;
        bool rescale;
        bool bySwap;
        uint256 exitMask;
    }

    struct Leg {
        uint256[] members;
        bool live;
        ExecBucket pre;
    }

    function setUp() public override {
        super.setUp();
        _leaveGenesis();
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _case(uint256 seed) internal pure returns (Case memory c_) {
        c_.isToken0 = seed & 1 == 0;
        c_.members = 1 + (seed >> 1) % 3;
        c_.lentMask = (seed >> 3) & 7;
        c_.partials = (seed >> 6) % 3;
        c_.midCollect = (seed >> 8) & 1 == 1;
        c_.cell = (seed >> 9) & 1 == 1;
        c_.rescale = (seed >> 10) & 1 == 1;
        c_.bySwap = (seed >> 11) & 1 == 1;
        c_.exitMask = seed >> 12;
        if (c_.rescale) c_.lentMask = (seed >> 20) & 1 == 1 ? 7 : 0;
    }

    function _book(Case memory c, int24 tick, uint256 sizeSeed) internal returns (uint256[] memory ids_) {
        address[3] memory who = [maker, alice, bob];
        ids_ = new uint256[](c.members);
        for (uint256 i; i < c.members; ++i) {
            uint128 size = uint128(bound(uint256(keccak256(abi.encode(sizeSeed, i))), 3000e18 + 1, 25_000e18 + 7));
            ids_[i] = _place(who[i], c.isToken0, size, tick, (c.lentMask >> i) & 1 == 1);
        }
    }

    function _join(uint256[] memory ids, uint256 id) internal pure returns (uint256[] memory out_) {
        out_ = new uint256[](ids.length + 1);
        for (uint256 i; i < ids.length; ++i) {
            out_[i] = ids[i];
        }
        out_[ids.length] = id;
    }

    function _same(uint256[] memory ids, bool isLent) internal view returns (uint256[] memory out_) {
        uint256 n;
        for (uint256 i; i < ids.length; ++i) {
            if (_slotOf(ids[i]).isLent == isLent) ++n;
        }
        out_ = new uint256[](n);
        n = 0;
        for (uint256 i; i < ids.length; ++i) {
            if (_slotOf(ids[i]).isLent == isLent) out_[n++] = ids[i];
        }
    }

    function _exit(uint256 id, uint256 mode, string memory where) internal {
        if (mode == 0) {
            _collectClosed(id, where);
        } else if (mode == 1) {
            _cancelClosed(id, where);
        } else if (mode == 2) {
            address who = _views().getOrder(id).owner;
            vm.prank(who);
            pair.transferOrder(id, dave, "");
            _assertClosedValue(id, string.concat(where, " transferred"));
            _collectClosed(id, where);
        } else {
            address who = _views().getOrder(id).owner;
            uint256 owed = _owed(id);
            Slot memory slot = _slotOf(id);
            uint256 before = _outputBalance(slot, who);
            OrderExit[] memory exits = new OrderExit[](1);
            exits[0] = OrderExit({
                kind: uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER),
                orderId: id,
                amount: 0,
                requireCash: false,
                tick: 0
            });
            vm.prank(who);
            pair.exitOrders(exits, address(0));
            assertEq(_outputBalance(slot, who) - before, owed, string.concat("exitOrders pays the output @", where));
            _checkAll(where);
        }
    }

    function _leg(uint256[] memory ids, bool isLent) internal view returns (Leg memory l_) {
        l_.members = _same(ids, isLent);
        if (l_.members.length == 0) return l_;
        Slot memory s = _slotOf(l_.members[0]);
        (l_.live, l_.pre) = (!_isClosed(s), _raw(s));
    }

    function _assertClosedBy(Vm.Log[] memory logs, Leg memory l, uint256 fills, string memory where) internal {
        if (!l.live) return;
        Slot memory s = _slotOf(l.members[0]);
        if (!_isClosed(s)) return;
        _assertCloseReported(_closingFill(logs, s), s, l.pre, l.members.length, string.concat(where, " slot"));
        _assertMembersShareThePot(l.members, fills, string.concat(where, " members"));
    }

    function _fillAndAssertCloses(
        Case memory c,
        int24 tick,
        uint256[] memory ids,
        uint128 amountIn,
        bool bySwap,
        uint256 fills
    ) internal {
        Leg memory dead = _leg(ids, false);
        Leg memory lent = _leg(ids, true);
        if (!dead.live && !lent.live) return;
        Vm.Log[] memory logs = bySwap ? _swapHinted(c.isToken0, amountIn) : _fillTickLogged(c.isToken0, tick, amountIn);
        _assertClosedBy(logs, dead, fills, "dead");
        _assertClosedBy(logs, lent, fills, "lent");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_closedSlot_everyStatePaysItsLogicalOutput(uint256 seed, uint256 sizeSeed, uint128 partialIn)
        public
    {
        Case memory c = _case(seed);
        int24 st = _spotTick();
        int24 tick = c.isToken0 ? st - 1 : st + 2;
        if (c.cell) _deposit(carol, tick, c.isToken0 ? 20_000e18 + 23 : 0, c.isToken0 ? 0 : 20_000e18 + 23);
        uint256[] memory ids = _book(c, tick, sizeSeed);
        for (uint256 r; r < c.partials; ++r) {
            uint128 amountIn = uint128(bound(uint256(keccak256(abi.encode(partialIn, r))), 1e18, 1000e18));
            if (c.rescale && r == 0) {
                (, uint128 fullIn) = _views().quoteFillTick(c.isToken0, tick, type(uint128).max);
                amountIn = fullIn - fullIn / 1e9;
            }
            _fillAndAssertCloses(c, tick, ids, amountIn, false, r + 1);
            if (c.rescale && r == 0) ids = _join(ids, _place(carol, c.isToken0, 4000e18 + 3, tick, c.lentMask != 0));
            if (c.midCollect && !_isClosed(_slotOf(ids[0])) && _owed(ids[0]) != 0) {
                address who = _views().getOrder(ids[0]).owner;
                vm.prank(who);
                pair.collectOrder(ids[0], address(0));
                _checkAll("mid collect");
            }
            if (c.isToken0 || c.lentMask == 0) _warp(300);
        }
        uint128 closingIn = c.bySwap && !c.isToken0 ? 1_500_000e18 : 1_000_000e18;
        _fillAndAssertCloses(c, tick, ids, closingIn, c.bySwap, c.partials + 1);
        for (uint256 i; i < ids.length; ++i) {
            _assertClosedValue(ids[i], "closed");
        }
        for (uint256 i; i < ids.length; ++i) {
            _exit(ids[i], (c.exitMask >> (2 * i)) & 3, string.concat("exit ", vm.toString(i)));
        }
        if (c.cell) _close(carol, tick, WAD);
        _checkAll("end");
    }

    function test_closedSlot_aPartialFillClosesTheDeadSlotBeforeTheClosingSwap() public {
        testFuzz_closedSlot_everyStatePaysItsLogicalOutput(
            14_576_488_285_239_602_159_804_965_984_844_756_755_736_765_197_488_180_186_567_846_447_338_625_196,
            224_389_577_253_182_882_774_281_124_763_840_755_215_691_363_714_741_055_201_610_423_425_734_852_888,
            166_217_290_913_871_223_500_845_965_611_202_810_770
        );
    }

    function test_closedSlot_aPartialFillClosesTheOnlySlotSoNoClosingFillRuns() public {
        testFuzz_closedSlot_everyStatePaysItsLogicalOutput(138, 404, 272);
    }
}
