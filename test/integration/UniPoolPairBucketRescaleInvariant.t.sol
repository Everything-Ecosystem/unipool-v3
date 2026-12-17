// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    ExecBucket,
    FillTickParams,
    Order,
    OrderCancelledData,
    OrderCollectedData,
    OrderFilledData,
    OrderValue,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { BucketRescaleLentFixture } from "./UniPoolPairBucketRescale.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

contract BucketRescaleHandler is CommonBase, StdAssertions, StdUtils {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;

    struct Leg {
        bool isToken0;
        bool isLent;
        int24 tick;
    }

    struct Member {
        uint256 id;
        address owner;
        uint8 leg;
        uint64 version;
        bool alive;
        uint256 paid;
        uint256 exactOut;
        uint256 fills;
        uint256 rescales;
    }

    struct Slot {
        uint256 booked;
        uint256 paid;
        uint256 gapBound;
        uint256 fills;
    }

    struct Pre {
        uint64 version;
        uint64 scale;
    }

    struct Holdings {
        uint256 input;
        uint256 output;
        uint256 positionShares;
        uint256 supplyShares;
    }

    struct Counters {
        uint256 calls;
        uint256 places;
        uint256 grinds;
        uint256 fills;
        uint256 closes;
        uint256 collects;
        uint256 cancels;
        uint256 slices;
        uint256 slicesAtLag1;
        uint256 slicesAtLag2;
        uint256 transfers;
        uint256 potPlaces;
        uint256 potCloses;
        uint256 flips;
        uint256 reopenedRescaled;
        uint256 maxLag;
        uint256 maxScale;
        uint256 exitProbes;
    }

    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address internal taker = address(0xB0B);
    address internal lper = address(0x1B0);
    address[4] public makers = [address(0x2A1), address(0x2A2), address(0x2A3), address(0x2A4)];

    Leg[4] internal legs;
    int24[2] internal flipTicks;
    Member[] internal members;
    OrderLists internal lists;
    mapping(uint256 => uint256) internal memberIndex;
    mapping(bytes32 => Slot) internal slots;
    uint256[4] public rescalesOn;
    Counters internal c;

    constructor(UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_, int24 spotTick) {
        pair = pair_;
        views = IUniPoolPair(address(pair_));
        token0 = token0_;
        token1 = token1_;
        legs[0] = Leg({ isToken0: true, isLent: false, tick: spotTick - 4 });
        legs[1] = Leg({ isToken0: true, isLent: true, tick: spotTick - 6 });
        legs[2] = Leg({ isToken0: false, isLent: false, tick: spotTick + 4 });
        legs[3] = Leg({ isToken0: false, isLent: true, tick: spotTick + 6 });
        flipTicks = [spotTick - 4, spotTick + 4];
    }

    function place(uint8 who, uint8 legSeed, uint256 sizeSeed) external {
        c.calls++;
        uint8 leg = legSeed % 4;
        uint128 size = _size(leg, sizeSeed);
        _place(makers[who % 4], leg, size);
        _scan();
    }

    function grind(uint8 legSeed, uint256 depthSeed) external {
        c.calls++;
        uint8 leg = legSeed % 4;
        _place(makers[3], leg, _grindSize(leg));
        uint256 target = _bound(depthSeed, ExecMath.RESCALE_FLOOR / 8, ExecMath.RESCALE_FLOOR * 99 / 100);
        for (uint256 i; i < 8; ++i) {
            uint256 factor = _bucket(leg).remainingFactor;
            if (_fillToFactor(leg, target)) {
                c.grinds++;
                break;
            }
            if (_bucket(leg).remainingFactor >= factor) break;
        }
        _scan();
    }

    function fillPartial(uint8 legSeed, uint256 fractionSeed) external {
        c.calls++;
        uint8 leg = legSeed % 4;
        ExecBucket memory b = _bucket(leg);
        if (b.remainingFactor == 0) return;
        _fillToFactor(leg, b.remainingFactor * _bound(fractionSeed, 1, 999) / 1000);
        _scan();
    }

    function fillWhole(uint8 legSeed) external {
        c.calls++;
        uint8 leg = legSeed % 4;
        uint256 resting = _resting(leg);
        if (resting == 0) return;
        _fill(leg, resting * 2 + 1e18);
        _scan();
    }

    function collect(uint8 who, uint256 idxSeed) external {
        c.calls++;
        (uint256 mi, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        _assertCapNeverBinds(m);
        vm.recordLogs();
        vm.prank(m.owner);
        try pair.collectOrder(m.id, address(0), OrderBook.batchOf(address(pair), m.id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _settled(m, vm.getRecordedLogs());
            lists.sync(views, m.owner, m.id);
            c.collects++;
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            _requireSelector(reason, IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        }
        _scan();
    }

    function cancelWhole(uint8 who, uint256 idxSeed) external {
        c.calls++;
        (uint256 mi, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        _assertBeltsNeverBind(m);
        _assertCapNeverBinds(m);
        vm.recordLogs();
        vm.prank(m.owner);
        pair.cancelOrder(m.id, 0, false, address(0));
        _settled(m, vm.getRecordedLogs());
        lists.sync(views, m.owner, m.id);
        c.cancels++;
        _scan();
    }

    function cancelSlice(uint8 who, uint256 idxSeed, uint256 fractionSeed) external {
        c.calls++;
        (uint256 mi, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        if (m.version != _version(m.leg)) return;
        (,, uint256 value) = pair.memberResting(m.id);
        if (value < 3) return;
        uint256 lag = _bucket(m.leg).scale - views.getOrder(m.id).entryScale;
        _assertBeltsNeverBind(m);
        _assertCapNeverBinds(m);
        vm.recordLogs();
        vm.prank(m.owner);
        try pair.cancelOrder(
            m.id, value * _bound(fractionSeed, 1, 999) / 1000, false, address(0), OrderBook.batchOf(address(pair), m.id)
        ) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _settled(m, vm.getRecordedLogs());
            lists.sync(views, m.owner, m.id);
            c.slices++;
            if (lag >= 1) c.slicesAtLag1++;
            if (lag >= 2) c.slicesAtLag2++;
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                "unexpected slice revert"
            );
        }
        _scan();
    }

    function transfer(uint8 who, uint256 idxSeed, uint8 toSeed) external {
        c.calls++;
        (uint256 mi, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        address to = makers[toSeed % 4];
        if (to == m.owner) return;
        vm.prank(m.owner);
        pair.transferOrder(m.id, to, "");
        lists.sync(views, m.owner, m.id);
        m.owner = to;
        c.transfers++;
        _scan();
    }

    function placeLiquidity(bool onToken0, uint256 sizeSeed) external {
        c.calls++;
        uint128 size = uint128(_bound(sizeSeed, 1e16, 1e20));
        token0.mint(lper, size);
        token1.mint(lper, size);
        vm.startPrank(lper);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.placeLiquidity(flipTicks[onToken0 ? 0 : 1], onToken0 ? size : 0, onToken0 ? 0 : size, 0, lper) {
            c.potPlaces++;
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector,
                "unexpected liquidity placement revert"
            );
        }
        vm.stopPrank();
        _scan();
    }

    function closeLiquidity(bool onToken0, uint256 fractionSeed) external {
        c.calls++;
        int24 tick = flipTicks[onToken0 ? 0 : 1];
        (uint128 shares,) = _position(tick);
        if (shares == 0) return;
        vm.prank(lper);
        try pair.closeLiquidity(tick, _bound(fractionSeed, 1, WAD), address(0)) {
            c.potCloses++;
        } catch (bytes memory reason) {
            _requireSelector(reason, IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        }
        _scan();
    }

    function checkAll() external {
        _scan();
    }

    function probeExits() external {
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            if (members[i].alive) _probeExit(members[i]);
        }
    }

    function counters() external view returns (Counters memory c_) {
        c_ = c;
    }

    function _position(int24 tick) internal view returns (uint128 shares_, uint64 generation_) {
        (bool ok, bytes memory data) =
            address(pair).staticcall(abi.encodeWithSignature("getLiquidityPosition(address,int24)", lper, tick));
        require(ok, "position read failed");
        (shares_, generation_) = abi.decode(data, (uint128, uint64));
    }

    function _size(uint8 leg, uint256 seed) internal view returns (uint128 size_) {
        uint256 lo = _minimum(legs[leg].isToken0) + 1;
        uint256 hi = legs[leg].isLent ? 2e20 : 1e22;
        uint256 e = _bound(seed >> 128, 0, 10);
        size_ = uint128(_bound((seed & type(uint64).max) * 10 ** e, lo, hi) | 1);
    }

    function _grindSize(uint8 leg) internal pure returns (uint128 size_) {
        size_ = leg % 2 == 1 ? 3e20 + 7 : 1e22 + 7;
    }

    function _minimum(bool isToken0) internal view returns (uint256 minimum_) {
        (uint128 m0, uint128 m1) = views.getMinTokenAmounts();
        minimum_ = isToken0 ? m0 : m1;
    }

    function _bucket(uint8 leg) internal view returns (ExecBucket memory b_) {
        Leg memory l = legs[leg];
        b_ = l.isLent ? views.getExecBucket(l.tick, l.isToken0) : views.getExecBucketDead(l.tick, l.isToken0);
    }

    function _bucketAt(uint8 leg, uint64 version) internal view returns (ExecBucket memory b_) {
        Leg memory l = legs[leg];
        if (l.isToken0) {
            b_ = l.isLent
                ? pair.getExecBucket0AtVersion(l.tick, version)
                : pair.getExecBucketDead0AtVersion(l.tick, version);
        } else {
            b_ = l.isLent
                ? pair.getExecBucket1AtVersion(l.tick, version)
                : pair.getExecBucketDead1AtVersion(l.tick, version);
        }
    }

    function _version(uint8 leg) internal view returns (uint64 version_) {
        Leg memory l = legs[leg];
        version_ = uint64(
            l.isLent ? views.getExecTickVersion(l.tick, l.isToken0) : views.getExecTickVersionDead(l.tick, l.isToken0)
        );
    }

    function _index(bool isToken0) internal view returns (uint256 index_) {
        index_ = isToken0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex;
    }

    function _resting(uint8 leg) internal view returns (uint256 resting_) {
        ExecBucket memory b = _bucket(leg);
        if (legs[leg].isLent) {
            resting_ = SupplyIndex._toUnderlying(
                ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), _index(legs[leg].isToken0)
            );
        } else {
            resting_ = ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor);
        }
    }

    function _place(address maker, uint8 leg, uint128 size) internal {
        Leg memory l = legs[leg];
        MockERC20 token = l.isToken0 ? token0 : token1;
        ExecBucket memory before = _bucket(leg);
        token.mint(maker, size);
        vm.startPrank(maker);
        token.approve(address(pair), type(uint256).max);
        try pair.placeOrder(l.isToken0, l.tick, size, l.isLent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            Order memory o = views.getOrder(id);
            members.push(
                Member({
                    id: id,
                    owner: maker,
                    leg: leg,
                    version: uint64(o.bucketVersion),
                    alive: true,
                    paid: 0,
                    exactOut: 0,
                    fills: 0,
                    rescales: 0
                })
            );
            memberIndex[id] = members.length;
            lists.add(maker, id);
            c.places++;
            if (before.count == 0 && before.potNorm == 0 && before.scale != 0) c.reopenedRescaled++;
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                    || sel == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderSharesZero.selector,
                "unexpected placement revert"
            );
        }
        vm.stopPrank();
    }

    function _fillToFactor(uint8 leg, uint256 targetFactor) internal returns (bool rescaled_) {
        ExecBucket memory b = _bucket(leg);
        if (b.remainingFactor == 0 || targetFactor >= b.remainingFactor) return false;
        uint256 resting = _resting(leg);
        uint256 keep = resting.fullMulDivUp(targetFactor, b.remainingFactor);
        if (keep >= resting) return false;
        Leg memory l = legs[leg];
        uint256 net = Sweep._outToInCeil(
            l.isToken0, resting - keep, TickMath._calcPriceAtTick(l.tick, OnePercentGrid.GRID), 1, 1
        );
        (uint24 lp, uint24 proto,) = views.getFeesPips();
        rescaled_ = _fill(leg, net.fullMulDivUp(PIPS, PIPS - lp - proto) + 1);
    }

    function _fill(uint8 leg, uint256 amountIn) internal returns (bool rescaled_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return false;
        Leg memory l = legs[leg];
        Pre memory pre = Pre({ version: _version(leg), scale: _bucket(leg).scale });
        MockERC20 tokenIn = l.isToken0 ? token1 : token0;
        tokenIn.mint(taker, amountIn);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.fillTick(
            FillTickParams({
                isToken0Out: l.isToken0, tick: l.tick, amountIn: uint128(amountIn), amountOut: 0, to: taker
            })
        ) {
            vm.stopPrank();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 flipped;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter != address(pair)) continue;
                if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                    c.flips++;
                    (flipped,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                }
                if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                uint256 kept = d.makerOutput + d.makerFee - flipped;
                flipped = 0;
                if (d.isLent != l.isLent || d.inputIsToken0 != l.isToken0) continue;
                if (TickId.unwrap(Ticks._calcTickId(l.tick, pre.version)) != uint256(logs[i].topics[1])) continue;
                _bookFill(leg, pre, kept);
            }
            if (_version(leg) != pre.version) {
                c.closes++;
            } else if (_bucket(leg).scale != pre.scale) {
                _rescaled(leg, pre.version);
                rescaled_ = true;
            }
        } catch (bytes memory reason) {
            vm.stopPrank();
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "unexpected fill revert"
            );
        }
    }

    function _weight(Member storage m, uint256 scale) internal view returns (uint256 weight_) {
        Order memory o = views.getOrder(m.id);
        uint256 lag = scale - o.entryScale;
        if (lag >= 12) return 0;
        weight_ = (legs[m.leg].isLent ? uint256(o.inputShares) : uint256(o.inputAmount)).fullMulDiv(1e45, o.entryFactor)
            / ExecMath.SCALE_STEP ** lag;
    }

    function _bookFill(uint8 leg, Pre memory pre, uint256 proceeds) internal {
        Slot storage s = slots[keccak256(abi.encode(leg, pre.version))];
        s.booked += proceeds;
        s.fills++;
        c.fills++;
        uint256 n = members.length;
        uint256 total;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (m.alive && m.leg == leg && m.version == pre.version) total += _weight(m, pre.scale);
        }
        if (total == 0) return;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (!m.alive || m.leg != leg || m.version != pre.version) continue;
            m.exactOut += proceeds.fullMulDiv(_weight(m, pre.scale), total);
            m.fills++;
        }
    }

    function _rescaled(uint8 leg, uint64 version) internal {
        rescalesOn[leg]++;
        uint256 scale = _bucket(leg).scale;
        if (scale > c.maxScale) c.maxScale = scale;
        Slot storage s = slots[keccak256(abi.encode(leg, version))];
        uint256 live;
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (!m.alive || m.leg != leg || m.version != version) continue;
            m.rescales++;
            live++;
        }
        s.gapBound = s.gapBound / ExecMath.SCALE_STEP + live + (legs[leg].isLent ? 0 : 1);
    }

    function _pick(uint8 who, uint256 idxSeed) internal view returns (uint256 mi_, bool ok_) {
        address maker = makers[who % 4];
        uint256 count = lists.count(maker);
        if (count == 0) return (0, false);
        uint256 id = lists.at(maker, idxSeed % count);
        mi_ = memberIndex[id];
        require(mi_ != 0, "an order the ghost never registered");
        mi_ -= 1;
        ok_ = true;
    }

    function _settled(Member storage m, Vm.Log[] memory logs) internal {
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (
                log.emitter == address(pair) && log.topics[0] == IUniPoolPairCore.OrderCollected.selector
                    && uint256(log.topics[2]) == m.id
            ) {
                OrderCollectedData memory d = abi.decode(log.data, (OrderCollectedData));
                m.paid += d.collectedOutput;
                slots[keccak256(abi.encode(m.leg, m.version))].paid += d.collectedOutput;
                if (d.pruned) m.alive = false;
                return;
            }
        }
        // a whole cancel that settled nothing emits no OrderCollected: the cancel carries the removal
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (
                log.emitter == address(pair) && log.topics[0] == IUniPoolPairCore.OrderCancelled.selector
                    && uint256(log.topics[2]) == m.id
            ) {
                if (abi.decode(log.data, (OrderCancelledData)).pruned) m.alive = false;
                return;
            }
        }
        revert("no OrderCollected or OrderCancelled for the settled order");
    }

    function _assertCapNeverBinds(Member storage m) internal view {
        assertLe(
            pair.memberOutput(m.id), _bucketAt(m.leg, m.version).outputOwed, "a member's output exceeds its slot's pot"
        );
    }

    function _assertBeltsNeverBind(Member storage m) internal view {
        if (m.version != _version(m.leg)) return;
        Order memory o = views.getOrder(m.id);
        ExecBucket memory b = _bucket(m.leg);
        uint256 lag = b.scale - o.entryScale;
        uint256 normPrincipal = ExecMath._translate(ExecMath._normalize(o.inputAmount, o.entryFactor), lag);
        (uint256 principal, uint256 shares,) = pair.memberResting(m.id);
        assertLe(principal, b.filledYieldValue, "an exit would debit more than the slot's custody mirror");
        if (legs[m.leg].isLent) {
            uint256 normShares = ExecMath._translate(ExecMath._normalize(o.inputShares, o.entryFactor), lag);
            assertLe(normShares, b.orderNormShares, "an exit would remove more share norm than the pool holds");
            assertLe(normPrincipal, b.orderYieldPrincipalNorm, "an exit would remove more principal norm than held");
            assertLe(shares, b.restingShares, "an exit would burn more shares than the exact ledger holds");
            uint256 lent = legs[m.leg].isToken0 ? pair.ledger0().lentOrderTotal : pair.ledger1().lentOrderTotal;
            assertLe(principal, lent, "an exit would release more than the lent occupancy");
        } else {
            assertLe(normPrincipal, b.orderFixedNorm - b.potNorm, "an exit would remove more norm than the pool holds");
        }
        uint256 custody = legs[m.leg].isToken0 ? pair.ledger0().orderBalance : pair.ledger1().orderBalance;
        assertLe(principal, custody, "an exit would debit more than the side's custody");
    }

    function _holdings(Member storage m) internal view returns (Holdings memory h_) {
        Leg memory l = legs[m.leg];
        h_.input = (l.isToken0 ? token0 : token1).balanceOf(m.owner);
        h_.output = (l.isToken0 ? token1 : token0).balanceOf(m.owner);
        (, h_.positionShares,) = views.getSupplyPosition(m.owner, l.isToken0);
        h_.supplyShares = l.isToken0 ? pair.ledger0().totalSupplyShares : pair.ledger1().totalSupplyShares;
    }

    function _probeExit(Member storage m) internal {
        c.exitProbes++;
        OrderValue memory v = views.getOrderValue(m.id);
        Holdings memory before = _holdings(m);
        uint256 snap = vm.snapshotState();
        vm.prank(m.owner);
        uint256 paid = pair.cancelOrder(m.id, 0, false, address(0));
        Holdings memory after_ = _holdings(m);
        assertEq(after_.output - before.output, v.fixedOutput + v.yieldOutput, "an exit paid other output");
        assertEq(after_.input - before.input, paid, "an exit transferred other than its return");
        if (after_.positionShares > before.positionShares) {
            assertEq(paid, 0, "a re-homed exit paid cash");
            assertEq(
                after_.positionShares - before.positionShares,
                v.shares,
                "a re-homed exit credited other shares than the view"
            );
        } else {
            assertEq(paid, v.value, "a cash exit paid other than the view's value");
            assertGe(before.supplyShares - after_.supplyShares, v.shares, "a cash exit burned under the view's shares");
        }
        vm.revertToStateAndDelete(snap);
    }

    function _scan() internal {
        for (uint8 leg; leg < 4; ++leg) {
            _checkLeg(leg);
        }
        _checkReservation(true);
        _checkReservation(false);
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            _checkMember(members[i]);
        }
    }

    function _checkLeg(uint8 leg) internal {
        uint64 version = _version(leg);
        ExecBucket memory b = _bucket(leg);
        Slot storage s = slots[keccak256(abi.encode(leg, version))];
        uint256 sumPrincipal;
        uint256 sumShares;
        uint256 sumNormPrincipal;
        uint256 sumNormShares;
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (!m.alive || m.leg != leg || m.version != version) continue;
            Order memory o = views.getOrder(m.id);
            uint256 lag = b.scale - o.entryScale;
            if (lag > c.maxLag) c.maxLag = lag;
            (uint256 principal, uint256 shares,) = pair.memberResting(m.id);
            sumPrincipal += principal;
            sumShares += shares;
            sumNormPrincipal += ExecMath._translate(ExecMath._normalize(o.inputAmount, o.entryFactor), lag);
            sumNormShares += ExecMath._translate(ExecMath._normalize(o.inputShares, o.entryFactor), lag);
        }
        if (legs[leg].isLent) {
            assertLe(
                sumShares, ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), "members over the shares"
            );
            assertLe(
                sumPrincipal,
                ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor),
                "members over the principal pool"
            );
            assertGe(b.orderNormShares, sumNormShares, "the share pool under its members' norms");
            assertLe(b.orderNormShares - sumNormShares, s.gapBound, "the share pool over its members past the floors");
            assertGe(b.orderYieldPrincipalNorm, sumNormPrincipal, "the principal pool under its members' norms");
            assertLe(
                b.orderYieldPrincipalNorm - sumNormPrincipal,
                s.gapBound,
                "the principal pool over its members past floors"
            );
        } else {
            uint256 plain = b.orderFixedNorm - b.potNorm;
            assertLe(sumPrincipal, ExecMath._bucketResting(plain, b.remainingFactor), "members over the plain pool");
            assertGe(plain, sumNormPrincipal, "the plain pool under its members' norms");
            assertLe(plain - sumNormPrincipal, s.gapBound, "the plain pool over its members past the floors");
        }
        assertGe(b.filledYieldValue, sumPrincipal, "the custody mirror under its members' principal");
        assertTrue(
            b.remainingFactor == 0 || b.remainingFactor >= ExecMath.RESCALE_FLOOR, "a live factor under the floor"
        );
    }

    function _checkReservation(bool outputIsToken0) internal view {
        uint256 sum;
        for (uint8 leg; leg < 4; ++leg) {
            if (legs[leg].isToken0 == outputIsToken0) continue;
            uint64 current = _version(leg);
            for (uint64 v; v <= current; ++v) {
                sum += _bucketAt(leg, v).outputOwed;
            }
        }
        uint256 owed = outputIsToken0 ? pair.ledger0().fillClaimsOwed : pair.ledger1().fillClaimsOwed;
        assertEq(owed, sum, "fillClaimsOwed is not the sum of the reserved pots");
    }

    function _checkMember(Member storage m) internal view {
        Slot storage s = slots[keccak256(abi.encode(m.leg, m.version))];
        uint256 pending = m.alive ? pair.memberOutput(m.id) : 0;
        if (m.alive) assertLe(pending, _bucketAt(m.leg, m.version).outputOwed, "a member's output over its pot");
        assertLe(s.paid, s.booked, "a slot paid more than its fills booked");
        Leg memory l = legs[m.leg];
        uint256 unit = legs[m.leg].isLent ? SupplyIndex._toUnderlying(1, _index(l.isToken0)) + 1 : 1;
        uint256 perUnit =
            Sweep._outToInCeil(l.isToken0, unit, TickMath._calcPriceAtTick(l.tick, OnePercentGrid.GRID), 1, 1);
        assertLe(
            m.exactOut,
            m.paid + pending + (m.rescales + 1) * (perUnit + 1) + m.fills,
            "a member drew under its exact share by more than one unit of its leg per rescale"
        );
        if (!m.alive || m.version != _version(m.leg)) return;
        Order memory o = views.getOrder(m.id);
        ExecBucket memory b = _bucket(m.leg);
        uint256 lag = b.scale - o.entryScale;
        uint256 q = l.isLent ? o.inputShares : o.inputAmount;
        uint256 exact = lag >= 12 ? 0 : q.fullMulDiv(b.remainingFactor, o.entryFactor) / ExecMath.SCALE_STEP ** lag;
        (uint256 principal, uint256 shares,) = pair.memberResting(m.id);
        uint256 resting = l.isLent ? shares : principal;
        assertLe(resting, exact, "a member reads above its exact resting");
        assertLe(exact - resting, 1, "a member reads more than one unit of its leg under its exact resting");
    }

    function _requireSelector(bytes memory reason, bytes4 expected) internal pure {
        require(bytes4(reason) == expected, "unexpected revert");
    }
}

contract UniPoolPairBucketRescaleInvariantTest is BucketRescaleLentFixture {
    BucketRescaleHandler internal handler;

    function setUp() public override {
        super.setUp();
        _openRegime();
        _tryBorrowToken0(60e18, 6);
        vm.warp(block.timestamp + 365 days);
        pair.updateState();
        _repayAll();
        assertGt(pair.ledger0().supplyIndex, 1e27, "the token0 index did not season");
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(false, 1e12, pairs);
        vm.prank(address(factory));
        pair.setFees(0, 0, 0, 0);
        handler = new BucketRescaleHandler(pair, token0, token1, _spotTick());
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](11);
        selectors[0] = BucketRescaleHandler.place.selector;
        selectors[1] = BucketRescaleHandler.grind.selector;
        selectors[2] = BucketRescaleHandler.grind.selector;
        selectors[3] = BucketRescaleHandler.fillPartial.selector;
        selectors[4] = BucketRescaleHandler.fillWhole.selector;
        selectors[5] = BucketRescaleHandler.collect.selector;
        selectors[6] = BucketRescaleHandler.cancelWhole.selector;
        selectors[7] = BucketRescaleHandler.cancelSlice.selector;
        selectors[8] = BucketRescaleHandler.transfer.selector;
        selectors[9] = BucketRescaleHandler.placeLiquidity.selector;
        selectors[10] = BucketRescaleHandler.closeLiquidity.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// forge-config: default.invariant.depth = 128
    function invariant_rescaledBucketsStayWithinTheirFloorsAndEveryOrderExitsAtItsView() public {
        handler.checkAll();
        handler.probeExits();
        _check("bucketRescaleInvariant");
    }

    function afterInvariant() external view {
        BucketRescaleHandler.Counters memory k = handler.counters();
        console2.log("=== bucket rescale handler coverage (this run) ===");
        console2.log("  calls / places / grinds   :", k.calls, k.places, k.grinds);
        console2.log(
            "  rescales per leg          :",
            handler.rescalesOn(0) + handler.rescalesOn(1),
            handler.rescalesOn(2) + handler.rescalesOn(3)
        );
        console2.log("  max scale / max lag        :", k.maxScale, k.maxLag);
        console2.log("  slices / at lag 1 / lag 2 :", k.slices, k.slicesAtLag1, k.slicesAtLag2);
        console2.log("  collects / cancels / xfers:", k.collects, k.cancels, k.transfers);
        console2.log("  pots placed / closed / flips:", k.potPlaces, k.potCloses, k.flips);
        console2.log("  closes / reopened rescaled:", k.closes, k.reopenedRescaled);
        if (k.calls >= 96) assertGt(k.grinds, 0, "COVERAGE FLOOR: a long run never rescaled a bucket");
    }

    function test_getOrderValue_aLentMemberReadingOneShareWorthZeroExitsByCashAtItsView() public {
        handler.place(143, 9, 10_120);
        handler.place(3, 1, 369_175_254_015_333_001_382_314_731_180_450_473_930_755_282);
        handler.cancelWhole(11, 17_163_948_840_102_509_954_369_833_726_381_755_471_472_889);
        handler.cancelSlice(3, 345_773_960_411_075, 69_679_232_364_774_878_407_724_450_187_176);
        handler.grind(25, 7_640_850_083_352_431_899_950_561);
        handler.grind(109, 11_950);
        handler.grind(1, 11_447_336_945_846_011_389_069_250_755_973_014_746_401_983_023_127_407_687_971_324);
        OrderValue memory v = IUniPoolPair(address(pair)).getOrderValue(1);
        assertEq(v.principal, 1, "the dust member reads one raw unit");
        assertEq(v.shares, 1, "the dust member reads one share");
        assertEq(v.value, 0, "one unit of principal grown at the order's own rate floors to zero");
        handler.probeExits();
        _check("aLentMemberReadingOneShareWorthZero");
    }

    function test_coverage_theHandlerReachesDeepScalesOnBothSidesAndLegs() public {
        for (uint8 leg; leg < 4; ++leg) {
            handler.place(0, leg, 7e19 + leg);
            handler.place(1, leg, 3e18 + 11 * leg);
            for (uint256 r; r < 3; ++r) {
                handler.grind(leg, ExecMath.RESCALE_FLOOR / 2 + r);
                if (r == 1) handler.place(2, leg, 5e19 + r);
            }
            handler.cancelSlice(2, 0, 250);
            handler.collect(0, 0);
            handler.transfer(1, 0, 3);
            assertGe(handler.rescalesOn(leg), 3, "a leg took fewer than three rescales");
        }
        handler.placeLiquidity(true, 5e19);
        handler.grind(0, ExecMath.RESCALE_FLOOR / 3);
        handler.fillWhole(0);
        handler.place(0, 0, 4e19 + 1);
        handler.grind(0, ExecMath.RESCALE_FLOOR / 3);
        handler.closeLiquidity(true, WAD / 2);
        handler.cancelWhole(0, 0);
        handler.checkAll();
        handler.probeExits();
        _check("coverage");
        BucketRescaleHandler.Counters memory k = handler.counters();
        assertGe(k.maxScale, 3, "COVERAGE FLOOR: no slot reached scale three");
        assertGe(k.maxLag, 2, "COVERAGE FLOOR: no member lived two rescales behind");
        assertGt(k.slicesAtLag1, 0, "COVERAGE FLOOR: no slice behind a rescale");
        assertGt(k.collects, 0, "COVERAGE FLOOR: no collect");
        assertGt(k.transfers, 0, "COVERAGE FLOOR: no transfer");
        assertGt(k.potPlaces, 0, "COVERAGE FLOOR: no liquidity pot");
        assertGt(k.flips, 0, "COVERAGE FLOOR: no pot flipped on a fill");
        assertGt(k.exitProbes, 0, "COVERAGE FLOOR: no exit probed against its view");
        assertGt(k.closes, 0, "COVERAGE FLOOR: no whole consume");
        assertGt(k.reopenedRescaled + k.closes, 0, "COVERAGE FLOOR: no slot turnover");
    }
}
