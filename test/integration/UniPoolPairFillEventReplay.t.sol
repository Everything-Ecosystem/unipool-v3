// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    ExecBucket,
    ExecBucketData,
    ExecBucketRescaledData,
    FillTickParams,
    FlipCell,
    FrontReason,
    LoanParams,
    OrderCancelledData,
    OrderCollectedData,
    OrderFilledData,
    OrderPlacedData,
    SwapParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { ExecBucketReplay } from "../utils/ExecBucketReplay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairClosedSlotFixture } from "./UniPoolPairClosedSlotFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairFillEventReplayTest is UniPoolPairClosedSlotFixture {
    struct Row {
        uint256 remainingFactor;
        uint256 count;
        uint256 scale;
        uint256 orderNormShares;
        uint256 orderFixedNorm;
        uint256 restingShares;
        uint256 orderYieldPrincipalNorm;
        uint256 outputOwed;
        uint256 filledYieldValue;
        uint256 yieldFillAcc;
        uint256 potNorm;
    }

    struct Key {
        bool isToken0;
        bool isLent;
        int24 tick;
    }

    struct Ledgers {
        uint256 orderBalance;
        uint256 lentOrderTotal;
        uint256 fillClaimsOwed;
        int256 frontedYield;
    }

    struct Coverage {
        uint256 partials;
        uint256 closes;
        uint256 drains;
        uint256 lentFills;
        uint256 deadFills;
        uint256 token0Fills;
        uint256 token1Fills;
        uint256 flips;
        uint256 fillFronts;
        uint256 rescales;
        uint256 fillTicks;
        uint256 deposits;
    }

    struct CallMarks {
        uint256 lastFill;
        uint256 fills;
        uint256 ledgerEvents;
        uint256 ledgerAt;
        uint256 fillFronts;
        uint256 frontAt;
    }

    mapping(bool => mapping(bool => mapping(uint256 => Row))) internal rows;
    mapping(bool => mapping(bool => mapping(int24 => uint232))) internal versionOf;
    mapping(bool => mapping(bool => mapping(int24 => bool))) internal keyed;
    Key[] internal keys;
    mapping(bool => Ledgers) internal ledgers;
    mapping(int24 => FlipCell) internal cells;
    mapping(int24 => bool) internal cellKeyed;
    int24[] internal cellKeys;
    Coverage internal cov;

    function _key(bool isToken0, bool isLent, int24 tick) internal {
        if (keyed[isToken0][isLent][tick]) return;
        keyed[isToken0][isLent][tick] = true;
        keys.push(Key({ isToken0: isToken0, isLent: isLent, tick: tick }));
    }

    function _split(uint256 id) internal returns (int24 tick_, uint232 version_) {
        tick_ = int24(int256(id) >> 232);
        version_ = uint232(id);
        assertEq(TickId.unwrap(Ticks._calcTickId(tick_, version_)), id, "the bucket key splits into tick and version");
    }

    function _row(bool isToken0, bool isLent, uint256 id) internal returns (Row storage row_) {
        (int24 tick, uint232 version) = _split(id);
        _key(isToken0, isLent, tick);
        if (version > versionOf[isToken0][isLent][tick]) versionOf[isToken0][isLent][tick] = version;
        row_ = rows[isToken0][isLent][id];
    }

    function _onPlaced(OrderPlacedData memory d) internal {
        Row storage r = _row(d.inputIsToken0, d.isLent, TickId.unwrap(d.bucketTickId));
        r.remainingFactor = d.remainingFactor;
        r.count = d.count;
        r.filledYieldValue = d.filledYieldValue;
        if (d.isLent) {
            r.orderNormShares = d.orderNormShares;
            r.restingShares = d.restingShares;
            r.orderYieldPrincipalNorm = d.orderYieldPrincipalNorm;
        } else {
            r.orderFixedNorm = d.orderFixedNorm;
        }
        ledgers[d.inputIsToken0].orderBalance = d.orderBalanceAfter;
        ledgers[d.inputIsToken0].lentOrderTotal = d.lentOrderTotalAfter;
    }

    function _onSnapshot(uint256 id, ExecBucketData memory d) internal {
        Row storage r = _row(d.inputIsToken0, d.isLent, id);
        r.remainingFactor = d.remainingFactor;
        r.count = d.count;
        r.orderNormShares = d.orderNormShares;
        r.orderFixedNorm = d.orderFixedNorm;
        r.restingShares = d.restingShares;
        r.orderYieldPrincipalNorm = d.orderYieldPrincipalNorm;
        r.outputOwed = d.outputOwed;
        r.filledYieldValue = d.filledYieldValue;
        r.yieldFillAcc = d.yieldFillAcc;
        r.potNorm = d.potNorm;
    }

    function _onFill(uint256 id, OrderFilledData memory d) internal {
        Row storage r = _row(d.inputIsToken0, d.isLent, id);
        (int24 tick, uint232 version) = _split(id);
        if (!d.massClosed && d.remainingFactorAfter == 0) {
            delete rows[d.inputIsToken0][d.isLent][id];
            cov.drains++;
        } else {
            r.remainingFactor = d.remainingFactorAfter;
            r.outputOwed = d.outputOwedAfter;
            r.filledYieldValue = d.filledYieldValueAfter;
            r.yieldFillAcc = d.yieldFillAccAfter;
            r.restingShares = d.restingSharesAfter;
            if (d.massClosed) {
                versionOf[d.inputIsToken0][d.isLent][tick] = version + 1;
                cov.closes++;
            } else {
                cov.partials++;
            }
        }
        if (d.isLent) cov.lentFills++;
        else cov.deadFills++;
        if (d.inputIsToken0) cov.token0Fills++;
        else cov.token1Fills++;
    }

    function _onRescale(uint256 id, ExecBucketRescaledData memory d) internal {
        Row storage r = _row(d.inputIsToken0, d.isLent, id);
        r.scale = d.scale;
        r.remainingFactor = d.remainingFactor;
        if (d.isLent) {
            r.orderNormShares = d.orderNormShares;
            r.orderYieldPrincipalNorm = d.orderYieldPrincipalNorm;
        } else {
            r.orderFixedNorm = d.orderFixedNorm;
            r.potNorm = d.potNorm;
        }
        cov.rescales++;
    }

    function _onLedgers(bytes memory data) internal {
        (bool inputIsToken0, uint128 orderBalance, uint128 lentOrderTotal, uint256 fillClaimsOwed) =
            abi.decode(data, (bool, uint128, uint128, uint256));
        ledgers[inputIsToken0].orderBalance = orderBalance;
        ledgers[inputIsToken0].lentOrderTotal = lentOrderTotal;
        ledgers[!inputIsToken0].fillClaimsOwed = fillClaimsOwed;
    }

    function _onFronted(bytes memory data) internal returns (bool fill_) {
        (bool isToken0, FrontReason reason, uint128 fronted, int128 after_) =
            abi.decode(data, (bool, FrontReason, uint128, int128));
        assertEq(
            int256(after_) - ledgers[isToken0].frontedYield,
            int256(uint256(fronted)),
            "the booking's amount is the ledger's rise"
        );
        ledgers[isToken0].frontedYield = after_;
        fill_ = reason == FrontReason.FILL;
    }

    function _onUnwound(bytes memory data) internal {
        (bool isToken0,, int128 after_,) = abi.decode(data, (bool, uint128, int128, bool));
        ledgers[isToken0].frontedYield = after_;
    }

    function _onFlipped(Vm.Log memory log) internal {
        bool fromToken0 = log.topics[2] != bytes32(0);
        (uint128 flippedValue,,) = abi.decode(log.data, (uint128, uint128, uint232));
        ledgers[!fromToken0].orderBalance += flippedValue;
        cov.flips++;
    }

    function _cell(bytes32 topic) internal returns (FlipCell storage cell_) {
        int24 tick = int24(int256(uint256(topic)));
        cell_ = cells[tick];
        if (!cellKeyed[tick]) {
            cellKeyed[tick] = true;
            cellKeys.push(tick);
        }
    }

    function _onCell(Vm.Log memory log) internal {
        FlipCell storage c = _cell(log.topics[1]);
        (c.totalShares, c.idle0, c.idle1, c.generation) = abi.decode(log.data, (uint128, uint128, uint128, uint64));
    }

    function _onDeposited(Vm.Log memory log) internal {
        FlipCell storage c = _cell(log.topics[2]);
        uint128 amount0;
        uint128 amount1;
        (amount0, amount1,,, c.generation, c.totalShares, c.idle0, c.idle1) =
            abi.decode(log.data, (uint128, uint128, uint128, uint128, uint64, uint128, uint128, uint128));
        ledgers[true].orderBalance += amount0;
        ledgers[false].orderBalance += amount1;
        cov.deposits++;
    }

    function _onSettled(uint256 id, bytes memory data) internal {
        (bool inputIsToken0, bool isLent, uint64 count, uint256 outputOwed, uint256 filledYieldValue) =
            abi.decode(data, (bool, bool, uint64, uint256, uint256));
        Row storage r = _row(inputIsToken0, isLent, id);
        (r.count, r.outputOwed, r.filledYieldValue) = (count, outputOwed, filledYieldValue);
    }

    function _onOutputOwed(uint256 id, bytes memory data) internal {
        (bool inputIsToken0, bool isLent, uint256 outputOwed) = abi.decode(data, (bool, bool, uint256));
        _row(inputIsToken0, isLent, id).outputOwed = outputOwed;
    }

    function _apply(Vm.Log memory log, uint256 i, CallMarks memory m) internal {
        bytes32 sig = log.topics[0];
        if (sig == IUniPoolPairCore.OrderPlaced.selector) {
            _onPlaced(abi.decode(log.data, (OrderPlacedData)));
        } else if (sig == IUniPoolPairCore.ExecBucketUpdated.selector) {
            _onSnapshot(uint256(log.topics[1]), abi.decode(log.data, (ExecBucketData)));
        } else if (sig == IUniPoolPairCore.ExecBucketPotUpdated.selector) {
            _onSnapshot(uint256(log.topics[1]), ExecBucketReplay.potSnapshot(log.data));
        } else if (sig == IUniPoolPairCore.OrderFilled.selector) {
            _onFill(uint256(log.topics[1]), abi.decode(log.data, (OrderFilledData)));
            (m.lastFill, m.fills) = (i, m.fills + 1);
        } else if (sig == IUniPoolPairCore.ExecBucketRescaled.selector) {
            _onRescale(uint256(log.topics[1]), abi.decode(log.data, (ExecBucketRescaledData)));
        } else if (sig == IUniPoolPairCore.FillLedgersUpdated.selector) {
            _onLedgers(log.data);
            (m.ledgerAt, m.ledgerEvents) = (i, m.ledgerEvents + 1);
        } else if (sig == IUniPoolPairCore.YieldFronted.selector) {
            if (_onFronted(log.data)) (m.frontAt, m.fillFronts) = (i, m.fillFronts + 1);
        } else if (sig == IUniPoolPairCore.FrontingUnwound.selector) {
            _onUnwound(log.data);
        } else if (sig == IUniPoolPairCore.OrderFlipped.selector) {
            _onFlipped(log);
        } else if (sig == IUniPoolPairCore.FlipCellUpdated.selector) {
            _onCell(log);
        } else if (sig == IUniPoolPairCore.LiquidityDeposited.selector) {
            _onDeposited(log);
        } else if (sig == IUniPoolPairCore.ClosedSlotSettled.selector) {
            _onSettled(uint256(log.topics[1]), log.data);
        } else if (sig == IUniPoolPairCore.OutputOwedUpdated.selector) {
            _onOutputOwed(uint256(log.topics[1]), log.data);
        } else if (sig == IUniPoolPairCore.OrderCollected.selector) {
            OrderCollectedData memory c = abi.decode(log.data, (OrderCollectedData));
            ledgers[!c.inputIsToken0].fillClaimsOwed = c.fillClaimsOwedAfter;
        } else if (sig == IUniPoolPairCore.OrderCancelled.selector) {
            OrderCancelledData memory c = abi.decode(log.data, (OrderCancelledData));
            ledgers[c.inputIsToken0].orderBalance = c.orderBalanceAfter;
            ledgers[c.inputIsToken0].lentOrderTotal = c.lentOrderTotalAfter;
        }
    }

    function _replay(string memory where) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        CallMarks memory m;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            _apply(logs[i], i, m);
        }
        if (m.fills != 0) {
            assertEq(m.ledgerEvents, 1, string.concat("one FillLedgersUpdated per filling call @", where));
            assertGt(m.ledgerAt, m.lastFill, string.concat("the ledgers follow the call's last fill @", where));
        } else {
            assertEq(m.ledgerEvents, 0, string.concat("no fill, no FillLedgersUpdated @", where));
        }
        assertLe(m.fillFronts, 1, string.concat("at most one FILL booking per call @", where));
        if (m.fillFronts != 0) {
            assertGt(m.frontAt, m.lastFill, string.concat("the FILL booking follows the call's last fill @", where));
            cov.fillFronts++;
        }
        _compare(where);
        _checkAll(where);
    }

    function _assertRow(Row storage r, ExecBucket memory b, bool live, string memory where) internal view {
        assertEq(b.count, r.count, string.concat("count @", where));
        assertEq(b.scale, r.scale, string.concat("scale @", where));
        assertEq(b.outputOwed, r.outputOwed, string.concat("outputOwed @", where));
        assertEq(b.filledYieldValue, r.filledYieldValue, string.concat("filledYieldValue @", where));
        assertEq(b.yieldFillAcc, r.yieldFillAcc, string.concat("yieldFillAcc @", where));
        assertEq(b.restingShares, r.restingShares, string.concat("restingShares @", where));
        if (!live) return;
        assertEq(b.remainingFactor, r.remainingFactor, string.concat("remainingFactor @", where));
        assertEq(b.orderNormShares, r.orderNormShares, string.concat("orderNormShares @", where));
        assertEq(b.orderFixedNorm, r.orderFixedNorm, string.concat("orderFixedNorm @", where));
        assertEq(b.orderYieldPrincipalNorm, r.orderYieldPrincipalNorm, string.concat("principalNorm @", where));
        assertEq(b.potNorm, r.potNorm, string.concat("potNorm @", where));
    }

    function _closedSlot(Key memory k, uint232 version) internal view returns (ExecBucket memory b_) {
        if (k.isToken0) {
            b_ = k.isLent
                ? pair.getExecBucket0AtVersion(k.tick, version)
                : pair.getExecBucketDead0AtVersion(k.tick, version);
        } else {
            b_ = k.isLent
                ? pair.getExecBucket1AtVersion(k.tick, version)
                : pair.getExecBucketDead1AtVersion(k.tick, version);
        }
    }

    function _compareKey(Key memory k, string memory where) internal view {
        IUniPoolPair v = _views();
        uint232 current =
            k.isLent ? v.getExecTickVersion(k.tick, k.isToken0) : v.getExecTickVersionDead(k.tick, k.isToken0);
        assertEq(current, versionOf[k.isToken0][k.isLent][k.tick], string.concat("version @", where));
        ExecBucket memory live =
            k.isLent ? v.getExecBucket(k.tick, k.isToken0) : v.getExecBucketDead(k.tick, k.isToken0);
        _assertRow(
            rows[k.isToken0][k.isLent][TickId.unwrap(Ticks._calcTickId(k.tick, current))],
            live,
            true,
            string.concat("current slot @", where)
        );
        for (uint232 old; old < current; ++old) {
            _assertRow(
                rows[k.isToken0][k.isLent][TickId.unwrap(Ticks._calcTickId(k.tick, old))],
                _closedSlot(k, old),
                false,
                string.concat("closed slot @", where)
            );
        }
    }

    function _compare(string memory where) internal view {
        for (uint256 i; i < keys.length; ++i) {
            _compareKey(keys[i], where);
        }
        IUniPoolPair v = _views();
        for (uint256 side; side < 2; ++side) {
            bool isToken0 = side == 0;
            (uint128 orderBalance,,, uint128 lentOrderTotal,, uint256 fillClaimsOwed) = v.getSideLedger(isToken0);
            assertEq(orderBalance, ledgers[isToken0].orderBalance, string.concat("orderBalance @", where));
            assertEq(lentOrderTotal, ledgers[isToken0].lentOrderTotal, string.concat("lentOrderTotal @", where));
            assertEq(fillClaimsOwed, ledgers[isToken0].fillClaimsOwed, string.concat("fillClaimsOwed @", where));
            assertEq(v.getFrontedYield(isToken0), ledgers[isToken0].frontedYield, string.concat("fronted @", where));
        }
        for (uint256 i; i < cellKeys.length; ++i) {
            FlipCell memory c = v.getFlipCell(cellKeys[i]);
            FlipCell storage r = cells[cellKeys[i]];
            assertEq(c.totalShares, r.totalShares, string.concat("cell shares @", where));
            assertEq(c.generation, r.generation, string.concat("cell generation @", where));
            assertEq(c.idle0, r.idle0, string.concat("cell idle0 @", where));
            assertEq(c.idle1, r.idle1, string.concat("cell idle1 @", where));
        }
    }

    function _discardTheRevertedCallsLogs() internal {
        vm.getRecordedLogs();
    }

    function _tryPlace(address who, bool inputIsToken0, int24 tick, uint128 size, bool lent) internal {
        (inputIsToken0 ? token0 : token1).mint(who, size);
        vm.prank(who);
        try pair.placeOrder(inputIsToken0, tick, size, lent, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _trackSlotTick(tick);
        } catch {
            _discardTheRevertedCallsLogs();
        }
        _replay("place");
    }

    function _tryCell(address who, int24 tick, uint128 amount0, uint128 amount1) internal {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.prank(who);
        try pair.placeLiquidity(tick, amount0, amount1, 0, address(0)) {
            _track(tick);
            _trackSlotTick(tick);
        } catch {
            _discardTheRevertedCallsLogs();
        }
        _replay("cell");
    }

    function _trySwap(bool isToken0Out, uint128 amountIn) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
        catch {
            _discardTheRevertedCallsLogs();
        }
        _replay("swap");
    }

    function _tryFillTick(bool isToken0Out, int24 tick, uint128 amountIn) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.prank(taker);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) {
            cov.fillTicks++;
        } catch {
            _discardTheRevertedCallsLogs();
        }
        _replay("fillTick");
    }

    function _openToken0Loan(uint128 borrowAmount) internal {
        pair.updateState();
        IUniPoolPair v = _views();
        (uint256 r0, uint256 r1) = v.getReserves();
        int24 tick = v.calcTickAtPrice(
            (r1 * WAD) / r0, v.getInterestMultiplier0(), v.previewYieldAccumulator(true), true
        ) + v.getTickBuffer() + 8;
        token1.mint(dave, 5_000_000e18);
        vm.prank(dave);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: borrowAmount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: dave,
                to: dave,
                callbackData: ""
            })
        );
    }

    function _seasonWithDebtOnBothSides() internal {
        vm.recordLogs();
        _replay("start");
        _leaveGenesis();
        _replay("genesis exit");
        _openToken1Loan(borrower, 20_000e18, 200);
        _openToken0Loan(20_000e18);
        _replay("loans");
    }

    function _bookOnBothSides(int24 spot, uint256 seed) internal {
        address[5] memory who = [maker, alice, bob, carol, dave];
        for (uint256 i; i < 4; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint128 size = uint128(5000e18 + r % 25_000e18);
            int24 below = spot - 1 - int24(uint24(i));
            int24 above = spot + 2 + int24(uint24(i));
            _tryPlace(who[i % 5], true, below, size, r % 3 != 0);
            _tryPlace(who[(i + 1) % 5], false, above, size / 2, (r >> 8) % 3 != 0);
            if ((r >> 16) % 2 == 0) _tryPlace(who[(i + 2) % 5], true, below, size / 3, (r >> 24) % 2 == 0);
            if ((r >> 32) % 2 == 0) _tryPlace(who[(i + 3) % 5], false, above, size / 4, (r >> 40) % 2 == 0);
        }
        _tryCell(alice, spot, 40_000e18 + uint128(seed % 1e18), 0);
        _tryCell(bob, spot + 1, 0, 20_000e18 + uint128((seed >> 64) % 1e18));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_replay_swapsAndFillsRebuildEveryTouchedSlotAndLedgerFromTheLogsAlone() public {
        _seasonWithDebtOnBothSides();
        int24 spot = _spotTick();
        _bookOnBothSides(spot, 7);
        _warp(120 days);
        pair.updateState();
        _replay("season");

        _trySwap(true, 60_000e18);
        _trySwap(true, 25_000e18);
        _tryFillTick(true, spot - 3, 9000e18);
        _trySwap(false, 260_000e18);
        _tryPlace(maker, true, spot - 1, 12_000e18, false);
        _tryPlace(alice, true, spot - 1, 12_000e18, true);
        _warp(30 days);
        _trySwap(true, 300_000e18);
        _tryFillTick(false, spot + 4, 40_000e18);
        _trySwap(false, 400_000e18);
        _trySwap(true, 500_000e18);

        assertGt(cov.partials, 0, "a partial fill");
        assertGt(cov.closes, 0, "a close");
        assertGt(cov.drains, 0, "a liquidity slot drained in place");
        assertGt(cov.lentFills, 0, "a lent fill");
        assertGt(cov.deadFills, 0, "a non-lent fill");
        assertGt(cov.token0Fills, 0, "a falling sweep");
        assertGt(cov.token1Fills, 0, "a rising sweep");
        assertGt(cov.flips, 0, "a liquidity cell flipped");
        assertGt(cov.fillFronts, 0, "a call booked its fills' growth");
        assertGt(cov.fillTicks, 0, "an external fill");
        assertGt(cov.deposits, 0, "a liquidity cell rebuilt from its deposit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_replay_swapsAndFillsRebuildEveryTouchedSlotAndLedgerFromTheLogsAlone(uint256 seed, uint8 rounds)
        public
    {
        _seasonWithDebtOnBothSides();
        int24 spot = _spotTick();
        _bookOnBothSides(spot, seed);
        _warp(1 days + seed % 200 days);
        pair.updateState();
        _replay("season");
        rounds = uint8(bound(rounds, 4, 14));
        for (uint256 i; i < rounds; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "round", i)));
            uint256 op = r % 8;
            uint128 amount = uint128(1000e18 + (r >> 8) % 400_000e18);
            int24 now_ = _spotTick();
            if (op < 3) {
                _trySwap(true, amount);
            } else if (op < 6) {
                _trySwap(false, amount);
            } else if (op == 6) {
                bool down = (r >> 120) % 2 == 0;
                _tryFillTick(
                    down,
                    down ? now_ - int24(uint24((r >> 128) % 5)) : now_ + 1 + int24(uint24((r >> 128) % 5)),
                    amount / 4
                );
            } else {
                bool sellToken0 = (r >> 120) % 2 == 0;
                int24 tick =
                    sellToken0 ? now_ - 1 - int24(uint24((r >> 128) % 4)) : now_ + 2 + int24(uint24((r >> 128) % 4));
                _tryPlace(
                    sellToken0 ? carol : dave,
                    sellToken0,
                    tick,
                    uint128(2000e18 + (r >> 136) % 20_000e18),
                    (r >> 200) % 2 == 0
                );
            }
            if ((r >> 248) % 3 == 0) {
                _warp(1 hours + (r >> 216) % 30 days);
                pair.updateState();
                _replay("warp");
            }
        }
    }
}
