// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_X } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract TryGetDxHarness {
    function tryGetDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 dxMin)
        external
        pure
        returns (uint256 dx_, bool ok_)
    {
        (dx_, ok_) = CryptoSwapMath.tryGetDx(st, i, j, dy, dxMin);
    }

    function tryGetDxGas(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 dxMin)
        external
        view
        returns (uint256 gas_)
    {
        uint256 before = gasleft();
        CryptoSwapMath.tryGetDx(st, i, j, dy, dxMin);
        gas_ = before - gasleft();
    }

    function tryGetDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDy(st, i, j, dx);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._trySolveReserveD(st);
    }
}

contract CryptoSwapMathTryGetDxTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant SOLVE_FLOOR_DIV = 200;
    uint256 internal constant ROOM = 1e9;

    TryGetDxHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new TryGetDxHarness();
    }

    function _state(uint256 priceScale, uint256 precision0, uint256 precision1, uint256 reserve0, uint256 reserve1)
        internal
        pure
        returns (CryptoSwapMath.CurveState memory st_)
    {
        st_ = CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: priceScale,
            d: 0,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _wholeUnits() internal pure returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(WAD, 1, 1, 2_000_000e18, 1_700_000e18);
    }

    function _sixDecimalCoin0AtAnOffPegScale() internal pure returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(2000e18 + 777, 1e12, 1, 2_000_000e6, 900e18);
    }

    function _eightDecimalCoin1BelowPar() internal pure returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(5e17 + 13, 1, 1e10, 1_000_000e18, 2_100_000e8);
    }

    function _reserve(CryptoSwapMath.CurveState memory st, uint256 coin) internal pure returns (uint256 reserve_) {
        reserve_ = coin == 0 ? st.reserve0 : st.reserve1;
    }

    function _outputs(CryptoSwapMath.CurveState memory st, uint256 coin)
        internal
        pure
        returns (uint256[6] memory outputs_)
    {
        uint256 reserve = _reserve(st, coin);
        outputs_ = [uint256(1), reserve / 2_000_003, reserve / 97_001, reserve / 131, reserve / 13, reserve / 3];
    }

    function _assertInvertsTheExactInLeg(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dy)
        internal
        view
        returns (uint256 dx_)
    {
        bool ok;
        (dx_, ok) = h.tryGetDx(st, i, 1 - i, dy, 0);
        assertTrue(ok, "the output is reachable");
        (uint256 reached, bool priced) = h.tryGetDy(st, i, 1 - i, dx_);
        assertTrue(priced);
        assertGe(reached, dy, "the answer reaches the output");
        if (dx_ == 0) return dx_;
        (uint256 short, bool pricedShort) = h.tryGetDy(st, i, 1 - i, dx_ - 1);
        assertTrue(!pricedShort || short < dy, "one raw unit less falls short of it");
    }

    function _assertEveryOutputIsInverted(CryptoSwapMath.CurveState memory st) internal view {
        for (uint256 i; i < 2; ++i) {
            uint256[6] memory outputs = _outputs(st, 1 - i);
            for (uint256 k; k < outputs.length; ++k) {
                _assertInvertsTheExactInLeg(st, i, outputs[k]);
            }
        }
    }

    function test_tryGetDx_returnsTheFirstInputWhoseExactInLegReachesTheOutput() public view {
        _assertEveryOutputIsInverted(_wholeUnits());
    }

    function test_tryGetDx_returnsTheFirstReachingInputOnMixedDecimalsAndOffPegScales() public view {
        _assertEveryOutputIsInverted(_sixDecimalCoin0AtAnOffPegScale());
        _assertEveryOutputIsInverted(_eightDecimalCoin1BelowPar());
    }

    function _assertHonoursTheFloor(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dy, uint256 dxMin)
        internal
        view
        returns (uint256 dx_)
    {
        bool ok;
        (dx_, ok) = h.tryGetDx(st, i, 1 - i, dy, dxMin);
        assertTrue(ok);
        assertGe(dx_, dxMin, "never under the input the caller admits");
        assertLe(dx_, dxMin + dxMin / 1e12 + 1, "and within dust of it once it reaches the output");
        (uint256 reached, bool priced) = h.tryGetDy(st, i, 1 - i, dx_);
        assertTrue(priced && reached >= dy, "the answer reaches the output");
        if (dx_ == dxMin) return dx_;
        (uint256 short, bool pricedShort) = h.tryGetDy(st, i, 1 - i, dx_ - 1);
        assertTrue(!pricedShort || short < dy, "one raw unit less falls short of it");
    }

    function test_tryGetDx_neverAnswersBelowTheInputTheCallerAdmits() public view {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        for (uint256 i; i < 2; ++i) {
            uint256[6] memory outputs = _outputs(st, 1 - i);
            for (uint256 k = 1; k < outputs.length; ++k) {
                uint256 first = _assertInvertsTheExactInLeg(st, i, outputs[k]);
                assertGt(first, 1);
                assertEq(_assertHonoursTheFloor(st, i, outputs[k], first), first, "a floor on the first reaching input");
                assertGe(_assertHonoursTheFloor(st, i, outputs[k], first - 1), first, "a floor one under it");
                _assertHonoursTheFloor(st, i, outputs[k], first + 1000);
                _assertHonoursTheFloor(st, i, outputs[k], 2 * first);
            }
        }
    }

    function test_tryGetDx_outputAtOrAboveTheReserveIsUnreachable() public view {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        for (uint256 i; i < 2; ++i) {
            uint256 reserve = _reserve(st, 1 - i);
            uint256[3] memory outputs = [reserve, reserve + 1, type(uint256).max];
            for (uint256 k; k < outputs.length; ++k) {
                (uint256 dx, bool ok) = h.tryGetDx(st, i, 1 - i, outputs[k], 0);
                assertFalse(ok, "the out side cannot supply it");
                assertEq(dx, 0);
            }
        }
    }

    function test_tryGetDx_outputLeavingLessThanTheSolveFloorIsUnreachable() public view {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        (uint256 d, bool solved) = h.trySolveReserveD(st);
        assertTrue(solved);
        for (uint256 i; i < 2; ++i) {
            uint256 reserve = _reserve(st, 1 - i);
            uint256[3] memory left = [uint256(1), d / 1000, d / SOLVE_FLOOR_DIV - 1];
            for (uint256 k; k < left.length; ++k) {
                (uint256 dx, bool ok) = h.tryGetDx(st, i, 1 - i, reserve - left[k], 0);
                assertFalse(ok, "the reduced balance is under the solve's floor");
                assertEq(dx, 0);
            }
        }
    }

    function test_tryGetDx_outputLeavingExactlyTheSolveFloorIsRefusedAfterTheSearch_andOneLeavingRoomIsQuoted()
        public
        view
    {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        (uint256 d, bool solved) = h.trySolveReserveD(st);
        assertTrue(solved);
        uint256 floor = (d + SOLVE_FLOOR_DIV - 1) / SOLVE_FLOOR_DIV;
        for (uint256 i; i < 2; ++i) {
            uint256 reserve = _reserve(st, 1 - i);
            (uint256 dx, bool ok) = h.tryGetDx(st, i, 1 - i, reserve - floor, 0);
            assertFalse(ok, "reaching it would take the balance one wei under the floor");
            assertEq(dx, 0);
            assertGt(
                h.tryGetDxGas(st, i, 1 - i, reserve - floor, 0),
                5 * h.tryGetDxGas(st, i, 1 - i, reserve, 0),
                "refused by the search past its seed, not by the reserve check"
            );

            _assertInvertsTheExactInLeg(st, i, reserve - floor - ROOM);
        }
    }

    function test_tryGetDx_unpriceableReservesAreRefused() public view {
        uint256[2][5] memory reserves = [
            [uint256(3_000_000e18), 1],
            [uint256(1), 3_000_000e18],
            [uint256(0), 1_000_000e18],
            [uint256(0), 0],
            [MAX_X + 1, MAX_X / 2]
        ];
        for (uint256 k; k < reserves.length; ++k) {
            CryptoSwapMath.CurveState memory st = _state(WAD, 1, 1, reserves[k][0], reserves[k][1]);
            for (uint256 i; i < 2; ++i) {
                (uint256 dx, bool ok) = h.tryGetDx(st, i, 1 - i, 1, 0);
                assertFalse(ok, "no invariant prices these reserves");
                assertEq(dx, 0);
            }
        }
    }

    function test_tryGetDx_revertsOnACoinOutsideThePairOrTheSameCoinTwice() public {
        CryptoSwapMath.CurveState memory st = _wholeUnits();
        uint256[2][6] memory legs =
            [[uint256(0), 0], [uint256(1), 1], [uint256(2), 0], [uint256(0), 2], [uint256(2), 1], [uint256(1), 2]];
        for (uint256 k; k < legs.length; ++k) {
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidCoin.selector);
            h.tryGetDx(st, legs[k][0], legs[k][1], 1e18, 0);
        }
    }
}
