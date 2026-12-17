// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { PreviewBudgetHarness } from "./UniPoolPairViewCascadeAdversarial.t.sol";
import { ViewGateParityBase } from "./UniPoolPairViewGateParity.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for PreviewBudgetHarness;

contract UniPoolPairBorrowGuardToken1GatesTest is ViewGateParityBase {
    function _token1TickTheDoorWillJudge(int16 margin) internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        _onePreamble();
        (uint256 r0, uint256 r1) = _v().getReserves();
        tick_ = _v()
            .calcTickAtPrice((r0 * WAD) / r1, _v().getInterestMultiplier1(), _v().previewYieldAccumulator(false), true)
        + _v().getTickBuffer() + margin;
        vm.revertToState(snap);
    }

    function _token1Params(int24 tick, uint256 amount) internal view returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _token1Verdict(int24 tick, uint256 amount) internal returns (bool ok_, bytes memory err_) {
        uint256 snap = vm.snapshotState();
        token0.mint(borrower, 1_000_000_000e18);
        BorrowParams memory bp = _token1Params(tick, amount);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch (bytes memory err) {
            err_ = err;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _token1Takes(int24 tick, uint256 amount) internal returns (bool ok_) {
        if (amount == 0 || amount > type(uint128).max) return false;
        (ok_,) = _token1Verdict(tick, amount);
    }

    function _token1DoorMax(int24 tick, uint256 hi) internal returns (uint256 max_) {
        if (hi == 0 || _token1Takes(tick, hi)) return hi;
        uint256 lo = 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_token1Takes(tick, mid)) lo = mid + 1;
            else hi = mid;
        }
        max_ = lo - 1;
    }

    function _token1BorrowAt(int24 tick, uint256 amount) internal {
        token0.mint(borrower, 1_000_000_000e18);
        BorrowParams memory bp = _token1Params(tick, amount);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _sellToken0(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _tightenToken1SideHeadroomTo(uint256 target) internal {
        uint16 lo = 1;
        uint16 hi = 10_000;
        while (lo < hi) {
            uint16 mid = uint16((uint256(lo) + hi) / 2);
            _setBorrowLimit(mid);
            if (pair.committedSideCap(false) < target) lo = mid + 1;
            else hi = mid;
        }
        _setBorrowLimit(lo);
    }

    function _lowestToken1TickTheDoorAccepts() internal returns (int24 tick_) {
        tick_ = _token1TickTheDoorWillJudge(1);
        assertTrue(_token1Takes(tick_, LOAN), "setup: the start tick is refused, the walk has no anchor");
        while (_token1Takes(tick_ - 1, LOAN)) {
            tick_ -= 1;
        }
    }

    function _advanceToken1Band() internal {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();
        _setBorrowRatios(200_000, 1000);
        _sellToken0(800_000e18);
        vm.warp(vm.getBlockTimestamp() + _v().getPriceDecay() + 1);
        (, uint256 previewSell) = pair.previewedBand();
        (, uint256 storedSell) = pair.committedBand();
        assertGt(previewSell, storedSell, "setup: the advance does not raise the lower anchor, the probe is vacuous");
    }

    function test_getAvailableBorrow_token1MatchesWhatBorrowAccepts() public {
        _seedUnderwaterToken0Backlog(8);
        _assertCascadeIsPending("token1 borrow-door");
        _check("token1 borrow-door / before the preamble");

        int24 tick = _token1TickTheDoorWillJudge(6);
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, false);
        uint256 quoted = FixedPointMathLib.min(onTick, inRange);
        assertGt(quoted, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        assertEq(quoted, _token1DoorMax(tick, quoted * 4), "getAvailableBorrow != the size a token1 borrow accepts");
        assertTrue(_token1Takes(tick, quoted), "a token1 borrow refused its own quote");
        (bool ok, bytes memory err) = _token1Verdict(tick, quoted + 1);
        assertFalse(ok, "a token1 borrow accepted one wei past the quote");
        assertEq(
            err,
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, false, tick, quoted + 1, quoted
            ),
            "one wei past the quote is not refused by the tick gate at the quote"
        );
        _check("token1 borrow-door / after the probe");
    }

    function test_getAvailableBorrow_token1RangeLegBindsAtItsQuoteUnderAnAdvancedBand() public {
        _advanceToken1Band();

        int24 tick = _lowestToken1TickTheDoorAccepts();
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, false);
        assertLt(inRange, onTick, "setup: the range leg does not bind, so the frontier cannot be observed");
        assertGt(inRange, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        assertEq(inRange, _token1DoorMax(tick, inRange * 4), "getAvailableBorrow != the size a token1 borrow accepts");
        assertTrue(_token1Takes(tick, inRange), "a token1 borrow refused its own quote");
        (bool ok, bytes memory err) = _token1Verdict(tick, inRange + 1);
        assertFalse(ok, "a token1 borrow accepted one wei past the range quote");
        assertEq(
            err,
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, false, tick, inRange + 1, inRange
            ),
            "one wei past the range quote is not refused by the range gate at the quote"
        );
        _check("token1 advanced-band / after the probe");
    }

    function test_getAvailableBorrow_token1IsClampedByTheSideGateTheSameCallApplies() public {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();

        int24 farTick = _token1TickTheDoorWillJudge(30);
        (uint256 farOnTick, uint256 farInRange) = _v().getAvailableBorrow(farTick, false);
        uint256 taken = FixedPointMathLib.min(farOnTick, farInRange) / 2;
        _token1BorrowAt(farTick, taken);
        _tightenToken1SideHeadroomTo(taken + 1e15);

        int24 tick = _token1TickTheDoorWillJudge(45);
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, false);
        uint256 quoted = FixedPointMathLib.min(onTick, inRange);
        assertGt(quoted, 0, "setup: the quote admits nothing, the boundary probe is vacuous");
        (bool ok, bytes memory err) = _token1Verdict(tick, quoted + 1);
        assertFalse(ok, "a token1 borrow accepted one wei past the side-clamped quote");
        assertEq(
            err,
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector),
            "the side gate is not what refuses one past the quote"
        );

        assertEq(quoted, _token1DoorMax(tick, quoted * 4), "getAvailableBorrow != the size a token1 borrow accepts");
        assertTrue(_token1Takes(tick, quoted), "a token1 borrow refused its own quote");
        _check("token1 side-clamp / after the probe");
    }

    function test_borrow_token1TickGateRefusesTheTickUnderTheLowestItAdmits() public {
        _advanceToken1Band();

        int24 lowest = _lowestToken1TickTheDoorAccepts();
        (uint256 lowestOnTick, uint256 lowestInRange) = _v().getAvailableBorrow(lowest, false);
        assertGt(
            FixedPointMathLib.min(lowestOnTick, lowestInRange),
            0,
            "the view quotes nothing on the lowest tick the token1 tick gate admits"
        );
        (bool ok, bytes memory err) = _token1Verdict(lowest - 1, LOAN);
        assertFalse(ok, "the tick under the lowest admitted one opened a token1 loan");
        assertEq(
            err,
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairInvalidTick.selector),
            "the tick under the lowest admitted one is not refused by the tick gate"
        );
        for (int24 i; i < 5; ++i) {
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(lowest - 1 - i, false);
            assertEq(onTick, 0, "the view quotes per-tick capacity where the token1 tick gate reverts");
            assertEq(inRange, 0, "the view quotes range capacity where the token1 tick gate reverts");
        }
        _check("token1 tick-validity / after the probe");
    }
}
