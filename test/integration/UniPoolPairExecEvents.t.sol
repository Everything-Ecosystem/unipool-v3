// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    ExecBucket,
    ExecBucketData,
    ExecBucketRescaledData,
    FillTickParams,
    OrderCancelledData,
    OrderCollectedData,
    OrderFilledData,
    OrderPlacedData,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { ExecBucketReplay } from "../utils/ExecBucketReplay.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairExecEventsTest is UniPoolPairFillFixture, BackingSurplusOracle {
    uint256 internal constant WALL = 50_000e18;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _place(int24 tick, uint128 amount, bool lent) internal returns (uint256 orderId) {
        token0.mint(maker, amount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _findLogs(Vm.Log[] memory logs, bytes32 selector) internal view returns (Vm.Log[] memory found) {
        uint256 n;
        found = new Vm.Log[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                found[n++] = logs[i];
            }
        }
        assembly {
            mstore(found, n)
        }
    }

    function _assertSnapshotMatches(ExecBucketData memory d, ExecBucket memory b, string memory label) internal pure {
        assertEq(d.remainingFactor, b.remainingFactor, string.concat(label, ": remainingFactor"));
        assertEq(d.count, b.count, string.concat(label, ": count"));
        assertEq(d.orderNormShares, b.orderNormShares, string.concat(label, ": orderNormShares"));
        assertEq(d.orderFixedNorm, b.orderFixedNorm, string.concat(label, ": orderFixedNorm"));
        assertEq(
            d.orderYieldPrincipalNorm, b.orderYieldPrincipalNorm, string.concat(label, ": orderYieldPrincipalNorm")
        );
        assertEq(d.outputOwed, b.outputOwed, string.concat(label, ": outputOwed"));
        assertEq(d.fixedOutputOwed, d.isLent ? 0 : b.outputOwed, string.concat(label, ": fixedOutputOwed"));
        assertEq(d.filledYieldValue, b.filledYieldValue, string.concat(label, ": filledYieldValue"));
        assertEq(d.yieldFillAcc, b.yieldFillAcc, string.concat(label, ": yieldFillAcc"));
        assertEq(d.potNorm, b.potNorm, string.concat(label, ": potNorm"));
    }

    function _applyPlacement(ExecBucketData memory row, OrderPlacedData memory d) internal pure {
        row.remainingFactor = d.remainingFactor;
        row.count = d.count;
        if (d.isLent) {
            row.orderNormShares = d.orderNormShares;
            row.restingShares = d.restingShares;
            row.orderYieldPrincipalNorm = d.orderYieldPrincipalNorm;
        } else {
            row.orderFixedNorm = d.orderFixedNorm;
        }
        row.filledYieldValue = d.filledYieldValue;
    }

    function _deposit(bool isToken0, int24 tick, uint128 amount) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(maker, amount);
        vm.startPrank(maker);
        token.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, isToken0 ? amount : 0, isToken0 ? 0 : amount, 0, address(0));
        vm.stopPrank();
    }

    function _assertFreshPotReplays(bool isToken0, int24 tick, string memory label) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(
            _findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length,
            0,
            string.concat(label, ": no full snapshot")
        );
        Vm.Log[] memory pots = _findLogs(logs, IUniPoolPairCore.ExecBucketPotUpdated.selector);
        assertEq(pots.length, 1, string.concat(label, ": one pot event"));
        IUniPoolPair views = IUniPoolPair(address(pair));
        TickId id = Ticks._calcTickId(tick, views.getExecTickVersionDead(tick, isToken0));
        assertEq(uint256(pots[0].topics[1]), TickId.unwrap(id), string.concat(label, ": the slot's key"));
        ExecBucketData memory d = ExecBucketReplay.potSnapshot(pots[0].data);
        assertEq(d.inputIsToken0, isToken0, string.concat(label, ": the slot's side"));
        _assertSnapshotMatches(d, views.getExecBucketDead(tick, isToken0), label);
    }

    function test_liquidity_aFreshSlotReportsItsPotAlone_whichReplaysAsTheGettersRead() public {
        int24 below = _spotTick() - 3;
        int24 above = _spotTick() + 3;
        vm.recordLogs();
        _deposit(true, below, uint128(WALL));
        _assertFreshPotReplays(true, below, "token0 booking");
        vm.recordLogs();
        _deposit(false, above, uint128(WALL));
        _assertFreshPotReplays(false, above, "token1 booking");
        vm.recordLogs();
        _deposit(true, below, uint128(WALL / 3));
        _assertFreshPotReplays(true, below, "top-up");
        vm.recordLogs();
        vm.prank(maker);
        pair.closeLiquidity(below, 0.5e18, address(0));
        _assertFreshPotReplays(true, below, "half redemption");
        vm.recordLogs();
        vm.prank(maker);
        pair.closeLiquidity(above, 1e18, address(0));
        _assertFreshPotReplays(false, above, "whole redemption");
        assertEq(IUniPoolPair(address(pair)).getExecBucketDead(above, false).potNorm, 0, "the last redeemer took it");
    }

    function test_placeOrder_emitsOrderPlacedWithTheJoinedBucket() public {
        int24 tick = _spotTick() - 3;
        vm.recordLogs();
        uint256 orderId = _place(tick, uint128(WALL), false);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory placed = _findLogs(logs, IUniPoolPairCore.OrderPlaced.selector);
        assertEq(placed.length, 1, "one OrderPlaced");
        assertEq(placed[0].topics[1], bytes32(uint256(uint160(maker))), "owner topic");
        assertEq(uint256(placed[0].topics[2]), orderId, "orderId topic");
        OrderPlacedData memory d = abi.decode(placed[0].data, (OrderPlacedData));
        assertTrue(d.inputIsToken0, "input side");
        assertFalse(d.isLent, "non-lent order");
        assertEq(TickId.unwrap(d.bucketTickId), TickId.unwrap(Ticks._calcTickId(tick, 0)), "fresh sub-bucket version 0");
        assertEq(d.priceB, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), "static price B");
        assertEq(d.inputAmount, uint128(WALL), "raw principal");
        assertEq(d.inputShares, 0, "no shares for a non-lent order");
        assertEq(d.entryFactor, RAY, "fresh bucket opens at the full factor");
        assertEq(d.yieldAccEntry, 0, "fresh acc");
        assertEq(d.orderBalanceAfter, pair.ledger0().orderBalance, "escrow aggregate snapshot");
        assertEq(d.lentOrderTotalAfter, 0, "no lent occupancy");

        assertEq(_findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length, 0, "no bucket snapshot");
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        assertEq(d.remainingFactor, b.remainingFactor, "joined factor");
        assertEq(d.count, b.count, "joined count");
        assertEq(d.orderFixedNorm, b.orderFixedNorm, "dead norm");
        assertEq(d.filledYieldValue, b.filledYieldValue, "custody mirror");
        assertEq(d.orderNormShares + d.restingShares + d.orderYieldPrincipalNorm, 0, "lent leg untouched");
    }

    function test_placeOrder_lentEmitsSharesAndOccupancy() public {
        int24 tick = _spotTick() - 3;
        vm.recordLogs();
        _place(tick, uint128(WALL), true);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool found, Vm.Log memory log) = _findLog(logs, IUniPoolPairCore.OrderPlaced.selector);
        assertTrue(found, "OrderPlaced emitted");
        OrderPlacedData memory d = abi.decode(log.data, (OrderPlacedData));
        assertTrue(d.isLent, "lent order");
        assertEq(d.inputShares, WALL, "genesis L == RAY: shares == amount");
        assertEq(d.lentOrderTotalAfter, WALL, "lent occupancy booked");

        (bool foundBucket,) = _findLog(logs, IUniPoolPairCore.ExecBucketUpdated.selector);
        assertFalse(foundBucket, "no bucket snapshot");
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(d.remainingFactor, b.remainingFactor, "joined factor");
        assertEq(d.count, b.count, "joined count");
        assertEq(d.orderNormShares, b.orderNormShares, "share norm");
        assertEq(d.restingShares, b.restingShares, "resting shares");
        assertEq(d.orderYieldPrincipalNorm, b.orderYieldPrincipalNorm, "yield principal norm");
        assertEq(d.filledYieldValue, b.filledYieldValue, "custody mirror");
        assertEq(d.orderFixedNorm, 0, "dead leg untouched");
    }

    function test_placeOrder_aPlainJoinBesideAPotReportsTheSlotsWholeNorm() public {
        int24 tick = _spotTick() - 1;
        address holder = address(0xCE11);
        token0.mint(holder, 400_000e18 + 4242);
        vm.startPrank(holder);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, 400_000e18 + 4242, 0, 0, address(0));
        vm.stopPrank();
        token1.mint(taker, 50_000e18 + 3);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 50_000e18 + 3, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        ExecBucket memory potOnly = IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        assertEq(potOnly.count, 0, "the slot holds the pot alone");
        assertLt(potOnly.remainingFactor, RAY, "the fill moved the pot's factor off RAY");
        _assertPlacedReportsTheSlot(tick, 20_000e18 + 77);
        _assertPlacedReportsTheSlot(tick, 30_000e18 + 1);
        _check("aPlainJoinBesideAPotReportsTheSlotsWholeNorm");
    }

    function _assertPlacedReportsTheSlot(int24 tick, uint128 amount) internal {
        vm.recordLogs();
        _place(tick, amount, false);
        (bool found, Vm.Log memory log) = _findLog(vm.getRecordedLogs(), IUniPoolPairCore.OrderPlaced.selector);
        assertTrue(found, "OrderPlaced emitted");
        OrderPlacedData memory d = abi.decode(log.data, (OrderPlacedData));
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        assertGt(b.potNorm, 0, "the pot rests on the joined slot");
        assertGt(b.orderFixedNorm, b.potNorm, "the view's whole norm holds the plain members beside the pot");
        assertEq(d.orderFixedNorm, b.orderFixedNorm, "the event reports the whole norm the view reads");
        assertEq(d.remainingFactor, b.remainingFactor, "joined factor");
        assertEq(d.count, b.count, "joined count");
        assertEq(d.filledYieldValue, b.filledYieldValue, "custody mirror");
    }

    function _findLog(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found, Vm.Log memory log) {
        Vm.Log[] memory all = _findLogs(logs, selector);
        if (all.length > 0) return (true, all[0]);
    }

    function _position(Vm.Log[] memory logs, bytes32 selector) internal view returns (uint256 at_, uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) (at_, count_) = (i, count_ + 1);
        }
    }

    function test_swapFill_emitsPerSubBucketFillsNonLentFirst() public {
        int24 tick = _spotTick() - 1;
        _place(tick, uint128(WALL), false);
        _place(tick, uint128(WALL), true);
        assertGt(IUniPoolPair(address(pair)).getExecBucket(tick, true).restingShares, 0, "the lent slot holds shares");

        vm.recordLogs();
        _swapToken0Out(300_000e18);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory fills = _findLogs(logs, IUniPoolPairCore.OrderFilled.selector);
        assertEq(fills.length, 2, "one OrderFilled per sub-bucket");
        OrderFilledData memory dead = abi.decode(fills[0].data, (OrderFilledData));
        OrderFilledData memory lent = abi.decode(fills[1].data, (OrderFilledData));
        assertFalse(dead.isLent, "non-lent sub-bucket fills first");
        assertTrue(lent.isLent, "lent sub-bucket fills second");
        assertEq(fills[0].topics[1], bytes32(TickId.unwrap(Ticks._calcTickId(tick, 0))), "dead sub-bucket key");
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertEq(dead.makerOutput, Sweep._outToIn(true, dead.filledInput, b, 1, 1), "fill at B");
        assertEq(dead.restingSharesAfter, 0, "no shares in the dead sub-bucket");
        assertEq(lent.restingSharesAfter, 0, "the lent slot consumed whole released its shares");

        (uint256 lastFill,) = _position(logs, IUniPoolPairCore.OrderFilled.selector);
        (uint256 ledgersAt, uint256 ledgerEvents) = _position(logs, IUniPoolPairCore.FillLedgersUpdated.selector);
        assertEq(ledgerEvents, 1, "one FillLedgersUpdated per swap");
        assertGt(ledgersAt, lastFill, "the ledgers follow the last fill");
        (bool inputIsToken0, uint128 orderBalance, uint128 lentOrderTotal, uint256 fillClaimsOwed) =
            abi.decode(logs[ledgersAt].data, (bool, uint128, uint128, uint256));
        assertTrue(inputIsToken0, "the filled makers sell token0");
        assertEq(fillClaimsOwed, pair.ledger1().fillClaimsOwed, "final output-side reservation snapshot");
        assertEq(orderBalance, pair.ledger0().orderBalance, "final escrow snapshot");
        assertEq(lentOrderTotal, pair.ledger0().lentOrderTotal, "final occupancy snapshot");

        assertEq(_findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length, 0, "no snapshot on a fill");
        assertTrue(dead.massClosed && lent.massClosed, "both sub-buckets fully consumed by the big swap");
        assertEq(dead.remainingFactorAfter + lent.remainingFactorAfter, 0, "a closed slot reports no resting factor");
        assertGt(dead.outputOwedAfter, 0, "closed slot keeps its pot for later collects");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "lent version bumped");
    }

    function test_swapFill_withoutAWallEmitsNoFillLedgers() public {
        vm.recordLogs();
        _swapToken0Out(1000e18);
        (, uint256 ledgerEvents) = _position(vm.getRecordedLogs(), IUniPoolPairCore.FillLedgersUpdated.selector);
        assertEq(ledgerEvents, 0, "a curve-only swap reports no fill ledgers");
    }

    function test_swapFill_partialNonLentReportsTheSlotAsItLeavesIt() public {
        int24 tick = _spotTick() - 1;
        _place(tick, uint128(400_000e18), false);
        vm.recordLogs();
        _swapToken0Out(150_000e18);
        _assertPartialFillsReportTheirSlot(tick, vm.getRecordedLogs());
    }

    function test_swapFill_partialLentReportsTheSlotAsItLeavesIt() public {
        int24 tick = _spotTick() - 1;
        _place(tick, uint128(400_000e18), true);
        vm.recordLogs();
        _swapToken0Out(150_000e18);
        _assertPartialFillsReportTheirSlot(tick, vm.getRecordedLogs());
    }

    /// @dev A fill emits no snapshot: its `OrderFilled` carries the filled sub-bucket's fields as the fill leaves
    /// them, which the slot's getter must agree with.
    function _assertPartialFillsReportTheirSlot(int24 tick, Vm.Log[] memory logs) internal view {
        assertEq(_findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length, 0, "no snapshot on a fill");
        Vm.Log[] memory fills = _findLogs(logs, IUniPoolPairCore.OrderFilled.selector);
        assertEq(fills.length, 1, "one sub-bucket filled");
        OrderFilledData memory d = abi.decode(fills[0].data, (OrderFilledData));
        assertFalse(d.massClosed, "a partial fill");
        ExecBucket memory b = d.isLent
            ? IUniPoolPair(address(pair)).getExecBucket(tick, true)
            : IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        assertEq(d.remainingFactorAfter, b.remainingFactor, "the factor as the fill leaves it");
        assertGt(d.remainingFactorAfter, 0, "still resting");
        assertEq(d.outputOwedAfter, b.outputOwed, "the pot after the accrual");
        assertEq(d.filledYieldValueAfter, b.filledYieldValue, "the custody mirror after the debit");
        assertEq(d.yieldFillAccAfter, b.yieldFillAcc, "the accumulator after the accrual");
        assertEq(d.restingSharesAfter, b.restingShares, "the share ledger after the release");
    }

    function test_collectOrder_emitsPostReanchorStateOnPartialFill() public {
        int24 tick = _spotTick() - 1;
        uint256 orderId = _place(tick, uint128(400_000e18), false);
        _swapToken0Out(150_000e18);

        vm.prank(maker);
        vm.recordLogs();
        pair.collectOrder(orderId, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory collected = _findLogs(logs, IUniPoolPairCore.OrderCollected.selector);
        assertEq(collected.length, 1, "one OrderCollected");
        assertEq(uint256(collected[0].topics[2]), orderId, "orderId topic");
        OrderCollectedData memory d = abi.decode(collected[0].data, (OrderCollectedData));
        assertFalse(d.pruned, "partial fill re-anchors, not prunes");
        assertGt(d.filledValueSettled, 0, "settled the filled portion");
        assertGt(d.collectedOutput, 0, "real output paid");
        assertEq(
            d.newInputAmount,
            IUniPoolPair(address(pair)).getOrder(orderId).inputAmount,
            "re-anchored principal matches storage"
        );
        assertEq(
            d.newInputShares,
            IUniPoolPair(address(pair)).getOrder(orderId).inputShares,
            "re-anchored shares match storage"
        );
        assertEq(
            d.newEntryFactor,
            IUniPoolPair(address(pair)).getOrder(orderId).entryFactor,
            "re-anchored factor matches storage"
        );
        assertEq(
            d.newYieldAccEntry,
            IUniPoolPair(address(pair)).getOrder(orderId).yieldAccEntry,
            "re-anchored acc matches storage"
        );

        (bool foundPot, Vm.Log memory plog) = _findLog(logs, IUniPoolPairCore.OutputOwedUpdated.selector);
        assertTrue(foundPot, "a non-zero draw reports the pot it drew from");
        assertEq(uint256(plog.topics[1]), TickId.unwrap(Ticks._calcTickId(tick, 0)), "the order's own slot");
        (bool potInputIsToken0, bool potIsLent, uint256 outputOwed) = abi.decode(plog.data, (bool, bool, uint256));
        assertTrue(potInputIsToken0, "input side (token0) carried on the pot update");
        assertFalse(potIsLent, "non-lent sub-bucket");
        assertEq(
            outputOwed, IUniPoolPair(address(pair)).getExecBucketDead(tick, true).outputOwed, "post-draw pot == storage"
        );
        assertEq(_findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length, 0, "a collect snapshots nothing");
    }

    function test_collectOrder_fullyFilledEmitsPrunedAndTheClosedSlotSettle() public {
        int24 tick = _spotTick() - 1;
        uint256 orderId = _place(tick, uint128(WALL), false);
        _swapToken0Out(300_000e18);
        assertEq(
            uint256(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true)),
            1,
            "sub-bucket mass-closed (fixture sanity)"
        );

        vm.prank(maker);
        vm.recordLogs();
        pair.collectOrder(orderId, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool found, Vm.Log memory log) = _findLog(logs, IUniPoolPairCore.OrderCollected.selector);
        assertTrue(found, "OrderCollected emitted");
        OrderCollectedData memory d = abi.decode(log.data, (OrderCollectedData));
        assertTrue(d.pruned, "fully filled prunes");
        assertEq(d.newInputAmount, 0, "no post-re-anchor state");
        assertEq(TickId.unwrap(d.bucketTickId), TickId.unwrap(Ticks._calcTickId(tick, 0)), "settled the closed slot");
        assertGt(d.collectedOutput, 0, "reserved output paid");

        (bool foundSettle, Vm.Log memory slog) = _findLog(logs, IUniPoolPairCore.ClosedSlotSettled.selector);
        assertTrue(foundSettle, "the closed slot reports the fields the settle moved");
        assertEq(uint256(slog.topics[1]), TickId.unwrap(Ticks._calcTickId(tick, 0)), "the closed slot");
        (bool sInputIsToken0, bool sIsLent, uint64 count, uint256 outputOwed, uint256 filledYieldValue) =
            abi.decode(slog.data, (bool, bool, uint64, uint256, uint256));
        assertTrue(sInputIsToken0, "input side (token0) carried on the settle");
        assertFalse(sIsLent, "non-lent sub-bucket");
        assertEq(count, 0, "the sole claimant settled");
        assertEq(outputOwed, 0, "sole maker drained the pot, the residue released");
        assertEq(filledYieldValue, 0, "the custody mirror released with the last claimant");
        assertEq(_findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length, 0, "no snapshot on a settle");
    }

    function test_cancelOrder_emitsAmountsAndTotalResetSnapshot() public {
        int24 tick = _spotTick() - 3;
        uint256 orderId = _place(tick, uint128(WALL), false);

        vm.prank(maker);
        vm.recordLogs();
        pair.cancelOrder(orderId, 0, false, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory cancels = _findLogs(logs, IUniPoolPairCore.OrderCancelled.selector);
        assertEq(cancels.length, 1, "one OrderCancelled");
        OrderCancelledData memory c = abi.decode(cancels[0].data, (OrderCancelledData));
        assertEq(TickId.unwrap(c.bucketTickId), TickId.unwrap(Ticks._calcTickId(tick, 0)), "sub-bucket key");
        assertTrue(c.inputIsToken0, "input side (token0) carried on the cancel");
        assertFalse(c.isLent, "non-lent order");
        assertEq(c.principalReturned, uint128(WALL), "full resting principal returned");
        assertEq(c.yieldPaid, 0, "no yield on a non-lent order");
        assertEq(c.fronted, 0, "nothing fronted");
        assertEq(c.orderBalanceAfter, 0, "escrow released");
        assertTrue(c.pruned, "the whole cancel carries the removal");
        assertEq(
            _findLogs(logs, IUniPoolPairCore.OrderCollected.selector).length, 0, "nothing settled: no collect event"
        );

        (bool foundBucket, Vm.Log memory blog) = _findLog(logs, IUniPoolPairCore.ExecBucketUpdated.selector);
        assertTrue(foundBucket, "cancel emits a bucket snapshot");
        ExecBucketData memory bd = abi.decode(blog.data, (ExecBucketData));
        assertEq(bd.count, 0, "bucket emptied");
        assertEq(bd.remainingFactor, 0, "empty-bucket total reset");
        assertEq(bd.orderFixedNorm, 0, "norm pools cleared");
        _assertSnapshotMatches(bd, IUniPoolPair(address(pair)).getExecBucketDead(tick, true), "cancel");
    }

    function test_cancelOrder_partiallyFilledEmitsCollectedAndCancelled() public {
        int24 tick = _spotTick() - 1;
        uint256 orderId = _place(tick, uint128(400_000e18), false);
        _swapToken0Out(150_000e18);
        uint128 restingBefore = IUniPoolPair(address(pair)).getOrder(orderId).inputAmount;

        vm.prank(maker);
        vm.recordLogs();
        pair.cancelOrder(orderId, 0, false, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool foundCollect, Vm.Log memory clog) = _findLog(logs, IUniPoolPairCore.OrderCollected.selector);
        assertTrue(foundCollect, "the filled portion settles with its own OrderCollected");
        OrderCollectedData memory cd = abi.decode(clog.data, (OrderCollectedData));
        assertTrue(cd.pruned, "the cancel prunes the order");
        assertTrue(cd.inputIsToken0, "input side (token0) carried on the collect");
        assertGt(cd.filledValueSettled, 0, "settled the filled portion");
        assertGt(cd.collectedOutput, 0, "reserved output paid");
        assertEq(cd.fillClaimsOwedAfter, pair.ledger1().fillClaimsOwed, "output-side reservation snapshot");

        Vm.Log[] memory cancels = _findLogs(logs, IUniPoolPairCore.OrderCancelled.selector);
        assertEq(cancels.length, 1, "one OrderCancelled");
        OrderCancelledData memory c = abi.decode(cancels[0].data, (OrderCancelledData));
        assertTrue(c.inputIsToken0, "input side (token0) carried on the cancel");
        assertTrue(c.pruned, "the whole cancel carries the removal");
        assertGt(c.principalReturned, 0, "resting principal released");
        assertLt(c.principalReturned, restingBefore + 1, "released at most the pre-cancel resting");
        assertEq(c.orderBalanceAfter, pair.ledger0().orderBalance, "escrow aggregate snapshot");

        Vm.Log[] memory buckets = _findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector);
        assertEq(buckets.length, 1, "the settle and the resting removal share one snapshot, taken after both");
        ExecBucketData memory last = abi.decode(buckets[0].data, (ExecBucketData));
        _assertSnapshotMatches(last, IUniPoolPair(address(pair)).getExecBucketDead(tick, true), "post-cancel");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order deleted");
    }

    function test_cancelOrder_fullyFilledEmitsZeroAmounts() public {
        int24 tick = _spotTick() - 1;
        uint256 orderId = _place(tick, uint128(WALL), false);
        _swapToken0Out(300_000e18);
        assertEq(
            uint256(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true)),
            1,
            "sub-bucket mass-closed (fixture sanity)"
        );

        vm.prank(maker);
        vm.recordLogs();
        pair.cancelOrder(orderId, 0, false, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool foundCollect, Vm.Log memory clog) = _findLog(logs, IUniPoolPairCore.OrderCollected.selector);
        assertTrue(foundCollect, "the reserved output settles");
        OrderCollectedData memory cd = abi.decode(clog.data, (OrderCollectedData));
        assertTrue(cd.pruned, "pruned");
        assertGt(cd.collectedOutput, 0, "reserved output paid");

        Vm.Log[] memory cancels = _findLogs(logs, IUniPoolPairCore.OrderCancelled.selector);
        assertEq(cancels.length, 1, "one OrderCancelled");
        OrderCancelledData memory c = abi.decode(cancels[0].data, (OrderCancelledData));
        assertEq(c.principalReturned, 0, "nothing resting on a fully-filled order");
        assertEq(c.yieldPaid, 0, "no yield leg");
        assertEq(c.fronted, 0, "nothing fronted");
        assertTrue(c.pruned, "the settle of a fully filled order removes it");
        (bool foundSettle,) = _findLog(logs, IUniPoolPairCore.ClosedSlotSettled.selector);
        assertTrue(foundSettle, "the closed slot reports its settle");
        assertEq(_findLogs(logs, IUniPoolPairCore.ExecBucketUpdated.selector).length, 0, "no snapshot on a settle");
    }

    function test_replay_lastLiveSnapshotsMatchGetters() public {
        int24 tick = _spotTick() - 1;
        vm.recordLogs();
        uint256 deadOrder = _place(tick, uint128(400_000e18), false);
        _place(tick, uint128(WALL), true);
        _swapToken0Out(150_000e18);
        vm.prank(maker);
        pair.collectOrder(deadOrder, address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        ExecBucketData memory finalDead;
        ExecBucketData memory finalLent;
        bool sawDead;
        bool sawLent;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderPlaced.selector) {
                OrderPlacedData memory d = abi.decode(logs[i].data, (OrderPlacedData));
                _applyPlacement(d.isLent ? finalLent : finalDead, d);
                if (d.isLent) sawLent = true;
                else sawDead = true;
            } else if (logs[i].topics[0] == IUniPoolPairCore.ExecBucketUpdated.selector) {
                ExecBucketData memory bd = abi.decode(logs[i].data, (ExecBucketData));
                if (bd.isLent) finalLent = bd;
                else finalDead = bd;
            } else if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory fd = abi.decode(logs[i].data, (OrderFilledData));
                if (fd.massClosed) continue;
                ExecBucketData memory row = fd.isLent ? finalLent : finalDead;
                row.remainingFactor = fd.remainingFactorAfter;
                row.outputOwed = fd.outputOwedAfter;
                if (!fd.isLent) row.fixedOutputOwed = fd.outputOwedAfter;
                row.filledYieldValue = fd.filledYieldValueAfter;
                row.yieldFillAcc = fd.yieldFillAccAfter;
                row.restingShares = fd.restingSharesAfter;
            } else if (logs[i].topics[0] == IUniPoolPairCore.ExecBucketRescaled.selector) {
                ExecBucketRescaledData memory rd = abi.decode(logs[i].data, (ExecBucketRescaledData));
                ExecBucketData memory row = rd.isLent ? finalLent : finalDead;
                row.remainingFactor = rd.remainingFactor;
                row.orderNormShares = rd.orderNormShares;
                row.orderYieldPrincipalNorm = rd.orderYieldPrincipalNorm;
                row.orderFixedNorm = rd.orderFixedNorm;
                row.potNorm = rd.potNorm;
            } else if (logs[i].topics[0] == IUniPoolPairCore.OutputOwedUpdated.selector) {
                (, bool isLent, uint256 outputOwed) = abi.decode(logs[i].data, (bool, bool, uint256));
                ExecBucketData memory row = isLent ? finalLent : finalDead;
                row.outputOwed = outputOwed;
                if (!isLent) row.fixedOutputOwed = outputOwed;
            }
        }
        assertTrue(sawDead && sawLent, "placements on both sub-buckets");
        _assertSnapshotMatches(finalDead, IUniPoolPair(address(pair)).getExecBucketDead(tick, true), "replay dead");
        _assertSnapshotMatches(finalLent, IUniPoolPair(address(pair)).getExecBucket(tick, true), "replay lent");
    }
}
