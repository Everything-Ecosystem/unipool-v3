// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    FillTickParams,
    FrontReason,
    LoanInfo,
    OrderFilledData,
    OrderValue,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { LentFillChargesBookedGrowthFixture } from "./UniPoolPairLentFillChargesBookedGrowth.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

abstract contract LentFillParityAttackTest is LentFillChargesBookedGrowthFixture {
    using FixedPointMathLib for uint256;

    uint256 internal flashMode;
    uint128 internal flashBudget;
    uint256 internal flashAsk;
    uint256 internal flashOut;
    bool internal flashOk;

    struct Parity {
        uint256 value;
        uint256 principal;
        uint256 hand;
        uint256 fill;
        uint256 unlend;
        uint256 lbb;
        uint128 budget;
        bool curveBound;
    }

    function _lbbAt(uint256 seed) internal pure returns (uint16 lbb_) {
        uint16[8] memory set = [uint16(1), 7, 100, 2500, 5000, 9000, 9999, 10_000];
        lbb_ = set[seed % set.length];
    }

    function _setLbb(uint16 lbb) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setLendBorrowBps(lbb, pairs);
    }

    function _repayHalf() internal {
        for (uint256 j = loans.length; j > loans.length / 2; j--) {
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
    }

    function _donate0(uint256 amount) internal {
        token0.mint(address(this), amount);
        token0.transfer(address(pair), amount);
    }

    function _pushPriceUp(uint256 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: uint128(amountIn), amountOut: 0, isToken0Out: false, to: taker, callBackData: "" })
        ) { }
            catch { }
        vm.stopPrank();
        try pair.liquidate() { } catch { }
    }

    function _regime(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 amountSeed
    ) internal {
        _open(curveSeed);
        _setLbb(_lbbAt(lbbSeed));
        _twins();
        _borrow(_headroom() * 95 / 100);
        _growTo(bound(growthBps, 10_050, 15_000));
        mode = mode % 5;
        if (mode == 1) _repayEveryLoan();
        if (mode == 2) _repayHalf();
        if (mode == 3) _donate0(bound(amountSeed, 1e12, 200e18));
        pair.stabilize();
        uint256 lbb = _views().getLendBorrowBps();
        uint256 shed = uint256(_value(bobId).principal) * lbb * bound(edgeBps, 3000, 13_000) / (BPS * BPS);
        _borrow(_headroom().zeroFloorSub(shed));
        if (mode == 4) _pushPriceUp(bound(amountSeed, 1e18, 400e18));
        try pair.stabilize() { }
        catch {
            vm.assume(false);
        }
        _check("regime");
        vm.assume(_value(bobId).value > _value(bobId).principal);
    }

    function _parity() internal returns (Parity memory r_) {
        OrderValue memory v = _value(bobId);
        r_.value = v.value;
        r_.principal = v.principal;
        r_.lbb = _views().getLendBorrowBps();
        r_.hand = _handMax(bobId, bob);
        r_.unlend = _views().getMaxUnlendAssets(theLender, true);
        r_.budget = FILL_ALL;
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 out, bytes4 err) = _fillTickOutcome(bobTick, FILL_ALL);
        if (!ok && err == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector) {
            r_.curveBound = true;
            r_.budget = _largestBudgetTheCurveAdmits(bobTick);
            (ok, out,) = _fillTickOutcome(bobTick, r_.budget);
            assertTrue(ok, "the largest fill the curve admits reverted");
            emit log_named_decimal_uint("largest fill the curve admits", out, 18);
        }
        r_.fill = out;
        if (r_.fill != 0) _check("after the fill");
        vm.revertToStateAndDelete(snap);
        emit log_named_uint("lendBorrowBps", r_.lbb);
        emit log_named_decimal_uint("order value", r_.value, 18);
        emit log_named_decimal_uint("order principal", r_.principal, 18);
        emit log_named_decimal_uint("fillTick pays", r_.fill, 18);
        emit log_named_decimal_uint("hand cancel pays", r_.hand, 18);
        emit log_named_decimal_uint("twin unlend pays", r_.unlend, 18);
    }

    function _fillTickOutcome(int24 tick, uint128 budget) internal returns (bool ok_, uint256 out_, bytes4 err_) {
        token1.mint(taker, budget);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: budget, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128
        ) {
            (ok_, out_) = (true, out);
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _largestBudgetTheCurveAdmits(int24 tick) internal returns (uint128 budget_) {
        uint256 lo;
        uint256 hi = FILL_ALL;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,,) = _fillTickOutcome(tick, uint128(mid));
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        budget_ = uint128(lo);
    }

    function _dust(Parity memory r) internal pure returns (uint256 dust_) {
        uint256 rate = r.lbb == 0 ? 1 : BPS / r.lbb + 1;
        dust_ = (TOLERANCE + rate) * _growthRatio(r.value, r.principal);
    }

    function _assertTwoSided(Parity memory r) internal pure {
        uint256 dust = _dust(r);
        assertLe(r.fill, r.hand + TOLERANCE, "the fill paid more than the hand cancel");
        if (!r.curveBound) assertLe(r.hand, r.fill + dust, "the fill paid less than the hand cancel");
        assertLe(r.unlend, r.hand + dust, "the twin unlend may take more than the hand cancel");
        assertLe(r.hand, r.unlend + dust, "the twin unlend may take less than the hand cancel");
    }

    function _assertSameAfter(Parity memory r) internal {
        if (r.fill == 0) return;
        uint256 snap = vm.snapshotState();
        _fillTickTry(bobTick, r.budget);
        SideState memory afterFill = _state();
        uint256 restAfterFill = _value(bobId).value;
        uint256 twinAfterFill = _views().getMaxUnlendAssets(theLender, true);
        uint256 handAfterFill = _handMax(bobId, bob);
        vm.revertToState(snap);
        uint256 ask = r.fill >= r.value ? 0 : r.fill;
        assertTrue(_cancel(bobId, bob, ask, true), "the hand cancel of what the fill paid reverted");
        _check("after the hand cancel of what the fill paid");
        uint256 dust = _dust(r);
        _assertSameState(afterFill, _state(), dust, "fill vs hand cancel of the same amount");
        assertApproxEqAbs(restAfterFill, _value(bobId).value, dust, "the rest after the fill != after the hand cancel");
        assertApproxEqAbs(
            twinAfterFill,
            _views().getMaxUnlendAssets(theLender, true),
            dust,
            "the twin unlend after the fill != after the hand cancel"
        );
        assertApproxEqAbs(
            handAfterFill, _handMax(bobId, bob), dust, "the rest's hand cancel after the fill != after the hand cancel"
        );
        vm.revertToStateAndDelete(snap);
    }

    function _fuzzParity(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 amountSeed
    ) internal {
        _regime(curveSeed, lbbSeed, growthBps, edgeBps, mode, amountSeed);
        Parity memory r = _parity();
        _assertTwoSided(r);
        _assertSameAfter(r);
        _assertFillTickQuoted(bobTick);
    }

    function _fuzzPartsThenHand(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 cutSeed
    ) internal {
        _regime(curveSeed, lbbSeed, growthBps, edgeBps, mode, cutSeed);
        Parity memory r;
        r.value = _value(bobId).value;
        r.principal = _value(bobId).principal;
        r.lbb = _views().getLendBorrowBps();
        r.hand = _handMax(bobId, bob);
        uint256 wholeIn;
        try _views().quoteFillTick(true, bobTick, FILL_ALL) returns (uint128, uint128 used) {
            wholeIn = used;
        } catch { }
        vm.assume(wholeIn > 3);
        uint256 paid;
        uint256 parts = cutSeed % 4 + 1;
        for (uint256 i; i < parts; ++i) {
            uint256 part = bound(uint256(keccak256(abi.encode(cutSeed, i))), 1, wholeIn);
            paid += _fillTickTry(bobTick, uint128(part));
            _check("after a part fill");
        }
        uint256 rest = _handMax(bobId, bob);
        emit log_named_decimal_uint("one hand cancel", r.hand, 18);
        emit log_named_decimal_uint("part fills", paid, 18);
        emit log_named_decimal_uint("hand cancel of the rest", rest, 18);
        uint256 dust = _dust(r) * (parts + 1);
        assertLe(paid + rest, r.hand + dust, "part fills + the rest's hand cancel took more than one hand cancel");
        _assertTheRestLeavesWholeOnceRepaid(paid, r, dust);
    }

    function _assertTheRestLeavesWholeOnceRepaid(uint256 paid, Parity memory r, uint256 dust) internal {
        _repayEveryLoan();
        pair.stabilize();
        _check("after every loan is repaid");
        uint256 rest = _value(bobId).value;
        if (rest != 0) {
            assertTrue(_cancel(bobId, bob, 0, true), "the rest's whole hand cancel once every loan is repaid");
            _check("after the rest's whole hand cancel");
        }
        emit log_named_decimal_uint("rest paid whole once every loan is repaid", rest, 18);
        assertApproxEqAbs(paid + rest, r.value, dust, "the order did not leave whole once every loan was repaid");
    }

    function _fuzzHandPartThenFill(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 askSeed
    ) internal {
        _regime(curveSeed, lbbSeed, growthBps, edgeBps, mode, askSeed);
        Parity memory r;
        r.value = _value(bobId).value;
        r.principal = _value(bobId).principal;
        r.lbb = _views().getLendBorrowBps();
        r.hand = _handMax(bobId, bob);
        vm.assume(r.hand > 1e15);
        uint256 ask = bound(askSeed, r.hand / 100 + 1, r.hand - r.hand / 100);
        assertTrue(_cancel(bobId, bob, ask, true), "a hand cancel under the hand max reverted");
        _check("after the part hand cancel");
        uint256 fill = _fillTickTry(bobTick, FILL_ALL);
        if (fill != 0) _check("after the fill of the rest");
        emit log_named_decimal_uint("one hand cancel", r.hand, 18);
        emit log_named_decimal_uint("part hand cancel", ask, 18);
        emit log_named_decimal_uint("fill of the rest", fill, 18);
        uint256 dust = _dust(r) * 2;
        assertLe(ask + fill, r.hand + dust, "a part hand cancel + the fill took more than one hand cancel");
        _assertTheRestLeavesWholeOnceRepaid(ask + fill, r, dust);
    }

    function _armWallsAt(uint256 curveSeed, uint16 lbb, uint256 warp, uint256 donation, uint256 debtBps) internal {
        _open(curveSeed);
        _setLbb(lbb);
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
        if (donation != 0) _donate0(donation);
        pair.stabilize();
        _check("armed walls");
    }

    function _swapAs(uint128 amountIn, uint256 hint) internal returns (bytes memory outcome_) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        SwapParams memory params =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" });
        if (hint == type(uint256).max) {
            try pair.swap(params) {
                outcome_ = abi.encode(token0.balanceOf(taker) - before);
            } catch (bytes memory reason) {
                outcome_ = reason;
            }
        } else {
            try pair.swapWithHint(params, uint16(hint)) returns (uint128 out) {
                outcome_ = abi.encode(token0.balanceOf(taker) - before);
                assertEq(uint256(out), token0.balanceOf(taker) - before, "swapWithHint's return != its transfer");
            } catch (bytes memory reason) {
                outcome_ = reason;
            }
        }
        vm.stopPrank();
    }

    function _fuzzHintedSwap(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed,
        uint256 hintSeed
    ) internal {
        _armWallsAt(
            curveSeed,
            _lbbAt(lbbSeed),
            bound(warp, 1 days, 365 days),
            bound(donation, 0, 4000e18),
            bound(debtBps, 5000, 9800)
        );
        uint128 amountIn = uint128(bound(amountSeed, 1e15, _largestQuotedSwap() + 1e15));
        uint16 plan;
        try _views().quoteSwapPlan(true, amountIn) returns (uint16 k) {
            plan = k;
        } catch { }
        uint256 snap = vm.snapshotState();
        bytes memory plain = _swapAs(amountIn, type(uint256).max);
        SideState memory a = _state();
        vm.revertToState(snap);
        bytes memory hinted = _swapAs(amountIn, plan);
        SideState memory b = _state();
        vm.revertToState(snap);
        uint256 wrong = hintSeed % 3 == 0 ? 0 : hintSeed % 3 == 1 ? uint256(plan) + 1 + hintSeed % 7 : hintSeed % 65_536;
        bytes memory garbage = _swapAs(amountIn, wrong);
        SideState memory c = _state();
        vm.revertToStateAndDelete(snap);
        assertEq(hinted, plain, "a swap with the quoted plan != the plain swap");
        assertEq(garbage, plain, "a swap with a wrong hint != the plain swap");
        if (plain.length == 32) {
            _assertSameState(a, b, 0, "hinted vs plain swap");
            _assertSameState(a, c, 0, "wrong hint vs plain swap");
        }
    }

    function _fuzzSwapWallsAt(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed
    ) internal {
        _armWallsAt(
            curveSeed,
            _lbbAt(lbbSeed),
            bound(warp, 1 days, 365 days),
            bound(donation, 0, 4000e18),
            bound(debtBps, 5000, 9800)
        );
        uint128 largest = _largestQuotedSwap();
        vm.assume(largest > 1e15);
        _assertSwapPaysEachWallItsHandCancel(uint128(bound(amountSeed, 1e15, largest)));
        _assertQuotesMatch(amountSeed);
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        if (flashMode == 1) {
            flashOut = _fillTickTry(bobTick, flashBudget);
            flashOk = flashOut != 0;
        } else if (flashMode == 2) {
            flashOk = _cancel(bobId, bob, flashAsk, true);
        }
        MockERC20(token).approve(address(pair), amount + fee);
    }

    function _fuzzUnderAFlash(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 flashSeed
    ) internal {
        _regime(curveSeed, lbbSeed, growthBps, edgeBps, mode, flashSeed);
        Parity memory r = _parity();
        uint256 balance = token0.balanceOf(address(pair));
        vm.assume(balance > r.value + 1e18);
        uint256 flash = bound(flashSeed, 1, balance - r.value - 1e18);
        uint256 snap = vm.snapshotState();
        flashMode = 1;
        flashBudget = r.budget;
        pair.flashLoan(address(token0), flash, "");
        assertEq(flashOut, r.fill, "a fill under a flash != the same fill without it");
        vm.revertToState(snap);
        if (r.hand != 0) {
            flashMode = 2;
            flashAsk = r.hand == r.value ? 0 : r.hand;
            pair.flashLoan(address(token0), flash, "");
            assertTrue(flashOk, "the hand cancel under a flash reverted where it passes without it");
            vm.revertToState(snap);
        }
        flashMode = 0;
    }

    function _fuzzPartFillsVsPartHands(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 cutSeed
    ) internal {
        _regime(curveSeed, lbbSeed, growthBps, edgeBps, mode, cutSeed);
        Parity memory r;
        r.value = _value(bobId).value;
        r.principal = _value(bobId).principal;
        r.lbb = _views().getLendBorrowBps();
        uint256 wholeIn;
        try _views().quoteFillTick(true, bobTick, FILL_ALL) returns (uint128, uint128 used) {
            wholeIn = used;
        } catch { }
        vm.assume(wholeIn > 3);
        uint256 parts = cutSeed % 4 + 1;
        uint256[] memory paid = new uint256[](parts);
        uint256 root = vm.snapshotState();
        for (uint256 i; i < parts; ++i) {
            paid[i] = _fillTickTry(
                bobTick, uint128(bound(uint256(keccak256(abi.encode(cutSeed, i))), wholeIn / 20 + 1, wholeIn))
            );
            _check("after a part fill");
        }
        uint256 restAfterFills = _handMax(bobId, bob);
        SideState memory afterFills = _state();
        vm.revertToStateAndDelete(root);
        uint256 dust = _dust(r) * (parts + 1);
        for (uint256 i; i < parts; ++i) {
            if (paid[i] <= dust) continue;
            uint256 resting = _value(bobId).value;
            uint256 hmax = _handMax(bobId, bob);
            assertLe(paid[i], hmax + TOLERANCE, "a part fill paid more than the hand cancel could at that step");
            uint256 ask = FixedPointMathLib.min(paid[i], hmax);
            bytes memory reason = _cancelReason(bobId, bob, ask >= resting ? 0 : ask);
            if (reason.length == 4 && bytes4(reason) == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector) {
                vm.assume(false);
            }
            assertEq(
                reason.length,
                0,
                string.concat("a hand cancel of what a part fill paid reverted: ", vm.toString(reason))
            );
            _check("after a part hand cancel");
        }
        uint256 restAfterHands = _handMax(bobId, bob);
        emit log_named_decimal_uint("rest's hand cancel after the part fills", restAfterFills, 18);
        emit log_named_decimal_uint("rest's hand cancel after the same part hand cancels", restAfterHands, 18);
        assertApproxEqAbs(
            restAfterFills, restAfterHands, dust, "part fills and the same part hand cancels leave rests apart"
        );
        _assertSameState(afterFills, _state(), dust, "part fills vs the same part hand cancels");
    }

    function _cancelReason(uint256 id, address who, uint256 ask) internal returns (bytes memory reason_) {
        vm.prank(who);
        try pair.cancelOrder(id, ask, true, who, OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        } catch (bytes memory reason) {
            reason_ = reason.length == 0 ? bytes("empty") : reason;
        }
    }

    function _fuzzGrowthFreeAtTheHandEdge(uint256 curveSeed, uint256 lbbSeed, uint256 sizeSeed) internal {
        _open(curveSeed);
        _setLbb(_lbbAt(lbbSeed));
        bobTick = _spotTick() - 2;
        uint256 size = _roomFor(bound(sizeSeed, 1e18, TWIN), bobTick);
        vm.assume(size != 0);
        bobId = _place(bob, true, uint128(size), bobTick, true);
        _lendAs(theLender, uint128(size));
        _lendAs(lender, 50e18);
        _borrow(_headroom() / 2);
        pair.stabilize();
        _settleTheEdge();
        _check("at the hand edge");
        Parity memory r = _parity();
        assertEq(r.value, r.principal, "regime: a growth-free order");
        assertEq(r.hand, r.value, "regime: the hand cancel takes the whole order at the edge");
        _assertTwoSided(r);
        _assertSameAfter(r);
    }

    function _grossDebt() internal view returns (uint256 gross_) {
        int256 front = _views().getFrontedYield(true);
        gross_ = _views().getTotalBorrowed0() + (front > 0 ? uint256(front) : 0);
    }

    function _fillTakesWhole(int24 tick, uint256 id) internal returns (bool whole_) {
        _fillTickTry(tick, FILL_ALL);
        whole_ = _value(id).value == 0;
    }

    function _fuzzWholeConsumeAtTheEdge(uint256 curveSeed, uint256 lbbSeed, uint256 cutSeed, uint256 warp) internal {
        _open(curveSeed);
        _setLbb(_lbbAt(lbbSeed));
        int24 tick = _spotTick() - 2;
        uint256 size = _roomFor(50e18, tick);
        vm.assume(size != 0);
        uint256 wall = _place(maker, true, uint128(size), tick, true);
        _lendAs(lender, 50e18);
        uint256 wholeIn;
        try _views().quoteFillTick(true, tick, FILL_ALL) returns (uint128, uint128 used) {
            wholeIn = used;
        } catch { }
        vm.assume(wholeIn > 2);
        _fillTickTry(tick, uint128(bound(cutSeed, 1, wholeIn - 1)));
        _check("after the cut");
        vm.assume(_value(wall).value != 0);
        _borrow(_headroom() / 2);
        vm.warp(vm.getBlockTimestamp() + bound(warp, 0, 30 days));
        pair.stabilize();
        uint256 lo;
        uint256 hi = _headroom();
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 probe = vm.snapshotState();
            bool fits = _borrow(mid) == mid && _fillTakesWhole(tick, wall);
            vm.revertToStateAndDelete(probe);
            if (fits) lo = mid;
            else hi = mid;
        }
        vm.assume(_borrow(lo) == lo);
        pair.stabilize();
        uint256 value = _value(wall).value;
        bool handWhole = _cancelPasses(wall, maker, 0);
        uint256 snap = vm.snapshotState();
        uint256 fill = _fillTickTry(tick, FILL_ALL);
        vm.assume(fill != 0);
        _check("after the whole consume at the edge");
        emit log_named_decimal_uint("fill at the edge", fill, 18);
        emit log_named_uint("hand cancel takes the whole order at the edge", handWhole ? 1 : 0);
        assertLe(_grossDebt(), _views().getSideCap(true), "a whole consume at the edge took the side past its cap");
        SideState memory afterFill = _state();
        uint256 unlendAfterFill = _views().getMaxUnlendAssets(lender, true);
        vm.revertToStateAndDelete(snap);
        assertFalse(
            _value(wall).value != 0 && fill >= value && !handWhole, "the fill took whole what no hand cancel can"
        );
        if (!handWhole) return;
        assertTrue(_cancel(wall, maker, 0, true), "the whole hand cancel at the edge");
        _assertSameState(afterFill, _state(), TOLERANCE, "whole fill vs whole hand cancel at the edge");
        uint256 dust = (TOLERANCE + BPS / _views().getLendBorrowBps() + 1) * 2;
        assertApproxEqAbs(
            unlendAfterFill,
            _views().getMaxUnlendAssets(lender, true),
            dust,
            "the unlend after the fill != after the cancel"
        );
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
            assertTrue(_cancel(wallIds[i], maker, ask, true), "the hand cancel of what the swap took reverted");
            _check("after a hand cancel of what the swap took");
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
contract UniPoolPairLentFillParityAttackCurveModelTest is LentFillParityAttackTest {
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_parity_fillHandUnlend_overRegimes(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 amountSeed
    ) public {
        _fuzzParity(curveSeed, lbbSeed, growthBps, edgeBps, mode, amountSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_parity_partFillsThenHandCancel(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 cutSeed
    ) public {
        _fuzzPartsThenHand(curveSeed, lbbSeed, growthBps, edgeBps, mode, cutSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_parity_handPartThenFill(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 askSeed
    ) public {
        _fuzzHandPartThenFill(curveSeed, lbbSeed, growthBps, edgeBps, mode, askSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_parity_hintedSwap(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed,
        uint256 hintSeed
    ) public {
        _fuzzHintedSwap(curveSeed, lbbSeed, warp, donation, debtBps, amountSeed, hintSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_parity_swapWallsAtEveryLendBorrowBps(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 warp,
        uint256 donation,
        uint256 debtBps,
        uint256 amountSeed
    ) public {
        _fuzzSwapWallsAt(curveSeed, lbbSeed, warp, donation, debtBps, amountSeed);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_parity_underAFlash(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 flashSeed
    ) public {
        _fuzzUnderAFlash(curveSeed, lbbSeed, growthBps, edgeBps, mode, flashSeed);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_parity_partFillsLeaveWhatTheSamePartHandCancelsLeave(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 growthBps,
        uint256 edgeBps,
        uint256 mode,
        uint256 cutSeed
    ) public {
        _fuzzPartFillsVsPartHands(curveSeed, lbbSeed, growthBps, edgeBps, mode, cutSeed);
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_parity_growthFreeOrderAtTheHandEdge_fillsWhatTheHandCancelPays(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 sizeSeed
    ) public {
        _fuzzGrowthFreeAtTheHandEdge(curveSeed, lbbSeed, sizeSeed);
    }

    function test_parity_growthFreeOrderAtTheHandEdgeAtOneBps_fillsWhatTheHandCancelPays() public {
        _fuzzGrowthFreeAtTheHandEdge(
            611_989_002_808_399_541_131_118_418_950_665_160_780_149_258_310_574_640_750,
            84_977_719_344_567_440,
            2_494_202_200_923_488_431_226_809
        );
    }

    function test_parity_twoHandCancelsAtOnePercentLendBorrowBps_holdTheRestBackUntilTheLoansRepay() public {
        _regime(
            10_050,
            58,
            177_788_301_377_827_645_300_272_133_609_216_136_337_796_969_953_013_922_920_808_135_077_486_982_423,
            76_622_930_700_828_534_759_670_339_681_231_833_951_861_403_718_352_100_657_482_250_422_239_063_259_394,
            842_498_333_348_553_273_823_875_220_112_360_865_515_373_705_451_954_903_040_152_062_573,
            57_815_022_151_131_386_756_303_781_837_042_588_784_036_928_807_743_174_288_772_611_950_468_761_938_010
        );
        uint256 one = _handMax(bobId, bob);
        uint256 first = 2_797_663_456_357_292_975;
        assertTrue(_cancel(bobId, bob, first, true), "the first part hand cancel");
        _check("after the first part hand cancel");
        uint256 rest = _handMax(bobId, bob);
        emit log_named_decimal_uint("one hand cancel", one, 18);
        emit log_named_decimal_uint("first part hand cancel", first, 18);
        emit log_named_decimal_uint("hand cancel of the rest", rest, 18);
        assertLe(first + rest, one, "two hand cancels pay more than one hand cancel");
        Parity memory r;
        r.value = first + _value(bobId).value;
        _assertTheRestLeavesWholeOnceRepaid(first, r, TOLERANCE);
    }

    function test_parity_twoPartFillsAtOnePercentLendBorrowBps_holdTheRestBackUntilTheLoansRepay() public {
        _fuzzPartsThenHand(
            10_050,
            58,
            177_788_301_377_827_645_300_272_133_609_216_136_337_796_969_953_013_922_920_808_135_077_486_982_423,
            76_622_930_700_828_534_759_670_339_681_231_833_951_861_403_718_352_100_657_482_250_422_239_063_259_394,
            842_498_333_348_553_273_823_875_220_112_360_865_515_373_705_451_954_903_040_152_062_573,
            57_815_022_151_131_386_756_303_781_837_042_588_784_036_928_807_743_174_288_772_611_950_468_761_938_010
        );
    }

    function test_parity_twoPartFillsAtHalfLendBorrowBps_holdTheRestBackUntilTheLoansRepay() public {
        _fuzzPartsThenHand(
            633_825_300_117_354_288_639_855_183_900,
            16_621_011_477_444_348_760_168_005_797_504_753_361_275_346_435_815_543_094_033_043_116,
            20_977_998_771_888_935_454_504_360_036_140_399_722_826_116_381_708_004_196_327_773_334_731_580_293_948,
            112_354_436_834_440_744_160_015_057_851_979_422_471_670_167_363_968_636_960_416_647_795_008_590_198_071,
            883_423_532_389_192_164_791_648_750_371_459_257_913_741_948_437_809_479_060_803_100_646_313_018,
            7143
        );
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_parity_wholeConsumeAtTheEdge_keepsEveryLentExitOpen(
        uint256 curveSeed,
        uint256 lbbSeed,
        uint256 cutSeed,
        uint256 warp
    ) public {
        _fuzzWholeConsumeAtTheEdge(curveSeed, lbbSeed, cutSeed, warp);
    }
}
