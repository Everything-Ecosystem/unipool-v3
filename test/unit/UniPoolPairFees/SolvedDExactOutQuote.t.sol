// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SolvedDExactOutHarness {
    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256, bool) {
        return CryptoSwapMath._trySolveReserveD(st);
    }

    function getP(CryptoSwapMath.CurveState memory st) external pure returns (uint256) {
        return CryptoSwapMath._getP(
            st.ann, st.gamma, st.reserve0 * st.precision0, st.reserve1 * st.precision1 * st.priceScale / WAD, st.d
        );
    }

    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external pure returns (uint128) {
        return FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
    }

    function getAmountInAtSolvedD(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees,
        uint256 solvedD
    ) external pure returns (uint128) {
        return FeesLib.getAmountInAtSolvedD(curve, isToken0Out, amountOut, fees, solvedD);
    }

    function getAmountInGas(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external view returns (uint256 gas_) {
        uint256 g0 = gasleft();
        FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        gas_ = g0 - gasleft();
    }

    function getAmountInAtSolvedDGas(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees,
        uint256 solvedD
    ) external view returns (uint256 gas_) {
        uint256 g0 = gasleft();
        FeesLib.getAmountInAtSolvedD(curve, isToken0Out, amountOut, fees, solvedD);
        gas_ = g0 - gasleft();
    }

    function executionBasis(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint256 priceBuy,
        uint256 priceSell
    ) external pure returns (CryptoSwapMath.CurveState memory) {
        return PriceEma.executionBasis(curve, isToken0Out, priceBuy, priceSell);
    }

    function executionBasisAtSolvedD(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint256 priceBuy,
        uint256 priceSell,
        uint256 solvedD
    ) external pure returns (CryptoSwapMath.CurveState memory) {
        return PriceEma.executionBasisAtSolvedD(curve, isToken0Out, priceBuy, priceSell, solvedD);
    }
}

contract UniPoolPairFeesSolvedDExactOutQuoteTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant PRE_SEIZURE_RESERVE = 1e24;
    uint128 internal constant SEIZED_RESERVE0 = 2e28;

    SolvedDExactOutHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new SolvedDExactOutHarness();
    }

    function _state(uint256 d, uint128 reserve0, uint128 reserve1, uint256 priceScale, uint256 precision1)
        internal
        pure
        returns (CryptoSwapMath.CurveState memory)
    {
        return CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: priceScale,
            d: d,
            precision0: 1,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _solved(uint128 reserve0, uint128 reserve1, uint256 priceScale, uint256 precision1)
        internal
        view
        returns (CryptoSwapMath.CurveState memory st_, uint256 solvedD_)
    {
        st_ = _state(0, reserve0, reserve1, priceScale, precision1);
        bool ok;
        (solvedD_, ok) = harness.trySolveReserveD(st_);
        assertTrue(ok);
        st_.d = solvedD_;
    }

    function _fees(uint256 priceBuy, uint256 priceSell, bool dynamicFee) internal pure returns (FeeParams memory) {
        return FeeParams({
            lpSwapFeePips: 3000,
            lpSwapOutFeePips: dynamicFee ? 9000 : 3000,
            swapFeeGamma: dynamicFee ? 5e14 : 0,
            protocolSwapFeePips: 500,
            utilizationFeeMaxPips: 1100,
            utilizationStartBps: 5000,
            freeReserve0: 1e24,
            freeReserve1: 1e24,
            priceBuy: priceBuy,
            priceSell: priceSell
        });
    }

    function _band(CryptoSwapMath.CurveState memory st, uint256 skewBps)
        internal
        view
        returns (uint256 priceBuy_, uint256 priceSell_)
    {
        uint256 spot = harness.getP(st) * st.priceScale / WAD;
        priceBuy_ = spot * (10_000 + skewBps) / 10_000;
        priceSell_ = spot * (10_000 - skewBps) / 10_000;
    }

    function _assertSameOutcome(
        CryptoSwapMath.CurveState memory st,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees,
        uint256 solvedD
    ) internal view {
        (bool okProbe, bytes memory retProbe) = address(harness)
            .staticcall(abi.encodeCall(harness.getAmountIn, (st, isToken0Out, amountOut, fees)));
        (bool okSolved, bytes memory retSolved) = address(harness)
            .staticcall(abi.encodeCall(harness.getAmountInAtSolvedD, (st, isToken0Out, amountOut, fees, solvedD)));
        assertEq(okSolved, okProbe);
        assertEq(retSolved, retProbe);
    }

    function test_getAmountInAtSolvedD_matchesGetAmountInOnAnActiveBasis() public view {
        (CryptoSwapMath.CurveState memory st, uint256 solvedD) = _solved(3e24, 1e24, WAD, 1);
        (uint256 priceBuy, uint256 priceSell) = _band(st, 150);
        FeeParams memory fees = _fees(priceBuy, priceSell, false);

        CryptoSwapMath.CurveState memory basis = harness.executionBasis(st, true, priceBuy, priceSell);
        assertTrue(basis.reserve0 != st.reserve0);

        uint128 quoted = harness.getAmountIn(st, true, 5e22, fees);
        assertGt(quoted, 0);
        assertEq(harness.getAmountInAtSolvedD(st, true, 5e22, fees, solvedD), quoted);
        assertEq(
            harness.getAmountInAtSolvedD(st, false, 5e22, fees, solvedD), harness.getAmountIn(st, false, 5e22, fees)
        );
    }

    function test_getAmountInAtSolvedD_refusesAZeroSolve() public {
        (CryptoSwapMath.CurveState memory st,) = _solved(3e24, 1e24, WAD, 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        harness.getAmountInAtSolvedD(st, true, 5e22, _fees(0, 0, false), 0);
    }

    function test_getAmountInAtSolvedD_refusesTheSeizedSurplusTerminalItsSolveReports() public {
        uint256 staleD = CryptoSwapMath._getD(ANN, GAMMA, PRE_SEIZURE_RESERVE, PRE_SEIZURE_RESERVE);
        CryptoSwapMath.CurveState memory st = _state(staleD, SEIZED_RESERVE0, PRE_SEIZURE_RESERVE, WAD, 1);
        (uint256 d, bool ok) = harness.trySolveReserveD(st);
        assertFalse(ok);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        harness.getAmountInAtSolvedD(st, true, 1e18, _fees(0, 0, false), ok ? d : 0);
    }

    function test_getAmountInAtSolvedD_skipsBothSolves() public view {
        (CryptoSwapMath.CurveState memory st, uint256 solvedD) = _solved(3e24, 1e24, WAD, 1);
        FeeParams memory fees = _fees(0, 0, false);
        uint256 probing = harness.getAmountInGas(st, true, 5e22, fees);
        uint256 solved = harness.getAmountInAtSolvedDGas(st, true, 5e22, fees, solvedD);
        assertLt(solved + 10_000, probing);
    }

    function test_executionBasisAtSolvedD_zeroSolveKeepsTheRawReserves() public view {
        (CryptoSwapMath.CurveState memory st,) = _solved(3e24, 1e24, WAD, 1);
        (uint256 priceBuy, uint256 priceSell) = _band(st, 150);
        CryptoSwapMath.CurveState memory basis = harness.executionBasisAtSolvedD(st, true, priceBuy, priceSell, 0);
        assertEq(abi.encode(basis), abi.encode(st));
    }

    function testFuzz_getAmountInAtSolvedD_matchesGetAmountIn(
        uint128 reserve0,
        uint128 reserve1,
        uint128 amountOut,
        uint16 skewBps,
        bool isToken0Out,
        bool dynamicFee
    ) public view {
        reserve0 = uint128(bound(reserve0, 1e21, 1e27));
        reserve1 = uint128(bound(reserve1, uint256(reserve0) / 2, uint256(reserve0) * 2));
        amountOut = uint128(bound(amountOut, 1e18, uint256(isToken0Out ? reserve0 : reserve1) / 4));
        (CryptoSwapMath.CurveState memory st, uint256 solvedD) = _solved(reserve0, reserve1, WAD, 1);
        (uint256 priceBuy, uint256 priceSell) = _band(st, bound(skewBps, 0, 400));

        _assertSameOutcome(st, isToken0Out, amountOut, _fees(priceBuy, priceSell, dynamicFee), solvedD);
    }

    function testFuzz_getAmountInAtSolvedD_matchesGetAmountInOnMixedDecimals(
        uint128 reserve0,
        uint128 amountOut,
        uint16 skewBps,
        bool isToken0Out
    ) public view {
        reserve0 = uint128(bound(reserve0, 1e21, 1e26));
        uint128 reserve1 = uint128(uint256(reserve0) * 2000 / 1e12);
        amountOut = uint128(bound(amountOut, isToken0Out ? 1e18 : 1e6, uint256(isToken0Out ? reserve0 : reserve1) / 4));
        (CryptoSwapMath.CurveState memory st, uint256 solvedD) = _solved(reserve0, reserve1, WAD / 2000, 1e12);
        (uint256 priceBuy, uint256 priceSell) = _band(st, bound(skewBps, 0, 400));

        _assertSameOutcome(st, isToken0Out, amountOut, _fees(priceBuy, priceSell, false), solvedD);
    }

    function testFuzz_executionBasisAtSolvedD_matchesExecutionBasis(
        uint128 reserve0,
        uint128 reserve1,
        uint16 skewBps,
        bool isToken0Out
    ) public view {
        reserve0 = uint128(bound(reserve0, 1e21, 1e27));
        reserve1 = uint128(bound(reserve1, uint256(reserve0) / 2, uint256(reserve0) * 2));
        (CryptoSwapMath.CurveState memory st, uint256 solvedD) = _solved(reserve0, reserve1, WAD, 1);
        (uint256 priceBuy, uint256 priceSell) = _band(st, bound(skewBps, 0, 400));

        CryptoSwapMath.CurveState memory probing = harness.executionBasis(st, isToken0Out, priceBuy, priceSell);
        CryptoSwapMath.CurveState memory solved =
            harness.executionBasisAtSolvedD(st, isToken0Out, priceBuy, priceSell, solvedD);
        assertEq(abi.encode(solved), abi.encode(probing));
    }
}
