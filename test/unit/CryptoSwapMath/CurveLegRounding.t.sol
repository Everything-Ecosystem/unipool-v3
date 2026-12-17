// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract CurveLegRoundingHarness {
    function tryGetDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDy(st, i, j, dx);
    }

    function tryGetDyOn(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 reserveD)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDyOn(st, i, j, dx, reserveD);
    }

    function tryDyAtY(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 y)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath._tryDyAtY(st, i, j, dx, y);
    }

    function getDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy)
        external
        pure
        returns (uint256 dx_)
    {
        dx_ = CryptoSwapMath._getDx(st, i, j, dy);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._trySolveReserveD(st);
    }

    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }
}

contract CryptoSwapMathCurveLegRoundingTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;

    CurveLegRoundingHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new CurveLegRoundingHarness();
    }

    function _solved(CryptoSwapMath.CurveState memory st) internal view returns (CryptoSwapMath.CurveState memory) {
        (uint256 d, bool ok) = h.tryGetD(st.ann, st.gamma, _value(st, 0, st.reserve0), _value(st, 1, st.reserve1));
        assertTrue(ok, "the state prices");
        (uint256 fresh, bool solved) = h.trySolveReserveD(st);
        assertTrue(solved);
        assertEq(fresh, d, "the reserves' invariant is the invariant of their value-unit balances");
        st.d = d;
        return st;
    }

    function _sixDecimalCoin0AtAnOffPegScale() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _solved(
            CryptoSwapMath.CurveState({
                ann: ANN,
                gamma: GAMMA,
                priceScale: 2000e18 + 777,
                d: 0,
                precision0: 1e12,
                precision1: 1,
                reserve0: 2_000_000e6,
                reserve1: 900e18
            })
        );
    }

    function _eightDecimalCoin1BelowPar() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _solved(
            CryptoSwapMath.CurveState({
                ann: ANN,
                gamma: GAMMA,
                priceScale: 5e17 + 13,
                d: 0,
                precision0: 1,
                precision1: 1e10,
                reserve0: 1_000_000e18,
                reserve1: 2_100_000e8
            })
        );
    }

    function _wholeUnits() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _solved(
            CryptoSwapMath.CurveState({
                ann: ANN,
                gamma: GAMMA,
                priceScale: WAD,
                d: 0,
                precision0: 1,
                precision1: 1,
                reserve0: 2_000_000e18,
                reserve1: 1_700_000e18
            })
        );
    }

    function _reserve(CryptoSwapMath.CurveState memory st, uint256 coin) internal pure returns (uint256 reserve_) {
        reserve_ = coin == 0 ? st.reserve0 : st.reserve1;
    }

    function _value(CryptoSwapMath.CurveState memory st, uint256 coin, uint256 raw)
        internal
        pure
        returns (uint256 value_)
    {
        value_ = coin == 0 ? raw * st.precision0 : (raw * st.precision1).fullMulDiv(st.priceScale, WAD);
    }

    function _raw(CryptoSwapMath.CurveState memory st, uint256 coin, uint256 value)
        internal
        pure
        returns (uint256 raw_)
    {
        raw_ = coin == 0 ? value / st.precision0 : value.fullMulDiv(WAD, st.priceScale) / st.precision1;
    }

    function _inputs(CryptoSwapMath.CurveState memory st, uint256 coin)
        internal
        pure
        returns (uint256[4] memory inputs_)
    {
        uint256 reserve = _reserve(st, coin);
        inputs_ = [reserve / 2_000_003, reserve / 97_001, reserve / 131, reserve / 13];
    }

    function _solvedOutput(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dx)
        internal
        view
        returns (uint256 solved_, uint256 moved_)
    {
        bool okY;
        (solved_, okY) = h.tryGetY(st.ann, st.gamma, _value(st, i, _reserve(st, i) + dx), st.d);
        assertTrue(okY);
        uint256 held = _value(st, 1 - i, _reserve(st, 1 - i));
        assertGt(held, solved_ + 1, "the leg moves the output balance");
        moved_ = held - solved_;
    }

    function _assertPaid(uint256 dy, bool ok, uint256 expected, string memory what) internal pure {
        assertTrue(ok, what);
        assertEq(dy, expected, what);
    }

    function _assertPaysTheSolvedDeltaMinusOneWeiFloored(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dx)
        internal
        view
    {
        (uint256 solved, uint256 moved) = _solvedOutput(st, i, dx);
        uint256 expected = _raw(st, 1 - i, moved - 1);
        (uint256 dy, bool ok) = h.tryGetDy(st, i, 1 - i, dx);
        _assertPaid(dy, ok, expected, "the solved delta, one value wei less, floored to the raw unit");
        assertLt(_value(st, 1 - i, dy), moved, "the taker is paid strictly less than the curve moved");
        (dy, ok) = h.tryGetDyOn(st, i, 1 - i, dx, st.d);
        _assertPaid(dy, ok, expected, "the same leg on a supplied invariant");
        (dy, ok) = h.tryDyAtY(st, i, 1 - i, dx, solved);
        _assertPaid(dy, ok, expected, "the same leg on a supplied balance");
    }

    function _assertEveryLegPaysTheFlooredDelta(CryptoSwapMath.CurveState memory st) internal view {
        for (uint256 i; i < 2; ++i) {
            uint256[4] memory inputs = _inputs(st, i);
            for (uint256 k; k < inputs.length; ++k) {
                _assertPaysTheSolvedDeltaMinusOneWeiFloored(st, i, inputs[k]);
            }
        }
    }

    function test_tryGetDy_paysTheSolvedDeltaMinusOneWeiFlooredOnASixDecimalCoin0AtAnOffPegScale() public view {
        _assertEveryLegPaysTheFlooredDelta(_sixDecimalCoin0AtAnOffPegScale());
    }

    function test_tryGetDy_paysTheSolvedDeltaMinusOneWeiFlooredOnAnEightDecimalCoin1BelowPar() public view {
        _assertEveryLegPaysTheFlooredDelta(_eightDecimalCoin1BelowPar());
    }

    function test_tryGetDy_onWholeUnitsPaysExactlyOneWeiLessThanTheCurveMoved() public view {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        for (uint256 i; i < 2; ++i) {
            uint256[4] memory inputs = _inputs(st, i);
            for (uint256 k; k < inputs.length; ++k) {
                (uint256 solved, bool okY) = h.tryGetY(st.ann, st.gamma, _reserve(st, i) + inputs[k], st.d);
                assertTrue(okY);
                (uint256 dy, bool ok) = h.tryGetDy(st, i, 1 - i, inputs[k]);
                assertTrue(ok);
                assertEq(dy + 1, _reserve(st, 1 - i) - solved, "one wei stays with the pool");
            }
        }
    }

    function test_tryDyAtY_aBalanceAtTheReservePaysNothing_andOneAboveItIsRefused() public view {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        for (uint256 i; i < 2; ++i) {
            uint256 held = _reserve(st, 1 - i);
            (uint256 dy, bool ok) = h.tryDyAtY(st, i, 1 - i, 1e18, held);
            assertTrue(ok, "a solve on the reserve is consistent");
            assertEq(dy, 0, "and pays nothing");
            (dy, ok) = h.tryDyAtY(st, i, 1 - i, 1e18, held - 1);
            assertTrue(ok);
            assertEq(dy, 0, "a one-wei move stays with the pool");
            (dy, ok) = h.tryDyAtY(st, i, 1 - i, 1e18, held - 2);
            assertTrue(ok);
            assertEq(dy, 1, "the second wei is the first one paid");
            (dy, ok) = h.tryDyAtY(st, i, 1 - i, 1e18, held + 1);
            assertFalse(ok, "a balance above the reserve is an inconsistent solve");
            assertEq(dy, 0);
        }
    }

    function _assertIsTheFloorOfTheSolvedInput(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dy)
        internal
        view
    {
        uint256 j = 1 - i;
        (uint256 solved, bool okY) = h.tryGetY(st.ann, st.gamma, _value(st, j, _reserve(st, j) - dy), st.d);
        assertTrue(okY);
        uint256 held = _value(st, i, _reserve(st, i));
        assertGt(solved, held, "the leg needs an input");
        uint256 dx = h.getDx(st, i, j, dy);
        assertEq(dx, _raw(st, i, solved - held), "the solved input, floored to the raw unit");
        assertLe(_value(st, i, dx), solved - held, "never above the curve's input");
        assertGe(_value(st, i, dx + 1), solved - held, "and short of it by less than one raw unit");
    }

    function _assertEveryExactOutLegIsFloored(CryptoSwapMath.CurveState memory st) internal view {
        for (uint256 i; i < 2; ++i) {
            uint256[4] memory outputs = _inputs(st, 1 - i);
            for (uint256 k; k < outputs.length; ++k) {
                _assertIsTheFloorOfTheSolvedInput(st, i, outputs[k]);
            }
        }
    }

    function test_getDx_isTheFloorOfTheSolvedInputOnASixDecimalCoin0AtAnOffPegScale() public view {
        _assertEveryExactOutLegIsFloored(_sixDecimalCoin0AtAnOffPegScale());
    }

    function test_getDx_isTheFloorOfTheSolvedInputOnAnEightDecimalCoin1BelowPar() public view {
        _assertEveryExactOutLegIsFloored(_eightDecimalCoin1BelowPar());
    }

    function test_getDx_chargedAsReturnedTheExactInLegNeverPaysMoreThanTheOutput() public view {
        CryptoSwapMath.CurveState memory st = _sixDecimalCoin0AtAnOffPegScale();
        uint256[4] memory outputs = _inputs(st, 0);
        for (uint256 k; k < outputs.length; ++k) {
            uint256 dx = h.getDx(st, 1, 0, outputs[k]);
            (uint256 dy, bool ok) = h.tryGetDy(st, 1, 0, dx);
            assertTrue(ok);
            assertLe(dy, outputs[k], "the floored input never buys more than the output");
            assertGe(dy + outputs[k] / 1e9 + 2, outputs[k], "and misses it by dust at most");
        }
    }
}
