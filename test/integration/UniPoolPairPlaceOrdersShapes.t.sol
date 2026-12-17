// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { ExecBucket, FillTickParams, OrderPlacedData, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { GasBenchCurves } from "../gas/fixtures/GasBenchCurves.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { netStorageWrites } from "../utils/StateDiff.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairPlaceOrdersShapesTest is GasBenchCurves {
    uint128 internal constant SIZE = 1000e18;

    uint128 internal constant FILL_ALL = 50_000_000e18;

    uint8 internal constant BELOW = 0;

    uint8 internal constant ABOVE = 1;

    uint8 internal constant GRID = 2;

    int24 internal constant NEAR = 2;

    int24 internal constant FAR = 64;

    struct Outcome {
        bool ok;
        bytes32 writes;
        bytes32 events;
        bytes32 orders;
        uint256 records;
        bytes[] details;
    }

    struct Tally {
        uint256 compared;
        uint256 landed;
        uint256 lent;
        uint256 pots;
    }

    uint256 internal constant ROUNDS = 3;

    struct VersionTally {
        uint256 plain;
        uint256 lent;
    }

    struct Case {
        bool isToken0;
        int24 consumed;
        int24 resting;
        bool lent;
    }

    function _open(CurvePreset memory curve, uint24 tier) internal {
        _onCurve(curve, tier);
        _nextBlock();
    }

    function _nextBlock() internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
    }

    function _entry(bool isToken0, int24 tick, bool isLent) internal pure returns (OrderPlacement memory p_) {
        p_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: isLent,
            tick: tick,
            inputAmount: SIZE,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _shape(uint8 side, uint256 n, uint256 k, bool isLent, int24 offset)
        internal
        view
        returns (OrderPlacement[] memory entries_)
    {
        entries_ = new OrderPlacement[](n);
        int24 spot = _spotTick();
        int24[2] memory next = [spot - offset, spot + offset];
        for (uint256 i; i < n; ++i) {
            bool below = side == BELOW || (side == GRID && i % 2 == 0);
            entries_[i] = _entry(below, below ? next[0] : next[1], isLent);
            if (below) next[0] -= int24(int256(k));
            else next[1] += int24(int256(k));
        }
    }

    function _isSync(bytes32 topic) internal pure returns (bool) {
        return topic == IUniPoolPairCore.ReserveSync.selector || topic == IUniPoolPairCore.OracleSync.selector
            || topic == IUniPoolPairCore.AccrualSync.selector || topic == IUniPoolPairCore.FeeSync.selector
            || topic == IUniPoolPairCore.DebtSync.selector || topic == IUniPoolPairCore.SharesSync.selector;
    }

    function _pairEvents(Vm.Log[] memory logs) internal view returns (bytes32 h_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || _isSync(logs[i].topics[0])) continue;
            bytes memory data = logs[i].data;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderPlaced.selector) {
                OrderPlacedData memory d = abi.decode(data, (OrderPlacedData));
                d.batchKey = 0;
                data = abi.encode(d);
            }
            h_ = keccak256(abi.encode(h_, logs[i].topics, data));
        }
    }

    function _isRecordOf(bytes32 value, bytes[] memory details) internal pure returns (bool is_) {
        for (uint256 k; k < details.length && !is_; ++k) {
            is_ = value == keccak256(details[k]);
        }
    }

    function _dropRecords(Vm.AccountAccess[] memory accesses, bytes[] memory details)
        internal
        view
        returns (uint256 dropped_)
    {
        for (uint256 i; i < accesses.length; ++i) {
            Vm.StorageAccess[] memory writes = accesses[i].storageAccesses;
            for (uint256 j; j < writes.length; ++j) {
                if (!writes[j].isWrite || writes[j].reverted || writes[j].account != address(pair)) continue;
                if (!_isRecordOf(writes[j].newValue, details)) continue;
                writes[j].isWrite = false;
                ++dropped_;
            }
        }
    }

    function _orders(uint256 firstId, uint256 count) internal view returns (bytes32 h_) {
        for (uint256 id = firstId; id < firstId + count; ++id) {
            h_ = keccak256(abi.encode(h_, pair.getOrder(id)));
        }
    }

    function _start() internal {
        vm.recordLogs();
        vm.startStateDiffRecording();
    }

    function _stop(Outcome memory o, uint256 firstId, uint256 count) internal {
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        o.records = _dropRecords(accesses, o.details);
        (o.writes,) = netStorageWrites(accesses);
        o.events = _pairEvents(vm.getRecordedLogs());
        if (!o.ok) return;
        assertEq(o.records, o.details.length, "each detail returned is recorded once");
        OrderBook.keepAll(address(pair), o.details);
        o.orders = _orders(firstId, count);
    }

    function _batch(OrderPlacement[] memory entries) internal returns (Outcome memory o_) {
        uint256 firstId = pair.getNextOrderId();
        _start();
        vm.prank(maker);
        bytes memory ret;
        (o_.ok, ret) = address(pair).call(abi.encodeCall(IUniPoolPairCore.placeOrders, (entries, address(0))));
        if (o_.ok) (, o_.details) = abi.decode(ret, (uint256, bytes[]));
        _stop(o_, firstId, pair.getNextOrderId() - firstId);
    }

    function _singles(OrderPlacement[] memory entries) internal returns (Outcome memory o_) {
        uint256 firstId = pair.getNextOrderId();
        _start();
        o_.ok = true;
        o_.details = new bytes[](entries.length);
        for (uint256 i; i < entries.length && o_.ok; ++i) {
            OrderPlacement memory e = entries[i];
            vm.prank(maker);
            bytes memory ret;
            (o_.ok, ret) = address(pair)
                .call(
                    abi.encodeCall(
                        IUniPoolPairCore.placeOrder, (e.inputIsToken0, e.tick, e.inputAmount, e.isLent, address(0))
                    )
                );
            if (o_.ok) (,, o_.details[i]) = abi.decode(ret, (uint256, uint128, bytes));
        }
        _stop(o_, firstId, entries.length);
    }

    function _assertSame(OrderPlacement[] memory entries, string memory label, bool mustLand, Tally memory t)
        internal
        returns (bool landed_)
    {
        uint256 snap = vm.snapshotState();
        uint256 firstId = pair.getNextOrderId();
        Outcome memory batch = _batch(entries);
        if (batch.ok) {
            assertEq(pair.getNextOrderId(), firstId + entries.length, label);
            _assertPoolNotShort(label);
        }
        vm.revertToState(snap);
        Outcome memory singles = _singles(entries);
        vm.revertToState(snap);
        assertEq(batch.ok, singles.ok, string.concat(label, ": the batch lands exactly when every single does"));
        if (mustLand) assertTrue(batch.ok, string.concat(label, ": lands"));
        ++t.compared;
        landed_ = batch.ok;
        if (!landed_) return landed_;
        assertEq(batch.writes, singles.writes, string.concat(label, ": the same storage"));
        assertEq(batch.events, singles.events, string.concat(label, ": the same order events"));
        assertEq(batch.orders, singles.orders, string.concat(label, ": the same orders in the records"));
        assertLe(batch.records, singles.records, string.concat(label, ": no more records than the singles"));
        ++t.landed;
        if (entries[0].isLent) ++t.lent;
    }

    function _fillWhole(bool isToken0Out, int24 tick) internal {
        (, uint128 used) = pair.quoteFillTick(isToken0Out, tick, FILL_ALL);
        vm.prank(taker);
        pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out, tick: tick, amountIn: used + used / 100 + 1, amountOut: 0, to: taker
            })
        );
    }

    function _fillPart(bool isToken0Out, int24 tick) internal {
        (, uint128 used) = pair.quoteFillTick(isToken0Out, tick, FILL_ALL);
        vm.prank(taker);
        pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: used / 3, amountOut: 0, to: taker })
        );
    }

    function _rest(OrderPlacement[] memory entries, bool isLent) internal returns (bool ok_) {
        ok_ = true;
        for (uint256 i; i < entries.length && ok_; ++i) {
            vm.prank(maker2);
            try pair.placeOrder(entries[i].inputIsToken0, entries[i].tick, SIZE, isLent, address(0)) returns (
                uint256, uint128, bytes memory batch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            } catch {
                ok_ = false;
            }
        }
        _nextBlock();
    }

    function _cells(OrderPlacement[] memory entries) internal {
        vm.startPrank(maker2);
        for (uint256 i; i < entries.length; ++i) {
            bool isToken0 = entries[i].inputIsToken0;
            pair.placeLiquidity(entries[i].tick, isToken0 ? SIZE : 0, isToken0 ? 0 : SIZE, 0, address(0));
        }
        vm.stopPrank();
        _nextBlock();
    }

    function _plainShapes(string memory at, Tally memory t) internal {
        _assertSame(_shape(BELOW, 12, 1, false, NEAR), string.concat(at, ": ladder below"), true, t);
        _assertSame(_shape(ABOVE, 12, 1, false, NEAR), string.concat(at, ": ladder above"), true, t);
        _assertSame(_shape(GRID, 12, 1, false, NEAR), string.concat(at, ": grid"), true, t);
        _assertSame(_shape(ABOVE, 6, 10, false, NEAR), string.concat(at, ": ladder above, every 10 ticks"), true, t);
        _assertSame(_shape(GRID, 6, 256, false, NEAR), string.concat(at, ": grid, every 256 ticks"), true, t);
    }

    function _lentShapes(string memory at, Tally memory t) internal {
        _assertSame(_shape(ABOVE, 6, 1, true, NEAR), string.concat(at, ": lent ladder above"), false, t);
        _assertSame(_shape(BELOW, 6, 1, true, NEAR), string.concat(at, ": lent ladder below"), false, t);
        _assertSame(_shape(GRID, 6, 1, true, NEAR), string.concat(at, ": lent grid"), false, t);
    }

    function _populatedShapes(string memory at, Tally memory t) internal {
        uint256 root = vm.snapshotState();
        OrderPlacement[] memory plain = _shape(GRID, 8, 1, false, NEAR);
        assertTrue(_rest(plain, false), string.concat(at, ": the plain orders rest"));
        _assertSame(plain, string.concat(at, ": grid on resting plain orders"), true, t);
        vm.revertToState(root);
        OrderPlacement[] memory lent = _shape(GRID, 6, 1, true, NEAR);
        if (_rest(lent, true)) _assertSame(lent, string.concat(at, ": lent grid on resting lent orders"), false, t);
        vm.revertToState(root);
    }

    function _reopenedShapes(string memory at, Tally memory t) internal {
        uint256 root = vm.snapshotState();
        OrderPlacement[] memory plain = _shape(GRID, 4, 1, false, NEAR);
        assertTrue(_rest(plain, false), string.concat(at, ": the plain orders rest"));
        uint256 firstId = pair.getNextOrderId() - plain.length;
        for (uint256 i; i < plain.length; ++i) {
            if (i % 2 == 0) _fillWhole(plain[i].inputIsToken0, plain[i].tick);
            else _fillPart(plain[i].inputIsToken0, plain[i].tick);
        }
        _nextBlock();
        _assertSame(plain, string.concat(at, ": grid on consumed and partly filled ticks"), false, t);
        vm.startPrank(maker2);
        for (uint256 i = 1; i < plain.length; i += 2) {
            pair.cancelOrder(firstId + i, 0, false, address(0));
        }
        vm.stopPrank();
        _nextBlock();
        _assertSame(plain, string.concat(at, ": grid on emptied ticks that kept their accumulator"), false, t);
        vm.revertToState(root);
    }

    function _potShapes(string memory at, Tally memory t) internal {
        uint256 root = vm.snapshotState();
        OrderPlacement[] memory plain = _shape(GRID, 6, 1, false, FAR);
        _cells(plain);
        if (_assertSame(plain, string.concat(at, ": grid on fresh cells"), false, t)) ++t.pots;
        for (uint256 i; i < plain.length; ++i) {
            _fillWhole(plain[i].inputIsToken0, plain[i].tick);
        }
        _nextBlock();
        if (_assertSame(plain, string.concat(at, ": grid on drained cells"), false, t)) ++t.pots;
        vm.revertToState(root);
    }

    function _mixedShape(string memory at) internal {
        OrderPlacement[] memory entries = _shape(GRID, 8, 1, false, NEAR);
        entries[1].isLent = true;
        entries[2].isLiquidity = true;
        entries[2].amount0Max = SIZE;
        entries[5].isLiquidity = true;
        entries[5].amount1Max = SIZE;
        uint256 snap = vm.snapshotState();
        uint256 firstId = pair.getNextOrderId();
        Outcome memory batch = _batch(entries);
        if (batch.ok) {
            assertEq(pair.getNextOrderId(), firstId + 6, string.concat(at, ": six orders booked"));
            _assertPoolNotShort(at);
        }
        vm.revertToState(snap);
    }

    function _onEveryCurveAt(uint24 tier) internal returns (Tally memory t_) {
        CurvePreset[] memory curves = CurvePresets.every();
        for (uint256 i; i < curves.length; ++i) {
            _open(curves[i], tier);
            string memory at = string.concat(curves[i].name, ", tier ", vm.toString(uint256(tier)));
            _plainShapes(at, t_);
            _lentShapes(at, t_);
            _populatedShapes(at, t_);
            _reopenedShapes(at, t_);
            _potShapes(at, t_);
            _mixedShape(at);
        }
    }

    function test_placeOrders_equalsSingles_everyCurve_onePercentGrid() public {
        Tally memory t = _onEveryCurveAt(OnePercentGrid.TIER);
        assertGe(t.compared, 130, "thirteen shapes or more on each of the ten curves");
        assertGt(t.lent, 0, "a lent shape lands");
        assertGt(t.pots, 0, "a shape on cells lands");
    }

    function test_placeOrders_equalsSingles_everyCurve_finestGrid() public {
        Tally memory t = _onEveryCurveAt(FINEST_TIER);
        assertGe(t.compared, 130, "thirteen shapes or more on each of the ten curves");
        assertGt(t.lent, 0, "a lent shape lands");
        assertGt(t.pots, 0, "a shape on cells lands");
    }

    function _fill(bool isToken0Out, int24 tick, bool whole) internal {
        (, uint128 used) = pair.quoteFillTick(isToken0Out, tick, FILL_ALL);
        vm.prank(taker);
        pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out,
                tick: tick,
                amountIn: whole ? used + used / 100 + 1 : used / 3,
                amountOut: 0,
                to: taker
            })
        );
    }

    function _version(Case memory p, int24 tick) internal view returns (uint256 version_) {
        version_ = p.lent ? pair.getExecTickVersion(tick, p.isToken0) : pair.getExecTickVersionDead(tick, p.isToken0);
    }

    function _bucket(Case memory p, int24 tick) internal view returns (bytes memory bucket_) {
        ExecBucket memory b = p.lent ? pair.getExecBucket(tick, p.isToken0) : pair.getExecBucketDead(tick, p.isToken0);
        bucket_ = abi.encode(b);
    }

    function _admitsLent(Case memory p) internal view returns (bool admits_) {
        (uint256 consumedOnTick, uint256 inRange) = pair.getAvailableLentOrder(p.consumed, p.isToken0);
        (uint256 restingOnTick,) = pair.getAvailableLentOrder(p.resting, p.isToken0);
        admits_ = consumedOnTick >= SIZE && restingOnTick >= SIZE && inRange >= 2 * SIZE;
    }

    function _consumeOneTickOfASlot(Case memory p, string memory at, VersionTally memory t) internal {
        if (p.lent && !_admitsLent(p)) return;
        uint256 root = vm.snapshotState();
        vm.prank(maker2);
        (uint256 restingId,) = pair.placeOrderTracked(p.isToken0, p.resting, SIZE, p.lent, address(0));
        bytes memory restingBucket = _bucket(p, p.resting);
        uint256[ROUNDS] memory ids;
        for (uint256 k; k < ROUNDS; ++k) {
            vm.prank(maker);
            (ids[k],) = pair.placeOrderTracked(p.isToken0, p.consumed, SIZE, p.lent, address(0));
            _fill(p.isToken0, p.consumed, true);
            assertEq(_version(p, p.consumed), k + 1, string.concat(at, ": a whole fill bumps the consumed tick"));
            assertEq(_version(p, p.resting), 0, string.concat(at, ": its slot neighbour keeps its version"));
            assertEq(_bucket(p, p.resting), restingBucket, string.concat(at, ": and its bucket"));
        }
        assertEq(pair.getExecTickVersion(p.consumed, p.isToken0), p.lent ? ROUNDS : 0, at);
        assertEq(pair.getExecTickVersionDead(p.consumed, p.isToken0), p.lent ? 0 : ROUNDS, at);
        _fill(p.isToken0, p.resting, false);
        assertEq(_version(p, p.resting), 0, string.concat(at, ": a partial fill keeps the version"));
        _fill(p.isToken0, p.resting, true);
        assertEq(_version(p, p.resting), 1, string.concat(at, ": the neighbour bumps on its own"));
        assertEq(_version(p, p.consumed), ROUNDS, string.concat(at, ": the consumed tick keeps its version"));
        vm.startPrank(maker);
        for (uint256 k; k < ROUNDS; ++k) {
            pair.collectOrder(ids[k], maker);
            assertEq(pair.getOrder(ids[k]).owner, address(0), string.concat(at, ": a filled order settles"));
        }
        vm.stopPrank();
        vm.prank(maker2);
        pair.collectOrder(restingId, maker2);
        assertEq(pair.getOrder(restingId).owner, address(0), string.concat(at, ": the neighbour's order settles"));
        _assertPoolNotShort(at);
        vm.revertToState(root);
        if (p.lent) ++t.lent;
        else ++t.plain;
    }

    function _even(int24 tick) internal pure returns (int24 even_) {
        even_ = tick % 2 == 0 ? tick : tick - 1;
    }

    function _versionsOnEveryCurveAt(uint24 tier) internal returns (VersionTally memory t_) {
        CurvePreset[] memory curves = CurvePresets.every();
        for (uint256 i; i < curves.length; ++i) {
            uint256 root = vm.snapshotState();
            _onCurve(curves[i], tier);
            int24 spot = _spotTick();
            assertGt(spot, 8, "the spot sits above the ticks around zero");
            int24 below = _even(spot - 6);
            int24 above = _even(spot + 7);
            string memory at = string.concat(curves[i].name, ", tier ", vm.toString(uint256(tier)));
            for (uint256 lent; lent < 2; ++lent) {
                bool isLent = lent == 1;
                _consumeOneTickOfASlot(
                    Case({ isToken0: true, consumed: below, resting: below + 1, lent: isLent }),
                    string.concat(at, ", even below"),
                    t_
                );
                _consumeOneTickOfASlot(
                    Case({ isToken0: true, consumed: below + 1, resting: below, lent: isLent }),
                    string.concat(at, ", odd below"),
                    t_
                );
                _consumeOneTickOfASlot(
                    Case({ isToken0: false, consumed: above, resting: above + 1, lent: isLent }),
                    string.concat(at, ", even above"),
                    t_
                );
                _consumeOneTickOfASlot(
                    Case({ isToken0: false, consumed: above + 1, resting: above, lent: isLent }),
                    string.concat(at, ", odd above"),
                    t_
                );
                _consumeOneTickOfASlot(
                    Case({ isToken0: true, consumed: -2, resting: -1, lent: isLent }), string.concat(at, ", -2"), t_
                );
                _consumeOneTickOfASlot(
                    Case({ isToken0: true, consumed: -1, resting: -2, lent: isLent }), string.concat(at, ", -1"), t_
                );
            }
            vm.revertToState(root);
        }
    }

    function test_sharedSlot_eachTickBumpsOnItsOwn_onePercentGrid() public {
        VersionTally memory t = _versionsOnEveryCurveAt(OnePercentGrid.TIER);
        assertEq(t.plain, 60, "every plain case on every curve");
        assertGt(t.lent, 0, "a lent case lands");
    }

    function test_sharedSlot_eachTickBumpsOnItsOwn_finestGrid() public {
        VersionTally memory t = _versionsOnEveryCurveAt(FINEST_TIER);
        assertEq(t.plain, 60, "every plain case on every curve");
        assertGt(t.lent, 0, "a lent case lands");
    }
}
