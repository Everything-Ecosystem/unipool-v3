// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    ExecBucket,
    FillTickParams,
    Order,
    OrderCollectedData,
    OrderExit,
    OrderFilledData,
    OrderValue,
    SwapParams,
    TickId,
    TokenStorage
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSlot as SlotLib } from "../../src/libraries/UniPoolPairSlot.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import { IMintableToken, SpotDriver } from "../utils/MatrixReach.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract ClosedSlotHandler is CommonBase, StdUtils, SpotDriver {
    using OrderListsLib for OrderLists;

    struct Shadow {
        bool isToken0;
        bool isLent;
        int24 tick;
        uint232 version;
        uint256 pot;
        uint256 acc;
        uint256 count;
        uint256 fills;
    }

    struct Live {
        uint232 version;
        uint256 pot;
        uint256 count;
        uint256 fills;
    }

    UniPoolPairFillHarness public pair;
    MockERC20 public token0;
    MockERC20 public token1;
    address public taker = address(0x7A4E);
    int24 public baseTick;
    address[4] public actors = [address(0xA1), address(0xB2), address(0xC3), address(0xD4)];

    bytes32[] public closedKeys;
    mapping(bytes32 => Shadow) public shadows;
    mapping(bytes32 => Live) internal live;
    OrderLists internal orderLists;
    uint256 public closes;
    uint256 public lentCloses;
    uint256 public closedSettles;
    uint256 public closedTransfers;
    uint256 public batchExits;
    uint256 public drains;
    mapping(uint256 => ExecBucket) internal mainSlots;
    uint256 internal mainSlotCount;
    TokenStorage internal mainInput;
    TokenStorage internal mainOutput;

    constructor(UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_) {
        pair = pair_;
        token0 = token0_;
        token1 = token1_;
        baseTick =
            TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
        for (uint256 i; i < 4; i++) {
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

    function closedCount() external view returns (uint256 count_) {
        count_ = closedKeys.length;
    }

    function shadowAt(uint256 i) external view returns (Shadow memory s_) {
        s_ = shadows[closedKeys[i]];
    }

    function tickAt(uint256 i) public view returns (int24 tick_) {
        tick_ = baseTick - 2 + int16(uint16(i % 4));
    }

    function keyOf(bool isToken0, bool isLent, int24 tick, uint232 version) public pure returns (bytes32 key_) {
        key_ = keccak256(abi.encode(isToken0, isLent, tick, version));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _current(bool isToken0, bool isLent, int24 tick) internal view returns (uint232 version_) {
        version_ =
            isLent ? _views().getExecTickVersion(tick, isToken0) : _views().getExecTickVersionDead(tick, isToken0);
    }

    function logical(bool isToken0, bool isLent, int24 tick, uint232 version)
        public
        view
        returns (ExecBucket memory b_)
    {
        if (isToken0) {
            b_ = isLent ? pair.getExecBucket0AtVersion(tick, version) : pair.getExecBucketDead0AtVersion(tick, version);
        } else {
            b_ = isLent ? pair.getExecBucket1AtVersion(tick, version) : pair.getExecBucketDead1AtVersion(tick, version);
        }
    }

    function _index(bool isToken0, bool isLent, int24 tick) internal view returns (uint256 index_) {
        index_ = uint256(int256(tick - tickAt(0))) * 4 + (isToken0 ? 0 : 2) + (isLent ? 1 : 0);
    }

    function _begin() internal returns (ExecBucket[] memory pre_) {
        pre_ = new ExecBucket[](16);
        for (uint256 i; i < 4; i++) {
            for (uint256 g; g < 4; g++) {
                bool isToken0 = g < 2;
                bool isLent = g % 2 == 1;
                int24 tick = tickAt(i);
                uint232 v = _current(isToken0, isLent, tick);
                ExecBucket memory b = logical(isToken0, isLent, tick, v);
                pre_[_index(isToken0, isLent, tick)] = pair.rawExecBucketAtVersion(isToken0, isLent, tick, v);
                bytes32 slot = keccak256(abi.encode(isToken0, isLent, tick));
                Live storage l = live[slot];
                if (l.version != v) (l.version, l.fills) = (v, 0);
                (l.pot, l.count) = (b.outputOwed, b.count);
            }
        }
        vm.recordLogs();
    }

    function _end(ExecBucket[] memory pre) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 flipped;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IUniPoolPairCore.OrderFlipped.selector) {
                (flipped,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
            } else if (sig == IUniPoolPairCore.OrderFilled.selector) {
                _onFill(
                    TickId.wrap(uint256(logs[i].topics[1])), abi.decode(logs[i].data, (OrderFilledData)), pre, flipped
                );
                flipped = 0;
            } else if (sig == IUniPoolPairCore.ClosedSlotSettled.selector) {
                (bool isToken0, bool isLent, uint64 count,,) =
                    abi.decode(logs[i].data, (bool, bool, uint64, uint256, uint256));
                _onSettle(TickId.wrap(uint256(logs[i].topics[1])), isToken0, isLent, count);
            } else if (sig == IUniPoolPairCore.OrderCollected.selector) {
                _onCollect(abi.decode(logs[i].data, (OrderCollectedData)));
            }
        }
        for (uint256 i; i < closedKeys.length; i++) {
            Shadow storage sh = shadows[closedKeys[i]];
            if (sh.count == 0) sh.pot = 0;
        }
    }

    function _decode(TickId id) internal pure returns (int24 tick_, uint232 version_) {
        uint256 raw = TickId.unwrap(id);
        tick_ = int24(uint24(raw >> 232));
        version_ = uint232(raw);
    }

    function _mainClose(ExecBucket memory pre, uint256 kept, uint256 custodyDebit, bool isLent)
        internal
        returns (ExecBucket memory main_)
    {
        uint256 k = mainSlotCount++;
        mainSlots[k] = pre;
        SlotLib._bookFill(mainSlots[k], kept, custodyDebit, isLent);
        if (!isLent) SlotLib._releaseResidue(mainInput, mainOutput, mainSlots[k], false);
        main_ = mainSlots[k];
    }

    function _onFill(TickId id, OrderFilledData memory d, ExecBucket[] memory pre, uint256 flipped) internal {
        (int24 tick, uint232 version) = _decode(id);
        bytes32 slot = keccak256(abi.encode(d.inputIsToken0, d.isLent, tick));
        Live storage l = live[slot];
        if (l.version != version) return;
        l.fills++;
        if (!d.massClosed) {
            if (d.remainingFactorAfter == 0) {
                require(_current(d.inputIsToken0, d.isLent, tick) == version, "a drain keeps its version");
                drains++;
            } else {
                l.pot = d.outputOwedAfter;
            }
            return;
        }
        ExecBucket memory before = pre[_index(d.inputIsToken0, d.isLent, tick)];
        uint256 kept = flipped == 0 ? d.makerOutput + d.makerFee : d.outputOwedAfter - before.outputOwed;
        ExecBucket memory main = _mainClose(before, kept, d.isLent ? before.filledYieldValue : d.filledInput, d.isLent);
        require(main.outputOwed == (l.count == 0 ? 0 : d.outputOwedAfter), "main's close books another pot");
        bytes32 key = keyOf(d.inputIsToken0, d.isLent, tick, version);
        closedKeys.push(key);
        shadows[key] = Shadow({
            isToken0: d.inputIsToken0,
            isLent: d.isLent,
            tick: tick,
            version: version,
            pot: main.outputOwed,
            acc: main.yieldFillAcc,
            count: l.count,
            fills: l.fills
        });
        closes++;
        if (d.isLent) lentCloses++;
    }

    function _onSettle(TickId id, bool isToken0, bool isLent, uint64 count) internal {
        (int24 tick, uint232 version) = _decode(id);
        Shadow storage sh = shadows[keyOf(isToken0, isLent, tick, version)];
        require(sh.count != 0, "a settle on an unknown closed slot");
        sh.count--;
        require(sh.count == count, "the settle's count is not the shadow's");
        closedSettles++;
    }

    function _onCollect(OrderCollectedData memory d) internal {
        (int24 tick, uint232 version) = _decode(d.bucketTickId);
        Shadow storage sh = shadows[keyOf(d.inputIsToken0, d.isLent, tick, version)];
        if (sh.fills == 0) return;
        sh.pot -= d.collectedOutput;
    }

    function place(uint8 who, bool inputIsToken0, uint8 tickSel, uint128 amt, bool lent) external {
        address actor = actors[who % 4];
        int24 tick = tickAt(tickSel);
        amt = uint128(bound(amt, 2e15, 30_000e18));
        (inputIsToken0 ? token0 : token1).mint(actor, amt);
        ExecBucket[] memory pre = _begin();
        vm.prank(actor);
        try pair.placeOrder(inputIsToken0, tick, amt, lent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.add(actor, id);
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderSharesZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                    || sel == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector
                    || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                "unexpected placement revert"
            );
        }
        _end(pre);
    }

    function deposit(uint8 who, uint8 tickSel, uint128 a0, uint128 a1) external {
        address actor = actors[who % 4];
        int24 tick = tickAt(tickSel);
        a0 = uint128(bound(a0, 1e15, 40_000e18));
        a1 = uint128(bound(a1, 1e15, 40_000e18));
        if (_views().getFlipCell(tick).totalShares == 0) {
            if (a0 % 2 == 0) a1 = 0;
            else a0 = 0;
        }
        token0.mint(actor, a0);
        token1.mint(actor, a1);
        ExecBucket[] memory pre = _begin();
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
        _end(pre);
    }

    function closeCell(uint8 who, uint8 tickSel, uint256 fraction) external {
        address actor = actors[who % 4];
        fraction = fraction % 3 == 0 ? WAD : bound(fraction, 1, WAD);
        ExecBucket[] memory pre = _begin();
        vm.prank(actor);
        try pair.closeLiquidity(tickAt(tickSel), fraction, address(0)) { }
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
        _end(pre);
    }

    function _pick(address actor, uint256 idx) internal view returns (bool found_, uint256 id_) {
        uint256 count = orderLists.count(actor);
        if (count == 0) return (false, 0);
        id_ = orderLists.at(actor, idx % count);
        found_ = true;
    }

    function collect(uint8 who, uint256 idx) external {
        address actor = actors[who % 4];
        (bool found, uint256 id) = _pick(actor, idx);
        if (!found) return;
        ExecBucket[] memory pre = _begin();
        vm.prank(actor);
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
        _end(pre);
    }

    function cancel(uint8 who, uint256 idx, uint256 slice) external {
        address actor = actors[who % 4];
        (bool found, uint256 id) = _pick(actor, idx);
        if (!found) return;
        OrderValue memory v = _views().getOrderValue(id);
        uint256 amountOut = v.closed || slice % 3 != 0 ? 0 : bound(slice, 1, v.value == 0 ? 1 : v.value);
        ExecBucket[] memory pre = _begin();
        vm.prank(actor);
        try pair.cancelOrder(id, amountOut, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(_views(), actor, id);
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "unexpected cancel revert"
            );
        }
        _end(pre);
    }

    function exitAll(uint8 who, uint256 mask) external {
        address actor = actors[who % 4];
        uint256 n = orderLists.count(actor);
        if (n == 0) return;
        if (n > 6) n = 6;
        uint256 total = orderLists.count(actor);
        OrderExit[] memory exits = new OrderExit[](n);
        for (uint256 j; j < n; ++j) {
            uint256 id = orderLists.at(actor, total - 1 - j);
            bool closed = _views().getOrderValue(id).closed;
            exits[j] = OrderExit({
                kind: uint8(
                    closed && (mask >> j) & 1 == 1
                        ? IUniPoolPairCore.ActionKind.COLLECT_ORDER
                        : IUniPoolPairCore.ActionKind.CANCEL_ORDER
                ),
                orderId: id,
                amount: 0,
                requireCash: false,
                tick: 0
            });
        }
        ExecBucket[] memory pre = _begin();
        vm.prank(actor);
        try pair.exitOrders(exits, address(0), OrderBook.batchesFor(address(pair), exits)) returns (
            bytes[] memory bookBatches
        ) {
            OrderBook.keepAll(address(pair), bookBatches);
            batchExits++;
            for (uint256 j; j < n; ++j) {
                orderLists.sync(_views(), actor, exits[j].orderId);
            }
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            require(
                bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "unexpected batch revert"
            );
        }
        _end(pre);
    }

    function transfer(uint8 who, uint256 idx, uint8 toSel) external {
        address actor = actors[who % 4];
        address to = actors[toSel % 4];
        if (to == actor) to = actors[(uint256(toSel) + 1) % 4];
        (bool found, uint256 id) = _pick(actor, idx);
        if (!found) return;
        bool closed = _views().getOrderValue(id).closed;
        ExecBucket[] memory pre = _begin();
        vm.prank(actor);
        pair.transferOrder(id, to, "");
        orderLists.sync(_views(), actor, id);
        _end(pre);
        if (closed) closedTransfers++;
    }

    function fill(bool isToken0Out, uint8 tickSel, uint128 amt, bool whole) external {
        amt = whole ? 400_000e18 : uint128(bound(amt, 1, 40_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        ExecBucket[] memory pre = _begin();
        vm.prank(taker);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tickAt(tickSel), amountIn: amt, amountOut: 0, to: taker })
        ) { }
        catch (bytes memory reason) {
            vm.getRecordedLogs();
            require(bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "unexpected fill revert");
        }
        _end(pre);
    }

    function swap(bool isToken0Out, uint128 amt, bool hinted) external {
        amt = uint128(bound(amt, 1000e18, isToken0Out ? 200_000e18 : 400_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        SwapParams memory p =
            SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" });
        uint16 k;
        if (hinted) {
            try _views().quoteSwapPlan(isToken0Out, amt) returns (uint16 plan) {
                k = plan;
            } catch (bytes memory reason) {
                _requireSwapRevert(reason);
                return;
            }
        }
        ExecBucket[] memory pre = _begin();
        vm.prank(taker);
        if (hinted) {
            try pair.swapWithHint(p, k) { }
            catch (bytes memory reason) {
                vm.getRecordedLogs();
                _requireSwapRevert(reason);
            }
        } else {
            try pair.swap(p) { }
            catch (bytes memory reason) {
                vm.getRecordedLogs();
                _requireSwapRevert(reason);
            }
        }
        _end(pre);
    }

    /// @notice Drives the spot through the walls at `tickSel` ({SpotDriver}): a deeper curve than the default pair's
    /// leaves a fixed swap short of them. The target is the tick beyond the walls' own: a spot that only just left
    /// their tick may still rest on them part-filled, one tick on it has consumed them whole.
    /// @return crossed_ Whether the spot is through the walls.
    function driveSpotPast(bool isToken0Out, uint8 tickSel) external returns (bool crossed_) {
        crossed_ = _driveSpotTickPast(
            IUniPoolPair(address(pair)),
            IMintableToken(address(isToken0Out ? token1 : token0)),
            isToken0Out,
            isToken0Out ? tickAt(tickSel) - 1 : tickAt(tickSel) + 1,
            16
        );
    }

    /// @dev The drive's swaps book their fills and closes as {swap}'s do.
    function _executeDriveSwap(Drive memory d, uint256 amount) internal override returns (bool ok_) {
        ExecBucket[] memory pre = _begin();
        (ok_,) = _swapIn(d, amount);
        if (!ok_) vm.getRecordedLogs();
        _end(pre);
    }

    function _requireSwapRevert(bytes memory reason) internal pure {
        bytes4 sel = bytes4(reason);
        require(
            sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                || sel == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                || sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector
                || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            "unexpected swap revert"
        );
    }

    function warp(uint32 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(uint256(dt), 1, 1 days));
        vm.roll(vm.getBlockNumber() + 1);
    }
}

contract UniPoolPairClosedSlotInvariantTest is UniPoolPairLiquidityPositionFixture {
    ClosedSlotHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        _openToken1Loan(borrower, _seedLoan(), 200);
        _swapDir(true, 30_000e18);
        _swapDir(false, 70_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        pair.updateState();
        assertGt(pair.ledger1().supplyIndex, RAY, "the token1 supply index grew");
        handler = new ClosedSlotHandler(pair, token0, token1);
        for (uint256 i; i < 4; i++) {
            _track(handler.tickAt(i));
        }
        holders.push(handler.actors(3));
        targetContract(address(handler));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _seedLoan() internal returns (uint128 amount_) {
        amount_ = 5000e18;
        int24 tick = _token1BorrowParams(borrower, amount_, 200).loanParams.liquidationTick;
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, false);
        uint256 cap = onTick < inRange ? onTick : inRange;
        if (cap < amount_) amount_ = uint128(cap / 2);
    }

    function _closedSlots() internal view returns (ClosedSlotHandler.Shadow[] memory list_) {
        uint256 n = handler.closedCount();
        list_ = new ClosedSlotHandler.Shadow[](n);
        for (uint256 i; i < n; i++) {
            list_[i] = handler.shadowAt(i);
        }
    }

    function _checkClosedSlots() internal view {
        ClosedSlotHandler.Shadow[] memory list = _closedSlots();
        for (uint256 i; i < list.length; i++) {
            ClosedSlotHandler.Shadow memory sh = list[i];
            ExecBucket memory lv = handler.logical(sh.isToken0, sh.isLent, sh.tick, sh.version);
            ExecBucket memory raw = pair.rawExecBucketAtVersion(sh.isToken0, sh.isLent, sh.tick, sh.version);
            assertEq(lv.count, sh.count, "the closed slot's claimants are not its members left");
            if (sh.count == 0) {
                assertEq(raw.filledYieldValue, 0, "a settled closed slot keeps its tagged word");
                assertEq(raw.outputOwed, 0, "a settled closed slot keeps a live pot");
                continue;
            }
            assertEq(lv.outputOwed, sh.pot, "the closed slot's pot is not what its fills and settles left");
            assertEq(lv.yieldFillAcc, sh.acc, "the closed slot's accumulator moved after its close");
            assertEq(lv.filledYieldValue, 0, "a closed slot mirrors custody");
            assertEq(raw.outputOwed, 0, "a closed slot keeps a live pot");
            assertEq(raw.yieldFillAcc, 0, "a closed slot keeps a live accumulator");
            assertEq(raw.filledYieldValue, sh.pot | SlotLib.PARKED, "the pot is not parked under the tag");
            assertEq(sh.isLent ? raw.orderNormShares : raw.orderFixedNorm, sh.acc, "the accumulator is not parked");
        }
    }

    function _checkMembersSharePots() internal view {
        ClosedSlotHandler.Shadow[] memory list = _closedSlots();
        uint256[] memory owed = new uint256[](list.length);
        uint256[] memory members = new uint256[](list.length);
        uint256 next = _views().getNextOrderId();
        for (uint256 id = 1; id < next; id++) {
            Order memory o = _views().getOrder(id);
            if (!_isActor(o.owner)) continue;
            bytes32 key = handler.keyOf(o.inputIsToken0, o.isLent, o.tick, o.bucketVersion);
            for (uint256 i; i < list.length; i++) {
                ClosedSlotHandler.Shadow memory sh = list[i];
                if (handler.keyOf(sh.isToken0, sh.isLent, sh.tick, sh.version) != key) continue;
                OrderValue memory v = _views().getOrderValue(id);
                assertTrue(v.closed, "a member of a closed slot reads open");
                owed[i] += v.fixedOutput + v.yieldOutput;
                members[i]++;
            }
        }
        for (uint256 i; i < list.length; i++) {
            assertEq(members[i], list[i].count, "a closed slot's claimants are not its listed members");
            assertLe(owed[i], list[i].pot, "the members of a closed slot are owed more than its pot");
            if (members[i] == list[i].count && list[i].count != 0) {
                assertLe(list[i].pot - owed[i], list[i].count * (list[i].fills + 2) * 4 + 4, "the members miss output");
            }
        }
    }

    function _isActor(address who) internal view returns (bool actor_) {
        for (uint256 a; a < 4; a++) {
            if (handler.actors(a) == who) return true;
        }
    }

    function _sumPots(bool gridIsToken0) internal view returns (uint256 sum_) {
        for (uint256 i; i < 4; i++) {
            int24 tick = handler.tickAt(i);
            for (uint256 l; l < 2; l++) {
                bool isLent = l == 1;
                uint232 cur = isLent
                    ? _views().getExecTickVersion(tick, gridIsToken0)
                    : _views().getExecTickVersionDead(tick, gridIsToken0);
                for (uint232 v; v <= cur; v++) {
                    sum_ += handler.logical(gridIsToken0, isLent, tick, v).outputOwed;
                }
            }
        }
    }

    function test_closedSlotHandler_closesSettlesTransfersAndDrains() public virtual {
        handler.deposit(1, 1, 30_000e18 + 18, 1);
        handler.fill(true, 1, 400_000e18, true);
        handler.place(0, true, 0, 20_000e18 + 7, false);
        handler.place(1, true, 0, 9000e18 + 1, false);
        handler.place(2, true, 0, 15_000e18 + 13, true);
        handler.place(3, false, 3, 12_000e18 + 11, false);
        handler.place(0, false, 3, 8000e18 + 3, true);
        handler.fill(true, 0, 3000e18 + 11, false);
        handler.collect(1, 0);
        handler.swap(true, 200_000e18, true);
        assertTrue(handler.driveSpotPast(true, 0), "the spot crosses the lowest walls");
        handler.swap(false, 400_000e18, false);
        assertTrue(handler.driveSpotPast(false, 3), "the spot crosses the highest walls");
        handler.transfer(0, 0, 3);
        handler.exitAll(3, 3);
        handler.collect(1, 0);
        handler.cancel(2, 0, 0);
        _checkClosedSlots();
        _checkMembersSharePots();
        assertGt(handler.closes(), 2, "no wall closed");
        assertGt(handler.lentCloses(), 0, "no lent wall closed");
        assertGt(handler.closedSettles(), 2, "no closed claimant settled");
        assertGt(handler.closedTransfers(), 0, "no closed order changed hands");
        assertGt(handler.batchExits(), 0, "no batch exit ran");
        assertGt(handler.drains(), 0, "no cell drained in place");
        _ok("handler");
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 64
    function invariant_closedSlotsReadTheirParkedPotAndAccumulator() public view {
        _checkClosedSlots();
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 64
    function invariant_theMembersOfAClosedSlotShareItsPot() public view {
        _checkMembersSharePots();
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 64
    function invariant_fillClaimsOwedIsTheSumOfThePots() public view {
        assertEq(pair.ledger1().fillClaimsOwed, _sumPots(true), "token1 claims != the token0 grid's pots");
        assertEq(pair.ledger0().fillClaimsOwed, _sumPots(false), "token0 claims != the token1 grid's pots");
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 64
    function invariant_thePoolIsNeverShort() public {
        _ok("invariant");
    }
}
