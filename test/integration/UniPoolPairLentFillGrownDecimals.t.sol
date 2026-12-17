// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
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
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

abstract contract UniPoolPairLentFillGrownFixture is UniPoolPairSwapWithHintFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant PARITY_TOLERANCE = 16;
    uint256 internal constant GROWN_DEBT_BPS = 9000;
    uint256 internal constant EDGE_BRACKET = 1000;
    uint256 internal constant PROBE = 2;

    address internal bob = address(0xB0BB);
    address internal theLender = address(0xF4ED);

    bool internal lentSide;
    uint256[] internal walls;
    int24[] internal lentTicks;
    address[] internal wallMakers;
    LoanId[] internal loans;

    struct Exit {
        uint256 value;
        uint256 principal;
        uint256 hand;
        uint256 fill;
        uint256 wider;
        uint256 funded;
    }

    struct SwapLeg {
        bool ok;
        uint256 out;
        uint256 quoted;
        uint256[] fills;
        bool[] whole;
        bool[] passed;
    }

    function _open(uint8 d0, uint8 d1, bool isToken0) internal {
        lentSide = isToken0;
        delete walls;
        delete lentTicks;
        delete wallMakers;
        delete loans;
        (token0, token1) = _orderedTokens(d0, d1);
        (uint128 g0, uint128 g1) = _genesis();
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        CurvePreset memory curve = CurvePresets.flattest();
        (config.curve.ann, config.curve.gamma) = (curve.ann, curve.gamma);
        int256 minBuffer = int256(factory.minTickBuffer(OnePercentGrid.TIER, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), OnePercentGrid.TIER, g0, g1, lp, config
        );
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _pairList());
        _leaveGenesis();
    }

    function _lent() internal view returns (MockERC20Flex token_) {
        token_ = lentSide ? token0 : token1;
    }

    function _paying() internal view returns (MockERC20Flex token_) {
        token_ = lentSide ? token1 : token0;
    }

    function _ledger() internal view returns (Ledger memory l_) {
        l_ = lentSide ? pair.ledger0() : pair.ledger1();
    }

    function _reserve() internal view returns (uint256 reserve_) {
        reserve_ = _ledger().pricingReserve;
    }

    function _lentTotal() internal view returns (uint256 lent_) {
        Ledger memory l = _ledger();
        lent_ = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
    }

    function _debt() internal view returns (uint256 debt_) {
        debt_ = lentSide ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _cap() internal view returns (uint256 cap_) {
        cap_ = _p().getSideCap(lentSide);
    }

    function _gross() internal view returns (uint256 gross_) {
        int256 front = _p().getFrontedYield(lentSide);
        gross_ = _debt() + (front > 0 ? uint256(front) : 0);
    }

    function _within() internal view returns (bool within_) {
        within_ = _gross() <= _cap();
    }

    function _headroom() internal view returns (uint256 headroom_) {
        headroom_ = _cap().zeroFloorSub(_gross());
    }

    function _setLendFactor(uint32 bps) internal {
        PairToken[] memory t = new PairToken[](1);
        t[0] = PairToken({ pair: _p(), isToken0: lentSide });
        factory.setLendFactor(bps, t);
    }

    function _supply(address who, uint256 amount) internal {
        _lent().mint(who, amount);
        vm.startPrank(who);
        _lent().approve(address(pair), type(uint256).max);
        pair.lendAssets(lentSide, uint128(amount), address(0));
        vm.stopPrank();
    }

    function _wallTick(uint256 k) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = lentSide ? st - int24(int256(k)) : st + int24(int256(k));
    }

    function _placeWall(address who, uint256 size, uint256 distance) internal {
        int24 tick = _wallTick(distance);
        (uint256 room, uint256 roomInRange) = _p().getAvailableLentOrder(tick, lentSide);
        assertGe(FixedPointMathLib.min(room, roomInRange), size, "regime: the lent wall rests whole");
        _lent().mint(who, size);
        vm.startPrank(who);
        _lent().approve(address(pair), type(uint256).max);
        (uint256 id,, bytes memory batch) = pair.placeOrder(lentSide, tick, uint128(size), true, address(0));
        vm.stopPrank();
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        walls.push(id);
        lentTicks.push(tick);
        wallMakers.push(who);
    }

    function _borrowOnce(uint256 amount, int24 margin) internal {
        BorrowParams memory bp = _borrowParams(lentSide, uint128(amount), margin);
        vm.startPrank(borrower);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
        } catch { }
        vm.stopPrank();
    }

    function _borrowTo(uint256 target) internal {
        (uint256 r0, uint256 r1) = _p().getReserves();
        _paying().mint(borrower, (lentSide ? r1 : r0) * 20);
        vm.prank(borrower);
        _paying().approve(address(pair), type(uint256).max);
        (,,, uint16 rangeSize) = _p().getTickGrid();
        int24 base = _ticksFor(1e18);
        for (uint256 j; j < 60 && _debt() < target; ++j) {
            int24 margin = base + int24(int256(j)) * int24(uint24(rangeSize));
            pair.updateState();
            (uint256 onTick, uint256 inRange) =
                _p().getAvailableBorrow(_lendTick(lentSide) + _p().getTickBuffer() + margin, lentSide);
            uint256 amount = FixedPointMathLib.min(target - _debt(), FixedPointMathLib.min(onTick, inRange));
            if (amount != 0) _borrowOnce(amount, margin);
        }
    }

    function _borrowToHeadroom(uint256 headroom) internal {
        _borrowTo(_debt() + _headroom().zeroFloorSub(headroom));
        assertEq(_headroom(), headroom, "regime: the debt leaves the headroom the state asks for");
    }

    function _repayAll() internal {
        uint256 m = lentSide ? _p().getInterestMultiplier0() : _p().getInterestMultiplier1();
        for (uint256 j = loans.length; j > 0; j--) {
            bytes memory batch = LoanBook.batchOf(address(pair), loans[j - 1]);
            LoanInfo memory loan = _p().getLoan(batch, loans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 due = Repay._calcAmountToRepay(loan.scaledDebt, m);
            _lent().mint(borrower, due);
            vm.startPrank(borrower);
            _lent().approve(address(pair), type(uint256).max);
            (,, bytes memory kept) = pair.repay(
                RepayParams({
                    loanId: loans[j - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                }),
                batch
            );
            vm.stopPrank();
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        }
        delete loans;
        assertEq(_debt(), 0, "regime: every loan is repaid");
        pair.stabilize();
    }

    function _accrue(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
        pair.stabilize();
    }

    function _book(uint8 d0, uint8 d1, bool isToken0) internal {
        _open(d0, d1, isToken0);
        uint256 r = _reserve();
        _supply(theLender, r / 10);
        _placeWall(maker, r / 50, 2);
        _placeWall(maker2, r / 20, 3);
        _placeWall(bob, r / 10, 4);
    }

    function _grow() internal {
        _borrowTo(_cap() * GROWN_DEBT_BPS / BPS);
        _accrue(YEAR);
        for (uint256 k; k < walls.length; ++k) {
            OrderValue memory v = _value(k);
            assertGt(v.value, v.principal, "regime: a year of debt grew every lent wall");
        }
        _check("grown book");
    }

    function _grownBook(uint8 d0, uint8 d1, bool isToken0) internal {
        _book(d0, d1, isToken0);
        _grow();
    }

    function _wholeCancelFitsAt(uint256 k, uint256 headroom) internal returns (bool fits_) {
        uint256 snap = vm.snapshotState();
        _borrowToHeadroom(headroom);
        (fits_,) = _cancelPays(k, 0);
        vm.revertToStateAndDelete(snap);
    }

    function _settleWholeEdge(uint256 k) internal returns (uint256 edge_) {
        uint256 estimate = _counted(k);
        uint256 lo = estimate - EDGE_BRACKET;
        edge_ = estimate + EDGE_BRACKET;
        assertFalse(_wholeCancelFitsAt(k, lo), "regime: the whole cancel needs more headroom than the bracket floor");
        assertTrue(_wholeCancelFitsAt(k, edge_), "regime: the whole cancel fits the bracket ceiling");
        while (edge_ - lo > 1) {
            uint256 mid = lo + (edge_ - lo) / 2;
            if (_wholeCancelFitsAt(k, mid)) edge_ = mid;
            else lo = mid;
        }
        _borrowToHeadroom(edge_);
    }

    function _value(uint256 k) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), walls[k]);
    }

    function _counted(uint256 k) internal view returns (uint256 term_) {
        term_ = _value(k).principal * _p().getLendBorrowBps() / BPS;
    }

    function _growth(uint256 k) internal view returns (uint256 growth_) {
        OrderValue memory v = _value(k);
        growth_ = v.value - v.principal;
    }

    function _tolerances(uint256 k) internal view returns (uint256 more_, uint256 less_) {
        OrderValue memory v = _value(k);
        more_ = PARITY_TOLERANCE * v.value.divUp(v.principal);
        less_ = v.value > v.principal ? PARITY_TOLERANCE * v.value.divUp(v.value - v.principal) : more_;
    }

    function _cancelTry(uint256 k, uint256 ask) internal returns (bool ok_, uint256 paid_) {
        bytes memory batch = OrderBook.batchOf(address(pair), walls[k]);
        vm.prank(wallMakers[k]);
        try pair.cancelOrder(walls[k], ask, true, wallMakers[k], batch) returns (uint256 paid, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            (ok_, paid_) = (true, paid);
        } catch { }
    }

    function _cancelPays(uint256 k, uint256 ask) internal returns (bool ok_, uint256 paid_) {
        uint256 snap = vm.snapshotState();
        (ok_, paid_) = _cancelTry(k, ask);
        vm.revertToStateAndDelete(snap);
    }

    function _handMax(uint256 k) internal returns (uint256 paid_) {
        uint256 resting = _value(k).value;
        if (resting == 0) return 0;
        bool ok;
        (ok, paid_) = _cancelPays(k, 0);
        if (ok) return paid_;
        uint256 lo;
        uint256 hi = resting;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (ok,) = _cancelPays(k, mid);
            if (ok) lo = mid;
            else hi = mid;
        }
        if (lo != 0) (, paid_) = _cancelPays(k, lo);
    }

    function _fillAmountIn() internal view returns (uint128 amountIn_) {
        amountIn_ = uint128(_reserveIn(lentSide) * 4);
    }

    function _quoteFill(int24 tick) internal view returns (bool ok_, uint256 out_, uint256 used_) {
        try _p().quoteFillTick(lentSide, tick, _fillAmountIn()) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
    }

    function _fill(int24 tick) internal returns (bool ok_, uint256 out_, uint256 used_) {
        uint128 amountIn = _fillAmountIn();
        _paying().mint(taker, amountIn);
        vm.startPrank(taker);
        _paying().approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: lentSide, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
        vm.stopPrank();
    }

    function _quoteWider(int24 tick) internal returns (uint256 out_) {
        uint256 snap = vm.snapshotState();
        factory.setBorrowLimitBps(uint16(BPS - 1), _pairList());
        (, out_,) = _quoteFill(tick);
        vm.revertToStateAndDelete(snap);
    }

    function _quoteFunded(int24 tick, uint256 gift) internal returns (uint256 out_) {
        uint256 snap = vm.snapshotState();
        _lent().mint(address(pair), gift);
        (, out_,) = _quoteFill(tick);
        vm.revertToStateAndDelete(snap);
    }

    function _fillAgainstHand(uint256 k, string memory where) internal returns (Exit memory e_) {
        OrderValue memory v = _value(k);
        (e_.value, e_.principal) = (v.value, v.principal);
        (bool quoted, uint256 quotedOut, uint256 quotedUsed) = _quoteFill(lentTicks[k]);
        e_.wider = _quoteWider(lentTicks[k]);
        e_.funded = _quoteFunded(lentTicks[k], v.value);
        assertTrue(_within(), string.concat(where, ": regime: the side starts within its cap"));
        uint256 snap = vm.snapshotState();
        (bool filled, uint256 out, uint256 used) = _fill(lentTicks[k]);
        assertEq(filled, quoted, string.concat(where, ": quoteFillTick lands exactly when fillTick does"));
        assertEq(out, quotedOut, string.concat(where, ": fillTick delivers what quoteFillTick quotes"));
        assertEq(used, quotedUsed, string.concat(where, ": fillTick charges what quoteFillTick quotes"));
        assertLe(_gross(), _cap(), string.concat(where, ": the fill leaves the side within its cap"));
        _check(string.concat(where, ": after the fill"));
        vm.revertToStateAndDelete(snap);
        e_.fill = out;
        e_.hand = _handMax(k);
        (uint256 more, uint256 less) = _tolerances(k);
        assertLe(e_.fill, e_.hand + more, string.concat(where, ": the fill pays no more than the hand cancel"));
        assertLe(e_.hand, e_.fill + less, string.concat(where, ": the fill pays no less than the hand cancel"));
    }

    function _quoteLands(uint256 amountIn) internal view returns (bool ok_) {
        try _p().quoteAmountOut(lentSide, uint128(amountIn)) returns (uint128, uint256, uint256, uint256) {
            ok_ = true;
        } catch { }
    }

    function _swapAmountIn() internal view returns (uint128 amountIn_) {
        uint256 hi = _reserveIn(lentSide) * 6 / 10;
        if (_quoteLands(hi)) return uint128(hi);
        uint256 lo;
        while (hi - lo > _reserveIn(lentSide) / 1e9) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_quoteLands(mid)) lo = mid;
            else hi = mid;
        }
        amountIn_ = uint128(lo);
    }

    function _reserveNeutralCap(uint256 reserve) internal view returns (uint256 cap_) {
        Ledger memory l = _ledger();
        cap_ = Availability._calcSideCap(
            reserve,
            _p().getBorrowLimitBps(),
            _p().getLendBorrowBps(),
            _p().getLendFactor(lentSide),
            l.lentOrderTotal,
            l.lentCollatTotal,
            l.supplyBalance,
            false
        );
    }

    function _wallOf(int24 tick) internal view returns (uint256 k_) {
        k_ = type(uint256).max;
        for (uint256 i; i < lentTicks.length; ++i) {
            if (lentTicks[i] == tick) k_ = i;
        }
    }

    function _readSwapFills(SwapLeg memory s, Vm.Log[] memory logs) internal view {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.inputIsToken0 != lentSide || !d.isLent) continue;
            uint256 k = _wallOf(int24(int256(uint256(logs[i].topics[1])) >> 232));
            if (k == type(uint256).max) continue;
            s.fills[k] += d.filledInput;
            s.whole[k] = s.whole[k] || d.remainingFactorAfter == 0;
        }
    }

    function _swap(uint128 amountIn, string memory where) internal returns (SwapLeg memory s_) {
        s_.fills = new uint256[](walls.length);
        s_.whole = new bool[](walls.length);
        s_.passed = new bool[](walls.length);
        bool quoted;
        try _p().quoteAmountOut(lentSide, amountIn) returns (uint128 out, uint256, uint256, uint256) {
            (quoted, s_.quoted) = (true, out);
        } catch { }
        assertTrue(_within(), string.concat(where, ": regime: the side starts within its cap"));
        uint256 reserve = _reserve();
        uint256 snap = vm.snapshotState();
        _paying().mint(taker, amountIn);
        uint256 before = _lent().balanceOf(taker);
        vm.startPrank(taker);
        _paying().approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: lentSide, to: taker, callBackData: "" })
        ) {
            s_.ok = true;
        } catch { }
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(s_.ok, quoted, string.concat(where, ": quoteAmountOut lands exactly when the swap does"));
        if (s_.ok) {
            s_.out = _lent().balanceOf(taker) - before;
            assertEq(s_.out, s_.quoted, string.concat(where, ": the swap delivers what quoteAmountOut quotes"));
            assertLe(
                _gross(),
                _reserveNeutralCap(reserve),
                string.concat(where, ": the swap's lent fills leave the side within its cap")
            );
            _check(string.concat(where, ": after the swap"));
            _readSwapFills(s_, logs);
            int24 spotAfter = _spotTick();
            for (uint256 k; k < walls.length; ++k) {
                s_.passed[k] = lentSide ? spotAfter < lentTicks[k] : spotAfter > lentTicks[k];
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _cutsAWallItPasses(SwapLeg memory s) internal view returns (bool cut_) {
        for (uint256 k; k < walls.length; ++k) {
            cut_ = cut_ || (s.passed[k] && s.fills[k] != 0 && s.fills[k] < _value(k).value);
        }
    }

    function _swapAgainstHands(string memory where) internal returns (SwapLeg memory s_) {
        s_ = _swap(_swapAmountIn(), where);
        assertTrue(s_.ok, string.concat(where, ": the swap over the walls lands"));
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < walls.length; ++k) {
            uint256 hand = _handMax(k);
            (uint256 more, uint256 less) = _tolerances(k);
            assertLe(
                s_.fills[k], hand + more, string.concat(where, ": the swap pays a wall no more than its hand cancel")
            );
            if (s_.passed[k]) {
                assertLe(
                    hand,
                    s_.fills[k] + less,
                    string.concat(where, ": the swap pays a wall it passed no less than its hand cancel")
                );
            }
            uint256 ask = s_.whole[k] ? 0 : FixedPointMathLib.min(s_.fills[k], hand);
            if (ask == 0 && !s_.whole[k]) continue;
            (bool ok,) = _cancelTry(k, ask);
            assertTrue(ok, string.concat(where, ": the hand cancel of what the swap took"));
            _check(string.concat(where, ": after a hand cancel of what the swap took"));
        }
        vm.revertToStateAndDelete(snap);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillGrownDecimalsTest is UniPoolPairLentFillGrownFixture {
    function _unbound(string memory pair) internal {
        string memory where = string.concat(pair, ", unbound");
        for (uint256 k; k < walls.length; ++k) {
            Exit memory e = _fillAgainstHand(k, where);
            assertEq(e.fill, e.value, string.concat(where, ": the fill pays the whole grown wall"));
            assertEq(e.hand, e.value, string.concat(where, ": the hand cancel pays the whole grown wall"));
        }
        SwapLeg memory s = _swapAgainstHands(string.concat(where, ", swap"));
        assertEq(s.fills[0], _value(0).value, string.concat(where, ": the swap pays the first grown wall whole"));
    }

    function _fundingBound(string memory pair) internal {
        string memory where = string.concat(pair, ", funding-bound");
        _borrowToHeadroom(_counted(PROBE) + _growth(PROBE) / 2);
        Exit memory e = _fillAgainstHand(PROBE, where);
        assertLt(e.fill, e.value, string.concat(where, ": regime: the unfunded growth cuts the fill"));
        assertEq(e.funded, e.value, string.concat(where, ": regime: funding the growth in cash fills the whole wall"));
        for (uint256 k; k < PROBE; ++k) {
            _fillAgainstHand(k, where);
        }
        SwapLeg memory s = _swapAgainstHands(string.concat(where, ", swap"));
        assertTrue(_cutsAWallItPasses(s), string.concat(where, ": regime: the swap's pass cuts a wall it passes"));
    }

    function _capacityBound(string memory pair) internal {
        string memory where = string.concat(pair, ", capacity-bound");
        _repayAll();
        _borrowToHeadroom(_counted(PROBE) / 2);
        Exit memory e = _fillAgainstHand(PROBE, where);
        assertLt(e.fill, e.value, string.concat(where, ": regime: the capacity cuts the fill"));
        assertEq(e.wider, e.value, string.concat(where, ": regime: a wider side cap fills the whole wall"));
        assertEq(e.funded, e.fill, string.concat(where, ": regime: cash alone lifts nothing, the growth is cash"));
        for (uint256 k; k < PROBE; ++k) {
            _fillAgainstHand(k, where);
        }
        SwapLeg memory s = _swapAgainstHands(string.concat(where, ", swap"));
        assertTrue(_cutsAWallItPasses(s), string.concat(where, ": regime: the swap's pass cuts a wall it passes"));
    }

    function _everyRegime(uint8 d0, uint8 d1, bool isToken0) internal {
        string memory pair = string.concat(vm.toString(uint256(d0)), "/", vm.toString(uint256(d1)));
        _grownBook(d0, d1, isToken0);
        uint256 grown = vm.snapshotState();
        _unbound(pair);
        vm.revertToState(grown);
        _fundingBound(pair);
        vm.revertToState(grown);
        _capacityBound(pair);
        vm.revertToStateAndDelete(grown);
    }

    function test_lentFill_grownWallsOnSixAndEighteenDecimals_payTheirHandCancelsUnboundFundingAndCapacityBound()
        public
    {
        _everyRegime(6, 18, true);
    }

    function test_lentFill_grownWallsOnEighteenAndSixDecimals_payTheirHandCancelsUnboundFundingAndCapacityBound()
        public
    {
        _everyRegime(18, 6, true);
    }

    function test_lentFill_grownWallsOnEightAndEighteenDecimals_payTheirHandCancelsUnboundFundingAndCapacityBound()
        public
    {
        _everyRegime(8, 18, true);
    }

    function test_lentFill_grownWallsOnSixAndSixDecimals_payTheirHandCancelsUnboundFundingAndCapacityBound() public {
        _everyRegime(6, 6, true);
    }

    function test_lentFill_grownSixDecimalToken1Walls_payTheirHandCancelsUnboundFundingAndCapacityBound() public {
        _everyRegime(18, 6, false);
    }
}
