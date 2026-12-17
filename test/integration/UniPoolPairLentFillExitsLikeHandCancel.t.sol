// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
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
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

abstract contract UniPoolPairLentFillExitsLikeHandCancelFixture is
    UniPoolPairAvailabilityFixture,
    BackingSurplusOracle
{
    using FixedPointMathLib for uint256;

    uint256 internal constant SLICE_RESOLUTION = 1;
    uint256 internal constant PARITY_TOLERANCE = 16;
    uint256 internal constant PARITY_DUST = 16;
    uint256 internal constant TWIN_BAND = 1e16;
    uint128 internal constant FILL_ALL = 1e30;
    uint128 internal constant SWAP_CEILING = 1_000_000e18;

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0BB);
    address internal deadMaker = address(0xDEAD1);
    address internal claimMaker = address(0xC1A1);
    address internal collatBorrower = address(0xB1B1);

    uint256[] internal lentIds;
    address[] internal lentOwners;
    int24[] internal lentTicks;
    address[] internal twins;
    bool internal withTwins;
    uint256 internal deadId;
    uint256 internal claimId;

    struct Scenario {
        uint256 curve;
        uint256 orders;
        uint256 orderSize;
        uint256 tickStep;
        uint256 supply;
        uint256 deadSize;
        uint256 claimSize;
        uint256 collatLoan;
        uint256 burnBps;
        uint256 debtBps;
        uint256 warp;
    }

    struct Fills {
        uint256[] lent;
        bool[] whole;
        uint256 dead;
        bool deadWhole;
    }

    struct Census {
        uint256 orders;
        uint256 whole;
        uint256 inPart;
        uint256 none;
        uint256 grownCapacityBound;
        uint256 maxGap;
        uint256 excess;
        uint256 twinsCompared;
        uint256 deadCompared;
    }

    struct SideView {
        uint256 maxUnlend;
        uint256 free;
        uint256 supplyEscrow;
        uint256 orderBase;
        uint256 exitBase;
        uint256 balance;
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

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _openOnCurve(uint256 index) internal {
        CurvePreset memory curve = CurvePresets.every()[index];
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
        emit log_string(curve.name);
    }

    function _openTicks() internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function _raiseLendFactor(uint32 bps) internal {
        PairToken[] memory t0 = new PairToken[](1);
        t0[0] = PairToken({ pair: _views(), isToken0: true });
        factory.setLendFactor(bps, t0);
    }

    function _liqTick0(int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = _views()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _views().getInterestMultiplier0(), _views().previewYieldAccumulator(true), true
            ) + _views().getTickBuffer() + margin;
    }

    function _ladder0(uint256 target) internal returns (uint256 reached_) {
        for (uint256 j; j < 400; ++j) {
            reached_ = pair.ledger0().totalBorrowed;
            if (reached_ >= target) break;
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 amt = FixedPointMathLib.min(target - reached_, FixedPointMathLib.min(onTick, inRange));
            if (amt < 1e16) continue;
            _tryBorrowToken0(uint128(amt), margin);
        }
        reached_ = pair.ledger0().totalBorrowed;
    }

    function _lendAs(address who, uint128 amount) internal {
        if (amount == 0) return;
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        try pair.lendAssets(true, amount, address(0)) { } catch { }
        vm.stopPrank();
    }

    function _placeLent(address who, uint256 size, int24 tick) internal returns (uint256 placed_) {
        (uint256 room, uint256 roomR) = _views().getAvailableLentOrder(tick, true);
        placed_ = FixedPointMathLib.min(size, FixedPointMathLib.min(room, roomR));
        if (placed_ < 1e18) return 0;
        lentIds.push(_place(who, true, uint128(placed_), tick, true));
        lentOwners.push(who);
        lentTicks.push(tick);
        if (withTwins) twins.push(_twinOf(placed_));
    }

    function _twinOf(uint256 principal) internal returns (address twin_) {
        address supplier = address(uint160(0x7000 + lentIds.length));
        uint256 sharesBefore = _views().getSupplyPositionShares(true);
        _lendAs(supplier, uint128(principal));
        if (_views().getSupplyPositionShares(true) != sharesBefore) twin_ = supplier;
    }

    function _placeBobLadder(uint256 total) internal {
        uint256 left = total;
        for (int24 k = 2; k <= 40 && left > 0; k++) {
            left -= _placeLent(bob, left, _spotTick() - k);
        }
    }

    function _makeFillClaims0(uint128 size) internal {
        if (size < 1e18) return;
        claimId = _place(claimMaker, false, size, _spotTick() + 2, false);
        _swapTry(uint128(uint256(size) * 4), false);
    }

    function _lentCollateral0(uint128 amount) internal {
        if (amount == 0) return;
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        int24 liqTick = _views()
            .calcTickAtPrice(
                (r0 * WAD) / r1, _views().getInterestMultiplier1(), _views().previewYieldAccumulator(false), true
            ) + _views().getTickBuffer() + 12;
        BorrowParams memory bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: collatBorrower,
            to: collatBorrower,
            callbackData: ""
        });
        token0.mint(collatBorrower, 100_000e18);
        vm.startPrank(collatBorrower);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lent) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lent);
            } catch { }
        } catch { }
        vm.stopPrank();
    }

    function _burnLp(uint256 bps) internal {
        if (bps == 0) return;
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        uint256 amount = held * bps / 10_000;
        if (amount == 0) return;
        uint256 reserve = pair.ledger0().pricingReserve;
        vm.prank(lp);
        pair.burn(amount, lp);
        assertEq(lpOf(address(pair)).balanceOf(lp), held - amount, "the LP burn did not burn the LP it was asked to");
        assertLt(pair.ledger0().pricingReserve, reserve, "the LP burn did not shrink the token0 reserve");
        _check("after the LP burn");
    }

    function _swapTry(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _fillTickTry(int24 tick) internal {
        token1.mint(taker, FILL_ALL);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: FILL_ALL, amountOut: 0, to: taker })
        ) { }
            catch { }
        vm.stopPrank();
    }

    function _value(uint256 id) internal view returns (uint256 value_) {
        value_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id).value;
    }

    function _cancel(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        vm.prank(who);
        try pair.cancelOrder(id, ask, true, who, OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
    }

    function _cancelPasses(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        ok_ = _cancel(id, who, ask);
        vm.revertToStateAndDelete(snap);
    }

    function _handMax(uint256 id, address who) internal returns (uint256 max_) {
        uint256 resting = _value(id);
        if (resting == 0) return 0;
        if (_cancelPasses(id, who, 0)) return resting;
        uint256 hi = resting;
        while (hi - max_ > SLICE_RESOLUTION) {
            uint256 mid = max_ + (hi - max_) / 2;
            if (_cancelPasses(id, who, mid)) max_ = mid;
            else hi = mid;
        }
    }

    function _cancelExactly(uint256 k, uint256 amount, bool whole) internal {
        if (amount == 0 && !whole) return;
        assertTrue(
            _cancel(lentIds[k], lentOwners[k], whole ? 0 : amount),
            "the hand cancel cannot take out what the fill delivered"
        );
    }

    function _readFills(Fills memory f) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            int24 tick = int24(int256(uint256(logs[i].topics[1])) >> 232);
            if (!d.isLent) {
                if (lentTicks.length != 0 && tick == lentTicks[0]) {
                    f.dead += d.filledInput;
                    f.deadWhole = f.deadWhole || d.remainingFactorAfter == 0;
                }
                continue;
            }
            for (uint256 k; k < lentTicks.length; ++k) {
                if (lentTicks[k] != tick) continue;
                f.lent[k] += d.filledInput;
                f.whole[k] = f.whole[k] || d.remainingFactorAfter == 0;
            }
        }
    }

    function _newFills() internal view returns (Fills memory f_) {
        f_.lent = new uint256[](lentIds.length);
        f_.whole = new bool[](lentIds.length);
    }

    function _sideView() internal view returns (SideView memory v_) {
        v_.maxUnlend = _views().getMaxUnlendShares(theLender, true);
        v_.free = _views().getFreeReserve(true);
        v_.supplyEscrow = _views().getAvailableSupplyEscrow(true);
        (v_.orderBase, v_.exitBase) = _views().getEscrowPayoutBase(true);
        v_.balance = token0.balanceOf(address(pair));
    }

    function _assertSameSide(SideView memory a, SideView memory b, uint256 dust) internal view {
        (uint128 raw,, uint256 value) = _views().getSupplyPosition(theLender, true);
        uint256 growthRatio = value > raw ? value.divUp(value - raw) : 1;
        assertApproxEqAbs(
            a.maxUnlend,
            b.maxUnlend,
            FixedPointMathLib.max(dust, PARITY_TOLERANCE) * growthRatio,
            "the supply lender's max unlend differs from after the hand cancels"
        );
        assertApproxEqAbs(a.free, b.free, dust, "the free reserve differs from after the hand cancels");
        assertApproxEqAbs(a.supplyEscrow, b.supplyEscrow, dust, "the supply escrow differs from after the hand cancels");
        assertApproxEqAbs(a.orderBase, b.orderBase, dust, "the order payout base differs from after the hand cancels");
        assertApproxEqAbs(a.exitBase, b.exitBase, dust, "the exit payout base differs from after the hand cancels");
        assertApproxEqAbs(a.balance, b.balance, dust, "the token0 balance differs from after the hand cancels");
    }

    function _probeState() internal {
        _openTicks();
        _lendAs(theLender, 500e18);
        _placeBobLadder(500e18);
        _burnLp(5000);
        _ladder0(800e18);
        _check("probe state");
    }

    function _repaySome(uint256 count) internal {
        for (uint256 j = loans.length; j > 0 && count > 0; j--) {
            LoanInfo memory loan = _views().getLoan(loans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 due = Repay._calcAmountToRepay(loan.scaledDebt, _views().getInterestMultiplier0());
            token0.mint(borrower, due + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            try pair.repay(
                RepayParams({
                    loanId: loans[j - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                }),
                LoanBook.batchOf(address(pair), loans[j - 1])
            ) returns (
                bool, uint256, bytes memory batch
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                --count;
            } catch { }
            vm.stopPrank();
        }
    }

    function _build(Scenario memory sc) internal {
        _buildWith(sc, 0, 60 days, 0);
    }

    function _buildWith(Scenario memory sc, uint256 warpMin, uint256 warpMax, uint256 repaySeed) internal {
        _openOnCurve(bound(sc.curve, 0, CurvePresets.every().length - 1));
        _buildBookWith(sc, warpMin, warpMax, repaySeed);
    }

    function _buildBook(Scenario memory sc) internal {
        _buildBookWith(sc, 0, 60 days, 0);
    }

    function _buildBookWith(Scenario memory sc, uint256 warpMin, uint256 warpMax, uint256 repaySeed) internal {
        _openTicks();
        _raiseLendFactor(20_000);
        _makeFillClaims0(uint128(bound(sc.claimSize, 0, 100e18)));
        _lendAs(theLender, uint128(bound(sc.supply, 0, 600e18)));
        uint256 orders = bound(sc.orders, 1, 4);
        int24 step = int24(int256(bound(sc.tickStep, 1, 6)));
        uint256 size = bound(sc.orderSize, 1e18, 500e18);
        int24 tick = _spotTick() - 2;
        for (uint256 i; i < orders; ++i) {
            _placeLent(address(uint160(0x5000 + i)), size, tick);
            tick -= step;
        }
        uint256 dead = bound(sc.deadSize, 0, 200e18);
        if (dead >= 1e18 && lentTicks.length != 0) {
            deadId = _place(deadMaker, true, uint128(dead), lentTicks[0], false);
        }
        _burnLp(bound(sc.burnBps, 0, 6000));
        _lentCollateral0(uint128(bound(sc.collatLoan, 0, 60e18)));
        uint256 debtTarget = _views().getSideCap(true) * bound(sc.debtBps, 0, 12_000) / 10_000;
        _ladder0(debtTarget);
        uint256 warp = bound(sc.warp, warpMin, warpMax);
        if (warp != 0) {
            vm.warp(vm.getBlockTimestamp() + warp);
            try pair.updateState() { } catch { }
        }
        uint256 repays = loans.length * bound(repaySeed, 0, 10_000) / 10_000;
        if (repays != 0) {
            _repaySome(repays);
            _ladder0(debtTarget);
        }
        _check("built state");
        _logMargin();
    }

    function _logMargin() internal {
        emit log_named_int("margin0 (reserve + lendable - debt)", _margin(true));
        emit log_named_int("backing excess X0", _X(true));
        emit log_named_uint("lent orders", lentIds.length);
    }

    function _fillTickEach() internal returns (Fills memory f_) {
        f_ = _newFills();
        vm.recordLogs();
        for (uint256 k; k < lentIds.length; ++k) {
            _fillTickTry(lentTicks[k]);
            _check("after a fillTick");
        }
        _readFills(f_);
    }

    function _deadPaysItsHandCancel(Fills memory f, bool exact, Census memory c) internal {
        if (deadId == 0 || _value(deadId) == 0) return;
        uint256 hand = _handMax(deadId, deadMaker);
        assertLe(f.dead, hand + SLICE_RESOLUTION, "the non-lent fill delivered more than its hand cancel takes out");
        if (exact && !f.deadWhole && _X(true) > 0) {
            assertApproxEqAbs(
                f.dead, hand, PARITY_TOLERANCE, "the non-lent fill delivered other than its hand cancel takes out"
            );
            ++c.deadCompared;
        }
    }

    function _cancelDeadLikeItsFill(Fills memory f) internal {
        if (f.dead == 0) return;
        vm.prank(deadMaker);
        (, bytes memory batch) = pair.cancelOrder(
            deadId, f.deadWhole ? 0 : f.dead, false, deadMaker, OrderBook.batchOf(address(pair), deadId)
        );
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        _check("after the non-lent hand cancel");
    }

    function _grownCapacityBound(uint256 k, uint256 filled) internal view returns (bool bound_) {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), lentIds[k]);
        bound_ = v.value > v.principal && filled < v.value
            && filled.fullMulDiv(v.principal, v.value) + PARITY_TOLERANCE >= _views().getLentExitCapacity(true);
    }

    function _tolerances(uint256 id) internal view returns (uint256 more_, uint256 less_) {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
        more_ = v.principal == 0 ? PARITY_TOLERANCE : PARITY_TOLERANCE * v.value.divUp(v.principal);
        less_ = v.value > v.principal ? PARITY_TOLERANCE * v.value.divUp(v.value - v.principal) : more_;
    }

    function _handEach(Fills memory f, uint256 exactUpTo) internal returns (Census memory c_) {
        _deadPaysItsHandCancel(f, exactUpTo != 0, c_);
        _cancelDeadLikeItsFill(f);
        for (uint256 k; k < lentIds.length; ++k) {
            uint256 resting = _value(lentIds[k]);
            (uint256 more, uint256 less) = _tolerances(lentIds[k]);
            uint256 twinUnlend = k < twins.length && twins[k] != address(0)
                ? _views().getMaxUnlendAssets(twins[k], true)
                : type(uint256).max;
            uint256 hand = _handMax(lentIds[k], lentOwners[k]);
            if (twinUnlend != type(uint256).max && (hand == resting || resting - hand >= TWIN_BAND)) {
                assertApproxEqAbs(twinUnlend, hand, less, "the twin supply's unlend and the hand cancel disagree");
                ++c_.twinsCompared;
            }
            assertLe(f.lent[k], hand + more, "the fill delivered more than the hand cancel could take out");
            ++c_.orders;
            if (f.whole[k]) ++c_.whole;
            else if (f.lent[k] == 0) ++c_.none;
            else ++c_.inPart;
            c_.excess += f.lent[k].zeroFloorSub(hand);
            if (k < exactUpTo) {
                assertLe(hand, f.lent[k] + less, "the fill delivered less than the hand cancel takes out");
                uint256 gap = hand > f.lent[k] ? hand - f.lent[k] : f.lent[k] - hand;
                if (gap > c_.maxGap) c_.maxGap = gap;
                if (_grownCapacityBound(k, f.lent[k])) ++c_.grownCapacityBound;
            }
            _cancelExactly(k, f.lent[k] < hand ? f.lent[k] : hand, f.whole[k] && hand == resting);
            _check("after a hand cancel");
        }
        emit log_named_uint("max parity gap (wei)", c_.maxGap);
        emit log_named_uint("twin supply unlends compared", c_.twinsCompared);
    }

    function _largestSwap() internal returns (uint128 amountIn_) {
        uint256 hi = SWAP_CEILING;
        uint256 lo;
        for (uint256 i; i < 48 && hi - lo > 1e12; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _swapTry(uint128(mid), true);
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        amountIn_ = uint128(lo);
    }

    function _lastReached(Fills memory f) internal pure returns (uint256 last_) {
        for (uint256 k; k < f.lent.length; ++k) {
            if (f.lent[k] != 0) last_ = k;
        }
    }

    function _total(Fills memory f) internal pure returns (uint256 total_) {
        for (uint256 k; k < f.lent.length; ++k) {
            total_ += f.lent[k];
        }
    }

    function _swapFills(uint128 amountIn) internal returns (Fills memory f_) {
        f_ = _newFills();
        vm.recordLogs();
        if (amountIn != 0) assertTrue(_swapTry(amountIn, true), "the swap reverted");
        _readFills(f_);
        _check("after the swap");
    }

    function _fillTickDifferential(uint256 dust) internal returns (Census memory c_) {
        uint256 root = vm.snapshotState();
        Fills memory f = _fillTickEach();
        SideView memory afterFills = _sideView();
        vm.revertToStateAndDelete(root);
        c_ = _handEach(f, f.lent.length);
        _assertSameSide(afterFills, _sideView(), dust == 0 ? 0 : dust + c_.excess);
    }

    function _swapDifferential() internal returns (Census memory c_) {
        if (lentIds.length == 0) return c_;
        uint256 state = vm.snapshotState();
        uint128 amountIn = _largestSwap();
        Fills memory f = _swapFills(amountIn);
        emit log_named_uint("largest swap in", amountIn);
        vm.revertToStateAndDelete(state);
        c_ = _handEach(f, _lastReached(f));
    }

    function _add(Census memory a, Census memory b) internal pure {
        a.orders += b.orders;
        a.whole += b.whole;
        a.inPart += b.inPart;
        a.none += b.none;
        a.grownCapacityBound += b.grownCapacityBound;
        a.excess += b.excess;
        a.twinsCompared += b.twinsCompared;
        a.deadCompared += b.deadCompared;
        if (b.maxGap > a.maxGap) a.maxGap = b.maxGap;
    }

    function _logCensus(string memory tag, Census memory c, uint256[4] memory regimes) internal {
        emit log(tag);
        emit log_named_uint("  lent orders compared", c.orders);
        emit log_named_uint("  filled whole", c.whole);
        emit log_named_uint("  filled in part", c.inPart);
        emit log_named_uint("  not filled", c.none);
        emit log_named_uint("  grown and capacity-bound", c.grownCapacityBound);
        emit log_named_uint("  max parity gap (wei)", c.maxGap);
        emit log_named_uint("  fills above the hand cancel, summed (wei)", c.excess);
        emit log_named_uint("  twin supply unlends compared", c.twinsCompared);
        emit log_named_uint("  non-lent fills cut and compared exactly", c.deadCompared);
        emit log_named_uint("  states with margin < 0 (debt > reserve + lendable)", regimes[0]);
        emit log_named_uint("  states with debt > reserve", regimes[1]);
        emit log_named_uint("  states with a backing surplus", regimes[2]);
        emit log_named_uint("  states with fill claims on token0", regimes[3]);
    }

    function _regimes(uint256[4] memory r) internal view {
        if (_margin(true) < 0) ++r[0];
        if (pair.ledger0().totalBorrowed > pair.ledger0().pricingReserve) ++r[1];
        if (_X(true) > 0) ++r[2];
        if (pair.ledger0().fillClaimsOwed > 0) ++r[3];
    }

    function _seeded(uint256 seed) internal pure returns (Scenario memory sc_) {
        uint256[11] memory w;
        for (uint256 i; i < 11; ++i) {
            w[i] = uint256(keccak256(abi.encode(seed, i)));
        }
        sc_ = _sc(w);
    }

    function _sc(uint256[11] memory w) internal pure returns (Scenario memory sc_) {
        sc_ = Scenario({
            curve: w[0],
            orders: w[1],
            orderSize: w[2],
            tickStep: w[3],
            supply: w[4],
            deadSize: w[5],
            claimSize: w[6],
            collatLoan: w[7],
            burnBps: w[8],
            debtBps: w[9],
            warp: w[10]
        });
    }

    function _clearBook() internal {
        delete lentIds;
        delete lentOwners;
        delete lentTicks;
        delete twins;
        deadId = 0;
        claimId = 0;
    }
}

contract LentFillFlashSwapper is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;
    MockERC20 internal immutable TOKEN_OUT;
    MockERC20 internal immutable TOKEN_IN;
    uint256 public swapOut;

    constructor(IUniPoolPair pair, MockERC20 tokenOut, MockERC20 tokenIn) {
        PAIR = pair;
        TOKEN_OUT = tokenOut;
        TOKEN_IN = tokenIn;
    }

    function run(uint256 flashAmount, uint128 amountIn) external {
        PAIR.flashLoan(address(TOKEN_OUT), flashAmount, abi.encode(amountIn));
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata data) external {
        uint128 amountIn = abi.decode(data, (uint128));
        TOKEN_IN.approve(address(PAIR), type(uint256).max);
        uint256 before = TOKEN_OUT.balanceOf(address(this));
        PAIR.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        );
        swapOut = TOKEN_OUT.balanceOf(address(this)) - before;
        IERC20(token).approve(address(PAIR), amount + fee);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillExitsLikeHandCancelTest is UniPoolPairLentFillExitsLikeHandCancelFixture {
    using FixedPointMathLib for uint256;

    struct EdgeTally {
        uint256 edges;
        uint256 tried;
        uint256 whole;
        uint256 inPart;
        uint256 pastCap;
    }

    function test_differentialCensus_fillTickAndSwapOverSeededStates() public {
        Census memory fills;
        Census memory swaps;
        uint256[4] memory regimes;
        for (uint256 seed; seed < 48; ++seed) {
            uint256 root = vm.snapshotState();
            _build(_seeded(seed));
            _regimes(regimes);
            uint256 state = vm.snapshotState();
            _add(fills, _fillTickDifferential(PARITY_DUST));
            vm.revertToStateAndDelete(state);
            _add(swaps, _swapDifferential());
            vm.revertToStateAndDelete(root);
            _clearBook();
        }
        _logCensus("fillTick vs hand cancels", fills, regimes);
        _logCensus("swap vs hand cancels", swaps, regimes);
    }

    function test_differentialCensus_grownOrdersAgainstTheirHandCancelAndTwinUnlend() public {
        Census memory fills;
        uint256[4] memory regimes;
        withTwins = true;
        for (uint256 seed; seed < 48; ++seed) {
            uint256 root = vm.snapshotState();
            _buildWith(_seeded(seed), 1 days, 365 days, uint256(keccak256(abi.encode(seed, "repay"))));
            _regimes(regimes);
            _add(fills, _fillTickDifferential(PARITY_DUST));
            vm.revertToState(root);
            _clearBook();
        }
        _logCensus("fillTick vs hand cancels vs twin unlends, 1 to 365 days", fills, regimes);
        assertGt(fills.twinsCompared, 0, "regime: no twin supply unlend was compared");
        assertGt(fills.grownCapacityBound, 0, "regime: no grown order was capacity-bound");
    }

    function test_fillTick_probe_paysBobsWholeOrderLikeHisHandCancel() public {
        _probeState();
        uint256 root = vm.snapshotState();
        Fills memory f = _fillTickEach();
        assertEq(_total(f), 500e18, "the fills did not deliver Bob's whole 500");
        SideView memory afterFills = _sideView();
        vm.revertToStateAndDelete(root);
        _handEach(f, f.lent.length);
        _assertSameSide(afterFills, _sideView(), 0);
        emit log_named_decimal_uint("theLender max unlend after the fills", afterFills.maxUnlend, 18);
    }

    function test_swap_probe_fillsBobsWholeOrder() public {
        _probeState();
        uint256 root = vm.snapshotState();
        Fills memory f = _swapFills(320e18);
        assertEq(_total(f), 500e18, "the swap did not fill Bob's whole 500");
        uint256 afterSwap = _views().getMaxUnlendShares(theLender, true);
        emit log_named_decimal_uint("reserve0 after the swap", pair.ledger0().pricingReserve, 18);
        emit log_named_decimal_uint("side cap after the swap", _views().getSideCap(true), 18);
        vm.revertToStateAndDelete(root);
        _handEach(f, f.lent.length);
        uint256 afterHand = _views().getMaxUnlendShares(theLender, true);
        assertLe(afterSwap, afterHand, "the swap left the supply lender more than the hand cancel");
        emit log_named_decimal_uint("theLender max unlend after the swap", afterSwap, 18);
        emit log_named_decimal_uint("theLender max unlend after the hand cancel", afterHand, 18);
    }

    function test_fillTick_probe_matchesTheHandCancelOnEveryCurve() public {
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 root = vm.snapshotState();
            _openOnCurve(c);
            _probeState();
            _fillTickDifferential(0);
            vm.revertToStateAndDelete(root);
            _clearBook();
        }
    }

    function test_swap_probe_neverPaysMoreThanTheHandCancelOnEveryCurve() public {
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 root = vm.snapshotState();
            _openOnCurve(c);
            _probeState();
            _swapDifferential();
            vm.revertToStateAndDelete(root);
            _clearBook();
        }
    }

    function _setLendBorrowBps(uint16 bps) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setLendBorrowBps(bps, pairs);
    }

    function _pastTheCap() internal view returns (bool past_) {
        past_ = _views().getSideCap(true) < pair.ledger0().totalBorrowed;
    }

    function _assertNothingLeavesPastTheCap(string memory where) internal {
        _check(where);
        assertTrue(_pastTheCap(), string.concat(where, ": arrangement, the side is past its cap"));
        assertEq(_views().getMaxUnlendShares(theLender, true), 0, string.concat(where, ": no unlend past the cap"));
        uint256 root = vm.snapshotState();
        Fills memory f = _fillTickEach();
        vm.revertToStateAndDelete(root);
        for (uint256 k; k < lentIds.length; ++k) {
            assertEq(f.lent[k], 0, string.concat(where, ": a lent fill past the cap takes nothing"));
            assertEq(
                _handMax(lentIds[k], lentOwners[k]),
                0,
                string.concat(where, ": a cash cancel past the cap pays nothing")
            );
        }
    }

    function _largestWallFreeSwap() internal view returns (uint128 amountIn_) {
        uint256 hi = SWAP_CEILING;
        uint256 lo;
        for (uint256 i; i < 96 && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            try _views().quoteAmountOut(true, uint128(mid)) returns (uint128, uint256 wallOut, uint256, uint256) {
                if (wallOut == 0) lo = mid;
                else hi = mid;
            } catch {
                hi = mid;
            }
        }
        amountIn_ = uint128(lo);
    }

    function test_fillTick_lendRatioCutToZeroPastTheCap_takesNothingLikeTheHandCancelOnEveryCurve() public {
        uint256 curves = CurvePresets.every().length;
        uint256 reached;
        for (uint256 c; c < curves; ++c) {
            uint256 root = vm.snapshotState();
            _openOnCurve(c);
            _probeState();
            _setLendBorrowBps(0);
            if (lentIds.length != 0 && _pastTheCap()) {
                _assertNothingLeavesPastTheCap("lend ratio cut to zero");
                ++reached;
            }
            vm.revertToStateAndDelete(root);
            _clearBook();
        }
        assertGe(reached, curves - 1, "the cut left the side past its cap on every curve with a lent order");
    }

    function test_fillTick_zeroLendRatioSideSwappedPastItsCap_takesNothingLikeTheHandCancelOnEveryCurve() public {
        uint256 curves = CurvePresets.every().length;
        uint256 reached;
        for (uint256 c; c < curves; ++c) {
            uint256 root = vm.snapshotState();
            _openOnCurve(c);
            _setLendBorrowBps(0);
            _openTicks();
            _lendAs(theLender, 500e18);
            for (int24 k = 30; k <= 60 && lentIds.length == 0; k++) {
                _placeLent(bob, 500e18, _spotTick() - k);
            }
            _ladder0(_views().getSideCap(true));
            _check("borrowed to the cap at a zero lend ratio");
            uint128 amountIn = _largestWallFreeSwap();
            if (lentIds.length != 0 && amountIn != 0) {
                assertTrue(_swapTry(amountIn, true), "the wall-free swap lands");
                if (_pastTheCap()) {
                    _assertNothingLeavesPastTheCap("zero lend ratio, swapped past the cap");
                    ++reached;
                }
            }
            vm.revertToStateAndDelete(root);
            _clearBook();
        }
        assertGt(reached, 0, "a curve swap took a zero-lend-ratio side past its cap");
    }

    function test_fillTick_capacityBoundPartialFillMatchesTheHandSlice() public {
        _build(
            _sc(
                [
                    uint256(0x000000000000000000000000000000000000000000000002b5e3af16b1880000),
                    0x264f58110ff8625e2a2185378517690eacd9881fc62eee12ecd6197be9c3ba00,
                    0x0000000000000000000000000000000000000000000000000000000000000045,
                    0x000000000000000000000000000000000000000000000000000000000000324a,
                    0x0000000000000000000000000000000000000000000000000000000000002328,
                    0x0000000000000000000000000000000000000000000000000000000000000006,
                    0x8ec2c8807faa1a86f9d27134738ff4d3d2ae6556dcf4ac06c048ed32b5443604,
                    0x0000000000000000000000000000000000000000000000000000000000000b51,
                    0x000000000000000000000000c7183455a4c133ae270771860664b6b7ec320bb0,
                    0x000000000000000080000000000000000000000000000000000000000000001b,
                    0x0000000000000000000000000000000000000000000000000000000000001e0a
                ]
            )
        );
        _fillTickDifferential(PARITY_DUST);
    }

    function test_fillTick_cashBoundPartialFillMatchesTheHandSlice() public {
        _build(
            _sc(
                [
                    uint256(0x427da25fe773164f88948d3e215c94b6554e2ed5e5f203a821c9f2f6131cf759),
                    0x0000000000000000000000000000000000000000000000000000000000003f04,
                    0x000000000000000000000000000000000000000000000000000000000000001e,
                    0x0000000000000000000000000000000000000000000000000000000000989680,
                    0x000000000000000000000000000000000000000000000004563918244f400000,
                    0x000000000000000000000000000000000000000000000000000000000000007f,
                    0x0000000000000000000000000000000000000000000000000000000000001d4c,
                    0x000000000000000000000000000000000000000000000000000000000000237c,
                    0x0000000000000000000000000000000000000000000000000000000000003453,
                    0x0000000000000000000000000000000000000000000000000000000000001a94,
                    0x0000000000000000000000000000000000000000000000000000000000000d49
                ]
            )
        );
        _fillTickDifferential(PARITY_DUST);
    }

    function test_swap_capacityBoundWallMatchesTheHandSlice() public {
        _build(
            _sc(
                [
                    uint256(0x0000000000000000000000000000000000000000000000000000000000000003),
                    0x0000000000000000000000000000000000000000001799b29b275f829fbe1ccb,
                    0x000000000000000000aa47ae2b5471df97e17b36659c3f6d2320a4bada8bbc5c,
                    0x0000000000000000000000000000000000000000000000000000000001f0ae81,
                    0x0000000000000000000000000000000000071d27ac7ec9becae0bb6ecda1b59c,
                    0x00000000000000000000000000000000000000000000000730e69bff8bec5202,
                    0x0000000000000069bb98620eff684513e870e60fcfb27e02578564afdf0dc914,
                    0x00000000013dee7c14abba4b2c7d08e95ef8d556158de63e3ba4b44d33aa41a8,
                    0x000000000000000000000000000000015aef657a6f1835f17e74736b3e6b36c7,
                    0x000000000000000000000000000000008a6c63ecc47fdaafa1c7dc7e78a641f0,
                    0x000000000000234356b10181794d02a7979bd555e02fe786c5bd65ee6cb9f996
                ]
            )
        );
        _swapDifferential();
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_fillTick_paysEachLentOrderWhatItsHandCancelPays(Scenario memory sc, uint256 repaySeed)
        public
        virtual
    {
        withTwins = true;
        _buildWith(sc, 1 days, 365 days, repaySeed);
        _fillTickDifferential(PARITY_DUST);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_swap_paysTheLentWallsWhatTheirHandCancelsPay(Scenario memory sc, uint256 repaySeed)
        public
        virtual
    {
        withTwins = true;
        _buildWith(sc, 1 days, 365 days, repaySeed);
        _swapDifferential();
    }

    function _knobs(uint16 borrowLimitBps, uint16 lendBorrowBps) internal {
        factory.setBorrowLimitBps(borrowLimitBps, _pairs());
        factory.setLendBorrowBps(lendBorrowBps, _pairs());
    }

    function _lendBorrowOf(uint256 knob) internal pure returns (uint16 bps_) {
        uint16[6] memory choices = [uint16(0), 1, 1000, 5000, 9000, 10_000];
        bps_ = choices[knob % 6];
    }

    function _borrowLimitOf(uint256 knob) internal pure returns (uint16 bps_) {
        uint16[4] memory choices = [uint16(1000), 5000, 8500, 9900];
        bps_ = choices[(knob / 6) % 4];
    }

    function _buildOnKnobs(Scenario memory sc, uint256 knob) internal {
        _openOnCurve(bound(sc.curve, 0, CurvePresets.every().length - 1));
        _knobs(_borrowLimitOf(knob), _lendBorrowOf(knob));
        emit log_named_uint("borrowLimitBps", _borrowLimitOf(knob));
        emit log_named_uint("lendBorrowBps", _lendBorrowOf(knob));
        _buildBook(sc);
    }

    function _debt0() internal view returns (uint256 debt_) {
        Ledger memory l = pair.ledger0();
        debt_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _withinCap0() internal view returns (bool within_) {
        within_ = _debt0() <= _views().getSideCap(true);
    }

    function _headroom0() internal view returns (uint256 headroom_) {
        headroom_ = _views().getSideCap(true).zeroFloorSub(_debt0());
    }

    function _seniorsPaid(string memory where) internal {
        if (deadId != 0) {
            vm.prank(deadMaker);
            try pair.cancelOrder(deadId, 0, false, deadMaker, OrderBook.batchOf(address(pair), deadId)) returns (
                uint256, bytes memory batch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            } catch (bytes memory err) {
                emit log_named_bytes("non-lent cancel revert", err);
                fail(string.concat("the non-lent maker cannot take its order out @", where));
            }
            _check(string.concat("after the non-lent maker's whole cancel @", where));
        }
        if (claimId != 0) {
            vm.prank(claimMaker);
            try pair.collectOrder(claimId, claimMaker, OrderBook.batchOf(address(pair), claimId)) returns (
                uint256, uint256, bytes memory batch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            } catch (bytes memory err) {
                if (bytes4(err) != IUniPoolPairCore.UniPoolPairNothingToCollect.selector) {
                    emit log_named_bytes("collect revert", err);
                    fail(string.concat("the fill-claim holder cannot collect @", where));
                }
            }
            _check(string.concat("after the fill-claim collect @", where));
        }
    }

    function _swapOut(uint128 amountIn) internal returns (uint256 out_) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        out_ = token0.balanceOf(taker) - before;
    }

    function _swapPass() internal {
        if (lentIds.length == 0) return;
        uint128 amountIn = _largestSwap();
        emit log_named_uint("largest swap in", amountIn);
        if (amountIn == 0) return;
        uint256 state = vm.snapshotState();
        pair.stabilize();
        (uint128 quoted,,,) = _views().quoteAmountOut(true, amountIn);
        Fills memory f = _newFills();
        vm.recordLogs();
        uint256 out = _swapOut(amountIn);
        _readFills(f);
        assertEq(out, quoted, "quoteAmountOut differs from the executed swap");
        _check("after the largest swap");
        _seniorsPaid("swap");
        vm.revertToStateAndDelete(state);
        _handEach(f, _lastReached(f));
    }

    function _fillTickPass() internal {
        if (lentIds.length == 0) return;
        uint256 state = vm.snapshotState();
        Fills memory f = _newFills();
        vm.recordLogs();
        for (uint256 k; k < lentIds.length; ++k) {
            bool within = _withinCap0();
            _fillTickTry(lentTicks[k]);
            _check("after a fillTick");
            if (within) assertTrue(_withinCap0(), "a fillTick pushed a side within its cap past it");
        }
        _readFills(f);
        _seniorsPaid("fillTick");
        vm.revertToStateAndDelete(state);
        _handEach(f, f.lent.length);
    }

    function _borrowHeadroomTo(uint256 target) internal returns (bool ok_) {
        for (uint256 j; j < 60; ++j) {
            uint256 h = _headroom0();
            if (h == target) return true;
            if (h < target) return false;
            uint256 gap = h - target;
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 room = FixedPointMathLib.min(onTick, inRange);
            uint256 amount = gap <= room ? gap : (gap > 1e18 ? FixedPointMathLib.min(room, gap - 1e18) : 0);
            if (amount == 0) continue;
            _tryBorrowToken0(uint128(amount), margin);
        }
        ok_ = _headroom0() == target;
    }

    function _fillTickIn(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _edgeBase(uint256 curve, uint16 lendBorrowBps) internal {
        _openOnCurve(curve);
        _knobs(8500, lendBorrowBps);
        _openTicks();
        _raiseLendFactor(20_000);
        _lendAs(theLender, 500e18);
        _burnLp(5000);
        _ladder0(_views().getSideCap(true) * 6 / 10);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.stabilize();
    }

    function _freshEdgeOrder(uint256 curve, uint16 lendBorrowBps) internal returns (bool placed_) {
        _edgeBase(curve, lendBorrowBps);
        int24 tick = _spotTick() - 2;
        (uint256 room, uint256 roomR) = _views().getAvailableLentOrder(tick, true);
        if (FixedPointMathLib.min(room, roomR) < 100e18 + 7) return false;
        lentIds.push(_place(bob, true, 100e18 + 7, tick, true));
        lentOwners.push(bob);
        lentTicks.push(tick);
        placed_ = true;
    }

    function _residueBucket(uint256 curve, uint16 lendBorrowBps) internal returns (bool placed_) {
        _edgeBase(curve, lendBorrowBps);
        int24 tick = _spotTick() - 2;
        uint256[3] memory sizes = [uint256(33e18 + 1), 33e18 + 2, 34e18 + 5];
        for (uint256 i; i < 3; ++i) {
            if (_placeLent(address(uint160(0x7000 + i)), sizes[i], tick) == 0) return false;
        }
        _fillTickIn(tick, 3e18 + 1);
        _fillTickIn(tick, 1e18 + 3);
        _check("after the residue fills");
        placed_ = true;
    }

    function _fillAt(uint256 headroom) internal returns (bool set_, Fills memory f_) {
        set_ = _borrowHeadroomTo(headroom) && _withinCap0();
        if (!set_) return (false, f_);
        _check("at the edge headroom");
        f_ = _newFills();
        vm.recordLogs();
        _fillTickTry(lentTicks[0]);
        _readFills(f_);
        _check("after the edge fillTick");
    }

    function _wholeAt(uint256 headroom) internal returns (bool set_, bool whole_) {
        uint256 snap = vm.snapshotState();
        Fills memory f;
        (set_, f) = _fillAt(headroom);
        whole_ = set_ && f.whole[0];
        vm.revertToStateAndDelete(snap);
    }

    function _handWholeAt(uint256 headroom) internal returns (bool set_, bool whole_) {
        uint256 snap = vm.snapshotState();
        set_ = _borrowHeadroomTo(headroom) && _withinCap0();
        whole_ = set_ && _cancel(lentIds[0], lentOwners[0], 0);
        vm.revertToStateAndDelete(snap);
    }

    function _exitWholeAt(uint256 headroom, bool byHand) internal returns (bool set_, bool whole_) {
        (set_, whole_) = byHand ? _handWholeAt(headroom) : _wholeAt(headroom);
    }

    function _wholeEdge(bool byHand) internal returns (bool found_, uint256 edge_) {
        uint256 hi = _headroom0();
        (bool set, bool whole) = _exitWholeAt(hi, byHand);
        if (!set || !whole) return (false, 0);
        uint256 lo;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (set, whole) = _exitWholeAt(mid, byHand);
            if (!set) return (false, 0);
            if (whole) hi = mid;
            else lo = mid;
        }
        (found_, edge_) = (true, hi);
    }

    function _probeEdge(uint256 headroom, EdgeTally memory t) internal {
        uint256 snap = vm.snapshotState();
        (bool set, Fills memory f) = _fillAt(headroom);
        if (set) {
            ++t.tried;
            if (f.whole[0]) ++t.whole;
            else ++t.inPart;
            if (!_withinCap0()) {
                ++t.pastCap;
                emit log_named_uint("headroom before the fill", headroom);
                emit log_named_uint("gross debt after", _debt0());
                emit log_named_uint("side cap after", _views().getSideCap(true));
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _freshEdgeRun(uint256 curve, uint16 lendBorrowBps, EdgeTally memory t) internal {
        uint256 root = vm.snapshotState();
        if (_freshEdgeOrder(curve, lendBorrowBps)) {
            (bool found, uint256 edge) = _wholeEdge(false);
            if (found) {
                ++t.edges;
                uint256 snap = vm.snapshotState();
                assertTrue(_borrowHeadroomTo(edge), "could not set the edge headroom");
                assertTrue(_cancelPasses(lentIds[0], bob, 0), "the fill consumes whole what the hand cancel cannot");
                vm.revertToStateAndDelete(snap);
                _probeEdge(edge, t);
                _probeEdge(edge - 1, t);
            }
        }
        vm.revertToStateAndDelete(root);
        _clearBook();
    }

    function _residueRun(uint256 curve, uint16 lendBorrowBps, EdgeTally memory t) internal {
        uint256 root = vm.snapshotState();
        if (_residueBucket(curve, lendBorrowBps)) {
            (bool found, uint256 edge) = _wholeEdge(false);
            if (found) {
                ++t.edges;
                for (uint256 h = edge > 4 ? edge - 4 : 0; h <= edge + 8; ++h) {
                    _probeEdge(h, t);
                }
            }
        }
        vm.revertToStateAndDelete(root);
        _clearBook();
    }

    function _grownResidueEdge(uint256 curve, uint16 lendBorrowBps) internal returns (EdgeTally memory t_) {
        if (!_residueBucket(curve, lendBorrowBps)) return t_;
        vm.warp(vm.getBlockTimestamp() + 60 days);
        pair.stabilize();
        _check("after the residue bucket grew");
        (bool found, uint256 edge) = _wholeEdge(false);
        if (!found) return t_;
        ++t_.edges;
        for (uint256 h = edge > 4 ? edge - 4 : 0; h <= edge + 4; ++h) {
            _probeEdge(h, t_);
        }
    }

    function _bucketUnderPrincipal(int24 tick) internal view returns (bool under_) {
        ExecBucket memory b = _views().getExecBucket(tick, true);
        uint256 value = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), pair.ledger0().supplyIndex
        );
        under_ = value < ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor);
    }

    function _repayAll0() internal {
        for (uint256 j; j < loans.length; ++j) {
            LoanInfo memory loan = LoanBook.getLoan(IUniPoolPairViews(address(pair)), loans[j]);
            if (loan.owner == address(0)) continue;
            token0.mint(borrower, uint256(loan.amount) * 10 + 1e21);
            RepayParams memory params = RepayParams({
                loanId: loans[j],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            });
            bytes memory batch = LoanBook.batchOf(address(pair), loans[j]);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            (,, bytes memory kept) = pair.repay(params, batch);
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            vm.stopPrank();
        }
        delete loans;
        _check("after every loan was repaid");
    }

    function _grownIndexEdgeBase(uint256 curve, uint16 lendBorrowBps) internal {
        _openOnCurve(curve);
        _knobs(8500, lendBorrowBps);
        _openTicks();
        _raiseLendFactor(20_000);
        _lendAs(theLender, 500e18);
        _burnLp(5000);
        _ladder0(_views().getSideCap(true) * 95 / 100);
        vm.warp(vm.getBlockTimestamp() + 3 * 365 days);
        pair.stabilize();
        _repayAll0();
        _ladder0(_views().getSideCap(true) * 6 / 10);
        pair.stabilize();
        emit log_named_decimal_uint("supply index", pair.ledger0().supplyIndex, 27);
    }

    function _underPrincipalBucket(uint256 curve, uint16 lendBorrowBps) internal returns (bool placed_) {
        _grownIndexEdgeBase(curve, lendBorrowBps);
        int24 tick = _spotTick() - 2;
        for (int24 k = 2; k <= 40; ++k) {
            tick = _spotTick() - k;
            (uint256 room, uint256 roomR) = _views().getAvailableLentOrder(tick, true);
            if (FixedPointMathLib.min(room, roomR) >= 100e18) break;
        }
        for (uint256 i; i < 160 && !placed_; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 size = 30e18 + uint256(keccak256(abi.encode(curve, i))) % 70e18;
            if (_placeLent(bob, size, tick) != 0) {
                _fillTickIn(tick, uint128(1e17 + uint256(keccak256(abi.encode(curve, i, 1))) % 3e18));
                placed_ = _bucketUnderPrincipal(tick);
            }
            if (placed_) vm.deleteStateSnapshot(snap);
            else vm.revertToStateAndDelete(snap);
        }
        if (placed_) _check("after a partial fill that leaves the bucket valued under its principal");
    }

    function _underPrincipalEdge(uint256 curve, uint16 lendBorrowBps) internal returns (EdgeTally memory t_) {
        if (!_underPrincipalBucket(curve, lendBorrowBps)) return t_;
        (bool found, uint256 edge) = _wholeEdge(false);
        if (!found) return t_;
        ++t_.edges;
        for (uint256 h = edge > 2 ? edge - 2 : 0; h <= edge + 2; ++h) {
            _probeEdge(h, t_);
        }
        assertTrue(_borrowHeadroomTo(edge), "could not set the edge headroom");
        assertTrue(_cancelPasses(lentIds[0], bob, 0), "the fill consumes whole what the hand cancel cannot");
    }

    function _addTally(EdgeTally memory a, EdgeTally memory b) internal pure {
        a.edges += b.edges;
        a.tried += b.tried;
        a.whole += b.whole;
        a.inPart += b.inPart;
        a.pastCap += b.pastCap;
    }

    function _edgesApart(uint256 curve, uint16 lendBorrowBps) internal returns (bool compared_, bool apart_) {
        if (!_freshEdgeOrder(curve, lendBorrowBps)) return (false, false);
        (bool fillFound, uint256 fillEdge) = _wholeEdge(false);
        (bool handFound, uint256 handEdge) = _wholeEdge(true);
        compared_ = fillFound && handFound;
        apart_ = compared_ && fillEdge != handEdge;
        if (!apart_) return (compared_, apart_);
        emit log_named_uint("curve", curve);
        emit log_named_uint("  lendBorrowBps", lendBorrowBps);
        emit log_named_uint("  order value", _value(lentIds[0]));
        emit log_named_uint("  smallest headroom the fill exits whole from", fillEdge);
        emit log_named_uint("  smallest headroom the hand cancel exits whole from", handEdge);
        (, Fills memory f) = _fillAt(FixedPointMathLib.min(fillEdge, handEdge));
        emit log_named_uint("  fill from the smaller of the two", f.lent[0]);
    }

    function _logTally(string memory tag, EdgeTally memory t) internal {
        emit log(tag);
        emit log_named_uint("  edges found", t.edges);
        emit log_named_uint("  headrooms tried", t.tried);
        emit log_named_uint("  filled whole", t.whole);
        emit log_named_uint("  filled in part", t.inPart);
        emit log_named_uint("  ended past the cap", t.pastCap);
    }

    function test_fillTick_freshOrderAtTheWholeConsumeEdge_leavesTheSideWithinItsCapOnEveryCurve() public {
        EdgeTally memory t;
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 freePointer = FrameMemory.mark();
            _freshEdgeRun(c, 9000, t);
            FrameMemory.release(freePointer);
            _freshEdgeRun(c, 5000, t);
            FrameMemory.release(freePointer);
        }
        _logTally("a fresh lent order at the whole-consume edge", t);
        assertGt(t.edges, 0, "the whole-consume edge was never found");
        assertEq(t.pastCap, 0, "a lent fill at the cap edge left the side past its cap");
        assertEq(t.whole, t.edges, "the edge headroom did not consume the order whole");
        assertEq(t.inPart, t.edges, "one wei under the edge headroom consumed the order whole");
    }

    function test_fillTick_freshOrder_exitsWholeFromTheHeadroomItsHandCancelExitsWholeFromOnEveryCurve() public {
        uint256 compared;
        uint256 apart;
        uint256 curves = CurvePresets.every().length;
        uint16[2] memory rates = [uint16(9000), 5000];
        for (uint256 c; c < curves; ++c) {
            for (uint256 r; r < 2; ++r) {
                uint256 freePointer = FrameMemory.mark();
                uint256 root = vm.snapshotState();
                (bool wasCompared, bool wasApart) = _edgesApart(c, rates[r]);
                vm.revertToStateAndDelete(root);
                FrameMemory.release(freePointer);
                _clearBook();
                if (wasCompared) ++compared;
                if (wasApart) ++apart;
            }
        }
        emit log_named_uint("edges compared", compared);
        emit log_named_uint("edges apart", apart);
        assertGt(compared, 0, "no whole-exit edge was compared");
        assertEq(apart, 0, "a fresh lent order exits whole by hand and by fill from different headrooms");
    }

    function test_fillTick_residueBucketAtTheWholeConsumeEdge_leavesTheSideWithinItsCapOnEveryCurve() public {
        EdgeTally memory t;
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 freePointer = FrameMemory.mark();
            _residueRun(c, 9000, t);
            FrameMemory.release(freePointer);
            _residueRun(c, 5000, t);
            FrameMemory.release(freePointer);
        }
        _logTally("a residue bucket around the whole-consume edge", t);
        assertGt(t.edges, 0, "the residue bucket's whole-consume edge was never found");
        assertEq(t.pastCap, 0, "a lent fill at the cap edge left the side past its cap");
        assertGt(t.whole, 0, "no headroom around the edge consumed the bucket whole");
        assertGt(t.inPart, 0, "every headroom around the edge consumed the bucket whole");
    }

    function test_fillTick_grownResidueBucketAtTheWholeConsumeEdge_leavesTheSideWithinItsCapOnEveryCurve() public {
        EdgeTally memory t;
        uint256 curves = CurvePresets.every().length;
        uint16[3] memory rates = [uint16(10_000), 9000, 5000];
        for (uint256 c; c < curves; ++c) {
            for (uint256 r; r < 3; ++r) {
                uint256 freePointer = FrameMemory.mark();
                uint256 root = vm.snapshotState();
                _addTally(t, _grownResidueEdge(c, rates[r]));
                vm.revertToStateAndDelete(root);
                FrameMemory.release(freePointer);
                _clearBook();
            }
        }
        _logTally("a grown residue bucket around the whole-consume edge", t);
        assertGt(t.edges, 0, "the grown residue bucket's whole-consume edge was never found");
        assertEq(t.pastCap, 0, "a whole consume at the cap edge left the side past its cap");
        assertGt(t.whole, 0, "no headroom around the edge consumed the bucket whole");
        assertGt(t.inPart, 0, "every headroom around the edge consumed the bucket whole");
    }

    function _underPrincipalEdges(uint16 lendBorrowBps) internal {
        EdgeTally memory t;
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _addTally(t, _underPrincipalEdge(c, lendBorrowBps));
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearBook();
        }
        _logTally("a partly filled lent bucket valued under its principal, around the whole-consume edge", t);
        assertGt(t.edges, 0, "no bucket valued under its principal reached the whole-consume edge");
        assertEq(t.pastCap, 0, "a whole consume at the cap edge left the side past its cap");
        assertGt(t.whole, 0, "no headroom around the edge consumed the bucket whole");
        assertGt(t.inPart, 0, "every headroom around the edge consumed the bucket whole");
    }

    function test_fillTick_bucketValuedUnderItsPrincipal_lendBorrowAtFull_wholeConsumeStaysWithinTheCap() public {
        _underPrincipalEdges(10_000);
    }

    function test_fillTick_bucketValuedUnderItsPrincipal_lendBorrowAt9000_wholeConsumeStaysWithinTheCap() public {
        _underPrincipalEdges(9000);
    }

    function test_swap_insideAToken0FlashMatchesThePlainSwap() public {
        _probeState();
        pair.stabilize();
        uint128 amountIn = 320e18;
        uint256 state = vm.snapshotState();
        uint256 plainOut = _swapOut(amountIn);
        uint256 plainBalance = token0.balanceOf(address(pair));
        Ledger memory plain = pair.ledger0();
        vm.revertToStateAndDelete(state);
        LentFillFlashSwapper swapper = new LentFillFlashSwapper(_views(), token0, token1);
        token1.mint(address(swapper), amountIn);
        swapper.run(token0.balanceOf(address(pair)) - plainOut, amountIn);
        _check("after the swap inside a flash");
        Ledger memory flashed = pair.ledger0();
        assertEq(swapper.swapOut(), plainOut, "the swap inside the flash paid a different output");
        assertEq(token0.balanceOf(address(pair)), plainBalance, "the swap inside the flash left another token0 balance");
        assertEq(flashed.orderBalance, plain.orderBalance, "orderBalance differs after the swap inside the flash");
        assertEq(flashed.lentOrderTotal, plain.lentOrderTotal, "lentOrderTotal differs after the swap inside the flash");
        assertEq(flashed.frontedYield, plain.frontedYield, "frontedYield differs after the swap inside the flash");
        assertEq(flashed.totalBorrowed, plain.totalBorrowed, "totalBorrowed differs after the swap inside the flash");
        assertEq(flashed.pricingReserve, plain.pricingReserve, "the reserve differs after the swap inside the flash");
    }

    function test_knobCensus_fillTickAndSwapPayTheHandCancelsAndTheSeniorsOnEveryKnobPair() public {
        for (uint256 seed; seed < 48; ++seed) {
            uint256 root = vm.snapshotState();
            _buildOnKnobs(_seeded(seed + 1000), seed);
            uint256 state = vm.snapshotState();
            _fillTickPass();
            vm.revertToStateAndDelete(state);
            _swapPass();
            vm.revertToStateAndDelete(root);
            _clearBook();
        }
    }

    /// forge-config: default.fuzz.runs = 96
    /// forge-config: ci.fuzz.runs = 96
    function testFuzz_swap_overTheKnobMatrix_paysTheHandCancelsAndTheSeniors(Scenario memory sc, uint256 knob) public {
        _buildOnKnobs(sc, knob);
        _swapPass();
    }

    /// forge-config: default.fuzz.runs = 192
    /// forge-config: ci.fuzz.runs = 192
    function testFuzz_fillTick_overTheKnobMatrix_paysTheHandCancelsAndTheSeniors(Scenario memory sc, uint256 knob)
        public
    {
        _buildOnKnobs(sc, knob);
        _fillTickPass();
    }
}
