// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    ExecBucket,
    ExecBucketRescaledData,
    FillTickParams,
    Order,
    OrderFilledData,
    SwapParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MemberKeepFixture } from "./UniPoolPairMemberKeep.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract BucketRescaleFixture is MemberKeepFixture {
    address internal alice = address(0xA11);
    address internal bob = address(0xB0B2);
    address internal attacker = address(0xA77);
    address internal heir = address(0xE1E);

    uint256 internal bookedProceeds;
    uint256 internal bookedFills;

    function _fillBooked(bool isToken0, int24 tick, uint256 out) internal returns (uint256 filled_) {
        vm.recordLogs();
        filled_ = _fillOutAt(isToken0, tick, out);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 flipped;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                (uint128 flippedValue,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                flipped += flippedValue;
            }
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            bookedProceeds += d.makerOutput + d.makerFee;
            bookedFills++;
        }
        bookedProceeds -= flipped;
    }

    function _fillToTheClamp(bool isToken0, int24 tick) internal returns (uint256 preRescaleFactor_) {
        ExecBucket memory b = _bucketAt(isToken0, tick, false);
        uint256 resting = _bucketResting(isToken0, tick, false);
        uint256 filled = _fillBooked(isToken0, tick, resting - 1);
        (preRescaleFactor_,) = ExecMath._applyFill(b.remainingFactor, resting, filled);
    }

    function _fillToFactor(bool isToken0, int24 tick, uint256 targetFactor) internal returns (uint256 filled_) {
        ExecBucket memory b = _bucketAt(isToken0, tick, false);
        uint256 resting = _bucketResting(isToken0, tick, false);
        filled_ = _fillBooked(isToken0, tick, resting - resting * targetFactor / b.remainingFactor);
    }

    function _proceedsPerInputUnit(bool isToken0, int24 tick) internal pure returns (uint256 perUnit_) {
        perUnit_ = Sweep._outToInCeil(isToken0, 1, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e12, 1);
    }

    function _assertMembersDrewTheBookedProceeds(
        bool isToken0,
        int24 tick,
        uint256 paid,
        uint256 members,
        uint256 scales
    ) internal view {
        uint256 slack = (members * (scales + 2) + bookedFills) * _proceedsPerInputUnit(isToken0, tick);
        assertLe(paid, bookedProceeds, "the members drew more than the fills booked");
        assertGe(paid + slack, bookedProceeds, "the members drew under the booked proceeds by more than the floors");
    }

    function _minimum(bool isToken0) internal view returns (uint128 minimum_) {
        (uint128 m0, uint128 m1) = _views().getMinTokenAmounts();
        minimum_ = isToken0 ? m0 : m1;
    }

    function _restingValue(uint256 orderId) internal view returns (uint256 principal_) {
        (principal_,,) = pair.memberResting(orderId);
    }

    function _assertExactExit(address maker, uint256 orderId) internal returns (uint256 paidOut_) {
        uint256 principal = _restingValue(orderId);
        uint256 owed = pair.memberOutput(orderId);
        uint256 paidIn;
        (paidIn, paidOut_) = _cancelWhole(maker, orderId);
        assertEq(paidIn, principal, "the cancel paid other than the member's resting");
        assertEq(paidOut_, owed, "the cancel paid other than the member's output");
    }

    function _assertSameRecord(Order memory a, Order memory b) internal pure {
        assertEq(a.owner, b.owner, "owner moved");
        assertEq(a.inputAmount, b.inputAmount, "anchor moved");
        assertEq(a.entryFactor, b.entryFactor, "entry factor moved");
        assertEq(a.entryScale, b.entryScale, "entry scale moved");
        assertEq(a.inputShares, b.inputShares, "share anchor moved");
        assertEq(a.yieldAccEntry, b.yieldAccEntry, "reward-debt basis moved");
        assertEq(a.bucketVersion, b.bucketVersion, "version moved");
    }

    function _swap(uint128 amountIn) internal returns (uint256 out_) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        out_ = token0.balanceOf(taker) - before;
    }
}

contract UniPoolPairBucketRescaleTest is BucketRescaleFixture {
    function test_fillTick_aSelfFilledMinimumOrderNoLongerMakesTheNextMakerFillOrNothing() public {
        uint256 aliceId = _placeAt(alice, true, TICK, 1e6, false);
        _fillOut(1e6 - 1);
        assertEq(_bucketResting(true, TICK, false), 1e3, "the self-fill stops at the placement minimum");
        assertEq(_bucketAt(true, TICK, false).remainingFactor, 1e24, "the factor where the old member floor pinned it");

        uint256 bobId = _placeAt(bob, true, TICK, 10_000_000e6, false);
        uint256 filled = _fillOut(1_000_000e6);
        assertApproxEqAbs(filled, 1_000_000e6, 1, "a one-million fill partially fills the ten-million joiner");
        assertEq(_views().getExecTickVersionDead(TICK, true), 0, "the fill did not close the slot");
        uint256 bobResting = _restingValue(bobId);
        assertApproxEqAbs(bobResting, 9_000_000e6, 1e3, "the joiner was filled pro rata, the dust maker beside it");

        _assertExactExit(alice, aliceId);
        _assertExactExit(bob, bobId);
        assertEq(pair.ledger0().orderBalance, 0, "the last exit leaves no custody");
        _check("aSelfFilledMinimumOrderNoLongerMakesTheNextMakerFillOrNothing");
    }

    function test_fillTick_rescalesNeverTouchAnOrderAndEveryRoundFillsItPartially() public {
        _placeAt(alice, true, TICK, 1000e6, false);
        _fillOut(1000e6 - 1200);
        uint256 factor = _bucketAt(true, TICK, false).remainingFactor;
        assertGt(factor, ExecMath.RESCALE_FLOOR, "the seed stops just above the rescale floor");
        assertLt(factor, 2 * ExecMath.RESCALE_FLOOR, "the seed stops near the rescale floor");

        uint256 bobId = _placeAt(bob, true, TICK, 1e24, false);
        Order memory record = _views().getOrder(bobId);
        uint256 lastResting = _restingValue(bobId);
        uint256 lastOutput = pair.memberOutput(bobId);
        uint256 rescales;
        for (uint256 i; i < 20; ++i) {
            uint256 scaleBefore = _bucketAt(true, TICK, false).scale;
            _fillOut(_bucketResting(true, TICK, false) * 9 / 10);
            if (_bucketAt(true, TICK, false).scale != scaleBefore) rescales++;
            _placeAt(attacker, true, TICK, _minimum(true), false);

            _assertSameRecord(_views().getOrder(bobId), record);
            uint256 resting = _restingValue(bobId);
            uint256 output = pair.memberOutput(bobId);
            assertLt(resting, lastResting, "the round did not fill the joiner");
            assertGt(resting, 0, "the round filled the joiner whole");
            assertGt(output, lastOutput, "the round paid the joiner nothing");
            (lastResting, lastOutput) = (resting, output);
            _check("rescalesNeverTouchAnOrder round");
        }
        assertGe(rescales, 3, "the rounds crossed the rescale floor repeatedly");
        _assertExactExit(bob, bobId);
        _check("rescalesNeverTouchAnOrderAndEveryRoundFillsItPartially");
    }

    function _assertMultiCycleDrive(bool isToken0, int24 tick, uint128 unit) internal {
        uint256 expected;
        uint256 cycles;
        while (_bucketAt(isToken0, tick, false).scale == 0) {
            _placeAt(cycles % 2 == 0 ? whale : minnow, isToken0, tick, unit, false);
            expected = _fillToTheClamp(isToken0, tick);
            assertLe(++cycles, 3, "the drive never rescaled");
        }
        ExecBucket memory b = _bucketAt(isToken0, tick, false);
        assertEq(b.scale, 1, "one rescale");
        assertLt(expected, ExecMath.RESCALE_FLOOR, "the rescale fired under the floor");
        assertEq(b.remainingFactor, expected * ExecMath.SCALE_STEP, "the rescale multiplied the factor by the step");

        uint256 joiner = _placeAt(bob, isToken0, tick, unit, false);
        uint256 joined = _restingValue(joiner);
        uint256 resting = _bucketResting(isToken0, tick, false);
        _fillOutAt(isToken0, tick, resting / 2);
        assertEq(
            isToken0 ? _views().getExecTickVersionDead(tick, true) : _views().getExecTickVersionDead(tick, false),
            0,
            "the joiner's fill closed the slot"
        );
        uint256 left = _restingValue(joiner);
        assertGt(left, 0, "the joiner was filled whole");
        assertLt(left, joined, "the joiner was not filled");
        _check("multiCycleDrive");
    }

    function test_fillTick_sixDecimalDriveRescalesAndTheNextJoinerFillsPartially() public {
        _assertMultiCycleDrive(true, TICK, 1000e6);
    }

    function test_fillTick_eighteenDecimalDriveRescalesAndTheNextJoinerFillsPartially() public {
        _assertMultiCycleDrive(false, TICK1, 1000e18);
    }

    function test_cancelOrder_aMemberTenScalesBehindExitsExactly() public {
        uint256 minnowId = _place(minnow, 1e9);
        for (uint256 i; i < 10; ++i) {
            _place(whale, 1e12);
            uint256 pre = _fillToTheClamp(true, TICK);
            assertLt(pre, ExecMath.RESCALE_FLOOR, "every cycle rescales");
        }
        Order memory o = _views().getOrder(minnowId);
        ExecBucket memory b = _bucketAt(true, TICK, false);
        assertEq(b.scale - o.entryScale, 10, "the member is ten scales behind");
        assertEq(_restingValue(minnowId), 0, "its norm translated to zero");
        uint256 owed = pair.memberOutput(minnowId);
        assertGt(owed, 0, "it was filled before its norm vanished");

        uint256 before = token1.balanceOf(minnow);
        vm.prank(minnow);
        (uint256 collected,) = pair.collectOrder(minnowId, address(0));
        assertEq(collected, owed, "the collect paid other than the member's output");
        assertEq(token1.balanceOf(minnow) - before, owed, "the collect transferred other than its output");
        _assertExactExit(minnow, minnowId);
        _check("aMemberTenScalesBehindExitsExactly");
    }

    function test_cancelOrder_aMemberFourBillionScalesBehindExitsWithoutReverting() public {
        _assertExitWithinTheLagBound(uint64(1) << 32);
    }

    function testFuzz_cancelOrder_anyScaleLagExitsWithoutReverting(uint64 lag) public {
        _assertExitWithinTheLagBound(uint64(_bound(lag, 0, uint256(1) << 32)));
    }

    function _assertExitWithinTheLagBound(uint64 lag) internal {
        uint256 minnowId = _place(minnow, 1e9);
        _place(whale, 1e12);
        _fillOut(5e11);
        pair.pokeExecScale(TICK, true, false, lag);
        uint256 gasBefore = gasleft();
        pair.memberOutput(minnowId);
        assertLt(gasBefore - gasleft(), 100_000, "the member's output read is bounded whatever its lag");
        if (lag >= ExecMath.MAX_SCALE_LAG) assertEq(_restingValue(minnowId), 0, "past the lag bound nothing rests");
        _assertExactExit(minnow, minnowId);
        _check("exitWithinTheLagBound");
    }

    function test_cancelOrder_aThousandDustMembersExitWithTheirOutputAndReleaseTheCustody() public {
        uint256[] memory ids = new uint256[](1000);
        for (uint256 i; i < ids.length; ++i) {
            ids[i] = _placeAt(address(uint160(0x10000 + i)), true, TICK, _minimum(true), false);
        }
        uint256 whaleId = _place(whale, 1e12);
        _fillToTheClamp(true, TICK);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the deep fill rescaled the bucket");

        for (uint256 i; i < ids.length; ++i) {
            address maker = address(uint160(0x10000 + i));
            assertEq(_restingValue(ids[i]), 0, "a dust member reads zero");
            uint256 owed = pair.memberOutput(ids[i]);
            assertGt(owed, 0, "a dust member was filled");
            (uint256 paidIn, uint256 paidOut) = _cancelWhole(maker, ids[i]);
            assertEq(paidIn, 0, "a dust member reading zero is paid no principal");
            assertEq(paidOut, owed, "a dust member's whole cancel pays its full output");
        }
        _assertExactExit(whale, whaleId);
        assertEq(pair.ledger0().orderBalance, 0, "the last exit releases every unowned custody unit");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last exit releases the reserved output residue");
        _check("aThousandDustMembersExitWithTheirOutputAndReleaseTheCustody");
    }

    struct Book {
        uint256[] ids;
        address[] owners;
    }

    function _checkModel(Book memory book) internal {
        ExecBucket memory b = _bucketAt(true, TICK, false);
        uint256 sumResting;
        uint256 sumOutput;
        for (uint256 i; i < book.ids.length; ++i) {
            Order memory o = _views().getOrder(book.ids[i]);
            if (o.owner == address(0)) continue;
            uint256 resting = _restingValue(book.ids[i]);
            uint256 exact = _exactResting(book.ids[i]);
            assertLe(resting, exact, "a member reads above its exact pro-rata resting");
            assertLe(exact - resting, 1, "a member reads more than one unit under its exact resting at any lag");
            sumResting += resting;
            sumOutput += pair.memberOutput(book.ids[i]);
        }
        assertLe(sumResting, _bucketResting(true, TICK, false), "the members read above the bucket");
        assertLe(sumOutput, b.outputOwed, "the members' output exceeds the reserved pot");
        assertEq(pair.ledger1().fillClaimsOwed, b.outputOwed, "fillClaimsOwed is not the reserved pot");
        _check("model");
    }

    function _push(Book memory book, uint256 id, address owner_) internal pure returns (Book memory grown_) {
        grown_.ids = new uint256[](book.ids.length + 1);
        grown_.owners = new address[](book.owners.length + 1);
        for (uint256 i; i < book.ids.length; ++i) {
            grown_.ids[i] = book.ids[i];
            grown_.owners[i] = book.owners[i];
        }
        grown_.ids[book.ids.length] = id;
        grown_.owners[book.ids.length] = owner_;
    }

    function test_rescale_tenScalesOfSlicesCollectsAndTransfersStayWithinOneUnitPerScaleOfTheExactModel() public {
        Book memory book;
        book = _push(book, _place(alice, 1e12), alice);
        book = _push(book, _place(bob, 1e9), bob);
        book = _push(book, _place(minnow, 1e6), minnow);
        for (uint256 c; c < 10; ++c) {
            address w = address(uint160(0x20000 + c));
            book = _push(book, _placeAt(w, true, TICK, 1e12, false), w);
            uint256 scaleBefore = _bucketAt(true, TICK, false).scale;
            _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR * 9 / 10);
            assertEq(_bucketAt(true, TICK, false).scale, scaleBefore + 1, "the cycle rescaled the bucket");
            _checkModel(book);

            uint256 last = book.ids.length - 1;
            uint256 resting = _restingValue(book.ids[last]);
            vm.prank(book.owners[last]);
            pair.cancelOrder(book.ids[last], resting / 2, false, address(0));
            _checkModel(book);

            if (c != 0 && pair.memberOutput(book.ids[last - 1]) != 0) {
                uint256 owed = pair.memberOutput(book.ids[last - 1]);
                vm.prank(book.owners[last - 1]);
                (uint256 collected,) = pair.collectOrder(book.ids[last - 1], address(0));
                assertEq(collected, owed, "a collect paid other than the member's output");
                _checkModel(book);
            }
            if (c > 1) {
                address from = book.owners[last - 2];
                vm.prank(from);
                pair.transferOrder(book.ids[last - 2], heir, "");
                book.owners[last - 2] = heir;
                _checkModel(book);
            }
        }
        for (uint256 i; i < book.ids.length; ++i) {
            _assertExactExit(book.owners[i], book.ids[i]);
        }
        assertEq(pair.ledger0().orderBalance, 0, "the last exit leaves no custody");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last exit leaves no reserved output");
        uint256 paid =
            token1.balanceOf(alice) + token1.balanceOf(bob) + token1.balanceOf(minnow) + token1.balanceOf(heir);
        for (uint256 c; c < 10; ++c) {
            paid += token1.balanceOf(address(uint160(0x20000 + c)));
        }
        _assertMembersDrewTheBookedProceeds(true, TICK, paid, book.ids.length, 10);
        _check("tenScalesOfSlicesCollectsAndTransfers");
    }

    function test_collectOrder_aClosedSlotAfterThreeRescalesSettlesEveryMemberExactly() public {
        address[4] memory makers = [alice, bob, minnow, whale];
        uint256[4] memory ids;
        for (uint256 i; i < 4; ++i) {
            ids[i] = _placeAt(makers[i], true, TICK, 1e12, false);
            if (i < 3) _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR / 2);
        }
        assertEq(_bucketAt(true, TICK, false).scale, 3, "three rescales");
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) + 1e6);
        assertEq(_views().getExecTickVersionDead(TICK, true), 1, "the whole consume closed the slot");

        uint256 paid;
        for (uint256 i; i < 4; ++i) {
            uint256 owed = pair.memberOutput(ids[i]);
            uint256 before = token1.balanceOf(makers[i]);
            vm.prank(makers[i]);
            (uint256 collected,) = pair.collectOrder(ids[i], address(0));
            assertEq(collected, owed, "a closed-slot member was paid other than its output");
            assertEq(token1.balanceOf(makers[i]) - before, owed, "the closed-slot payout moved other than its output");
            assertEq(_views().getOrder(ids[i]).owner, address(0), "the settled member is pruned");
            paid += collected;
        }
        _assertMembersDrewTheBookedProceeds(true, TICK, paid, 4, 3);
        ExecBucket memory closed = pair.getExecBucketDead0AtVersion(TICK, 0);
        assertEq(closed.count, 0, "a claimant remains on the closed slot");
        assertEq(closed.outputOwed, 0, "the closed slot's residue was not released");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation outlived its claimants");
        assertEq(pair.ledger0().orderBalance, 0, "custody outlived the closed slot");
        _check("aClosedSlotAfterThreeRescalesSettlesEveryMemberExactly");
    }

    function test_fillTick_aRescaleRecordsTheEndedScaleAndEmitsItsAccumulator() public {
        _place(whale, 1e12);
        TickId id = Ticks._calcTickId(TICK, 0);
        vm.recordLogs();
        _fillOut(_bucketResting(true, TICK, false) - 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        ExecBucket memory b = _bucketAt(true, TICK, false);
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.ExecBucketRescaled.selector) {
                continue;
            }
            assertEq(logs[i].topics[1], bytes32(TickId.unwrap(id)), "the event names the slot");
            ExecBucketRescaledData memory r = abi.decode(logs[i].data, (ExecBucketRescaledData));
            assertTrue(r.inputIsToken0, "token0 grid");
            assertFalse(r.isLent, "non-lent sub-bucket");
            assertEq(r.scale, 1, "the new scale");
            assertEq(r.scaleEndAcc, b.yieldFillAcc, "the ended scale's accumulator");
            assertEq(r.remainingFactor, b.remainingFactor, "the lifted factor, as stored");
            assertEq(r.orderFixedNorm, b.orderFixedNorm, "the floored dead norm, as stored");
            assertEq(r.potNorm, b.potNorm, "the floored pot norm, as stored");
            assertEq(r.orderNormShares + r.orderYieldPrincipalNorm, 0, "the lent leg's norms are not this slot's");
            seen = true;
        }
        assertTrue(seen, "no rescale event");
        assertEq(pair.scaleEndAcc(true, false, id, 0), b.yieldFillAcc, "the snapshot of the ended scale");
        assertEq(pair.scaleEndAcc(true, false, id, 1), 0, "no snapshot of the live scale");
        _check("aRescaleRecordsTheEndedScaleAndEmitsItsAccumulator");
    }

    function test_fillTick_aRescaleFloorsEveryDeadNormByTheStep() public {
        _place(whale, 1e12 + 7);
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR * 3);
        token0.mint(minnow, 1e9 + 3);
        vm.startPrank(minnow);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(TICK, 1e9 + 3, 0, 0, address(0));
        vm.stopPrank();
        _place(alice, 1e12 + 11);
        ExecBucket memory pre = _bucketAt(true, TICK, false);
        assertEq(pre.scale, 0, "the seed fill did not rescale");
        assertGt(pre.orderFixedNorm % ExecMath.SCALE_STEP, 0, "the fixed norm sits on the step");
        assertGt(pre.potNorm % ExecMath.SCALE_STEP, 0, "the pot norm sits on the step");
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR / 2);
        ExecBucket memory post = _bucketAt(true, TICK, false);
        assertEq(post.scale, 1, "the deep fill rescaled");
        assertEq(post.orderFixedNorm, pre.orderFixedNorm / ExecMath.SCALE_STEP, "the fixed norm was not floored");
        assertEq(post.potNorm, pre.potNorm / ExecMath.SCALE_STEP, "the pot norm was not floored");
        _check("aRescaleFloorsEveryDeadNormByTheStep");
    }

    function _rescaleIn(Vm.Log[] memory logs) internal view returns (ExecBucketRescaledData memory r_) {
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.ExecBucketRescaled.selector) {
                continue;
            }
            r_ = abi.decode(logs[i].data, (ExecBucketRescaledData));
            seen = true;
        }
        assertTrue(seen, "no rescale event");
    }

    function test_fillTick_aRescaleWhosePlainAndPotRemaindersCarryFloorsTheWholeNormWhole() public {
        uint256 first = _place(whale, 1e12 + 200_000);
        uint256 second = _place(alice, 3e11 + 300_000);
        token0.mint(minnow, 1e11 + 700_000);
        vm.startPrank(minnow);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(TICK, 1e11 + 700_000, 0, 0, address(0));
        vm.stopPrank();
        ExecBucket memory pre = _bucketAt(true, TICK, false);
        assertGe(
            (pre.orderFixedNorm - pre.potNorm) % ExecMath.SCALE_STEP + pre.potNorm % ExecMath.SCALE_STEP,
            ExecMath.SCALE_STEP,
            "the plain and pot remainders carry a step"
        );
        uint256 resting = _bucketResting(true, TICK, false);
        vm.recordLogs();
        _fillOut(resting - resting * (ExecMath.RESCALE_FLOOR / 2) / pre.remainingFactor);
        ExecBucketRescaledData memory r = _rescaleIn(vm.getRecordedLogs());
        ExecBucket memory post = _bucketAt(true, TICK, false);
        assertEq(post.scale, 1, "the deep fill rescaled");
        assertEq(r.orderFixedNorm, post.orderFixedNorm, "the event reports the whole norm the view reads");
        assertEq(r.potNorm, post.potNorm, "the event reports the pot norm the view reads");
        assertEq(post.orderFixedNorm, pre.orderFixedNorm / ExecMath.SCALE_STEP, "the whole norm floors whole");
        assertEq(post.potNorm, pre.potNorm / ExecMath.SCALE_STEP, "the pot norm floors on its own");
        _fillOut(_bucketResting(true, TICK, false) / 3);
        _assertExactExit(whale, first);
        _assertExactExit(alice, second);
        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(minnow, TICK, WAD);
        uint256 before0 = token0.balanceOf(minnow);
        uint256 before1 = token1.balanceOf(minnow);
        vm.prank(minnow);
        pair.closeLiquidity(TICK, WAD, address(0));
        assertEq(token0.balanceOf(minnow) - before0, preview0, "the pot's close paid other token0 than its preview");
        assertEq(token1.balanceOf(minnow) - before1, preview1, "the pot's close paid other token1 than its preview");
        assertGt(preview1, 0, "the pot was paid its flipped proceeds");
        _check("aRescaleWhosePlainAndPotRemaindersCarryFloorsTheWholeNormWhole");
    }

    function test_flipPot_keepsItsValueAcrossARescaleAndItsPreviewsMatchExecution() public {
        _place(whale, 1e12);
        _fillToTheClamp(true, TICK);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the leg rescaled before the deposit");

        token0.mint(minnow, 1e9);
        vm.startPrank(minnow);
        token0.approve(address(pair), type(uint256).max);
        (uint256 previewShares, uint256 preview0, uint256 preview1) = _views().previewLiquidityDeposit(TICK, 1e9, 0);
        (uint128 shares, uint128 amount0, uint128 amount1) = pair.placeLiquidity(TICK, 1e9, 0, 0, address(0));
        vm.stopPrank();
        assertEq(shares, previewShares, "the deposit minted other than its preview");
        assertEq(amount0, preview0, "the deposit pulled other token0 than its preview");
        assertEq(amount1, preview1, "the deposit pulled other token1 than its preview");

        _place(alice, 1e12);
        uint256 potNorm = _bucketAt(true, TICK, false).potNorm;
        _fillToTheClamp(true, TICK);
        ExecBucket memory b = _bucketAt(true, TICK, false);
        assertEq(b.scale, 2, "the second deep fill rescaled the leg again");
        uint256 preRescale = ExecMath._bucketResting(potNorm, b.remainingFactor / ExecMath.SCALE_STEP);
        (uint256 close0, uint256 close1) = _views().previewLiquidityClose(minnow, TICK, WAD);
        assertApproxEqAbs(close0, preRescale, 1, "the rescale moved the pot's value by more than one unit");
        uint256 before0 = token0.balanceOf(minnow);
        uint256 before1 = token1.balanceOf(minnow);
        vm.prank(minnow);
        pair.closeLiquidity(TICK, WAD, address(0));
        assertEq(token0.balanceOf(minnow) - before0, close0, "the close paid other token0 than its preview");
        assertEq(token1.balanceOf(minnow) - before1, close1, "the close paid other token1 than its preview");
        _check("flipPotKeepsItsValueAcrossARescale");
    }

    function test_quoteFillTick_matchesAFillThatRescales() public {
        _place(whale, 1e12);
        uint256 b = TickMath._calcPriceAtTick(TICK, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToIn(true, 1e12 - 1, b, 1e12, 1));
        (uint128 quotedOut, uint128 quotedIn) = _views().quoteFillTick(true, TICK, amountIn);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: TICK, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the fill rescaled the bucket");
        assertEq(out, quotedOut, "quoteFillTick out != fill out");
        assertEq(used, quotedIn, "quoteFillTick in != fill in");
        _check("quoteFillTickMatchesAFillThatRescales");
    }

    function _pinnedSwapIn() internal returns (uint128 pinned_) {
        uint128 lo = 1000e18;
        uint128 hi = 4_000_000e18;
        for (uint256 i; i < 64 && pinned_ == 0; ++i) {
            uint128 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            _swap(mid);
            uint256 version = _views().getExecTickVersionDead(TICK, true);
            uint256 scale = _bucketAt(true, TICK, false).scale;
            vm.revertToState(snap);
            if (version != 0) hi = mid;
            else if (scale != 0) pinned_ = mid;
            else lo = mid;
        }
        assertGt(pinned_, 0, "no swap lands the wall under the rescale floor");
    }

    function test_quoteAmountOut_matchesASwapWhoseWallFillRescales() public {
        _place(whale, 1_000_000e6);
        uint128 amountIn = _pinnedSwapIn();
        (uint128 quoted,,,) = _views().quoteAmountOut(true, amountIn);
        uint256 out = _swap(amountIn);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the swap rescaled the wall");
        assertEq(out, quoted, "quoteAmountOut != swap out across a rescale");
        _check("quoteAmountOutMatchesASwapWhoseWallFillRescales");
    }

    function test_quoteAmountIn_matchesASwapWhoseWallFillRescales() public {
        _place(whale, 1_000_000e6);
        uint128 pinned = _pinnedSwapIn();
        (uint128 forward,,,) = _views().quoteAmountOut(true, pinned);
        (uint128 amountIn, uint128 delivered) = _views().quoteAmountIn(true, forward);
        assertLe(amountIn, pinned, "the inverse walk asks more than the forward budget");
        uint256 out = _swap(amountIn);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the swap rescaled the wall");
        assertEq(out, delivered, "quoteAmountIn's delivery != swap out");
        assertGe(out, forward, "the inverse walk's budget delivers under its target");
        _check("quoteAmountInMatchesASwapWhoseWallFillRescales");
    }

    function _landFactorFrom(uint128 wall, uint256 keep) internal returns (ExecBucket memory b_) {
        _place(whale, wall);
        uint256 b = TickMath._calcPriceAtTick(TICK, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToInCeil(true, wall - keep, b, 1e12, 1));
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: TICK, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
        b_ = _bucketAt(true, TICK, false);
    }

    function test_fillTick_landingExactlyOnTheRescaleFloorDoesNotRescale() public {
        ExecBucket memory b = _landFactorFrom(1e21, 1e15);
        assertEq(b.remainingFactor, ExecMath.RESCALE_FLOOR, "the fill landed exactly on the rescale floor");
        assertEq(b.scale, 0, "a factor on the floor does not rescale");
        _check("landingExactlyOnTheRescaleFloor");
    }

    function test_fillTick_landingOneUnderTheRescaleFloorRescalesUnderRay() public {
        ExecBucket memory b = _landFactorFrom(1e21 + 1, 1e15);
        assertEq(b.scale, 1, "a factor one under the floor rescales");
        assertEq(
            b.remainingFactor, (ExecMath.RESCALE_FLOOR - 1) * ExecMath.SCALE_STEP, "the rescale multiplied by the step"
        );
        assertLt(b.remainingFactor, RAY, "the rescaled factor stays under RAY");
        _check("landingOneUnderTheRescaleFloor");
    }

    function _assertSliceAtLag(address maker, uint256 id, uint256 lag) internal {
        Order memory o = _views().getOrder(id);
        assertEq(_bucketAt(true, TICK, false).scale - o.entryScale, lag, "the member's lag");
        uint256 resting = _restingValue(id);
        uint256 ask = resting / 3;
        assertGe(resting - ask, _minimum(true), "the slice leaves at least the minimum");
        uint256 before = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 paid = pair.cancelOrder(id, ask, false, address(0));
        assertEq(token0.balanceOf(maker) - before, paid, "the slice transferred other than its return");
        assertLe(paid, ask, "a slice paid above its ask");
        assertLe(ask - paid, 2, "a slice paid more than two units under its ask");
        uint256 left = _restingValue(id);
        assertGe(left, resting - ask, "the slice kept less than what it did not ask");
        assertLe(left, resting - paid, "the slice kept more than what it did not pay");
        assertEq(_views().getOrder(id).entryScale, o.entryScale, "the slice moved the entry scale");
        assertLe(left, _bucketResting(true, TICK, false), "the member reads above its bucket");
        _check("sliceAtLag");
    }

    function test_cancelOrder_slicesAtLagOneAndTwoPayTheirAskAndKeepTheRest() public {
        _place(minnow, 1e12);
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR * 3 / 2);
        assertEq(_bucketAt(true, TICK, false).scale, 0, "the seed fill stops above the rescale floor");
        uint256 aliceId = _place(alice, 1e12 + 7);
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR * 4 / 5);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the first crossing rescaled");
        _assertSliceAtLag(alice, aliceId, 1);
        _place(bob, 1e12 + 9);
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR / 2);
        assertEq(_bucketAt(true, TICK, false).scale, 2, "the second crossing rescaled");
        _assertSliceAtLag(alice, aliceId, 2);
        _assertExactExit(alice, aliceId);
        _check("slicesAtLagOneAndTwo");
    }

    function test_placeOrder_aResetSlotReopensAtRayRescalesAndSettlesItsMembers() public {
        uint256 aliceId = _place(alice, 1e12 + 1);
        _fillToTheClamp(true, TICK);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the first generation rescaled");
        _cancelWhole(alice, aliceId);
        ExecBucket memory reset = _bucketAt(true, TICK, false);
        assertEq(reset.remainingFactor, 0, "the last exit reset the slot");
        assertEq(reset.scale, 1, "the reset keeps the slot's scale");
        assertEq(_views().getExecTickVersionDead(TICK, true), 0, "the reset did not bump the version");

        bookedProceeds = 0;
        bookedFills = 0;
        uint256 bobId = _place(bob, 1e12 + 3);
        uint256 minnowId = _place(minnow, 1e9 + 5);
        Order memory o = _views().getOrder(bobId);
        assertEq(o.entryFactor, RAY, "the reopened slot joins at a full factor");
        assertEq(o.entryScale, 1, "a joiner of the reopened slot registers at its live scale");
        _fillToFactor(true, TICK, ExecMath.RESCALE_FLOOR / 2);
        assertEq(_bucketAt(true, TICK, false).scale, 2, "the reopened slot rescaled again");

        uint256 owed = pair.memberOutput(bobId);
        vm.prank(bob);
        (uint256 paid,) = pair.collectOrder(bobId, address(0));
        assertEq(paid, owed, "a live member of the reopened slot was paid other than its output");
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) + 1e6);
        assertEq(_views().getExecTickVersionDead(TICK, true), 1, "the whole consume closed the reopened slot");
        address[2] memory makers = [bob, minnow];
        uint256[2] memory ids = [bobId, minnowId];
        for (uint256 i; i < 2; ++i) {
            owed = pair.memberOutput(ids[i]);
            vm.prank(makers[i]);
            (uint256 collected,) = pair.collectOrder(ids[i], address(0));
            assertEq(collected, owed, "a closed-slot member of the reopened slot was paid other than its output");
            paid += collected;
        }
        _assertMembersDrewTheBookedProceeds(true, TICK, paid, 2, 1);
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reopened slot's claimants left a reservation");
        assertEq(pair.ledger0().orderBalance, 0, "the reopened slot left custody");
        _check("aResetSlotReopensAtRayRescalesAndSettlesItsMembers");
    }

    function test_collectOrder_aClosedTokenOneSlotAfterThreeRescalesSettlesEveryMemberExactly() public {
        address[4] memory makers = [alice, bob, minnow, whale];
        uint256[4] memory ids;
        for (uint256 i; i < 4; ++i) {
            ids[i] = _placeAt(makers[i], false, TICK1, uint128(1000e18 + i * 7 + 1), false);
            if (i < 3) _fillToFactor(false, TICK1, ExecMath.RESCALE_FLOOR / 2);
        }
        assertEq(_bucketAt(false, TICK1, false).scale, 3, "three rescales");
        _fillBooked(false, TICK1, _bucketResting(false, TICK1, false) + 1e18);
        assertEq(_views().getExecTickVersionDead(TICK1, false), 1, "the whole consume closed the slot");

        uint256 paid;
        for (uint256 i; i < 4; ++i) {
            uint256 owed = pair.memberOutput(ids[i]);
            uint256 before = token0.balanceOf(makers[i]);
            vm.prank(makers[i]);
            (uint256 collected,) = pair.collectOrder(ids[i], address(0));
            assertEq(collected, owed, "a closed-slot member was paid other than its output");
            assertEq(token0.balanceOf(makers[i]) - before, owed, "the closed-slot payout moved other than its output");
            paid += collected;
        }
        _assertMembersDrewTheBookedProceeds(false, TICK1, paid, 4, 3);
        ExecBucket memory closed = pair.getExecBucketDead1AtVersion(TICK1, 0);
        assertEq(closed.count, 0, "a claimant remains on the closed slot");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "the reservation outlived its claimants");
        assertEq(pair.ledger1().orderBalance, 0, "custody outlived the closed slot");
        _check("aClosedTokenOneSlotAfterThreeRescales");
    }

    function _exactWeight(uint256 id) internal view returns (uint256 weight_) {
        Order memory o = _views().getOrder(id);
        weight_ = FixedPointMathLib.fullMulDiv(
            uint256(o.inputAmount) * ExecMath.SCALE_STEP ** o.entryScale, 1e36, o.entryFactor
        );
    }

    function _bookExactShares(uint256[] memory ids, uint256 live, uint256 proceeds, uint256[] memory exact)
        internal
        view
    {
        uint256 total;
        uint256[] memory weights = new uint256[](live);
        for (uint256 j; j < live; ++j) {
            weights[j] = _exactWeight(ids[j]);
            total += weights[j];
        }
        for (uint256 j; j < live; ++j) {
            exact[j] += FixedPointMathLib.fullMulDiv(proceeds, weights[j], total);
        }
    }

    function test_upgrade_aPinnedBucketRescalesOnItsNextFill() public {
        vm.record();
        uint256 aliceId = _place(alice, 1e12 + 3);
        (, bytes32[] memory writes) = vm.accesses(address(pair));
        bytes32 bucketSlot;
        for (uint256 i; i < writes.length; ++i) {
            uint256 word = uint256(vm.load(address(pair), writes[i]));
            if (word == RAY | (uint256(1) << 128)) bucketSlot = writes[i];
        }
        assertTrue(bucketSlot != bytes32(0), "the bucket's second slot no longer reads as the pre-upgrade layout");

        uint256 bobId = _place(bob, 1e9 + 1);
        vm.store(address(pair), bucketSlot, bytes32(uint256(5e20) | (uint256(2) << 128)));
        ExecBucket memory pinned = _bucketAt(true, TICK, false);
        assertEq(pinned.remainingFactor, 5e20, "the pre-upgrade factor under the rescale floor");
        assertEq(pinned.scale, 0, "a pre-upgrade bucket reads scale zero");
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) / 2);
        ExecBucket memory b = _bucketAt(true, TICK, false);
        assertEq(b.scale, 1, "the pinned bucket rescaled on its next partial fill");
        assertGe(b.remainingFactor, ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP, "the rescale landed too low");
        assertLt(b.remainingFactor, RAY, "the rescale reached RAY");
        _assertExactExit(alice, aliceId);
        _assertExactExit(bob, bobId);
        _check("pinnedBucketRescales");
    }

    function _assertGrinderBound(uint256 residents, uint256 rounds, uint256 seed) internal {
        uint256[] memory ids = new uint256[](residents + rounds);
        uint256[] memory exact = new uint256[](residents + rounds);
        for (uint256 i; i < residents; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "resident", i)));
            ids[i] = _placeAt(address(uint160(0x60000 + i)), true, TICK, uint128(_bound(r, 1e9, 1e14) | 1), false);
        }
        uint256 live = residents;
        for (uint256 r; r < rounds; ++r) {
            uint256 roll = uint256(keccak256(abi.encode(seed, "round", r)));
            ids[live++] = _placeAt(attacker, true, TICK, uint128(_bound(roll, 1e12, 1e14) | 1), false);
            uint256 before = bookedProceeds;
            uint256 scaleBefore = _bucketAt(true, TICK, false).scale;
            _fillToFactor(
                true, TICK, _bound(roll >> 64, ExecMath.RESCALE_FLOOR / 16, ExecMath.RESCALE_FLOOR * 99 / 100)
            );
            assertEq(_bucketAt(true, TICK, false).scale, scaleBefore + 1, "the grind rescaled");
            _bookExactShares(ids, live, bookedProceeds - before, exact);
            _check("grindRound");
        }
        uint256 perUnit = _proceedsPerInputUnit(true, TICK);
        for (uint256 i; i < residents; ++i) {
            uint256 output = pair.memberOutput(ids[i]);
            assertLe(
                exact[i],
                output + (rounds + 1) * (perUnit + 1) + rounds,
                "a co-resident drew under its exact share by more than one unit of its leg per rescale"
            );
            uint256 resting = _restingValue(ids[i]);
            uint256 exactResting = _exactResting(ids[i]);
            assertLe(resting, exactResting, "a co-resident reads above its exact resting");
            assertLe(exactResting - resting, 1, "a co-resident reads more than one unit under its exact resting");
            _assertExactExit(address(uint160(0x60000 + i)), ids[i]);
            _check("grindExit");
        }
    }

    function test_rescale_aGrinderCostsEachCoResidentUnderOneUnitOfItsLegPerRescale() public {
        _assertGrinderBound(5, 6, 0);
    }

    function testFuzz_rescale_aGrinderCostsEachCoResidentUnderOneUnitOfItsLegPerRescale(uint256 seed) public {
        _assertGrinderBound(_bound(seed, 1, 6), _bound(seed >> 8, 0, 7), seed);
    }

    function testFuzz_rescale_scalesOfSlicesCollectsAndTransfersStayWithinTheExactModel(uint256 seed) public {
        uint256 cycles = _bound(seed, 1, 10);
        Book memory book;
        book = _push(book, _place(alice, uint128(_bound(seed >> 8, 1e10, 1e13) | 1)), alice);
        book = _push(book, _place(bob, uint128(_bound(seed >> 48, 1e7, 1e10) | 1)), bob);
        book = _push(book, _place(minnow, uint128(_bound(seed >> 88, _minimum(true), 1e7) | 1)), minnow);
        for (uint256 c; c < cycles; ++c) {
            uint256 r = uint256(keccak256(abi.encode(seed, c)));
            address w = address(uint160(0x20000 + c));
            book = _push(book, _placeAt(w, true, TICK, uint128(_bound(r, 1e11, 1e13) | 1), false), w);
            uint256 scaleBefore = _bucketAt(true, TICK, false).scale;
            _fillToFactor(true, TICK, _bound(r >> 64, ExecMath.RESCALE_FLOOR / 16, ExecMath.RESCALE_FLOOR * 99 / 100));
            assertEq(_bucketAt(true, TICK, false).scale, scaleBefore + 1, "the cycle rescaled the bucket");
            _checkModel(book);

            uint256 last = book.ids.length - 1;
            uint256 resting = _restingValue(book.ids[last]);
            uint256 ask = resting * _bound(r >> 128, 1, 900) / 1000;
            if (resting - ask >= _minimum(true) && ask > 2) {
                vm.prank(book.owners[last]);
                pair.cancelOrder(book.ids[last], ask, false, address(0));
                _checkModel(book);
            }
            if (c != 0 && pair.memberOutput(book.ids[last - 1]) != 0) {
                uint256 owed = pair.memberOutput(book.ids[last - 1]);
                vm.prank(book.owners[last - 1]);
                (uint256 collected,) = pair.collectOrder(book.ids[last - 1], address(0));
                assertEq(collected, owed, "a collect paid other than the member's output");
                _checkModel(book);
            }
            if (c > 1 && r % 2 == 0) {
                address from = book.owners[last - 2];
                vm.prank(from);
                pair.transferOrder(book.ids[last - 2], heir, "");
                book.owners[last - 2] = heir;
                _checkModel(book);
            }
        }
        for (uint256 i; i < book.ids.length; ++i) {
            _assertExactExit(book.owners[i], book.ids[i]);
        }
        assertEq(pair.ledger0().orderBalance, 0, "the last exit leaves no custody");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last exit leaves no reserved output");
        uint256 paid =
            token1.balanceOf(alice) + token1.balanceOf(bob) + token1.balanceOf(minnow) + token1.balanceOf(heir);
        for (uint256 c; c < cycles; ++c) {
            paid += token1.balanceOf(address(uint160(0x20000 + c)));
        }
        _assertMembersDrewTheBookedProceeds(true, TICK, paid, book.ids.length, cycles);
        _check("scalesOfSlicesCollectsAndTransfers");
    }
}

abstract contract BucketRescaleLentFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    address internal dust1 = address(0xD1);
    address internal dust2 = address(0xD2);
    address internal whale2 = address(0x1A4F);

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _openRegime() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setMinTokenAmount(true, 1e12, pairs);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);
    }

    function _ladderT0To(uint256 target) internal {
        for (uint256 j = 0; j < 250; j++) {
            uint256 remaining = target - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 20e18 ? remaining : 20e18), int16(int256(6 + j)));
        }
        assertEq(pair.ledger0().totalBorrowed, target, "ladder reached the target borrow exactly");
    }

    function _lentResting(int24 tick) internal view returns (uint256 resting_) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        resting_ = ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
    }

    function _fillLentTo(int24 tick, uint256 keep) internal returns (OrderFilledData memory d_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToIn(true, _lentResting(tick) - keep, b, 1, 1));
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                d_ = abi.decode(logs[i].data, (OrderFilledData));
            }
        }
    }

    function _assertLentFillConserves(int24 tick) internal {
        uint256 supplyBefore = pair.ledger0().totalSupplyShares;
        uint256 lentBefore = pair.ledger0().lentOrderTotal;
        ExecBucket memory pre = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        OrderFilledData memory d = _fillLentTo(tick, 1);
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        uint256 consumed = pre.restingShares - d.restingSharesAfter;
        assertGt(consumed, 0, "the lent fill landed");
        assertEq(pair.ledger0().totalSupplyShares, supplyBefore - consumed, "a rescale moved the share supply");
        assertEq(
            pair.ledger0().lentOrderTotal,
            lentBefore - (pre.filledYieldValue - d.filledYieldValueAfter),
            "a rescale moved the lent occupancy"
        );
        assertEq(b.restingShares, d.restingSharesAfter, "a rescale moved the exact share ledger");
    }

    function _fillLentToFactor(int24 tick, uint256 targetFactor) internal returns (uint256 kept_) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        uint256 resting = _lentResting(tick);
        OrderFilledData memory d = _fillLentTo(tick, resting * targetFactor / b.remainingFactor);
        kept_ = d.makerOutput + d.makerFee;
    }

    function _deadResting(int24 tick) internal view returns (uint256 resting_) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        resting_ = ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor);
    }

    function _fillDeadToFactor(int24 tick, uint256 targetFactor) internal {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        uint256 resting = _deadResting(tick);
        uint256 out = resting - resting * targetFactor / b.remainingFactor;
        uint128 amountIn =
            uint128(Sweep._outToInCeil(true, out, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1, 1));
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }
}

contract UniPoolPairBucketRescaleLentTest is BucketRescaleLentFixture {
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_rescale_lentBucketConservesSharesAndLetsZeroShareMembersExitByCashAndByRehome() public {
        _openRegime();
        int24 tick = _spotTick() - 4;
        _place(maker, true, 100e18, tick, true);
        uint256 id1 = _place(dust1, true, 1e12, tick, true);
        uint256 id2 = _place(dust2, true, 1e12, tick, true);

        for (uint256 round; round < 2; ++round) {
            uint256 fills;
            while (IUniPoolPair(address(pair)).getExecBucket(tick, true).scale == round) {
                _assertLentFillConserves(tick);
                assertLe(++fills, 12, "the lent fills never rescaled the bucket");
            }
            assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).scale, round + 1, "one rescale per round");
            if (round == 0) _place(whale2, true, 100e18, tick, true);
            _check("lentRescaleRound");
        }
        (, uint256 shares1,) = pair.memberResting(id1);
        (, uint256 shares2,) = pair.memberResting(id2);
        assertEq(shares1, 0, "the first dust member reads zero shares");
        assertEq(shares2, 0, "the second dust member reads zero shares");

        uint256 owed1 = pair.memberOutput(id1);
        uint256 cash = token0.balanceOf(dust1);
        uint256 out = token1.balanceOf(dust1);
        vm.prank(dust1);
        pair.cancelOrder(id1, 0, true, address(0));
        assertEq(token0.balanceOf(dust1), cash, "a zero-share cash exit pays no principal");
        assertEq(token1.balanceOf(dust1) - out, owed1, "a zero-share cash exit pays its output");
        _check("zeroShareCashExit");

        _ladderT0To(IUniPoolPair(address(pair)).getSideCap(true));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(5000, pairs);
        assertGt(pair.ledger0().totalBorrowed, IUniPoolPair(address(pair)).getSideCap(true), "the side is over its cap");
        uint256 owed2 = pair.memberOutput(id2);
        uint256 snap = vm.snapshotState();
        vm.prank(dust2);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.cancelOrder(id2, 0, true, address(0));
        vm.revertToState(snap);
        out = token1.balanceOf(dust2);
        vm.prank(dust2);
        pair.cancelOrder(id2, 0, false, address(0));
        (uint128 raw, uint128 positionShares,) = IUniPoolPair(address(pair)).getSupplyPosition(dust2, true);
        assertEq(positionShares, 0, "a zero-share re-home credits no shares");
        assertEq(raw, 0, "a zero-share re-home credits no raw");
        assertEq(token1.balanceOf(dust2) - out, owed2, "a zero-share re-home still pays its output");
        assertEq(IUniPoolPair(address(pair)).getOrder(id2).owner, address(0), "the re-homed order is pruned");
        _check("zeroShareRehome");
    }

    function _zeroFeeRegime() internal returns (int24 tick_) {
        _openRegime();
        vm.prank(address(factory));
        pair.setFees(0, 0, 0, 0);
        tick_ = _spotTick() - 4;
    }

    function _lentScale(int24 tick) internal view returns (uint256 scale_) {
        scale_ = IUniPoolPair(address(pair)).getExecBucket(tick, true).scale;
    }

    function _deadScale(int24 tick) internal view returns (uint256 scale_) {
        scale_ = IUniPoolPair(address(pair)).getExecBucketDead(tick, true).scale;
    }

    function _assertLentSliceAtLag(address who, uint256 id, int24 tick, uint256 lag) internal {
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        assertEq(_lentScale(tick) - o.entryScale, lag, "the member's lag");
        (,, uint256 value) = pair.memberResting(id);
        uint256 ask = value / 3;
        uint256 sharePrice = SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex) + 1;
        uint256 before = token0.balanceOf(who);
        vm.prank(who);
        uint256 paid = pair.cancelOrder(id, ask, true, address(0));
        assertEq(token0.balanceOf(who) - before, paid, "the lent slice transferred other than its return");
        assertLe(paid, ask + sharePrice, "a lent slice paid over one share price above its ask");
        assertLe(ask, paid + 2 * sharePrice, "a lent slice paid over two share prices under its ask");
        (,, uint256 left) = pair.memberResting(id);
        assertGe(left + sharePrice, value - ask, "the lent slice kept less than what it did not ask");
        assertEq(IUniPoolPair(address(pair)).getOrder(id).entryScale, o.entryScale, "the slice moved the entry scale");
        _check("lentSliceAtLag");
    }

    function test_cancelOrder_aLentSliceAtLagOneAndTwoPaysItsAsk() public {
        int24 tick = _zeroFeeRegime();
        _place(maker, true, 100e18, tick, true);
        _fillLentToFactor(tick, ExecMath.RESCALE_FLOOR * 3 / 2);
        assertEq(_lentScale(tick), 0, "the seed fill stops above the rescale floor");
        uint256 id = _place(dust1, true, 2000e18 + 7, tick, true);
        _fillLentToFactor(tick, ExecMath.RESCALE_FLOOR * 4 / 5);
        assertEq(_lentScale(tick), 1, "the first crossing rescaled");
        _assertLentSliceAtLag(dust1, id, tick, 1);
        _place(whale2, true, 100e18 + 9, tick, true);
        _fillLentToFactor(tick, ExecMath.RESCALE_FLOOR / 2);
        assertEq(_lentScale(tick), 2, "the second crossing rescaled");
        _assertLentSliceAtLag(dust1, id, tick, 2);

        uint256 owed = pair.memberOutput(id);
        (,, uint256 value) = pair.memberResting(id);
        uint256 cash = token0.balanceOf(dust1);
        uint256 out = token1.balanceOf(dust1);
        vm.prank(dust1);
        pair.cancelOrder(id, 0, true, address(0));
        assertEq(token0.balanceOf(dust1) - cash, value, "the whole lent cancel paid other than its resting value");
        assertEq(token1.balanceOf(dust1) - out, owed, "the whole lent cancel paid other than its output");
        _check("aLentSliceAtLagOneAndTwo");
    }

    function _consumeLentBooked(int24 tick) internal returns (uint256 kept_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToIn(true, _lentResting(tick) * 2, b, 1, 1) + 1e18);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                kept_ += d.makerOutput + d.makerFee;
            }
        }
    }

    function test_collectOrder_aClosedLentSlotAfterTwoRescalesSettlesAgainstTheBookedProceeds() public {
        int24 tick = _zeroFeeRegime();
        address[3] memory makers = [maker, dust1, whale2];
        uint256[3] memory ids;
        ids[0] = _place(maker, true, 100e18 + 3, tick, true);
        ids[1] = _place(dust1, true, 1e15 + 1, tick, true);
        uint256 booked = _fillLentToFactor(tick, ExecMath.RESCALE_FLOOR / 2);
        assertEq(_lentScale(tick), 1, "the first fill rescaled");
        ids[2] = _place(whale2, true, 50e18 + 9, tick, true);
        booked += _fillLentToFactor(tick, ExecMath.RESCALE_FLOOR / 2);
        assertEq(_lentScale(tick), 2, "the second fill rescaled");
        booked += _consumeLentBooked(tick);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "the whole consume closed the slot");

        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            uint256 owed = pair.memberOutput(ids[i]);
            vm.prank(makers[i]);
            (uint256 collected,) = pair.collectOrder(ids[i], address(0));
            assertEq(collected, owed, "a closed lent member was paid other than its output");
            paid += collected;
        }
        uint256 perUnit = Sweep._outToInCeil(
            true,
            SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex) + 1,
            TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID),
            1,
            1
        );
        assertLe(paid, booked, "the lent members drew more than the fills booked");
        assertGe(paid + (3 * 4 + 3) * perUnit, booked, "the lent members drew under the booked proceeds");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the closed lent slot left a reservation");
        _check("aClosedLentSlotAfterTwoRescales");
    }

    function _lentExactWeight(uint256 id) internal view returns (uint256 weight_) {
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        weight_ = FixedPointMathLib.fullMulDiv(
            uint256(o.inputShares) * ExecMath.SCALE_STEP ** o.entryScale, 1e36, o.entryFactor
        );
    }

    function _bookLentExactShares(uint256[] memory ids, uint256 live, uint256 proceeds, uint256[] memory exact)
        internal
        view
    {
        uint256 total;
        uint256[] memory weights = new uint256[](live);
        for (uint256 j; j < live; ++j) {
            weights[j] = _lentExactWeight(ids[j]);
            total += weights[j];
        }
        for (uint256 j; j < live; ++j) {
            exact[j] += FixedPointMathLib.fullMulDiv(proceeds, weights[j], total);
        }
    }

    function _grindLent(int24 tick, uint256 target, uint256[] memory ids, uint256 live, uint256[] memory exact)
        internal
        returns (uint256 fills_)
    {
        uint256 scaleBefore = _lentScale(tick);
        while (_lentScale(tick) == scaleBefore) {
            _bookLentExactShares(ids, live, _fillLentToFactor(tick, target), exact);
            assertLe(++fills_, 12, "the lent grind never rescaled the bucket");
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_rescale_aLentMemberLosesUnderTheBoundInShares(uint256 seed) public {
        int24 tick = _zeroFeeRegime();
        _tryBorrowToken0(60e18, 6);
        vm.warp(block.timestamp + 365 days);
        pair.updateState();
        _repayAll();
        uint256 residents = _bound(seed, 1, 4);
        uint256 rounds = _bound(seed >> 8, 0, 4);
        uint256[] memory ids = new uint256[](residents + rounds);
        uint256[] memory exact = new uint256[](residents + rounds);
        for (uint256 i; i < residents; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "resident", i)));
            ids[i] = _place(address(uint160(0x70000 + i)), true, uint128(_bound(r, 1e13, 3e20) | 1), tick, true);
        }
        uint256 live = residents;
        uint256 fills;
        for (uint256 r; r < rounds; ++r) {
            uint256 roll = uint256(keccak256(abi.encode(seed, "round", r)));
            ids[live++] = _place(whale2, true, uint128(_bound(roll, 1e20, 3e20) | 1), tick, true);
            fills += _grindLent(
                tick,
                _bound(roll >> 64, ExecMath.RESCALE_FLOOR / 16, ExecMath.RESCALE_FLOOR * 99 / 100),
                ids,
                live,
                exact
            );
            _check("lentGrindRound");
        }
        uint256 perUnit = Sweep._outToInCeil(
            true,
            SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex) + 1,
            TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID),
            1,
            1
        );
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        for (uint256 i; i < residents; ++i) {
            assertLe(
                exact[i],
                pair.memberOutput(ids[i]) + (rounds + 1) * (perUnit + 1) + fills,
                "a lent member drew under its exact share by more than one share per rescale"
            );
            Order memory o = IUniPoolPair(address(pair)).getOrder(ids[i]);
            uint256 lag = b.scale - o.entryScale;
            uint256 exactShares = lag >= 12
                ? 0
                : FixedPointMathLib.fullMulDiv(o.inputShares, b.remainingFactor, o.entryFactor) / ExecMath.SCALE_STEP
                    ** lag;
            (, uint256 shares,) = pair.memberResting(ids[i]);
            assertLe(shares, exactShares, "a lent member reads above its exact shares");
            assertLe(exactShares - shares, 1, "a lent member reads more than one share under its exact shares");
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_aRescaleFloorsEveryLentNormByTheStep() public {
        int24 tick = _zeroFeeRegime();
        _tryBorrowToken0(60e18, 6);
        vm.warp(block.timestamp + 365 days);
        pair.updateState();
        _repayAll();
        _place(maker, true, 100e18 + 3, tick, true);
        _place(dust1, true, 7e18 + 11, tick, true);
        ExecBucket memory pre = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertGt(pre.orderNormShares % ExecMath.SCALE_STEP, 0, "the share norm sits on the step");
        assertGt(pre.orderYieldPrincipalNorm % ExecMath.SCALE_STEP, 0, "the principal norm sits on the step");
        uint256 fills;
        while (_lentScale(tick) == 0) {
            _fillLentToFactor(tick, ExecMath.RESCALE_FLOOR / 2);
            assertLe(++fills, 12, "the lent fills never rescaled the bucket");
        }
        ExecBucket memory post = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(post.scale, 1, "one rescale");
        assertEq(post.orderNormShares, pre.orderNormShares / ExecMath.SCALE_STEP, "the share norm was not floored");
        assertEq(
            post.orderYieldPrincipalNorm,
            pre.orderYieldPrincipalNorm / ExecMath.SCALE_STEP,
            "the principal norm was not floored"
        );
        _check("aRescaleFloorsEveryLentNormByTheStep");
    }

    function test_collectOrder_aLagSevenMemberWithANearMaximumNormStillCollects() public {
        int24 tick = _zeroFeeRegime();
        _place(maker, true, 1e18, tick, false);
        _fillDeadToFactor(tick, ExecMath.RESCALE_FLOOR * 3 / 2);
        assertEq(_deadScale(tick), 0, "the seed fill stops above the rescale floor");
        uint256 id = _place(dust1, true, 3e38, tick, false);
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        assertGt(
            ExecMath._translate(ExecMath._normalize(o.inputAmount, o.entryFactor), 7),
            0,
            "the member's norm survives seven floors"
        );
        for (uint256 lag = 1; lag <= 7; ++lag) {
            _fillDeadToFactor(tick, lag == 1 ? ExecMath.RESCALE_FLOOR * 4 / 5 : ExecMath.RESCALE_FLOOR / 2);
            assertEq(_deadScale(tick), lag, "every cycle rescaled");
            _place(whale2, true, 1e18, tick, false);
        }
        vm.prank(dust1);
        pair.collectOrder(id, address(0));
        _fillDeadToFactor(tick, IUniPoolPair(address(pair)).getExecBucketDead(tick, true).remainingFactor / 2);
        assertEq(_deadScale(tick), 7, "the half fill did not rescale");
        uint256 owed = pair.memberOutput(id);
        assertGt(owed, 0, "a lag-seven member's weight drew nothing from its scale's fill");
        vm.prank(dust1);
        (uint256 collected,) = pair.collectOrder(id, address(0));
        assertEq(collected, owed, "the lag-seven collect paid other than its output");
        _check("aLagSevenMemberWithANearMaximumNormStillCollects");
    }
}
