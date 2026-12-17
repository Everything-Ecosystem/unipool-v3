// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    FrontReason,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract LentFillChargesBookedGrowthFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant TOLERANCE = 16;
    uint128 internal constant FILL_ALL = 1e30;
    uint256 internal constant BPS = 10_000;
    uint128 internal constant TWIN = 100e18;

    address internal bob = address(0xB0BB);
    address internal theLender = address(0xF4ED);
    address internal lender = address(0x1E4D);

    uint256 internal bobId;
    int24 internal bobTick;
    uint256[] internal wallIds;
    int24[] internal wallTicks;

    struct SideState {
        uint256 sideCap;
        uint256 totalBorrowed;
        int256 front;
        int256 excess;
        uint256 free;
        uint256 balance;
        uint256 lentOrderTotal;
        uint256 supplyBalance;
    }

    struct Exits {
        uint256 value;
        uint256 principal;
        uint256 fill;
        uint256 hand;
        uint256 unlend;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _open(uint256 curveSeed) internal {
        CurvePreset memory curve = CurvePresets.every()[bound(curveSeed, 0, CurvePresets.every().length - 1)];
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            10_000,
            1000e18,
            500e18,
            lp,
            atMinTickBuffer(factory, 10_000, config)
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        PairToken[] memory t0 = new PairToken[](1);
        t0[0] = PairToken({ pair: p, isToken0: true });
        factory.setLendFactor(20_000, t0);
        emit log_string(curve.name);
    }

    function _lendAs(address who, uint128 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _liqTick0(int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = _views()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _views().getInterestMultiplier0(), _views().previewYieldAccumulator(true), true
            ) + _views().getTickBuffer() + margin;
    }

    function _borrowOnce(uint256 amount, int16 margin) internal returns (bool ok_) {
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: _liqTick0(margin), maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _borrow(uint256 amount) internal returns (uint256 borrowed_) {
        for (uint256 j; j < 200 && borrowed_ < amount; ++j) {
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 chunk = FixedPointMathLib.min(amount - borrowed_, FixedPointMathLib.min(onTick, inRange));
            if (chunk == 0) continue;
            if (_borrowOnce(chunk, margin)) borrowed_ += chunk;
        }
    }

    function _repayEveryLoan() internal {
        for (uint256 j = loans.length; j > 0; j--) {
            LoanInfo memory loan = _views().getLoan(LoanBook.batchOf(address(pair), loans[j - 1]), loans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 due = Repay._calcAmountToRepay(loan.scaledDebt, _views().getInterestMultiplier0());
            token0.mint(borrower, due + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            (,, bytes memory batch) = pair.repay(
                RepayParams({
                    loanId: loans[j - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                }),
                LoanBook.batchOf(address(pair), loans[j - 1])
            );
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            vm.stopPrank();
        }
        delete loans;
    }

    function _headroom() internal view returns (uint256 headroom_) {
        int256 front = _views().getFrontedYield(true);
        uint256 gross = _views().getTotalBorrowed0() + (front > 0 ? uint256(front) : 0);
        headroom_ = _views().getSideCap(true).zeroFloorSub(gross);
    }

    function _value(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
    }

    function _cancel(uint256 id, address who, uint256 ask, bool requireCash) internal returns (bool ok_) {
        vm.prank(who);
        try pair.cancelOrder(id, ask, requireCash, who, OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
    }

    function _preambleSettlesAndParksTheOutSide() internal returns (bool parked_) {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory ret) =
            address(pair).call(abi.encodeWithSignature("liquidate(uint256)", PairConstants.PREAMBLE_LIQUIDATION_ITER));
        vm.revertToStateAndDelete(snap);
        if (!ok || !abi.decode(ret, (LiquidationResult)).parked0) return false;
        snap = vm.snapshotState();
        (uint256 live0, uint256 live1) = LiveLoans.count(IUniPoolPairViews(address(pair)));
        pair.stabilize();
        (uint256 after0, uint256 after1) = LiveLoans.count(IUniPoolPairViews(address(pair)));
        vm.revertToStateAndDelete(snap);
        parked_ = after0 != live0 || after1 != live1;
    }

    function _assertFillTickFailsClosed(bytes memory executed, bytes memory quoted) internal pure {
        if (executed.length != 64) return;
        (uint128 out,) = abi.decode(executed, (uint128, uint128));
        uint128 quotedOut;
        if (quoted.length == 64) (quotedOut,) = abi.decode(quoted, (uint128, uint128));
        assertLe(out, quotedOut, "a fillTick on a parked side delivered past its quote");
    }

    function _cancelPasses(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        ok_ = _cancel(id, who, ask, true);
        vm.revertToStateAndDelete(snap);
    }

    function _handMax(uint256 id, address who) internal returns (uint256 max_) {
        uint256 resting = _value(id).value;
        if (resting == 0) return 0;
        if (_cancelPasses(id, who, 0)) return resting;
        uint256 hi = resting;
        while (hi - max_ > 1) {
            uint256 mid = max_ + (hi - max_) / 2;
            if (_cancelPasses(id, who, mid)) max_ = mid;
            else hi = mid;
        }
    }

    function _fillTick(int24 tick, uint128 budget) internal returns (uint256 out_, uint256 used_) {
        token1.mint(taker, budget);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 out, uint128 used) =
            pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: budget, amountOut: 0, to: taker }));
        vm.stopPrank();
        (out_, used_) = (out, used);
    }

    function _fillTickTry(int24 tick, uint128 budget) internal returns (uint256 out_) {
        token1.mint(taker, budget);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: budget, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128
        ) {
            out_ = out;
        } catch { }
        vm.stopPrank();
    }

    function _unlend(address who, uint256 assets) internal returns (bool ok_) {
        vm.prank(who);
        try pair.unlendAssets(true, uint128(assets), who) {
            ok_ = true;
        } catch { }
    }

    function _state() internal view returns (SideState memory s_) {
        s_.sideCap = _views().getSideCap(true);
        s_.totalBorrowed = _views().getTotalBorrowed0();
        s_.front = _views().getFrontedYield(true);
        s_.excess = _X(true);
        s_.free = _views().getFreeReserve(true);
        s_.balance = token0.balanceOf(address(pair));
        Ledger memory l = pair.ledger0();
        s_.lentOrderTotal = l.lentOrderTotal;
        s_.supplyBalance = l.supplyBalance;
    }

    function _assertSameState(SideState memory a, SideState memory b, uint256 dust, string memory where) internal view {
        assertApproxEqAbs(a.sideCap, b.sideCap, dust, string.concat("side cap @", where));
        assertApproxEqAbs(a.totalBorrowed, b.totalBorrowed, dust, string.concat("debt @", where));
        assertApproxEqAbs(a.front, b.front, dust, string.concat("front ledger @", where));
        assertApproxEqAbs(a.excess, b.excess, dust, string.concat("backing excess @", where));
        assertApproxEqAbs(a.free, b.free, dust, string.concat("free reserve @", where));
        assertApproxEqAbs(a.balance, b.balance, dust, string.concat("token0 balance @", where));
    }

    function _growthRatio(uint256 value, uint256 principal) internal pure returns (uint256 ratio_) {
        ratio_ = value > principal ? value.divUp(value - principal) : 1;
    }

    function _roomFor(uint256 size, int24 tick) internal view returns (uint256 placed_) {
        (uint256 room, uint256 roomInRange) = _views().getAvailableLentOrder(tick, true);
        placed_ = FixedPointMathLib.min(size, FixedPointMathLib.min(room, roomInRange));
        if (placed_ < 1e17) placed_ = 0;
    }

    function _twins() internal {
        bobTick = _spotTick() - 2;
        uint256 twin = _roomFor(TWIN, bobTick);
        vm.assume(twin != 0);
        bobId = _place(bob, true, uint128(twin), bobTick, true);
        _lendAs(theLender, uint128(twin));
        _lendAs(lender, 50e18);
    }

    function _growTo(uint256 targetBps) internal {
        for (uint256 j; j < 60 && _value(bobId).value * BPS < _value(bobId).principal * targetBps; ++j) {
            vm.warp(vm.getBlockTimestamp() + 7 days);
            pair.updateState();
            if (_headroom() > 50e18) _borrow(_headroom() - 40e18);
        }
    }

    function _edgeState(uint256 curveSeed, uint256 growthBps, uint256 edgeBps) internal {
        _open(curveSeed);
        _twins();
        _borrow(_headroom() * 95 / 100);
        _growTo(growthBps);
        _repayEveryLoan();
        pair.stabilize();
        uint256 lendBorrowBps = _views().getLendBorrowBps();
        uint256 shed = uint256(_value(bobId).principal) * lendBorrowBps * edgeBps / (BPS * BPS);
        _borrow(_headroom().zeroFloorSub(shed));
        pair.stabilize();
        _check("edge state");
    }

    function _settleTheEdge() internal {
        uint256 lo;
        uint256 hi = _headroom();
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool fits = _borrow(mid) == mid && _cancelPasses(bobId, bob, 0);
            vm.revertToStateAndDelete(snap);
            if (fits) lo = mid;
            else hi = mid;
        }
        assertEq(_borrow(lo), lo, "the last borrow to the edge");
        pair.stabilize();
    }

    function _exits() internal returns (Exits memory e_) {
        OrderValue memory v = _value(bobId);
        e_.value = v.value;
        e_.principal = v.principal;
        e_.hand = _handMax(bobId, bob);
        e_.unlend = _views().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        (e_.fill,) = _fillTick(bobTick, FILL_ALL);
        _check("after the fill");
        vm.revertToStateAndDelete(snap);
        emit log_named_decimal_uint("order value", e_.value, 18);
        emit log_named_decimal_uint("fillTick pays", e_.fill, 18);
        emit log_named_decimal_uint("hand cancel pays", e_.hand, 18);
        emit log_named_decimal_uint("unlend of the twin supply pays", e_.unlend, 18);
    }

    struct Crossing {
        uint256[] fills;
        bool[] cut;
        uint256 growthOut;
        uint256 booked;
    }

    struct Pass {
        uint256 lentFills;
        uint256 filled;
        uint256 booked;
        uint256 bookings;
        uint256 principalOut;
        uint256 reserveNeutralCap;
        uint256 grossAfter;
    }

    function _armWalls(uint256 curveSeed, uint256 warp, uint256 donation, uint256 debtBps) internal {
        _open(curveSeed);
        _lendAs(lender, 50e18);
        uint128[4] memory sizes = [uint128(0.7e18), 5.6e18, 50e18, 444e18];
        int24 st = _spotTick();
        for (uint256 i; i < 4; ++i) {
            int24 tick = st - 2 - int24(int256(i));
            uint256 size = _roomFor(sizes[i], tick);
            if (size == 0) continue;
            wallIds.push(_place(maker, true, uint128(size), tick, true));
            wallTicks.push(tick);
        }
        _borrow(_views().getSideCap(true) * debtBps / BPS);
        vm.warp(vm.getBlockTimestamp() + warp);
        pair.updateState();
        if (donation != 0) {
            token0.mint(address(this), donation);
            token0.transfer(address(pair), donation);
        }
        pair.stabilize();
        _check("armed walls");
    }

    function _readPass(Pass memory r) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                if (d.inputIsToken0 && d.isLent) {
                    ++r.lentFills;
                    r.filled += d.filledInput;
                }
            } else if (logs[i].topics[0] == IUniPoolPairCore.YieldFronted.selector) {
                (bool isToken0, FrontReason reason, uint128 booked,) =
                    abi.decode(logs[i].data, (bool, FrontReason, uint128, int128));
                if (isToken0 && reason == FrontReason.FILL) {
                    ++r.bookings;
                    r.booked += booked;
                }
            }
        }
    }

    function _passOver(function(uint128) internal returns (bool) run, uint128 amount)
        internal
        returns (bool ok_, Pass memory r_)
    {
        Ledger memory pre = pair.ledger0();
        vm.recordLogs();
        ok_ = run(amount);
        _readPass(r_);
        if (!ok_) return (ok_, r_);
        _check("after the pass");
        Ledger memory post = pair.ledger0();
        r_.principalOut = uint256(pre.lentOrderTotal) - post.lentOrderTotal;
        r_.reserveNeutralCap = Availability._calcSideCap(
            pre.pricingReserve,
            _views().getBorrowLimitBps(),
            _views().getLendBorrowBps(),
            _views().getLendFactor(true),
            post.lentOrderTotal,
            post.lentCollatTotal,
            post.supplyBalance,
            false
        );
        r_.grossAfter = uint256(post.totalBorrowed) + post.frontedYield;
    }

    function _swapRun(uint128 amountIn) internal returns (bool ok_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _largestQuotedSwap() internal view returns (uint128 amountIn_) {
        uint256 lo;
        uint256 hi = 4000e18;
        for (uint256 i; i < 64 && hi - lo > 1e12; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            try _views().quoteAmountOut(true, uint128(mid)) {
                lo = mid;
            } catch {
                hi = mid;
            }
        }
        amountIn_ = uint128(lo);
    }

    function _assertExitsStayOpen() internal {
        int256 front = _views().getFrontedYield(true);
        assertLe(
            _views().getTotalBorrowed0() + (front > 0 ? uint256(front) : 0),
            _views().getSideCap(true),
            "the fills left the side past its cap: every voluntary lent exit is blocked"
        );
        uint256 maxUnlend = _views().getMaxUnlendAssets(lender, true);
        if (maxUnlend != 0) assertTrue(_unlend(lender, maxUnlend), "the supply lender's max unlend reverted");
        _check("after the unlend");
        for (uint256 i; i < wallIds.length; ++i) {
            if (_value(wallIds[i]).value == 0) continue;
            assertTrue(_cancel(wallIds[i], maker, 0, false), "a lent cancel that may re-home reverted");
            _check("after a lent cancel");
        }
    }

    function _assertExitsAgree(Exits memory e) internal pure {
        uint256 less = TOLERANCE * _growthRatio(e.value, e.principal);
        assertLe(e.fill, e.hand + TOLERANCE, "the fill paid more than the hand cancel");
        assertLe(e.hand, e.fill + less, "the fill paid less than the hand cancel");
        assertApproxEqAbs(e.unlend, e.hand, less, "the twin unlend and the hand cancel disagree");
    }
}

abstract contract LentFillChargesBookedGrowthTest is LentFillChargesBookedGrowthFixture {
    using FixedPointMathLib for uint256;

    uint256 internal handCancelsShortOfACutWallsFill;

    function test_fillTick_grownOrderAtTheCapacityEdge_paysItsWholeHandCancel() public {
        _edgeState(0, 11_000, 12_000);
        _settleTheEdge();
        _check("at the edge");
        assertGt(_value(bobId).value, _value(bobId).principal * 109 / 100, "regime: the order grew about 10%");
        assertGe(_X(true), int256(_value(bobId).value - _value(bobId).principal), "regime: the growth is cash");
        uint256 snap = vm.snapshotState();
        _borrow(1e16);
        bool past = _cancelPasses(bobId, bob, 0);
        vm.revertToStateAndDelete(snap);
        assertFalse(past, "regime: 0.01 more debt and the whole cancel no longer fits");
        Exits memory e = _exits();
        assertEq(e.hand, e.value, "the hand cancel pays the whole grown order");
        assertEq(e.fill, e.value, "the fill pays the whole grown order, as its hand cancel");
        _assertExitsAgree(e);
    }

    function test_fillTick_grownOrderAtTheCapacityEdge_leavesTheStateItsHandCancelLeaves() public {
        _edgeState(0, 11_000, 12_000);
        _settleTheEdge();
        uint256 snap = vm.snapshotState();
        (uint256 filled,) = _fillTick(bobTick, FILL_ALL);
        _check("after the fill");
        assertGt(filled, 0, "regime: the fill paid");
        assertEq(_value(bobId).value, 0, "regime: the fill took the whole order");
        SideState memory afterFill = _state();
        vm.revertToStateAndDelete(snap);
        assertTrue(_cancel(bobId, bob, 0, true), "the hand cancel of the whole order");
        _check("after the hand cancel");
        _assertSameState(afterFill, _state(), 0, "fill vs hand cancel");
    }

    function test_fillTick_partFillThenHandCancelOfTheRest_paysOneHandCancel() public {
        _edgeState(0, 11_000, 12_000);
        _settleTheEdge();
        uint256 whole = _value(bobId).value;
        uint256 snap = vm.snapshotState();
        assertTrue(_cancel(bobId, bob, 0, true), "one hand cancel");
        SideState memory afterOne = _state();
        vm.revertToStateAndDelete(snap);
        (, uint128 wholeIn) = _views().quoteFillTick(true, bobTick, FILL_ALL);
        (uint256 part,) = _fillTick(bobTick, wholeIn / 2);
        _check("after the part fill");
        assertGt(part, 0, "regime: the fill paid a part");
        assertLt(part, whole, "regime: the fill left a part");
        uint256 rest = _value(bobId).value;
        assertTrue(_cancel(bobId, bob, 0, true), "the hand cancel of the rest");
        _check("after the hand cancel of the rest");
        assertApproxEqAbs(part + rest, whole, TOLERANCE, "part fill + hand cancel of the rest != one hand cancel");
        _assertSameState(afterOne, _state(), TOLERANCE, "part fill + rest vs one hand cancel");
    }

    function test_fillTick_grownOrderPastTheCapacityEdge_paysTheHandSlice() public {
        _edgeState(0, 11_000, 8000);
        Exits memory e = _exits();
        assertLt(e.hand, e.value, "regime: the capacity cuts the hand cancel");
        _assertExitsAgree(e);
    }

    function test_grownLentWall_pastTheCapAtZeroLendBorrowBps_restsWhileTheFillAndItsQuoteRevert() public {
        _open(4);
        int24 tick = _spotTick() - 2;
        uint256 wallId = _place(maker, true, uint128(_roomFor(50e18, tick)), tick, true);
        _lendAs(lender, 200e18);
        _borrow(_headroom() * 98 / 100);
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        assertGt(_value(wallId).value, _value(wallId).principal, "regime: the wall grew");
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setLendBorrowBps(0, pairs);
        pair.stabilize();
        assertGt(_gross(), _views().getSideCap(true), "regime: the side is past its cap");
        token1.mint(taker, FILL_ALL);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: FILL_ALL, amountOut: 0, to: taker }));
        vm.stopPrank();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _views().quoteFillTick(true, tick, FILL_ALL);
        assertGt(_value(wallId).value, _value(wallId).principal, "the grown lent wall still rests whole");
        _check("past the cap at lendBorrowBps 0");
    }

    function _fuzzGrownOrder(uint256 curveSeed, uint256 growthBps, uint256 edgeBps) internal {
        _edgeState(curveSeed, bound(growthBps, 10_050, 15_000), bound(edgeBps, 3000, 13_000));
        Exits memory e = _exits();
        _assertExitsAgree(e);
    }

    function test_swap_multiWallPassOverGrownWalls_neverBooksPastTheReserveNeutralCap() public {
        _armWalls(3, 180 days, 1200e18, 5000);
        uint256 principal;
        uint256 growth;
        for (uint256 i; i < wallIds.length; ++i) {
            OrderValue memory v = _value(wallIds[i]);
            principal += v.principal;
            growth += v.value - v.principal;
        }
        _borrow(_headroom().zeroFloorSub(principal * _views().getLendBorrowBps() / BPS + growth / 2));
        pair.stabilize();
        (bool ok, Pass memory r) = _passOver(_swapRun, _largestQuotedSwap());
        emit log_named_decimal_uint("lent filled", r.filled, 18);
        emit log_named_decimal_uint("lent principal out", r.principalOut, 18);
        emit log_named_decimal_uint("growth booked", r.booked, 18);
        assertTrue(ok, "the swap reverted");
        assertGe(r.lentFills, 2, "regime: a multi-wall pass");
        assertGt(r.filled.zeroFloorSub(r.principalOut), r.booked, "regime: some delivered growth is not booked");
        assertLe(r.grossAfter, r.reserveNeutralCap, "the pass booked past the post-fill side cap");
    }

    function test_swap_overGrownWalls_paysEachWallItsHandCancelAfterTheWallsAbove() public {
        _assertSwapOverTightWalls(false);
    }

    function test_swap_overGrownWallsOnAPrepaidCredit_paysEachWallItsHandCancelAfterTheWallsAbove() public {
        _assertSwapOverTightWalls(true);
    }

    function _assertSwapOverTightWalls(bool repaid) internal {
        _armWalls(3, 180 days, 1200e18, 5000);
        if (repaid) {
            _repayEveryLoan();
            pair.stabilize();
        }
        uint256 principal;
        uint256 growth;
        for (uint256 i; i < wallIds.length; ++i) {
            OrderValue memory v = _value(wallIds[i]);
            principal += v.principal;
            growth += v.value - v.principal;
        }
        uint256 shed = principal * _views().getLendBorrowBps() / BPS;
        _borrow(_headroom().zeroFloorSub(repaid ? shed : shed + growth / 2));
        pair.stabilize();
        assertLt(_headroom(), shed + growth, "regime: the headroom cannot also take every wei of growth");
        if (repaid) assertLt(_views().getFrontedYield(true), 0, "regime: the repaid interest left a prepaid credit");
        (uint256 swapWhole, uint256 handWhole, Crossing memory c) =
            _assertSwapPaysEachWallItsHandCancel(_largestQuotedSwap());
        if (!repaid) assertGt(c.growthOut, c.booked, "regime: some delivered growth raises no front");
        assertEq(handWhole, wallIds.length, "regime: each hand cancel after the walls above takes its wall whole");
        assertEq(swapWhole, handWhole, "the swap left part of a wall its hand cancel after the walls above takes whole");
    }

    function _fuzzSwapOverGrownWalls(
        uint256 curveSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed
    ) internal {
        _armWalls(curveSeed, bound(warp, 1 days, 365 days), bound(donation, 0, 4000e18), bound(debtBps, 5000, 9800));
        uint128 largest = _largestQuotedSwap();
        vm.assume(largest > 1e15);
        _assertSwapPaysEachWallItsHandCancel(uint128(bound(amountSeed, 1e15, largest)));
    }

    function _assertSwapPaysEachWallItsHandCancel(uint128 amountIn)
        internal
        returns (uint256 swapWhole_, uint256 handWhole_, Crossing memory c_)
    {
        uint256 root = vm.snapshotState();
        bool ok;
        (ok, c_) = _swapOverWalls(amountIn);
        vm.revertToStateAndDelete(root);
        if (!ok) return (0, 0, c_);
        for (uint256 i; i < wallIds.length; ++i) {
            if (i != 0 && _preamblePending()) break;
            OrderValue memory v = _value(wallIds[i]);
            uint256 hand = _handMax(wallIds[i], maker);
            if (hand == v.value) ++handWhole_;
            assertLe(
                c_.fills[i], hand + TOLERANCE, "a swap paid a wall more than its hand cancel after the walls above"
            );
            if (c_.fills[i] == 0) continue;
            if (!c_.cut[i]) {
                assertApproxEqAbs(
                    hand,
                    v.value,
                    TOLERANCE * _growthRatio(v.value, v.principal),
                    "a wall the swap took whole is not whole for its hand cancel after the walls above"
                );
                ++swapWhole_;
            }
            uint256 ask = !c_.cut[i] && hand == v.value ? 0 : FixedPointMathLib.min(c_.fills[i], hand);
            assertTrue(
                _cancelWhatTheSwapTook(wallIds[i], ask, c_.cut[i]), "the hand cancel of what the swap took reverted"
            );
            _check("after a hand cancel of what the swap took");
        }
    }

    function _cancelWhatTheSwapTook(uint256 id, uint256 ask, bool cut) internal returns (bool ok_) {
        if (_cancel(id, maker, ask, true)) return true;
        if (!cut) return false;
        for (uint256 short = 1; short <= TOLERANCE && short < ask; ++short) {
            if (_cancel(id, maker, ask - short, true)) {
                ++handCancelsShortOfACutWallsFill;
                return true;
            }
        }
    }

    function _swapOverWalls(uint128 amountIn) internal returns (bool ok_, Crossing memory c_) {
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
                _readBooking(logs[i], c_);
                continue;
            }
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            if (d.isLent) lentOut += d.filledInput;
            int24 tick = int24(int256(uint256(logs[i].topics[1])) >> 232);
            for (uint256 k; k < wallTicks.length; ++k) {
                if (wallTicks[k] != tick) continue;
                c_.fills[k] += d.filledInput;
                c_.cut[k] = c_.cut[k] || d.remainingFactorAfter != 0;
            }
        }
        c_.growthOut = lentOut.zeroFloorSub(lentBefore - pair.ledger0().lentOrderTotal);
    }

    function _readBooking(Vm.Log memory log, Crossing memory c) internal pure {
        if (log.topics.length == 0 || log.topics[0] != IUniPoolPairCore.YieldFronted.selector) return;
        (bool isToken0, FrontReason reason, uint128 booked,) =
            abi.decode(log.data, (bool, FrontReason, uint128, int128));
        if (isToken0 && reason == FrontReason.FILL) c.booked += booked;
    }

    function _preamblePending() internal view returns (bool pending_) {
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

    function _fuzzMultiWallSwap(uint256 curveSeed, uint256 warp, uint256 donation, uint256 debtBps, uint256 amountSeed)
        internal
    {
        _armWalls(curveSeed, bound(warp, 1 days, 365 days), bound(donation, 0, 4000e18), bound(debtBps, 5000, 9800));
        bool within = _gross() <= _views().getSideCap(true);
        uint128 amountIn = uint128(bound(amountSeed, 1e15, _largestQuotedSwap() + 1e15));
        (bool ok, Pass memory r) = _passOver(_swapRun, amountIn);
        if (!ok) return;
        assertLe(r.bookings, 1, "one booking per pass");
        if (!within) {
            assertEq(r.principalOut, 0, "a pass past the cap let lent principal out");
            assertEq(r.booked, 0, "a pass past the cap booked a front");
            return;
        }
        assertLe(r.grossAfter, r.reserveNeutralCap, "the pass booked past the post-fill side cap");
    }

    function _fuzzFillTickWalls(uint256 curveSeed, uint256 warp, uint256 donation, uint256 debtBps) internal {
        _armWalls(curveSeed, bound(warp, 1 days, 365 days), bound(donation, 0, 4000e18), bound(debtBps, 5000, 9800));
        vm.assume(_gross() <= _views().getSideCap(true));
        uint256 reserve = pair.ledger0().pricingReserve;
        for (uint256 i; i < wallTicks.length; ++i) {
            (, Pass memory r) = _passOver(_fillRun, uint128(i));
            assertLe(r.grossAfter, r.reserveNeutralCap, "a fillTick booked past the post-fill side cap");
        }
        try pair.stabilize() { }
        catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                "the preamble after the fills reverted"
            );
            return;
        }
        _check("after the preamble the fills leave");
        if (pair.ledger0().pricingReserve == reserve || _gross() <= _views().getSideCap(true)) _assertExitsStayOpen();
    }

    function _fillRun(uint128 index) internal returns (bool ok_) {
        _fillTickTry(wallTicks[index], FILL_ALL);
        ok_ = true;
    }

    function _gross() internal view returns (uint256 gross_) {
        int256 front = _views().getFrontedYield(true);
        gross_ = _views().getTotalBorrowed0() + (front > 0 ? uint256(front) : 0);
    }

    function _fuzzQuotes(uint256 curveSeed, uint256 warp, uint256 donation, uint256 debtBps, uint256 amountSeed)
        internal
    {
        _armWalls(curveSeed, bound(warp, 1 days, 365 days), bound(donation, 0, 4000e18), bound(debtBps, 5000, 9800));
        _assertQuotesMatch(amountSeed);
    }

    function _fuzzQuotesAtTheEdge(uint256 curveSeed, uint256 growthBps, uint256 edgeBps, uint256 amountSeed) internal {
        _edgeState(curveSeed, bound(growthBps, 10_050, 15_000), bound(edgeBps, 3000, 13_000));
        wallTicks.push(bobTick);
        _assertQuotesMatch(amountSeed);
    }

    function _assertQuotesMatch(uint256 amountSeed) internal {
        uint128 amountIn = uint128(bound(amountSeed, 1e15, _largestQuotedSwap() + 1e15));
        uint256 snap = vm.snapshotState();
        uint128 quotedOut;
        try _views().quoteAmountOut(true, amountIn) returns (uint128 out, uint256, uint256, uint256) {
            quotedOut = out;
        } catch {
            assertFalse(_swapRun(amountIn), "the swap passed where its quote reverted");
            return;
        }
        (bool ok, uint256 out) = _swapOut0Settled(amountIn);
        if (!ok) return;
        assertEq(out, quotedOut, "quoteAmountOut != swap");
        _check("after the quoted swap");
        vm.revertToState(snap);
        if (quotedOut > 1) {
            (uint128 quotedIn, uint128 delivered) = _views().quoteAmountIn(true, quotedOut / 2);
            (ok, out) = _swapOut0Settled(quotedIn);
            assertTrue(ok, "the exact-out swap reverted");
            assertEq(out, delivered, "quoteAmountIn's delivered output != swap");
            _check("after the exact-out swap");
            vm.revertToState(snap);
        }
        for (uint256 i; i < wallTicks.length; ++i) {
            _assertFillTickQuoted(wallTicks[i]);
        }
    }

    function _swapOut0Settled(uint128 amountIn) internal returns (bool ok_, uint256 out_) {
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

    function _assertFillTickQuoted(int24 tick) internal {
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
        _check("after a quoted fillTick");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillChargesBookedGrowthCurveModelTest is LentFillChargesBookedGrowthTest {
    function test_swap_aGrownWallCutAtItsMinimumResidual_itsHandCancelStopsAWeiShortOfTheSwapsFill() public {
        _fuzzSwapOverGrownWalls(
            81_237_726_788_846_502_463_365_276_957_805_944_313_063_054_021_006_923_234,
            type(uint256).max - 1,
            2_451_992_865_385_422_173_373_469_514_536_201_972_404_344_881_823_759_333_513,
            696_898_287_454_081_973_172_991_196_020_261_297_169_793,
            402_726_855_665_996_746
        );
        assertEq(handCancelsShortOfACutWallsFill, 1, "no hand cancel stopped short of a cut wall's fill");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_fillTick_grownOrder_paysWhatItsHandCancelAndItsTwinUnlendPay(
        uint256 curveSeed,
        uint256 growthBps,
        uint256 edgeBps
    ) public {
        _fuzzGrownOrder(curveSeed, growthBps, edgeBps);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_swap_multiWallPass_neverBooksPastTheReserveNeutralCap(
        uint256 curveSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed
    ) public {
        _fuzzMultiWallSwap(curveSeed, warp, donation, debtBps, amountSeed);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_swap_overGrownWalls_paysEachWallItsHandCancelAfterTheWallsAbove(
        uint256 curveSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed
    ) public {
        _fuzzSwapOverGrownWalls(curveSeed, warp, donation, debtBps, amountSeed);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_fillTick_grownWalls_leaveEveryVoluntaryLentExitOpen(
        uint256 curveSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps
    ) public {
        _fuzzFillTickWalls(curveSeed, warp, donation, debtBps);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_quotes_matchTheExecutionOverGrownCapacityBoundWalls(
        uint256 curveSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed
    ) public {
        _fuzzQuotes(curveSeed, warp, donation, debtBps, amountSeed);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_quotes_matchTheExecutionOnAGrownOrderAtTheCapacityEdge(
        uint256 curveSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 amountSeed
    ) public {
        _fuzzQuotesAtTheEdge(curveSeed, growthBps, edgeBps, amountSeed);
    }
}
