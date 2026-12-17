// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { UniPoolPairSweepNearBracketFixture } from "./UniPoolPairSweepNearBracketFixture.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSweepNearBracketTest is UniPoolPairSweepNearBracketFixture {
    uint16 internal constant BORROW_LIMIT_BPS = 9999;

    function _borrowUntilTheCurveRefuses(bool isToken0Out, uint128 amountIn) internal returns (bool refused_) {
        MockERC20Flex collateral = isToken0Out ? token1 : token0;
        collateral.mint(borrower, _reserveIn(isToken0Out) * 1000);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        uint128 slice = uint128(_reserveIn(!isToken0Out) / 8);
        for (uint256 i; i < 64; ++i) {
            if (
                _curveOnlyRefusal(isToken0Out, amountIn)
                    == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
            ) {
                return true;
            }
            if (slice == 0) return false;
            BorrowParams memory bp = _borrowParams(isToken0Out, slice, _ticksFor(0.4e18) + int24(int256(i)));
            vm.startPrank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            } catch {
                slice /= 2;
            }
            vm.stopPrank();
        }
    }

    function _borrowedOutCase(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        _openShape(s);
        factory.setBorrowLimitBps(BORROW_LIMIT_BPS, _pairList());
        if (!_anchoredPastNearEnd(isToken0Out)) return false;
        (bool ok, Book memory b) = _book(isToken0Out);
        if (!ok) return false;
        string memory what = _what(s, isToken0Out, true);
        _placeNear(isToken0Out, b, b.innerSize);
        uint128 amountIn = uint128(_nearCost(isToken0Out, b.near, b.innerSize) * 3 / 5);
        if (!_borrowUntilTheCurveRefuses(isToken0Out, amountIn)) return false;
        (, uint256 wallOut,, uint256 residualOut) = _p().quoteAmountOut(isToken0Out, amountIn);
        assertGt(wallOut, 0, string.concat(what, ": the near wall settles the swap"));
        assertEq(residualOut, 0, string.concat(what, ": the curve pays nothing"));
        (bool landed,) = _assertWallSwap(isToken0Out, amountIn, 0, what);
        assertTrue(landed, string.concat(what, ": the swap lands although the curve alone is refused"));
        ran_ = true;
    }

    function _pastFarEnd(bool isToken0Out, int24 tick) internal view returns (bool past_) {
        (uint256 pLo, uint256 pHi, uint256 scale) = _bracketEnds();
        uint256 target = Sweep._targetPwad(TickMath._calcPriceAtTick(tick, grid), scale);
        past_ = isToken0Out ? target < pLo : target > pHi;
    }

    function _farTick(bool isToken0Out, int24 from) internal view returns (int24 tick_) {
        uint256 step = 1;
        tick_ = from;
        while (!_pastFarEnd(isToken0Out, tick_)) {
            tick_ = _step(isToken0Out, from, step);
            step <<= 1;
        }
    }

    function _farCase(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        _openShape(s);
        string memory what = string.concat(_what(s, isToken0Out, false), ", far wall");
        Book memory b;
        b.inner = _firstInPath(isToken0Out);
        b.innerSize = uint128(_reserveIn(!isToken0Out) / 400);
        b.innerId = _place(maker, isToken0Out, b.innerSize, b.inner, false);
        (bool ok, uint128 amountIn) = _wallFillAmount(isToken0Out, b.innerSize);
        if (!ok) return false;
        uint256 snap = vm.snapshotState();
        Outcome memory control = _swapBook(isToken0Out, b, amountIn, string.concat(what, ", control"));
        vm.revertToState(snap);
        b.near = _farTick(isToken0Out, b.inner);
        b.nearId = _place(maker2, isToken0Out, _minSize(isToken0Out), b.near, false);
        Outcome memory far = _swapBook(isToken0Out, b, amountIn, what);
        assertEq(far.out, control.out, string.concat(what, ": the swap books exactly what it books without it"));
        assertEq(far.innerOut, control.innerOut, string.concat(what, ": the wall before it fills as without it"));
        assertEq(far.nearOut, 0, string.concat(what, ": the wall past the far end rests"));
        vm.revertToState(snap);
        ran_ = true;
    }

    function _nearAloneCase(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        _openShape(s);
        if (!_settledPastNearEnd(isToken0Out)) return false;
        string memory what = string.concat(_what(s, isToken0Out, false), ", near wall alone");
        Book memory b;
        b.near = _firstInPath(isToken0Out);
        b.nearId = _place(maker2, isToken0Out, _minSize(isToken0Out), b.near, false);
        uint128 amountIn = uint128(_reserveIn(isToken0Out) / 100);
        (bool curveOk, uint256 curveOut) = _curveOnlyOut(isToken0Out, amountIn);
        assertTrue(curveOk, string.concat(what, ": the curve alone takes the swap"));
        Outcome memory o = _swapBook(isToken0Out, b, amountIn, what);
        assertEq(o.out, curveOut, string.concat(what, ": with no wall inside the bracket the curve takes it all"));
        assertEq(o.nearOut, 0, string.concat(what, ": the near wall rests"));
        ran_ = true;
    }

    function test_sweep_wallPastTheBracketNearEnd_isFilledOnTheWay_hidesNoWallBehindIt_onePercentGrid() public {
        _bothDirections(_unanchoredCase, _defaultShape());
    }

    function test_sweep_anchoredBand_wallPastTheBracketNearEnd_fillsFirst_hidesNoWallBehindIt_onePercentGrid() public {
        _bothDirections(_anchoredCase, _defaultShape());
    }

    function test_sweep_wallPastTheBracketFarEnd_endsTheCandidates_theWallBeforeItFillsAsWithoutIt_onePercentGrid()
        public
    {
        _bothDirections(_farCase, _defaultShape());
    }

    function test_sweep_wallPastTheBracketNearEnd_alone_restsWhileTheCurveTakesTheSwap_onePercentGrid() public {
        _bothDirections(_nearAloneCase, _defaultShape());
    }

    function test_swap_anchoredBand_outSideBorrowed_wallsPastTheBracketNearEnd_settleItWithoutTheCurve() public {
        uint256 ran;
        for (uint256 i; i < 3; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 snap = vm.snapshotState();
                Shape memory s = _defaultShape();
                s.curve = [uint256(4), 0, 5][i];
                if (_borrowedOutCase(s, d == 0)) ++ran;
                vm.revertToState(snap);
            }
        }
        emit log_named_uint("cases where the curve alone is refused", ran);
        assertGe(ran, 2, "the borrowed out side refuses the curve alone in both directions");
    }

    function _fuzzNearWall(bool isToken0Out, Book memory b, uint256 seed, string memory what) internal {
        b.near = _step(isToken0Out, b.near, bound(seed >> 8, 0, _nearSpan(isToken0Out, 8) - 1));
        uint128 size = uint128(bound(seed >> 40, b.nearSize, uint256(b.innerSize) * 4));
        _placeNear(isToken0Out, b, size);
        uint256 whole = uint256(b.amountIn) + 2 * _nearCost(isToken0Out, b.near, size);
        bool generous = (seed >> 100) % 2 == 0;
        uint128 amountIn = uint128(generous ? whole : bound(seed >> 128, 1 + _reserveIn(isToken0Out) / 1e6, whole));
        _assertFuzzedSwap(isToken0Out, b, amountIn, generous, uint16(seed >> 200), what);
    }

    function _assertFuzzedSwap(
        bool isToken0Out,
        Book memory b,
        uint128 amountIn,
        bool generous,
        uint16 hint,
        string memory what
    ) internal {
        (bool curveOk, uint256 curveOut) = _curveOnlyOut(isToken0Out, amountIn);
        (bool landed,) = _assertWallSwap(isToken0Out, amountIn, hint, what);
        assertTrue(landed || !generous, string.concat(what, ": a budget for both walls lands"));
        if (!landed) return;
        Run memory r = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        _check(what);
        Outcome memory o = _outcome(b, r.out);
        if (curveOk) {
            assertGe(
                o.out + _crumb(isToken0Out, b.near) + _crumb(isToken0Out, b.inner),
                curveOut,
                string.concat(what, ": the walls never cost the taker more than the curve alone")
            );
        }
        if (generous) {
            assertEq(o.nearLeft, 0, string.concat(what, ": the near wall fills whole"));
            assertEq(o.innerLeft, 0, string.concat(what, ": and so does the wall behind it"));
        }
    }

    /// forge-config: default.fuzz.runs = 200
    function testFuzz_sweep_wallPastTheBracketNearEnd_anyTickSizeAndBudget_anyMatrixPair(
        uint256 shapeSeed,
        uint256 seed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        bool isToken0Out = seed % 2 == 0;
        bool anchored = (seed >> 1) % 2 == 0;
        _openShape(s);
        if (!(anchored ? _anchoredPastNearEnd(isToken0Out) : _settledPastNearEnd(isToken0Out))) return;
        (bool ok, Book memory b) = _book(isToken0Out);
        if (!ok) return;
        _fuzzNearWall(
            isToken0Out, b, seed, string.concat(_what(s, isToken0Out, anchored), ", seed ", vm.toString(seed))
        );
    }
}
