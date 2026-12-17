// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract StaleDExactOutHarness {
    function getDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy)
        external
        pure
        returns (uint256)
    {
        return CryptoSwapMath._getDx(st, i, j, dy);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256, bool) {
        return CryptoSwapMath._trySolveReserveD(st);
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
}

contract UniPoolPairSwapStaleDExactOutQuoteTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant PRE_SEIZURE_RESERVE = 1e24;
    uint128 internal constant SEIZED_RESERVE0 = 2e28;
    uint128 internal constant SURPLUS_TARGET_OUT = SEIZED_RESERVE0 - 99e22;

    StaleDExactOutHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new StaleDExactOutHarness();
    }

    function _state(uint256 d, uint128 reserve0, uint128 reserve1)
        internal
        pure
        returns (CryptoSwapMath.CurveState memory)
    {
        return CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: WAD,
            d: d,
            precision0: 1,
            precision1: 1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _fees() internal pure returns (FeeParams memory) {
        return FeeParams({
            lpSwapFeePips: 3000,
            lpSwapOutFeePips: 3000,
            swapFeeGamma: 0,
            protocolSwapFeePips: 0,
            utilizationFeeMaxPips: 0,
            utilizationStartBps: 0,
            freeReserve0: 0,
            freeReserve1: 0,
            priceBuy: 0,
            priceSell: 0
        });
    }

    function _seizedSurplusTerminal() internal pure returns (CryptoSwapMath.CurveState memory) {
        uint256 staleD = CryptoSwapMath._getD(ANN, GAMMA, PRE_SEIZURE_RESERVE, PRE_SEIZURE_RESERVE);
        return _state(staleD, SEIZED_RESERVE0, PRE_SEIZURE_RESERVE);
    }

    function _inDomain() internal pure returns (CryptoSwapMath.CurveState memory) {
        uint256 d = CryptoSwapMath._getD(ANN, GAMMA, 3e24, 1e24);
        return _state(d, 3e24, 1e24);
    }

    function test_trySolveReserveD_refusesSeizedSurplusTerminal() public view {
        (uint256 d, bool ok) = harness.trySolveReserveD(_seizedSurplusTerminal());
        assertEq(d, 0);
        assertFalse(ok);
    }

    function test_getDx_staleInvariantUnderQuotesTheSeizedSurplus() public view {
        uint256 dx = harness.getDx(_seizedSurplusTerminal(), 1, 0, SURPLUS_TARGET_OUT);
        assertGt(dx, 0);
        assertLt(dx, uint256(SURPLUS_TARGET_OUT) / 1000);
    }

    function test_getAmountIn_refusesSeizedSurplusTerminal() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        harness.getAmountIn(_seizedSurplusTerminal(), true, SURPLUS_TARGET_OUT, _fees());
    }

    function test_getAmountIn_refusesSeizedSurplusTerminalBothDirections() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        harness.getAmountIn(_seizedSurplusTerminal(), false, 1e18, _fees());
    }

    function test_getAmountOut_refusesSeizedSurplusTerminal() public {
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        harness.getAmountOut(_seizedSurplusTerminal(), true, 1e18, _fees());
    }

    function test_getAmountIn_quotesInDomainState() public view {
        uint128 amountIn = harness.getAmountIn(_inDomain(), true, 5e23, _fees());
        assertGt(amountIn, 0);
        assertGe(harness.getAmountOut(_inDomain(), true, amountIn, _fees()), 5e23);
    }

    function testFuzz_getAmountIn_quotesEveryInDomainState(uint128 reserve0, uint128 reserve1, uint128 amountOut)
        public
        view
    {
        reserve0 = uint128(bound(reserve0, 1e21, 1e27));
        reserve1 = uint128(bound(reserve1, uint256(reserve0) / 2, uint256(reserve0) * 2));
        amountOut = uint128(bound(amountOut, 1e18, uint256(reserve0) / 4));

        uint256 d = CryptoSwapMath._getD(ANN, GAMMA, reserve0, reserve1);
        CryptoSwapMath.CurveState memory st = _state(d, reserve0, reserve1);

        (, bool fresh) = harness.trySolveReserveD(st);
        assertTrue(fresh);
        assertGt(harness.getAmountIn(st, true, amountOut, _fees()), 0);
    }
}
