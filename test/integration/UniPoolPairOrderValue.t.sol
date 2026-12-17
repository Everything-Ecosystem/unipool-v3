// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { ExecBucket, FillTickParams, Order, OrderCancelledData, OrderValue } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BucketRescaleFixture, BucketRescaleLentFixture } from "./UniPoolPairBucketRescale.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract OrderValueProbe is Test {
    struct Exit {
        uint256 paidIn;
        uint256 paidOut;
        uint256 principalReturned;
        uint256 rehomedRaw;
        uint256 rehomedShares;
    }

    function _probePair() internal view virtual returns (IUniPoolPair pair_);

    function _probeToken(bool isToken0) internal view virtual returns (IERC20 token_);

    function _principalReturned(Vm.Log[] memory logs, uint256 orderId) internal view returns (uint256 principal_) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(_probePair())
                    && logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector
                    && uint256(logs[i].topics[2]) == orderId
            ) {
                return abi.decode(logs[i].data, (OrderCancelledData)).principalReturned;
            }
        }
        revert("no OrderCancelled for the order");
    }

    function _holdings(Order memory o) internal view returns (Exit memory h_) {
        IUniPoolPair p = _probePair();
        h_.paidIn = _probeToken(o.inputIsToken0).balanceOf(o.owner);
        h_.paidOut = _probeToken(!o.inputIsToken0).balanceOf(o.owner);
        (uint128 raw, uint128 shares,) = p.getSupplyPosition(o.owner, o.inputIsToken0);
        (h_.rehomedRaw, h_.rehomedShares) = (raw, shares);
    }

    function _cancelAgainstTheView(uint256 orderId, bool requireCash)
        internal
        returns (OrderValue memory v_, Exit memory x_)
    {
        IUniPoolPair p = _probePair();
        Order memory o = p.getOrder(orderId);
        v_ = p.getOrderValue(orderId);
        Exit memory before = _holdings(o);
        vm.recordLogs();
        vm.prank(o.owner);
        uint256 cancelled = p.cancelOrder(orderId, 0, requireCash, address(0));
        x_ = _holdings(o);
        x_.principalReturned = _principalReturned(vm.getRecordedLogs(), orderId);
        x_.paidIn -= before.paidIn;
        x_.paidOut -= before.paidOut;
        x_.rehomedRaw -= before.rehomedRaw;
        x_.rehomedShares -= before.rehomedShares;
        assertEq(cancelled, x_.paidIn, "the cancel returned other than the input it paid");
        _assertExitMatchesTheView(o, v_, x_);
        assertEq(p.getOrder(orderId).owner, address(0), "the whole cancel left the order behind");
    }

    function _assertExitMatchesTheView(Order memory o, OrderValue memory v, Exit memory x) internal pure {
        assertEq(x.paidOut, v.fixedOutput + v.yieldOutput, "the whole cancel paid other output than the view");
        assertEq(x.principalReturned, v.principal, "the whole cancel released other principal than the view");
        if (v.closed) assertEq(v.principal + v.shares + v.value, 0, "a closed slot's view shows resting legs");
        if (o.isLent) assertEq(v.fixedOutput, 0, "a lent order's view shows fixed-leg output");
        else assertEq(v.yieldOutput + v.shares, 0, "a non-lent order's view shows yield-leg legs");
    }

    function _assertCashCancelPaysTheView(uint256 orderId) internal returns (OrderValue memory v_) {
        Exit memory x;
        (v_, x) = _cancelAgainstTheView(orderId, true);
        assertEq(x.paidIn, v_.value, "the cash cancel paid other resting value than the view");
        assertEq(x.rehomedShares + x.rehomedRaw, 0, "the cash cancel re-homed a position");
    }

    function _assertCollectPaysTheView(uint256 orderId) internal returns (uint256 collected_) {
        IUniPoolPair p = _probePair();
        Order memory o = p.getOrder(orderId);
        OrderValue memory v = p.getOrderValue(orderId);
        IERC20 tokenOut = _probeToken(!o.inputIsToken0);
        uint256 before = tokenOut.balanceOf(o.owner);
        vm.prank(o.owner);
        try p.collectOrder(orderId, address(0), OrderBook.batchOf(address(p), orderId)) returns (
            uint256 collected, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(p), bookBatch);
            collected_ = collected;
            assertEq(collected, v.fixedOutput + v.yieldOutput, "the collect paid other than the view's output");
            assertEq(tokenOut.balanceOf(o.owner) - before, collected, "the collect moved other than its return");
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "unexpected collect revert");
            assertEq(v.fixedOutput + v.yieldOutput, 0, "the collect refused an order the view says is owed");
        }
    }

    function _assertEveryExitPaysTheView(uint256[] memory ids) internal returns (uint256 viewedOutput_) {
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < ids.length; ++i) {
            OrderValue memory v = _assertCashCancelPaysTheView(ids[i]);
            viewedOutput_ += v.fixedOutput + v.yieldOutput;
            vm.revertToState(snap);
            _assertCollectPaysTheView(ids[i]);
            vm.revertToState(snap);
        }
        vm.deleteStateSnapshot(snap);
    }
}

contract UniPoolPairOrderValueTest is BucketRescaleFixture, OrderValueProbe {
    function _probePair() internal view override returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _probeToken(bool isToken0) internal view override returns (IERC20 token_) {
        token_ = IERC20(address(isToken0 ? token0 : token1));
    }

    function _ids(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory ids_) {
        ids_ = new uint256[](3);
        (ids_[0], ids_[1], ids_[2]) = (a, b, c);
    }

    function _assertViewedOutputDrawsTheBookedProceeds(uint256[] memory ids, uint256 scales)
        internal
        returns (uint256 viewed_)
    {
        viewed_ = _assertEveryExitPaysTheView(ids);
        _assertMembersDrewTheBookedProceeds(true, TICK, viewed_, ids.length, scales);
        ExecBucket memory b = _bucketAt(true, TICK, false);
        assertLe(viewed_, b.outputOwed, "the viewed output exceeds the reserved pot");
    }

    function _assertSequentialExitsPayTheView(uint256[] memory ids) internal {
        for (uint256 i; i < ids.length; ++i) {
            (OrderValue memory v, Exit memory x) = _cancelAgainstTheView(ids[i], false);
            assertEq(x.paidIn, v.value, "a sequential cancel paid other resting value than the view");
            assertEq(v.principal, v.value, "a non-lent view values its resting at its principal");
            _check("sequentialExit");
        }
        assertEq(pair.ledger0().orderBalance, 0, "the last exit leaves no custody");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last exit leaves no reserved output");
    }

    function test_getOrderValue_isAllZeroForAnUnknownOrAPrunedOrder() public {
        uint256 id = _place(alice, 1e9);
        OrderValue memory unknown = _views().getOrderValue(id + 1);
        assertFalse(unknown.closed, "an unknown order reads closed");
        assertEq(unknown.principal + unknown.shares + unknown.value, 0, "an unknown order reads resting legs");
        assertEq(unknown.fixedOutput + unknown.yieldOutput, 0, "an unknown order reads output");
        _cancelWhole(alice, id);
        OrderValue memory pruned = _views().getOrderValue(id);
        assertFalse(pruned.closed, "a pruned order reads closed");
        assertEq(pruned.principal + pruned.value + pruned.fixedOutput, 0, "a pruned order reads a value");
        _check("allZeroForAnUnknownOrAPrunedOrder");
    }

    function test_getOrderValue_matchesEveryExitOnAnUnfilledBucket() public {
        uint256[] memory ids = _ids(_place(alice, 1e12), _place(bob, 1e9 + 7), _place(minnow, _minimum(true)));
        OrderValue memory v = _views().getOrderValue(ids[1]);
        assertEq(v.principal, 1e9 + 7, "an unfilled order's view is its whole placement");
        assertEq(v.fixedOutput, 0, "an unfilled order's view shows output");
        _assertEveryExitPaysTheView(ids);
        _assertSequentialExitsPayTheView(ids);
    }

    function test_getOrderValue_matchesEveryExitOnABucketThatNeverRescaled() public {
        uint256[] memory ids = _ids(_place(alice, 1e12), _place(bob, 1e9 + 7), _place(minnow, _minimum(true)));
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) * 2 / 5);
        assertEq(_bucketAt(true, TICK, false).scale, 0, "the fill did not rescale");
        assertGt(_views().getOrderValue(ids[0]).fixedOutput, 0, "the fill paid the whale nothing");
        _assertViewedOutputDrawsTheBookedProceeds(ids, 0);
        _assertSequentialExitsPayTheView(ids);
    }

    function test_getOrderValue_matchesEveryExitOneRescaleOn() public {
        uint256 aliceId = _place(alice, 1e12 + 3);
        uint256 minnowId = _place(minnow, _minimum(true) + 1);
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR * 9 / 10);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the deep fill rescaled");
        uint256 bobId = _place(bob, 1e9 + 7);
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) / 2);
        uint256[] memory ids = _ids(aliceId, minnowId, bobId);
        assertEq(_views().getOrderValue(minnowId).principal, 0, "the minimum member reads zero after the rescale");
        _assertViewedOutputDrawsTheBookedProceeds(ids, 1);
        _assertSequentialExitsPayTheView(ids);
    }

    function test_getOrderValue_matchesEveryExitSeveralRescalesOn() public {
        uint256[] memory ids = new uint256[](6);
        ids[0] = _place(minnow, _minimum(true) + 11);
        ids[1] = _place(alice, 1e12 + 13);
        for (uint256 c; c < 4; ++c) {
            ids[2 + c] = _placeAt(address(uint160(0x30000 + c)), true, TICK, uint128(1e12 + 17 * c + 1), false);
            uint256 scaleBefore = _bucketAt(true, TICK, false).scale;
            _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR / 2);
            assertEq(_bucketAt(true, TICK, false).scale, scaleBefore + 1, "the cycle rescaled");
        }
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) / 3);
        OrderValue memory dust = _views().getOrderValue(ids[0]);
        assertEq(dust.principal, 0, "a member four scales behind reads zero");
        assertGt(dust.fixedOutput, 0, "a member four scales behind still holds output");
        _assertViewedOutputDrawsTheBookedProceeds(ids, 4);
        _assertSequentialExitsPayTheView(ids);
    }

    function test_getOrderValue_matchesEveryExitOnASlotClosedAfterRescales() public {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            ids[i] = _placeAt(address(uint160(0x40000 + i)), true, TICK, uint128(1e12 + i * 7 + 1), false);
            if (i < 3) _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR / 2);
        }
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) + 1e6);
        assertEq(_views().getExecTickVersionDead(TICK, true), 1, "the whole consume closed the slot");
        for (uint256 i; i < 4; ++i) {
            assertTrue(_views().getOrderValue(ids[i]).closed, "a member of the consumed slot does not read closed");
        }
        uint256 viewed = _assertEveryExitPaysTheView(ids);
        _assertMembersDrewTheBookedProceeds(true, TICK, viewed, 4, 3);
        for (uint256 i; i < 4; ++i) {
            _cancelAgainstTheView(ids[i], false);
            _check("closedSlotExit");
        }
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the closed slot's last claimant leaves no reservation");
    }

    function test_getOrderValue_matchesEveryExitOnTheEighteenDecimalGrid() public {
        uint256 aliceId = _placeAt(alice, false, TICK1, 1000e18 + 3, false);
        uint256 minnowId = _placeAt(minnow, false, TICK1, _minimum(false) + 1, false);
        _fillToTheClamp(false, TICK1);
        assertEq(_bucketAt(false, TICK1, false).scale, 1, "the deep fill rescaled the token1 grid");
        uint256 bobId = _placeAt(bob, false, TICK1, 500e18 + 7, false);
        _fillBooked(false, TICK1, _bucketResting(false, TICK1, false) / 2);
        uint256[] memory ids = _ids(aliceId, minnowId, bobId);
        uint256 viewed = _assertEveryExitPaysTheView(ids);
        _assertMembersDrewTheBookedProceeds(false, TICK1, viewed, 3, 1);
        for (uint256 i; i < 3; ++i) {
            (OrderValue memory v, Exit memory x) = _cancelAgainstTheView(ids[i], false);
            assertEq(x.paidIn, v.value, "a token1-grid cancel paid other resting value than the view");
            _check("eighteenDecimalExit");
        }
        assertEq(pair.ledger1().orderBalance, 0, "the last exit leaves no token1 custody");
    }

    function testFuzz_getOrderValue_matchesEveryExitAfterAnyRescaleCount(uint256 seed) public {
        uint256 cycles = _bound(seed, 0, 5);
        uint256[] memory ids = new uint256[](cycles + 2);
        ids[0] = _place(minnow, uint128(_bound(seed >> 8, _minimum(true), 1e7)) | 1);
        ids[1] = _place(alice, uint128(_bound(seed >> 40, 1e9, 1e13)) | 1);
        uint256 rescales;
        for (uint256 c; c < cycles; ++c) {
            uint256 r = uint256(keccak256(abi.encode(seed, c)));
            ids[2 + c] = _placeAt(address(uint160(0x50000 + c)), true, TICK, uint128(_bound(r, 1e9, 1e13)) | 1, false);
            ExecBucket memory b = _bucketAt(true, TICK, false);
            _fillToFactor(true, TICK, _bound(r >> 64, ExecMath.RESCALE_FLOOR / 8, b.remainingFactor / 2));
            rescales += _bucketAt(true, TICK, false).scale - b.scale;
        }
        if (seed % 3 != 0) _fillBooked(true, TICK, _bucketResting(true, TICK, false) / 2);
        _assertViewedOutputDrawsTheBookedProceeds(ids, rescales);
        _assertSequentialExitsPayTheView(ids);
    }
}

contract UniPoolPairOrderValueLentTest is BucketRescaleLentFixture, OrderValueProbe {
    address internal dust3 = address(0xD3);

    function _probePair() internal view override returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _probeToken(bool isToken0) internal view override returns (IERC20 token_) {
        token_ = IERC20(address(isToken0 ? token0 : token1));
    }

    function _seasonedRegime() internal returns (int24 tick_) {
        _openRegime();
        _tryBorrowToken0(60e18, 6);
        vm.warp(block.timestamp + 365 days);
        pair.updateState();
        _repayAll();
        assertGt(pair.ledger0().supplyIndex, RAY, "the token0 index did not season");
        tick_ = _spotTick() - 4;
    }

    function _consumeLent(int24 tick) internal {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToIn(true, _lentResting(tick) * 2, b, 1, 1) + 1e18);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _assertProjectedIndexAheadOfTheStoredOne() internal {
        _tryBorrowToken0(40e18, 7);
        vm.warp(block.timestamp + 90 days);
        assertGt(
            IUniPoolPair(address(pair)).previewYieldAccumulator(false),
            pair.ledger0().supplyIndex,
            "the projected token0 index does not lead the stored one"
        );
    }

    function _assertPrincipalPoolCoversItsMembers(int24 tick, uint256[] memory ids) internal view {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        uint256 sumPrincipal;
        uint256 sumShares;
        uint256 members;
        for (uint256 i; i < ids.length; ++i) {
            if (IUniPoolPair(address(pair)).getOrder(ids[i]).owner == address(0)) continue;
            (uint256 principal, uint256 shares,) = pair.memberResting(ids[i]);
            sumPrincipal += principal;
            sumShares += shares;
            members++;
        }
        uint256 poolPrincipal = ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor);
        uint256 poolShares = ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
        assertLe(sumPrincipal, poolPrincipal, "the members' principal reads above the principal pool");
        assertLe(
            poolPrincipal - sumPrincipal, members + 1, "the principal pool reads above its members by over one each"
        );
        assertLe(sumShares, poolShares, "the members' shares read above the share pool");
        assertLe(poolShares - sumShares, members + 1, "the share pool reads above its members by over one each");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getOrderValue_matchesALentCashCancelAndCollectAtTheProjectedIndex() public {
        int24 tick = _seasonedRegime();
        uint256[] memory ids = new uint256[](3);
        ids[0] = _place(maker, true, 100e18 + 3, tick, true);
        ids[1] = _place(dust1, true, 1e12 + 1, tick, true);
        ids[2] = _place(maker2, true, 7e18 + 11, tick, true);
        _fillLentTo(tick, _lentResting(tick) / 2);
        _assertProjectedIndexAheadOfTheStoredOne();
        OrderValue memory v = IUniPoolPair(address(pair)).getOrderValue(ids[0]);
        assertGt(v.value, 0, "the whale's resting value is zero");
        assertGt(v.yieldOutput, 0, "the whale's output is zero");
        _assertEveryExitPaysTheView(ids);
        _check("lentCashCancelAtTheProjectedIndex");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getOrderValue_matchesLentExitsAcrossRescalesOnASeasonedIndex() public {
        int24 tick = _seasonedRegime();
        uint256[] memory ids = new uint256[](4);
        ids[0] = _place(maker, true, 100e18 + 3, tick, true);
        ids[1] = _place(dust1, true, 1e12 + 1, tick, true);
        ids[2] = _place(dust2, true, 1e12 + 5, tick, true);
        for (uint256 round; round < 2; ++round) {
            uint256 fills;
            while (IUniPoolPair(address(pair)).getExecBucket(tick, true).scale == round) {
                _assertLentFillConserves(tick);
                _assertPrincipalPoolCoversItsMembers(tick, ids);
                assertLe(++fills, 12, "the lent fills never rescaled the bucket");
            }
            _assertPrincipalPoolCoversItsMembers(tick, ids);
            if (round == 0) ids[3] = _place(whale2, true, 50e18 + 9, tick, true);
        }
        _fillLentTo(tick, _lentResting(tick) / 2);
        _assertPrincipalPoolCoversItsMembers(tick, ids);
        _assertProjectedIndexAheadOfTheStoredOne();
        assertEq(IUniPoolPair(address(pair)).getOrderValue(ids[1]).shares, 0, "the dust member reads shares");
        _assertEveryExitPaysTheView(ids);
        _check("lentExitsAcrossRescales");
    }

    function _assertRehomeMatchesTheView(uint256 orderId) internal {
        (OrderValue memory v, Exit memory x) = _cancelAgainstTheView(orderId, false);
        assertEq(x.paidIn, 0, "a re-homed cancel paid cash");
        assertEq(x.rehomedShares, v.shares, "the re-home credited other shares than the view");
        assertLe(x.rehomedRaw, v.principal, "the re-home credited more principal than the view releases");
        _check("lentRehome");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getOrderValue_matchesALentRehomeAcrossARescale() public {
        int24 tick = _seasonedRegime();
        uint256 whaleId = _place(maker, true, 100e18 + 3, tick, true);
        uint256 dustId = _place(dust1, true, 1e12 + 1, tick, true);
        uint256 midId = _place(dust3, true, 3e18 + 1, tick, true);
        uint256 fills;
        while (IUniPoolPair(address(pair)).getExecBucket(tick, true).scale == 0) {
            _fillLentTo(tick, 1);
            assertLe(++fills, 12, "the lent fills never rescaled the bucket");
        }
        _ladderT0To(IUniPoolPair(address(pair)).getSideCap(true));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(5000, pairs);
        assertGt(pair.ledger0().totalBorrowed, IUniPoolPair(address(pair)).getSideCap(true), "the side is over its cap");
        _assertRehomeMatchesTheView(dustId);
        _assertRehomeMatchesTheView(midId);
        assertGt(IUniPoolPair(address(pair)).getOrderValue(whaleId).shares, 0, "the whale left no shares to value");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getOrderValue_matchesALentSlotClosedAfterARescale() public {
        int24 tick = _seasonedRegime();
        uint256[] memory ids = new uint256[](2);
        ids[0] = _place(maker, true, 100e18 + 3, tick, true);
        ids[1] = _place(dust1, true, 1e12 + 1, tick, true);
        uint256 fills;
        while (IUniPoolPair(address(pair)).getExecBucket(tick, true).scale == 0) {
            _fillLentTo(tick, 1);
            assertLe(++fills, 12, "the lent fills never rescaled the bucket");
        }
        _consumeLent(tick);
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "the whole consume closed the lent slot"
        );
        assertTrue(IUniPoolPair(address(pair)).getOrderValue(ids[0]).closed, "the consumed member does not read closed");
        _assertEveryExitPaysTheView(ids);
        _check("lentClosedSlot");
    }
}
