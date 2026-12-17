// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FillTickParams, OrderFilledData, OrderValue, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { BPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLentFillEquivalenceFixture } from "./UniPoolPairLentFillEquivalence.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairLentFillRegimeFixture is UniPoolPairLentFillEquivalenceFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DEFAULT_CURVE = 4;
    uint256 internal constant LADDER = 300e18;
    uint256 internal constant WALL = LADDER / 5;
    uint256 internal constant CASH_GIFT = 1e24;
    uint16 internal constant BORROW_LIMIT_BPS = 5000;

    struct Levers {
        uint256 out;
        uint256 widened;
        uint256 funded;
    }

    struct Pass {
        Fills f;
        uint256 out;
        uint256 gas;
    }

    function _openBook(uint16 rate) internal {
        _openOnCurve(DEFAULT_CURVE);
        _openTicks();
        _setLendBorrow(rate);
        _raiseLendFactor(20_000);
        _placeBobLadder(LADDER);
        assertEq(lentIds.length, 5, "arrangement: the ladder rests five lent walls");
        factory.setBorrowLimitBps(BORROW_LIMIT_BPS, _pairs());
    }

    function _settleAt(uint256 debt, uint256 warp) internal {
        if (debt != 0) _ladder0(debt);
        _warp(warp);
        pair.stabilize();
        _check("regime state");
    }

    function _grownBookAt(uint16 rate, uint256 debtBps) internal {
        _openBook(rate);
        _ladder0(_views().getSideCap(true) * 6000 / BPS);
        _warp(30 days);
        _settleAt(_views().getSideCap(true) * debtBps / BPS, 0);
    }

    function _gross() internal view returns (uint256 gross_) {
        Ledger memory l = pair.ledger0();
        gross_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _headroom() internal view returns (uint256 headroom_) {
        headroom_ = pair.committedSideCap(true).zeroFloorSub(_gross());
    }

    function _withinCap() internal view returns (bool within_) {
        within_ = _gross() <= pair.committedSideCap(true);
    }

    function _lift() internal view returns (uint256 floored_, uint256 charge_) {
        Ledger memory l = pair.ledger0();
        uint256 bps = _views().getLendBorrowBps();
        floored_ = _headroom().fullMulDiv(BPS, bps);
        uint256 shares = l.totalSupplyShares.zeroFloorSub(l.reserveShares);
        charge_ = uint256(l.lentOrderTotal) + shares.fullMulDivUp(l.supplyIndex, RAY).fullMulDivUp(BPS, bps)
            + type(uint16).max;
    }

    function _lifted() internal view returns (bool lifted_) {
        (uint256 floored, uint256 charge) = _lift();
        lifted_ = floored >= charge;
    }

    function _uncounted() internal view returns (uint256 uncounted_) {
        Ledger memory l = pair.ledger0();
        uint256 lent = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
        uncounted_ = lent.zeroFloorSub(uint256(_views().getLendFactor(true)).fullMulDiv(l.pricingReserve, BPS));
    }

    function _orderValue(uint256 k) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), lentIds[k]);
    }

    function _fillOut(int24 tick, uint128 amountIn) internal returns (uint256 out_, uint256 used_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        (out_, used_) = (out, used);
    }

    function _fillTickAsQuoted(uint256 k, uint128 amountIn) internal returns (uint256 out_, uint256 used_) {
        (bool quoted, uint128 quotedOut, uint128 quotedUsed) = _quoteFill(lentTicks[k], amountIn);
        assertTrue(quoted, "the quote of the lent wall's fill lands");
        uint256 snap = vm.snapshotState();
        (out_, used_) = _fillOut(lentTicks[k], amountIn);
        _check("after the quoted fillTick");
        vm.revertToStateAndDelete(snap);
        assertEq(out_, quotedOut, "fillTick delivers quoteFillTick's amountOut to the wei");
        assertEq(used_, quotedUsed, "fillTick uses quoteFillTick's amountInUsed to the wei");
    }

    function _levers(uint256 k) internal returns (Levers memory l_) {
        uint256 snap = vm.snapshotState();
        (l_.out,) = _fillOut(lentTicks[k], FILL_ALL);
        vm.revertToState(snap);
        factory.setBorrowLimitBps(WIDE_BORROW_LIMIT_BPS, _pairs());
        (l_.widened,) = _fillOut(lentTicks[k], FILL_ALL);
        vm.revertToState(snap);
        token0.mint(address(pair), CASH_GIFT);
        (l_.funded,) = _fillOut(lentTicks[k], FILL_ALL);
        vm.revertToStateAndDelete(snap);
    }

    function _assertCapacityBound(uint256 k) internal returns (Levers memory l_) {
        l_ = _levers(k);
        OrderValue memory v = _orderValue(k);
        assertGt(l_.out, 0, "regime: the lent wall fills");
        assertLt(l_.out, v.value, "regime: the lent wall fills in part");
        assertGt(l_.widened, l_.out, "regime: a wider borrow limit fills the wall further");
        assertGe(l_.funded, l_.out, "regime: a cash gift never fills the wall less");
        assertLt(
            l_.funded - l_.out,
            l_.widened - l_.out,
            "regime: a cash gift fills the wall less further than a wider borrow limit, the capacity binds"
        );
        if (v.value == v.principal) assertEq(l_.funded, l_.out, "regime: a growth-free wall fills no further on cash");
    }

    function _readWalls(Fills memory f) internal returns (uint256 walls_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            walls_ += d.filledInput;
            if (!d.isLent) continue;
            int24 tick = int24(int256(uint256(logs[i].topics[1])) >> 232);
            for (uint256 k; k < lentTicks.length; ++k) {
                if (lentTicks[k] != tick) continue;
                f.lent[k] += d.filledInput;
                f.whole[k] = f.whole[k] || d.remainingFactorAfter == 0;
            }
        }
    }

    function _swapAsQuoted(uint128 amountIn) internal returns (Pass memory p_) {
        (uint128 quotedOut, uint256 quotedWalls,,) = _views().quoteAmountOut(true, amountIn);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        uint256 before = token0.balanceOf(taker);
        p_.f = _newFills();
        vm.recordLogs();
        uint256 left = gasleft();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        p_.gas = left - gasleft();
        vm.stopPrank();
        uint256 walls = _readWalls(p_.f);
        p_.out = token0.balanceOf(taker) - before;
        _check("after the quoted swap");
        assertEq(p_.out, quotedOut, "the swap delivers quoteAmountOut to the wei");
        assertEq(walls, quotedWalls, "the swap's walls deliver the quoted wall leg to the wei");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillRegimeQuoteParityTest is UniPoolPairLentFillRegimeFixture {
    function _assertCapacityBoundWallAsQuoted() internal {
        assertFalse(_lifted(), "regime: the pass's capacity budget is not lifted");
        Levers memory l = _assertCapacityBound(0);
        (uint256 out, uint256 used) = _fillTickAsQuoted(0, FILL_ALL);
        assertEq(out, l.out, "the quoted fillTick is the capacity-bound fill");
        _fillTickAsQuoted(0, uint128(used / 2));
        Pass memory p = _swapAsQuoted(_largestSwap());
        assertEq(p.f.lent[0], l.out, "the swap fills the capacity-bound wall as far as its fillTick");
        assertFalse(p.f.whole[0], "the swap leaves the capacity-bound wall resting in part");
    }

    function test_quotes_capacityBoundGrowthFreeWall_areTheFillTickAndSwapExecuted() public {
        _openBook(10_000);
        _settleAt(_views().getSideCap(true) * 9800 / BPS, 0);
        assertFalse(_isGrown(lentIds[0]), "regime: the wall has not grown");
        _assertCapacityBoundWallAsQuoted();
    }

    function test_quotes_capacityBoundGrownWall_areTheFillTickAndSwapExecuted() public {
        _grownBookAt(9000, 9800);
        assertTrue(_isGrown(lentIds[0]), "regime: the wall has grown");
        _assertCapacityBoundWallAsQuoted();
    }

    function test_quotes_liftedPass_areTheFillTickAndSwapExecuted() public {
        _openBook(5000);
        _settleAt(0, 0);
        assertTrue(_lifted(), "regime: the floored headroom covers the lent value charge, so the pass is lifted");
        (uint256 out, uint256 used) = _fillTickAsQuoted(0, FILL_ALL);
        assertEq(out, WALL, "the lifted pass fills the wall whole");
        _fillTickAsQuoted(0, uint128(used / 2));
        Pass memory p = _swapAsQuoted(_largestSwap());
        for (uint256 k; k < lentIds.length; ++k) {
            assertTrue(p.f.whole[k], "the lifted swap fills every lent wall whole");
        }
    }

    function test_quoteAmountOut_swapOverTwoLentWallsTheLastInPart_isTheSwapExecuted() public {
        _openBook(10_000);
        _settleAt(_views().getSideCap(true) - 3 * WALL / 2, 0);
        assertEq(_headroom(), 3 * WALL / 2, "regime: the side cap leaves one and a half walls of headroom");
        assertFalse(_lifted(), "regime: the pass's capacity budget is not lifted");
        uint256 snap = vm.snapshotState();
        Pass memory p = _swapAsQuoted(_largestSwap());
        vm.revertToState(snap);
        assertTrue(p.f.whole[0], "the swap fills the first lent wall whole");
        assertGt(p.f.lent[1], 0, "the swap reaches the second lent wall");
        assertFalse(p.f.whole[1], "the swap leaves the second lent wall resting in part");
        assertEq(p.f.lent[0] + p.f.lent[1], 3 * WALL / 2, "the two lent walls take the exit room to the wei");
        for (uint256 k = 2; k < lentIds.length; ++k) {
            assertEq(p.f.lent[k], 0, "the swap fills no lent wall past the capacity-bound one");
        }
        factory.setBorrowLimitBps(WIDE_BORROW_LIMIT_BPS, _pairs());
        Pass memory wide = _swapAsQuoted(_largestSwap());
        vm.revertToStateAndDelete(snap);
        assertGt(wide.f.lent[1], p.f.lent[1], "regime: a wider borrow limit fills the second lent wall further");
    }
}
