// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract ExactOutCoveringGridHarness {
    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256, bool) {
        return CryptoSwapMath._trySolveReserveD(st);
    }

    function spot(CryptoSwapMath.CurveState memory st) external pure returns (uint256) {
        return CryptoSwapMath._getP(
            st.ann, st.gamma, st.reserve0 * st.precision0, st.reserve1 * st.precision1 * st.priceScale / WAD, st.d
        ) * st.priceScale / WAD;
    }

    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external pure returns (uint128) {
        return FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
    }

    function getAmountOut(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountIn,
        FeeParams memory fees
    ) external pure returns (uint128) {
        return FeesLib.getAmountOut(curve, isToken0Out, amountIn, fees);
    }

    function rate(CryptoSwapMath.CurveState memory curve, uint256 i, uint256 amountIn, FeeParams memory fees)
        external
        pure
        returns (uint24)
    {
        return FeesLib._totalSwapFeePips(curve, i, amountIn, fees);
    }
}

contract UniPoolPairFeesExactOutCoveringGridTest is Test {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant RESERVE0 = 1e24;
    uint24 internal constant MID_PIPS = 42_500;
    uint24 internal constant OUT_PIPS = 140_000;
    uint64 internal constant FEE_GAMMA = 23e14;
    uint24 internal constant PROTOCOL_PIPS = 7500;
    uint24 internal constant UTIL_MAX_PIPS = 90_000;
    uint16 internal constant START_BPS = 8500;
    uint256 internal constant SKEW_BPS = 50;

    ExactOutCoveringGridHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new ExactOutCoveringGridHarness();
    }

    function _curve(uint128 reserve1) internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: WAD,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: RESERVE0,
            reserve1: reserve1
        });
        (uint256 d, bool ok) = harness.trySolveReserveD(st_);
        assertTrue(ok, "setup: the state prices");
        st_.d = d;
    }

    function _fees(CryptoSwapMath.CurveState memory curve, uint256 freeBps, uint24 utilMaxPips, uint64 feeGamma)
        internal
        view
        returns (FeeParams memory fees_)
    {
        uint256 p = harness.spot(curve);
        fees_ = FeeParams({
            lpSwapFeePips: MID_PIPS,
            lpSwapOutFeePips: OUT_PIPS,
            swapFeeGamma: feeGamma,
            protocolSwapFeePips: PROTOCOL_PIPS,
            utilizationFeeMaxPips: utilMaxPips,
            utilizationStartBps: START_BPS,
            freeReserve0: uint256(curve.reserve0) * freeBps / 10_000,
            freeReserve1: uint256(curve.reserve1) * freeBps / 10_000,
            priceBuy: p * (10_000 + SKEW_BPS) / 10_000,
            priceSell: p * (10_000 - SKEW_BPS) / 10_000
        });
    }

    function _reserves1() internal pure returns (uint128[7] memory r_) {
        r_ = [uint128(RESERVE0 / 20), RESERVE0 / 5, RESERVE0 / 2, RESERVE0, RESERVE0 * 2, RESERVE0 * 5, RESERVE0 * 20];
    }

    function _sizesPpm() internal pure returns (uint256[6] memory s_) {
        s_ = [uint256(1), 100, 1000, 10_000, 50_000, 150_000];
    }

    function _assertCovers(
        CryptoSwapMath.CurveState memory curve,
        FeeParams memory fees,
        bool isToken0Out,
        uint256 sizePpm
    ) internal view {
        uint128 amountOut = uint128(uint256(isToken0Out ? curve.reserve0 : curve.reserve1) * sizePpm / 1e6);
        uint128 amountIn = harness.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achieved = harness.getAmountOut(curve, isToken0Out, amountIn, fees);
        assertGe(achieved, amountOut, "getAmountOut(getAmountIn(y)) must deliver y, no slack");
    }

    function _runGrid(uint256 freeBps, uint24 utilMaxPips, uint64 feeGamma) internal view returns (uint256 points_) {
        uint128[7] memory reserves1 = _reserves1();
        uint256[6] memory sizes = _sizesPpm();
        for (uint256 r; r < reserves1.length; ++r) {
            CryptoSwapMath.CurveState memory curve = _curve(reserves1[r]);
            FeeParams memory fees = _fees(curve, freeBps, utilMaxPips, feeGamma);
            for (uint256 k; k < sizes.length; ++k) {
                _assertCovers(curve, fees, true, sizes[k]);
                _assertCovers(curve, fees, false, sizes[k]);
                points_ += 2;
            }
        }
    }

    function test_getAmountIn_coversTheOutputUnderTheDynamicRateAndADepletedFreeReserve() public view {
        assertEq(_runGrid(1400, UTIL_MAX_PIPS, FEE_GAMMA), 84);
    }

    function test_getAmountIn_coversTheOutputUnderTheDynamicRateAtFullDepletion() public view {
        assertEq(_runGrid(0, UTIL_MAX_PIPS, FEE_GAMMA), 84);
    }

    function test_getAmountIn_coversTheOutputUnderTheDynamicRateAlone() public view {
        assertEq(_runGrid(10_000, 0, FEE_GAMMA), 84);
    }

    function test_getAmountIn_coversTheOutputUnderTheSurchargeAlone() public view {
        assertEq(_runGrid(1400, UTIL_MAX_PIPS, 0), 84);
    }

    function test_getAmountIn_gridStatesRunTheDynamicRateAndTheSurcharge() public view {
        CryptoSwapMath.CurveState memory curve = _curve(RESERVE0 / 5);
        FeeParams memory fees = _fees(curve, 1400, UTIL_MAX_PIPS, FEE_GAMMA);
        uint256 amountIn = uint256(curve.reserve0) / 100;
        uint24 worsening = harness.rate(curve, 1, amountIn, fees);
        uint24 improving = harness.rate(curve, 0, amountIn, fees);
        assertGt(worsening, MID_PIPS + PROTOCOL_PIPS + 1, "setup: the dynamic rate and the surcharge are live");
        assertGt(worsening, improving, "setup: the imbalance prices the two directions apart");
        assertLt(
            fees.freeReserve0,
            uint256(curve.reserve0) * (10_000 - START_BPS) / 10_000,
            "setup: depleted past the ramp start"
        );
    }
}
