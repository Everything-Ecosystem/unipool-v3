// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    FillTickParams,
    FrontReason,
    InterestParams,
    OrderFilledData,
    OrderValue,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { LentFillChargesBookedGrowthFixture } from "./UniPoolPairLentFillChargesBookedGrowth.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

abstract contract LentFillBookingAttackFixture is LentFillChargesBookedGrowthFixture {
    using FixedPointMathLib for uint256;

    function _grossDebt() internal view returns (uint256 gross_) {
        int256 front = _views().getFrontedYield(true);
        gross_ = _views().getTotalBorrowed0() + (front > 0 ? uint256(front) : 0);
    }

    function _swapOut0(uint128 amountIn) internal returns (bool ok_, uint256 out_) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
            out_ = token0.balanceOf(taker) - before;
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                "the swap reverted where its quote passed, and not on a parked preamble"
            );
        }
        vm.stopPrank();
    }

    function _preambleAhead() internal view returns (bool pending_) {
        Ledger memory l = pair.ledger0();
        pending_ = _views().getSideCap(true)
            != Availability._calcSideCap(
                l.pricingReserve,
                _views().getBorrowLimitBps(),
                _views().getLendBorrowBps(),
                _views().getLendFactor(true),
                l.lentOrderTotal,
                l.lentCollatTotal,
                l.supplyBalance,
                false
            );
    }

    function _swapOverTheWalls(uint128 amountIn) internal returns (bool ok_, Crossing memory c_) {
        c_.fills = new uint256[](wallIds.length);
        c_.cut = new bool[](wallIds.length);
        uint256 lentBefore = pair.ledger0().lentOrderTotal;
        vm.recordLogs();
        ok_ = _swapRun(amountIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok_) return (ok_, c_);
        _check("after the swap over the walls");
        uint256 lentOut;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) {
                _readFrontBooking(logs[i], c_);
                continue;
            }
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            if (d.isLent) lentOut += d.filledInput;
            int24 tick = int24(int256(uint256(logs[i].topics[1])) >> 232);
            for (uint256 k; k < wallTicks.length; ++k) {
                if (wallTicks[k] != tick || !d.isLent) continue;
                c_.fills[k] += d.filledInput;
                c_.cut[k] = c_.cut[k] || d.remainingFactorAfter != 0;
            }
        }
        c_.growthOut = lentOut.zeroFloorSub(lentBefore - pair.ledger0().lentOrderTotal);
    }

    function _readFrontBooking(Vm.Log memory log, Crossing memory c) internal pure {
        if (log.topics.length == 0 || log.topics[0] != IUniPoolPairCore.YieldFronted.selector) return;
        (bool isToken0, FrontReason reason, uint128 booked,) =
            abi.decode(log.data, (bool, FrontReason, uint128, int128));
        if (isToken0 && reason == FrontReason.FILL) c.booked += booked;
    }

    function _swapPaysEachWallItsHandCancel(uint128 amountIn) internal {
        uint256 root = vm.snapshotState();
        (bool ok, Crossing memory c) = _swapOverTheWalls(amountIn);
        vm.revertToStateAndDelete(root);
        if (!ok) return;
        for (uint256 i; i < wallIds.length; ++i) {
            if (i != 0 && _preambleAhead()) break;
            OrderValue memory v = _value(wallIds[i]);
            uint256 hand = _handMax(wallIds[i], maker);
            assertLe(c.fills[i], hand + TOLERANCE, "a swap paid a wall more than its hand cancel after the walls above");
            if (c.fills[i] == 0) continue;
            if (!c.cut[i]) {
                assertApproxEqAbs(
                    hand,
                    v.value,
                    TOLERANCE * _growthRatio(v.value, v.principal),
                    "a wall the swap took whole is not whole for its hand cancel after the walls above"
                );
            }
            uint256 ask = !c.cut[i] && hand == v.value ? 0 : FixedPointMathLib.min(c.fills[i], hand);
            assertTrue(_cancel(wallIds[i], maker, ask, true), "the hand cancel of what the swap took reverted");
            _check("after a hand cancel of what the swap took");
        }
    }

    struct Knobs {
        uint256 lendBorrowBps;
        uint256 borrowLimitBps;
        uint256 cutPips;
        uint256 principalBps;
        uint256 growthBps;
        bool credit;
        bool frontFirst;
        bool deadToo;
    }

    function _knobs(uint256 seed) internal pure returns (Knobs memory k_) {
        uint16[8] memory rates = [uint16(1), 2, 100, 3333, 9000, 9999, 10_000, 5000];
        uint16[4] memory limits = [uint16(8500), 1000, 5000, 9999];
        uint24[4] memory cuts = [uint24(150_000), 0, 500_000, 900_000];
        k_.lendBorrowBps = rates[seed % 8];
        k_.borrowLimitBps = limits[(seed >> 8) % 4];
        k_.cutPips = cuts[(seed >> 16) % 4];
        k_.principalBps = 9000 + (seed >> 24) % 1001;
        k_.growthBps = (seed >> 40) % 20_001;
        k_.credit = (seed >> 64) % 3 == 0;
        k_.frontFirst = (seed >> 72) % 3 == 0;
        k_.deadToo = (seed >> 80) % 2 == 0;
    }

    function _setKnobs(Knobs memory k) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setLendBorrowBps(uint16(k.lendBorrowBps), pairs);
        factory.setBorrowLimitBps(uint16(k.borrowLimitBps), pairs);
        PairToken[] memory t0 = new PairToken[](1);
        t0[0] = PairToken({ pair: _views(), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: uint24(k.cutPips),
                optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                interestRateBaseBps: DefaultPairConfig.INTEREST_RATE_BASE_BPS,
                interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
                interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS
            }),
            t0
        );
        emit log_named_uint("lendBorrowBps", k.lendBorrowBps);
        emit log_named_uint("borrowLimitBps", k.borrowLimitBps);
        emit log_named_uint("protocolInterestFeePips", k.cutPips);
    }

    function _arm(uint256 curveSeed, Knobs memory k, uint256 warp, uint256 donation) internal {
        _open(curveSeed);
        _setKnobs(k);
        _lendAs(lender, 50e18);
        if (k.frontFirst) _lendAs(theLender, 300e18);
        uint128[4] memory sizes = [uint128(0.7e18), 5.6e18, 50e18, 444e18];
        int24 st = _spotTick();
        for (uint256 i; i < 4; ++i) {
            int24 tick = st - 2 - int24(int256(i));
            uint256 size = _roomFor(sizes[i], tick);
            if (size == 0) continue;
            wallIds.push(_place(maker, true, uint128(size), tick, true));
            wallTicks.push(tick);
            if (k.deadToo && i == 1) _place(maker2, true, 3e18, tick, false);
        }
        vm.assume(wallIds.length != 0);
        _borrow(_views().getSideCap(true) * 6000 / BPS);
        vm.warp(vm.getBlockTimestamp() + warp);
        pair.updateState();
        if (donation != 0) {
            token0.mint(address(this), donation);
            token0.transfer(address(pair), donation);
        }
        pair.stabilize();
        if (k.credit) {
            _repayEveryLoan();
            pair.stabilize();
        }
        if (k.frontFirst) {
            uint256 max = _views().getMaxUnlendAssets(theLender, true);
            if (max != 0) assertTrue(_unlend(theLender, max), "regime: the first supplier's max unlend");
            pair.stabilize();
        }
        _toTheEdge(k);
        _check("armed at the edge");
        emit log_named_int("front ledger", _views().getFrontedYield(true));
        emit log_named_int("backing excess", _X(true));
        emit log_named_uint("headroom", _headroom());
    }

    function _toTheEdge(Knobs memory k) internal {
        uint256 principal;
        uint256 growth;
        for (uint256 i; i < wallIds.length; ++i) {
            OrderValue memory v = _value(wallIds[i]);
            principal += v.principal;
            growth += v.value - v.principal;
        }
        uint256 shed = principal * _views().getLendBorrowBps() / BPS;
        uint256 target = shed * k.principalBps / BPS + growth * k.growthBps / BPS;
        _borrow(_headroom().zeroFloorSub(target));
        pair.stabilize();
    }

    function _assertFrontWithinTheReceivable(string memory where) internal view {
        Ledger memory l = pair.ledger0();
        uint256 receivable = SupplyIndex._supplierUnpaidInterest(
            l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, l.unrealizedInterestCut, l.interestCutFraction
        );
        assertLe(
            l.frontedYield, receivable, string.concat("the positive front passed the supplier receivable @", where)
        );
    }

    function _assertSupplierLeavesWhole(address who) internal {
        (, uint128 shares, uint256 value) = _views().getSupplyPosition(who, true);
        if (shares == 0) return;
        assertEq(
            _views().getMaxUnlendShares(who, true), shares, "a supplier cannot leave whole once every loan is repaid"
        );
        uint256 before = token0.balanceOf(who);
        vm.prank(who);
        pair.unlendShares(true, shares, who);
        assertEq(token0.balanceOf(who) - before, value, "a supplier left with less than its value");
        _check("a supplier leaves once every loan is repaid");
    }

    function _assertLendersLeaveWhole() internal {
        _repayEveryLoan();
        pair.stabilize();
        _check("every loan repaid");
        for (uint256 i; i < wallIds.length; ++i) {
            uint256 v = _value(wallIds[i]).value;
            if (v == 0) continue;
            uint256 before = token0.balanceOf(maker);
            assertTrue(
                _cancel(wallIds[i], maker, 0, true), "a lent order cannot leave in cash once every loan is repaid"
            );
            assertEq(token0.balanceOf(maker) - before, v, "a lent order left with less than its value");
            _check("a lent order leaves once every loan is repaid");
        }
        _assertSupplierLeavesWhole(lender);
        _assertSupplierLeavesWhole(theLender);
    }

    function _assertQuoteIsTheSwap(uint128 amountIn) internal {
        uint128 quotedOut;
        try _views().quoteAmountOut(true, amountIn) returns (uint128 out, uint256, uint256, uint256) {
            quotedOut = out;
        } catch {
            assertFalse(_swapRun(amountIn), "the swap passed where its quote reverted");
            return;
        }
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 out) = _swapOut0(amountIn);
        if (!ok) return;
        assertEq(out, quotedOut, "quoteAmountOut != swap");
        _check("after the quoted swap");
        _assertFrontWithinTheReceivable("after the quoted swap");
        vm.revertToStateAndDelete(snap);
        if (quotedOut < 2) return;
        try _views().quoteAmountIn(true, quotedOut / 2) returns (uint128 quotedIn, uint128 delivered) {
            (ok, out) = _swapOut0(quotedIn);
            if (!ok) return;
            assertEq(out, delivered, "quoteAmountIn's delivered output != swap");
            _check("after the exact-out swap");
        } catch { }
    }

    function _assertQuoteIsTheFillTick(int24 tick) internal {
        bool parked = _preambleSettlesAndParksTheOutSide();
        bytes memory quoted;
        try _views().quoteFillTick(true, tick, FILL_ALL) returns (uint128 out, uint128 used) {
            quoted = abi.encode(out, used);
        } catch (bytes memory reason) {
            quoted = reason;
        }
        token1.mint(taker, FILL_ALL);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        bytes memory executed;
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: FILL_ALL, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            executed = abi.encode(out, used);
        } catch (bytes memory reason) {
            executed = reason;
        }
        vm.stopPrank();
        if (executed.length == 4 && bytes4(executed) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) return;
        if (parked) {
            _assertFillTickFailsClosed(executed, quoted);
        } else {
            assertEq(executed, quoted, "quoteFillTick != fillTick");
        }
    }

    function _attackSwap(uint256 amountSeed) internal {
        uint128 largest = _largestQuotedSwap();
        if (largest < 1e15) return;
        uint128 amountIn = uint128(bound(amountSeed, 1e15, largest));
        bool within = _grossDebt() <= pair.committedSideCap(true);
        uint256 snap = vm.snapshotState();
        _assertQuoteIsTheSwap(amountIn);
        vm.revertToState(snap);
        (bool ok, Pass memory r) = _passOver(_swapRun, amountIn);
        if (ok) {
            if (within) assertLe(r.grossAfter, r.reserveNeutralCap, "the pass booked past the post-fill side cap");
            else assertEq(r.principalOut, 0, "a pass past the cap let lent principal out");
            _assertFrontWithinTheReceivable("after the pass");
            _assertLendersLeaveWhole();
        }
        vm.revertToStateAndDelete(snap);
        _swapPaysEachWallItsHandCancel(amountIn);
    }

    function _attackFillTick(uint256 wallSeed) internal {
        _attackFillTick(wallSeed, true);
    }

    function _attackFillTick(uint256 wallSeed, bool exact) internal {
        uint256 i = bound(wallSeed, 0, wallIds.length - 1);
        OrderValue memory v = _value(wallIds[i]);
        if (v.value == 0) return;
        uint256 hand = _handMax(wallIds[i], maker);
        uint256 snap = vm.snapshotState();
        uint256 fill = _lentFillTick(wallTicks[i]);
        _check("after the fillTick");
        _assertFrontWithinTheReceivable("after the fillTick");
        if (fill != 0) _assertLendersLeaveWhole();
        vm.revertToState(snap);
        _assertQuoteIsTheFillTick(wallTicks[i]);
        vm.revertToStateAndDelete(snap);
        emit log_named_uint("order value", v.value);
        emit log_named_uint("order principal", v.principal);
        emit log_named_uint("fillTick pays", fill);
        emit log_named_uint("hand cancel pays", hand);
        assertLe(fill, hand + TOLERANCE, "the fillTick paid more than the hand cancel of the same order");
        if (!exact) return;
        assertLe(
            hand,
            fill + TOLERANCE * _growthRatio(v.value, v.principal),
            "the fillTick paid less than the hand cancel of the same order"
        );
    }

    function _lentFillTick(int24 tick) internal returns (uint256 lent_) {
        vm.recordLogs();
        _fillTickTry(tick, FILL_ALL);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.inputIsToken0 && d.isLent) lent_ += d.filledInput;
        }
    }

    function _settleTheWallEdge(uint256 i) internal {
        uint256 lo;
        uint256 hi = _headroom();
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool fits = _borrow(mid) == mid && _cancelPasses(wallIds[i], maker, 0);
            vm.revertToStateAndDelete(snap);
            if (fits) lo = mid;
            else hi = mid;
        }
        _borrow(lo);
        pair.stabilize();
        _check("at the wall's edge");
    }

    function _fuzzWallEdge(uint256 curveSeed, uint256 knobSeed, uint256 warp, uint256 donation, uint256 wallSeed)
        internal
    {
        _fuzzWallEdge(curveSeed, knobSeed, warp, donation, wallSeed, true);
    }

    function _fuzzWallEdge(
        uint256 curveSeed,
        uint256 knobSeed,
        uint256 warp,
        uint256 donation,
        uint256 wallSeed,
        bool exact
    ) internal {
        Knobs memory k = _knobs(knobSeed);
        k.principalBps = BPS;
        k.growthBps = 20_000;
        _arm(curveSeed, k, bound(warp, 1 days, 365 days), bound(donation, 0, 2000e18));
        uint256 i = bound(wallSeed, 0, wallIds.length - 1);
        vm.assume(_cancelPasses(wallIds[i], maker, 0));
        _settleTheWallEdge(i);
        _attackFillTick(i, exact);
    }

    function _fuzzSwap(uint256 curveSeed, uint256 knobSeed, uint256 warp, uint256 donation, uint256 amountSeed)
        internal
    {
        _arm(curveSeed, _knobs(knobSeed), bound(warp, 1 days, 365 days), bound(donation, 0, 2000e18));
        _attackSwap(amountSeed);
    }

    function _fuzzFillTick(uint256 curveSeed, uint256 knobSeed, uint256 warp, uint256 donation, uint256 wallSeed)
        internal
    {
        _arm(curveSeed, _knobs(knobSeed), bound(warp, 1 days, 365 days), bound(donation, 0, 2000e18));
        _attackFillTick(wallSeed);
    }
}

abstract contract LentFillBookingAttackTest is LentFillBookingAttackFixture {
    using FixedPointMathLib for uint256;

    function _fixed(uint256 rate, bool credit, bool frontFirst, uint256 cutPips, uint256 growthBps)
        internal
        pure
        returns (Knobs memory k_)
    {
        k_.lendBorrowBps = rate;
        k_.borrowLimitBps = 8500;
        k_.cutPips = cutPips;
        k_.principalBps = BPS;
        k_.growthBps = growthBps;
        k_.credit = credit;
        k_.frontFirst = frontFirst;
        k_.deadToo = true;
    }

    function test_swap_creditAndNoReceivable_atLendBorrowBpsOne() public {
        _arm(3, _fixed(1, true, false, 150_000, 5000), 180 days, 0);
        _attackSwap(type(uint256).max);
    }

    function test_swap_creditAndNoReceivable_atLendBorrowBpsFull() public {
        _arm(3, _fixed(10_000, true, false, 150_000, 5000), 180 days, 0);
        _attackSwap(type(uint256).max);
    }

    function test_swap_receivableTakenByAnEarlierFront_maxCut() public {
        _arm(3, _fixed(9000, false, true, 900_000, 20_000), 365 days, 0);
        _attackSwap(type(uint256).max);
    }

    function test_swap_receivableTakenByAnEarlierFront_surplusFundsTheFirstWall() public {
        _arm(3, _fixed(9000, false, true, 150_000, 20_000), 365 days, 30e18);
        _attackSwap(type(uint256).max);
    }

    function test_fillTick_growthFreeWallAtLendBorrowBpsOne_paysItsHandCancel() public {
        _open(0);
        Knobs memory k = _fixed(1, false, false, 150_000, 0);
        _setKnobs(k);
        _lendAs(lender, 50e18);
        int24 tick = _spotTick() - 2;
        wallIds.push(_place(maker, true, uint128(_roomFor(50e18, tick) - 12_345), tick, true));
        wallTicks.push(tick);
        _borrow(_headroom() * 95 / 100);
        pair.stabilize();
        uint256 lo;
        uint256 hi = _headroom();
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool fits = _borrow(mid) == mid && _cancelPasses(wallIds[0], maker, 0);
            vm.revertToStateAndDelete(snap);
            if (fits) lo = mid;
            else hi = mid;
        }
        _borrow(lo);
        pair.stabilize();
        assertEq(_value(wallIds[0]).value, _value(wallIds[0]).principal, "regime: the wall has not grown");
        _attackFillTick(0);
    }

    function test_pastTheCapWithANonzeroLendBorrowBps_noLentValueLeavesInCash() public {
        _open(4);
        int24 tick = _spotTick() - 2;
        wallIds.push(_place(maker, true, uint128(_roomFor(50e18, tick)), tick, true));
        wallTicks.push(tick);
        _lendAs(lender, 200e18);
        _borrow(_headroom() * 98 / 100);
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setBorrowLimitBps(1000, pairs);
        factory.setLendBorrowBps(1000, pairs);
        pair.stabilize();
        assertGt(_grossDebt(), _views().getSideCap(true), "regime: the side is past its cap");
        assertGt(_views().getLendBorrowBps(), 0, "regime: a nonzero lendBorrowBps");
        assertFalse(_cancelPasses(wallIds[0], maker, 0), "regime: the cash hand cancel is refused");
        uint256 lentBefore = pair.ledger0().lentOrderTotal;
        assertEq(_fillTickTry(tick, FILL_ALL), 0, "a fillTick past the cap paid a lent order in cash");
        assertEq(pair.ledger0().lentOrderTotal, lentBefore, "a fillTick past the cap let lent principal out");
        (bool ok, Pass memory r) = _passOver(_swapRun, 50e18);
        if (ok) {
            assertEq(r.principalOut, 0, "a swap past the cap let lent principal out");
            assertEq(r.booked, 0, "a swap past the cap booked a front");
        }
        _check("past the cap");
        assertTrue(_cancel(wallIds[0], maker, 0, false), "the re-homing cancel past the cap reverted");
        _check("after the re-home");
        _assertLendersLeaveWhole();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillBookingAttackCurveModelTest is LentFillBookingAttackTest {
    function test_fillTick_grownWallAtItsEdgeOnATinySurplusAtLendBorrowBps9999_paysItsHandCancel() public {
        _fuzzWallEdge(
            9_950_330_852_905_940,
            87_112_285_931_760_246_646_623_899_502_532_662_136_117,
            452_312_834_997_980_763_129_447_076_158_761_568_858_350_108_524_737_331_201_744_857_029_930_828_084,
            20_775,
            309_485_000_597_973_031_870_025_249
        );
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_swap_anyKnobs_neverShortNeverPastTheCapNeverMoreThanTheHand(
        uint256 curveSeed,
        uint256 knobSeed,
        uint256 warp,
        uint256 donation,
        uint256 amountSeed
    ) public {
        _fuzzSwap(curveSeed, knobSeed, warp, donation, amountSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_fillTick_anyKnobs_paysItsHandCancel(
        uint256 curveSeed,
        uint256 knobSeed,
        uint256 warp,
        uint256 donation,
        uint256 wallSeed
    ) public {
        _fuzzFillTick(curveSeed, knobSeed, warp, donation, wallSeed);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_fillTick_anyKnobsAtTheWallsEdge_paysItsHandCancel(
        uint256 curveSeed,
        uint256 knobSeed,
        uint256 warp,
        uint256 donation,
        uint256 wallSeed
    ) public {
        _fuzzWallEdge(curveSeed, knobSeed, warp, donation, wallSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_fillTick_anyKnobsAtTheWallsEdge_neverMoreThanItsHandCancel(
        uint256 curveSeed,
        uint256 knobSeed,
        uint256 warp,
        uint256 donation,
        uint256 wallSeed
    ) public {
        _fuzzWallEdge(curveSeed, knobSeed, warp, donation, wallSeed, false);
    }
}
