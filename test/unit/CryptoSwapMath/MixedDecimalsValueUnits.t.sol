// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract MixedDecimalsValueUnitsHarness {
    function tryGetDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDy(st, i, j, dx);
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

    function getDynamicFeePips(
        CryptoSwapMath.CurveState memory st,
        uint256 i,
        uint256 dx,
        uint256 midFeePips,
        uint256 outFeePips,
        uint256 feeGamma
    ) external pure returns (uint256 feePips_) {
        feePips_ = CryptoSwapMath._getDynamicFeePips(st, i, dx, midFeePips, outFeePips, feeGamma);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._trySolveReserveD(st);
    }

    function getY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_) {
        y_ = CryptoSwapMath._getY(ann, gamma, x, d);
    }
}

contract CryptoSwapMathMixedDecimalsValueUnitsTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant COIN1_IN_COIN0 = 2000;
    uint256 internal constant MID_FEE = 500;
    uint256 internal constant OUT_FEE = 5000;
    uint256 internal constant FEE_GAMMA = 1e15;

    MixedDecimalsValueUnitsHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new MixedDecimalsValueUnitsHarness();
    }

    function _state(uint256 priceScale, uint256 precision0, uint256 precision1, uint256 reserve0, uint256 reserve1)
        internal
        view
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
        bool ok;
        (st_.d, ok) = h.trySolveReserveD(st_);
        assertTrue(ok, "the state prices");
    }

    function _sixDecimalCoin0() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(COIN1_IN_COIN0 * WAD, 1e12, 1, 2_000_000e6, 900e18);
    }

    function _sixDecimalCoin1() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(COIN1_IN_COIN0 * WAD, 1, 1e12, 2_000_000e18, 900e6);
    }

    function _valuePerRaw(CryptoSwapMath.CurveState memory st, uint256 coin) internal pure returns (uint256 unit_) {
        unit_ = coin == 0 ? st.precision0 : st.precision1 * COIN1_IN_COIN0;
    }

    function _reserve(CryptoSwapMath.CurveState memory st, uint256 coin) internal pure returns (uint256 reserve_) {
        reserve_ = coin == 0 ? st.reserve0 : st.reserve1;
    }

    function _twin(CryptoSwapMath.CurveState memory st) internal view returns (CryptoSwapMath.CurveState memory twin_) {
        twin_ = _state(WAD, 1, 1, st.reserve0 * _valuePerRaw(st, 0), st.reserve1 * _valuePerRaw(st, 1));
        assertEq(twin_.d, st.d, "the twin holds the same value-unit balances, so the same invariant");
    }

    function _amounts(CryptoSwapMath.CurveState memory st, uint256 coin)
        internal
        pure
        returns (uint256[3] memory amounts_)
    {
        uint256 reserve = _reserve(st, coin);
        amounts_ = [reserve / 2_000_003, reserve / 97_001, reserve / 13];
    }

    function _assertExactInIsTheTwinRoundedDown(CryptoSwapMath.CurveState memory st) internal view {
        CryptoSwapMath.CurveState memory twin = _twin(st);
        for (uint256 i; i < 2; ++i) {
            uint256 unitOut = _valuePerRaw(st, 1 - i);
            uint256[3] memory inputs = _amounts(st, i);
            for (uint256 k; k < inputs.length; ++k) {
                (uint256 dy, bool ok) = h.tryGetDy(st, i, 1 - i, inputs[k]);
                (uint256 twinDy, bool twinOk) = h.tryGetDy(twin, i, 1 - i, inputs[k] * _valuePerRaw(st, i));
                assertTrue(ok && twinOk);
                assertEq(dy, twinDy / unitOut, "the eighteen-decimal output, floored to the raw unit");
                assertLe(dy * unitOut, twinDy, "never above it in value");
                assertGt((dy + 1) * unitOut, twinDy, "and under it by less than one raw unit");
            }
        }
    }

    function test_tryGetDy_sixDecimalCoin0AtAnOffPegScale_matchesTheEighteenDecimalTwinRoundedDown() public view {
        _assertExactInIsTheTwinRoundedDown(_sixDecimalCoin0());
    }

    function test_tryGetDy_sixDecimalCoin1AtAnOffPegScale_matchesTheEighteenDecimalTwinRoundedDown() public view {
        _assertExactInIsTheTwinRoundedDown(_sixDecimalCoin1());
    }

    function _assertExactOutIsTheTwinRoundedDown(CryptoSwapMath.CurveState memory st) internal view {
        CryptoSwapMath.CurveState memory twin = _twin(st);
        for (uint256 i; i < 2; ++i) {
            uint256 unitIn = _valuePerRaw(st, i);
            uint256[3] memory outputs = _amounts(st, 1 - i);
            for (uint256 k; k < outputs.length; ++k) {
                uint256 dx = h.getDx(st, i, 1 - i, outputs[k]);
                uint256 twinDx = h.getDx(twin, i, 1 - i, outputs[k] * _valuePerRaw(st, 1 - i));
                assertEq(dx, twinDx / unitIn, "the eighteen-decimal input, floored to the raw unit");
                assertLe(dx * unitIn, twinDx, "never above it in value");
                assertGt((dx + 1) * unitIn, twinDx, "and under it by less than one raw unit");
            }
        }
    }

    function test_getDx_sixDecimalCoin0AtAnOffPegScale_matchesTheEighteenDecimalTwinRoundedDown() public view {
        _assertExactOutIsTheTwinRoundedDown(_sixDecimalCoin0());
    }

    function test_getDx_sixDecimalCoin1AtAnOffPegScale_matchesTheEighteenDecimalTwinRoundedDown() public view {
        _assertExactOutIsTheTwinRoundedDown(_sixDecimalCoin1());
    }

    function _assertFeeIsTheTwins(CryptoSwapMath.CurveState memory st) internal view {
        CryptoSwapMath.CurveState memory twin = _twin(st);
        for (uint256 i; i < 2; ++i) {
            uint256[3] memory inputs = _amounts(st, i);
            uint256 previous;
            for (uint256 k; k < inputs.length; ++k) {
                uint256 fee = h.getDynamicFeePips(st, i, inputs[k], MID_FEE, OUT_FEE, FEE_GAMMA);
                assertEq(
                    fee,
                    h.getDynamicFeePips(twin, i, inputs[k] * _valuePerRaw(st, i), MID_FEE, OUT_FEE, FEE_GAMMA),
                    "the fee reads value-unit balances: decimals and the price scale drop out"
                );
                assertGe(fee, MID_FEE);
                assertLe(fee, OUT_FEE);
                if (i == 0) assertGe(fee, previous, "a larger worsening input pays no less");
                previous = fee;
            }
        }
    }

    function test_getDynamicFeePips_mixedDecimalsAtAnOffPegScale_readTheEighteenDecimalTwinsFee() public view {
        _assertFeeIsTheTwins(_sixDecimalCoin0());
        _assertFeeIsTheTwins(_sixDecimalCoin1());
    }

    function _belowParWithASixDecimalCoin0() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(3e17 + 7, 1e12, 1, 1_000_000e6, 3_100_000e18 + 123_456_789);
    }

    function test_tryDyAtY_theCoin1BalanceEntersFlooredAndTheOutputLeavesFloored() public view {
        CryptoSwapMath.CurveState memory st = _belowParWithASixDecimalCoin0();
        assertTrue(mulmod(st.reserve1, st.priceScale, WAD) != 0, "premise: the held value is not whole");
        uint256 held = uint256(st.reserve1).fullMulDiv(st.priceScale, WAD);
        uint256 moved = 1e21;
        assertTrue(mulmod(moved, WAD, st.priceScale) != 0, "premise: the paid value is not a whole raw amount");

        (uint256 dy, bool ok) = h.tryDyAtY(st, 0, 1, 1e6, held - moved - 1);
        assertTrue(ok);
        assertEq(dy, moved.fullMulDiv(WAD, st.priceScale), "floor in, floor out");
        assertGt(moved.fullMulDivUp(WAD, st.priceScale), dy, "a ceiling would pay one raw unit more");
    }

    function test_tryDyAtY_theCoin0OutputLeavesFlooredToItsPrecision() public view {
        CryptoSwapMath.CurveState memory st = _belowParWithASixDecimalCoin0();
        uint256 held = st.reserve0 * st.precision0;
        uint256 moved = 5e23 + 12_344;
        (uint256 dy, bool ok) = h.tryDyAtY(st, 1, 0, 1e18, held - moved - 1);
        assertTrue(ok);
        assertEq(dy, 5e11, "the value moved, less one wei, floored to twelve dropped decimals");
        assertLt(dy * st.precision0, moved);
    }

    function test_getDx_theCoin1BalanceEntersFlooredAndTheInputLeavesFloored() public view {
        CryptoSwapMath.CurveState memory st = _belowParWithASixDecimalCoin0();
        uint256 held = uint256(st.reserve1).fullMulDiv(st.priceScale, WAD);
        uint256[3] memory outputs = _amounts(st, 0);
        for (uint256 k; k < outputs.length; ++k) {
            uint256 solved = h.getY(st.ann, st.gamma, (st.reserve0 - outputs[k]) * st.precision0, st.d);
            uint256 needed = solved - held;
            assertTrue(mulmod(needed, WAD, st.priceScale) != 0, "premise: the input is not a whole raw amount");
            uint256 dx = h.getDx(st, 1, 0, outputs[k]);
            assertEq(dx, needed.fullMulDiv(WAD, st.priceScale), "the solved balance less the floored holding, floored");
            assertEq(dx + 1, needed.fullMulDivUp(WAD, st.priceScale), "a ceiling would charge one raw unit more");
        }
    }
}
