// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    ExecBucket,
    FillTickParams,
    Order,
    OrderCancelledData,
    OrderCollectedData,
    OrderFilledData,
    SwapParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract CellGenerationsHandler is CommonBase, StdUtils {
    using OrderListsLib for OrderLists;

    struct Member {
        TickId slot;
        bool isToken0;
        bool live;
        bool sole;
        address owner;
        uint256 entryBooked;
        uint256 drawn;
        uint256 fills;
    }

    UniPoolPairFillHarness public pair;
    MockERC20 public token0;
    MockERC20 public token1;
    address public taker = address(0x7A4E);
    int24 public baseTick;
    address[3] public actors = [address(0xA1), address(0xB2), address(0xC3)];

    mapping(uint256 => Member) public members;
    uint256[] public memberIds;
    OrderLists internal orderLists;
    mapping(bool => mapping(TickId => uint256)) public booked;
    mapping(bool => mapping(TickId => uint256)) public liveMembers;
    uint256 public drainsInPlace;
    uint256 public memberSlotBumps;
    uint256 public memberlessBumps;
    uint256 public reopens;

    constructor(UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_) {
        pair = pair_;
        token0 = token0_;
        token1 = token1_;
        baseTick =
            TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
        for (uint256 i; i < 3; i++) {
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function memberCount() external view returns (uint256 count_) {
        count_ = memberIds.length;
    }

    function tickAt(uint256 i) public view returns (int24 tick_) {
        tick_ = baseTick - 1 + int16(uint16(i % 3));
    }

    function drained(int24 tick, bool isToken0) public view returns (bool drained_) {
        uint232 version = _views().getExecTickVersionDead(tick, isToken0);
        ExecBucket memory raw = isToken0
            ? pair.getExecBucketDead0AtVersion(tick, version)
            : pair.getExecBucketDead1AtVersion(tick, version);
        ExecBucket memory zero;
        drained_ = keccak256(abi.encode(_views().getExecBucketDead(tick, isToken0))) == keccak256(abi.encode(zero))
            && keccak256(abi.encode(raw)) != keccak256(abi.encode(zero));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _drainedMask() internal view returns (uint256 mask_) {
        for (uint256 i; i < 3; i++) {
            if (drained(tickAt(i), true)) mask_ |= 1 << (2 * i);
            if (drained(tickAt(i), false)) mask_ |= 1 << (2 * i + 1);
        }
    }

    function _begin() internal returns (uint256 mask_) {
        mask_ = _drainedMask();
        vm.recordLogs();
    }

    function _end(uint256 maskBefore) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 flipped;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IUniPoolPairCore.OrderFlipped.selector) {
                (flipped,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
            } else if (sig == IUniPoolPairCore.OrderFilled.selector) {
                _onFill(TickId.wrap(uint256(logs[i].topics[1])), abi.decode(logs[i].data, (OrderFilledData)), flipped);
                flipped = 0;
            } else if (sig == IUniPoolPairCore.OrderCollected.selector) {
                _onCollect(uint256(logs[i].topics[2]), abi.decode(logs[i].data, (OrderCollectedData)));
            } else if (sig == IUniPoolPairCore.OrderCancelled.selector) {
                if (abi.decode(logs[i].data, (OrderCancelledData)).pruned) _retire(uint256(logs[i].topics[2]));
            }
        }
        uint256 maskAfter = _drainedMask();
        reopens += _popcount(maskBefore & ~maskAfter);
    }

    function _popcount(uint256 x) internal pure returns (uint256 n_) {
        for (; x != 0; x &= x - 1) {
            n_++;
        }
    }

    function _onFill(TickId slot, OrderFilledData memory d, uint256 flipped) internal {
        if (d.isLent) return;
        booked[d.inputIsToken0][slot] += d.makerOutput + d.makerFee - flipped;
        if (d.remainingFactorAfter == 0) _onWholeConsume(slot, d.inputIsToken0);
        for (uint256 i; i < memberIds.length; i++) {
            Member storage m = members[memberIds[i]];
            if (!m.live || m.isToken0 != d.inputIsToken0 || TickId.unwrap(m.slot) != TickId.unwrap(slot)) continue;
            m.fills++;
        }
    }

    function _onWholeConsume(TickId slot, bool isToken0) internal {
        for (uint256 i; i < 3; i++) {
            int24 tick = tickAt(i);
            uint232 version = _views().getExecTickVersionDead(tick, isToken0);
            if (TickId.unwrap(Ticks._calcTickId(tick, version)) == TickId.unwrap(slot)) {
                drainsInPlace++;
                return;
            }
            if (version == 0 || TickId.unwrap(Ticks._calcTickId(tick, version - 1)) != TickId.unwrap(slot)) continue;
            ExecBucket memory closed = isToken0
                ? pair.getExecBucketDead0AtVersion(tick, version - 1)
                : pair.getExecBucketDead1AtVersion(tick, version - 1);
            if (closed.count != 0) memberSlotBumps++;
            else memberlessBumps++;
            return;
        }
    }

    function _onCollect(uint256 orderId, OrderCollectedData memory d) internal {
        Member storage m = members[orderId];
        if (m.owner == address(0)) return;
        m.drawn += d.collectedOutput;
        if (d.pruned) _retire(orderId);
    }

    function _retire(uint256 orderId) internal {
        Member storage m = members[orderId];
        if (m.owner == address(0) || !m.live) return;
        m.live = false;
        liveMembers[m.isToken0][m.slot]--;
    }

    function deposit(uint8 who, uint8 tickSel, uint128 a0, uint128 a1) external {
        address actor = actors[who % 3];
        int24 tick = tickAt(tickSel);
        a0 = uint128(bound(a0, 1e15, 60_000e18));
        a1 = uint128(bound(a1, 1e15, 60_000e18));
        if (_views().getFlipCell(tick).totalShares == 0) {
            if (a0 % 2 == 0) a1 = 0;
            else a0 = 0;
        }
        token0.mint(actor, a0);
        token1.mint(actor, a1);
        uint256 mask = _begin();
        vm.prank(actor);
        try pair.placeLiquidity(tick, a0, a1, 0, address(0)) { }
        catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "unexpected deposit revert"
            );
        }
        _end(mask);
    }

    function close(uint8 who, uint8 tickSel, uint256 fraction) external {
        address actor = actors[who % 3];
        int24 tick = tickAt(tickSel);
        fraction = fraction % 3 == 0 ? WAD : bound(fraction, 1, WAD);
        uint256 mask = _begin();
        vm.prank(actor);
        try pair.closeLiquidity(tick, fraction, address(0)) { }
        catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "unexpected close revert"
            );
        }
        _end(mask);
    }

    function placePlain(uint8 who, bool inputIsToken0, uint8 tickSel, uint128 amt) external {
        address actor = actors[who % 3];
        int24 tick = tickAt(tickSel);
        amt = uint128(bound(amt, 2e15, 40_000e18));
        (inputIsToken0 ? token0 : token1).mint(actor, amt);
        uint256 mask = _begin();
        vm.prank(actor);
        try pair.placeOrder(inputIsToken0, tick, amt, false, address(0)) returns (
            uint256 orderId, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.add(actor, orderId);
            Order memory o = _views().getOrder(orderId);
            TickId slot = Ticks._calcTickId(tick, o.bucketVersion);
            uint256 others = liveMembers[inputIsToken0][slot]++;
            members[orderId] = Member({
                slot: slot,
                isToken0: inputIsToken0,
                live: true,
                sole: others == 0,
                owner: actor,
                entryBooked: booked[inputIsToken0][slot],
                drawn: 0,
                fills: 0
            });
            memberIds.push(orderId);
            if (others != 0) _markShared(inputIsToken0, slot);
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector,
                "unexpected placement revert"
            );
        }
        _end(mask);
    }

    function _markShared(bool isToken0, TickId slot) internal {
        for (uint256 i; i < memberIds.length; i++) {
            Member storage m = members[memberIds[i]];
            if (m.live && m.isToken0 == isToken0 && TickId.unwrap(m.slot) == TickId.unwrap(slot)) m.sole = false;
        }
    }

    function exitPlain(uint8 who, uint256 idx, bool collectOnly) external {
        address actor = actors[who % 3];
        uint256 count = orderLists.count(actor);
        if (count == 0) return;
        uint256 id = orderLists.at(actor, idx % count);
        uint256 mask = _begin();
        vm.prank(actor);
        if (collectOnly) {
            try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                orderLists.sync(_views(), actor, id);
            } catch (bytes memory reason) {
                vm.getRecordedLogs();
                require(
                    bytes4(reason) == IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "unexpected collect revert"
                );
            }
        } else {
            try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                orderLists.sync(_views(), actor, id);
            } catch (bytes memory reason) {
                vm.getRecordedLogs();
                require(
                    bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                    "unexpected cancel revert"
                );
            }
        }
        _end(mask);
    }

    function fill(bool isToken0Out, uint8 tickSel, uint128 amt, bool whole) external {
        amt = whole ? 400_000e18 : uint128(bound(amt, 1, 50_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        uint256 mask = _begin();
        vm.prank(taker);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tickAt(tickSel), amountIn: amt, amountOut: 0, to: taker })
        ) { }
        catch (bytes memory reason) {
            vm.getRecordedLogs();
            require(bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "unexpected fill revert");
        }
        _end(mask);
    }

    function swap(bool isToken0Out, uint128 amt) external {
        amt = uint128(bound(amt, 1000e18, isToken0Out ? 300_000e18 : 600_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        uint256 mask = _begin();
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
        catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
                "unexpected swap revert"
            );
        }
        _end(mask);
    }

    function warp(uint32 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(uint256(dt), 1, 1 days));
        vm.roll(vm.getBlockNumber() + 1);
    }
}

contract UniPoolPairCellGenerationsInvariantTest is UniPoolPairLiquidityPositionFixture {
    CellGenerationsHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new CellGenerationsHandler(pair, token0, token1);
        for (uint256 i; i < 3; i++) {
            _track(handler.tickAt(i));
        }
        targetContract(address(handler));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _member(uint256 id) internal view returns (CellGenerationsHandler.Member memory m_) {
        (m_.slot, m_.isToken0, m_.live, m_.sole, m_.owner, m_.entryBooked, m_.drawn, m_.fills) = handler.members(id);
    }

    function _sumOutputOwed(bool gridIsToken0) internal view returns (uint256 sum_) {
        for (uint256 i; i < 3; i++) {
            int24 tick = cellTicks[i];
            uint232 deadVer = _views().getExecTickVersionDead(tick, gridIsToken0);
            for (uint232 v; v <= deadVer; v++) {
                sum_ += gridIsToken0
                    ? pair.getExecBucketDead0AtVersion(tick, v).outputOwed
                    : pair.getExecBucketDead1AtVersion(tick, v).outputOwed;
            }
        }
    }

    function test_cellHandler_drainsReopensAndBumpsCells() public virtual {
        int24 tick = handler.tickAt(1);
        handler.deposit(0, 1, 40_000e18, 1);
        handler.deposit(1, 1, 20_000e18, 1);
        handler.placePlain(2, true, 1, 5000e18);
        handler.fill(true, 1, 2000e18, false);
        handler.exitPlain(2, 0, false);
        assertGt(_raw(true, tick).yieldFillAcc, 0, "the departed member left an accumulator");
        handler.fill(true, 1, 0, true);
        assertTrue(handler.drained(tick, true), "the pot-only slot drained in place");
        handler.fill(false, 1, 0, true);
        assertFalse(handler.drained(tick, true), "the reflip reopened the slot");
        assertTrue(handler.drained(tick, false), "the token1 pot drained in place");
        handler.placePlain(0, true, 1, 3000e18);
        handler.fill(true, 1, 0, true);
        assertGt(handler.drainsInPlace(), 1, "no in-place drain");
        assertGt(handler.reopens(), 0, "no reopen");
        assertGt(handler.memberSlotBumps(), 0, "no member slot consumed whole");
        _checkMembers();
        _ok("cellHandler");
    }

    function _raw(bool isToken0, int24 tick) internal view returns (ExecBucket memory raw_) {
        uint232 version = _views().getExecTickVersionDead(tick, isToken0);
        raw_ = isToken0
            ? pair.getExecBucketDead0AtVersion(tick, version)
            : pair.getExecBucketDead1AtVersion(tick, version);
    }

    function _checkMembers() internal view {
        uint256 n = handler.memberCount();
        for (uint256 i; i < n; i++) {
            uint256 id = handler.memberIds(i);
            CellGenerationsHandler.Member memory m = _member(id);
            if (!m.live) continue;
            Order memory o = _views().getOrder(id);
            uint232 current = _views().getExecTickVersionDead(o.tick, m.isToken0);
            if (o.bucketVersion == current) {
                assertGe(_dead(m.isToken0, o.tick).count, 1, "a live member sits on a slot that reads empty");
            } else {
                assertLt(o.bucketVersion, current, "a member's version runs ahead of its slot's");
            }
            uint256 earned = handler.booked(m.isToken0, m.slot) - m.entryBooked;
            uint256 claimed = _views().getOrderValue(id).fixedOutput + m.drawn;
            assertLe(claimed, earned, "a member draws fills booked outside its own rest");
            if (m.sole) assertGe(claimed + 3 * m.fills + 2, earned, "a sole member lost fills it rested for");
        }
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_eachMemberDrawsExactlyItsOwnCohortsFills() public view {
        _checkMembers();
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_aDrainedSlotHoldsNothing() public view {
        for (uint256 i; i < 3; i++) {
            for (uint256 side; side < 2; side++) {
                int24 tick = cellTicks[i];
                if (!handler.drained(tick, side == 0)) continue;
                ExecBucket memory raw = _raw(side == 0, tick);
                assertEq(raw.count, 0, "a drained slot has a member");
                assertEq(raw.outputOwed, 0, "a drained slot keeps a reservation");
                assertEq(
                    _views().getExecBucketDead(tick, side == 0).filledYieldValue, 0, "a drained slot keeps custody"
                );
            }
        }
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_theOrderEscrowBacksEveryRestingWall() public view {
        for (uint256 side; side < 2; side++) {
            uint256 resting;
            for (uint256 i; i < 3; i++) {
                ExecBucket memory d = _dead(side == 0, cellTicks[i]);
                resting += ExecMath._bucketResting(d.orderFixedNorm, d.remainingFactor);
                resting += side == 0 ? _cell(cellTicks[i]).idle0 : _cell(cellTicks[i]).idle1;
            }
            uint256 escrow = side == 0 ? pair.ledger0().orderBalance : pair.ledger1().orderBalance;
            assertLe(resting, escrow, "the walls rest more than the order escrow holds");
        }
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_aCellOwesItsHoldersWhatItHolds() public view {
        for (uint256 i; i < 3; i++) {
            int24 tick = cellTicks[i];
            (uint256 x0, uint256 x1) = _legs(tick);
            uint256 owed0;
            uint256 owed1;
            uint256 shares;
            for (uint256 h; h < 3; h++) {
                uint256 live = _liveShares(holders[h], tick);
                if (live == 0) continue;
                shares += live;
                (uint256 p0, uint256 p1) = _views().previewLiquidityClose(holders[h], tick, WAD);
                (owed0, owed1) = (owed0 + p0, owed1 + p1);
            }
            assertEq(shares, _cell(tick).totalShares, "the holders' shares are not the supply");
            assertLe(owed0, x0, "the holders are owed more token0 than the cell holds");
            assertLe(owed1, x1, "the holders are owed more token1 than the cell holds");
            assertLe(x0 - owed0, 7, "the cell holds token0 no holder is owed");
            assertLe(x1 - owed1, 7, "the cell holds token1 no holder is owed");
        }
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_thePoolIsNeverShort() public {
        _ok("invariant");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_fillClaimsOwedEqualsTheSumOfThePots() public view {
        assertEq(pair.ledger0().fillClaimsOwed, _sumOutputOwed(false), "token0 fillClaimsOwed != sum outputOwed");
        assertEq(pair.ledger1().fillClaimsOwed, _sumOutputOwed(true), "token1 fillClaimsOwed != sum outputOwed");
    }
}
