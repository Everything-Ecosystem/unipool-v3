// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as Fees } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract StaleDResidualHarness {
    function getDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256)
    {
        return CryptoSwapMath._getDy(st, i, j, dx);
    }

    function tryGetDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256, bool)
    {
        return CryptoSwapMath.tryGetDy(st, i, j, dx);
    }

    function tryGetDyOn(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 reserveD)
        external
        pure
        returns (uint256, bool)
    {
        return CryptoSwapMath.tryGetDyOn(st, i, j, dx, reserveD);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256, bool) {
        return CryptoSwapMath._trySolveReserveD(st);
    }

    function getDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy)
        external
        pure
        returns (uint256)
    {
        return CryptoSwapMath._getDx(st, i, j, dy);
    }

    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external pure returns (uint128) {
        return Fees.getAmountIn(curve, isToken0Out, amountOut, fees);
    }
}

contract CryptoSwapMathStaleDResidualTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;

    StaleDResidualHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new StaleDResidualHarness();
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

    function _feesWithBandBelow(uint256 priceSell) internal pure returns (FeeParams memory) {
        return FeeParams({
            lpSwapFeePips: 500,
            lpSwapOutFeePips: 5000,
            swapFeeGamma: 1e15,
            protocolSwapFeePips: 100,
            utilizationFeeMaxPips: 0,
            utilizationStartBps: 0,
            freeReserve0: 0,
            freeReserve1: 0,
            priceBuy: 1e21,
            priceSell: priceSell
        });
    }

    function _balancedState() internal pure returns (CryptoSwapMath.CurveState memory) {
        return _state(CryptoSwapMath._getD(ANN, GAMMA, 2e24, 1e24), 2e24, 1e24);
    }

    function _drainedTerminalWithSurplus() internal pure returns (CryptoSwapMath.CurveState memory) {
        uint256 staleD = CryptoSwapMath._getD(ANN, GAMMA, 1e24, 1e24);
        return _state(staleD, 3e24, 1);
    }

    function test_getDy_staleCachedDInOutOfRatioTerminal_reverts() public {
        CryptoSwapMath.CurveState memory st = _drainedTerminalWithSurplus();
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        harness.getDy(st, 1, 0, 1e24);
    }

    function test_tryGetDy_staleCachedDInOutOfRatioTerminal_refuses() public view {
        CryptoSwapMath.CurveState memory st = _drainedTerminalWithSurplus();
        (uint256 dy, bool ok) = harness.tryGetDy(st, 1, 0, 1e24);
        assertEq(dy, 0);
        assertFalse(ok);
    }

    function test_trySolveReserveD_refusesWhenOneSideOutOfRatio() public view {
        (uint256 d, bool ok) = harness.trySolveReserveD(_drainedTerminalWithSurplus());
        assertEq(d, 0);
        assertFalse(ok);
    }

    function test_trySolveReserveD_solvesForBalancedPool() public view {
        uint256 cachedD = CryptoSwapMath._getD(ANN, GAMMA, 2e24, 1e24);
        (uint256 freshD, bool ok) = harness.trySolveReserveD(_state(cachedD, 2e24, 1e24));
        assertTrue(ok);
        assertEq(freshD, cachedD);
    }

    function test_getDy_priceableStatePricesUnchanged() public view {
        uint256 d = CryptoSwapMath._getD(ANN, GAMMA, 3e24, 1e24);
        CryptoSwapMath.CurveState memory st = _state(d, 3e24, 1e24);
        uint256 dy = harness.getDy(st, 1, 0, 5e23);
        (uint256 dyTry, bool ok) = harness.tryGetDy(st, 1, 0, 5e23);
        assertTrue(ok);
        assertEq(dy, dyTry);
        assertGt(dy, 0);
    }

    function test_getDx_outputAboveOutSideReserve_revertsInvalidSolve() public {
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        harness.getDx(_balancedState(), 1, 0, 2e24 + 1);
    }

    function test_getDx_outputDrainsOutSideExactly_revertsInvalidSolve() public {
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        harness.getDx(_balancedState(), 1, 0, 2e24);
    }

    function test_getDx_outputWithinOutSideReserve_pricesUnchanged() public view {
        assertGt(harness.getDx(_balancedState(), 1, 0, 1e21), 0);
    }

    function test_getAmountIn_outputAboveDisplacedBandBasisReserve_revertsInvalidSolve() public {
        CryptoSwapMath.CurveState memory curve = _balancedState();
        FeeParams memory fees = _feesWithBandBelow(WAD);
        CryptoSwapMath.CurveState memory basis = PriceEma.executionBasis(curve, true, fees.priceBuy, fees.priceSell);
        assertLt(basis.reserve0, curve.reserve0, "band basis must shrink the out-side reserve");

        uint128 amountOut = uint128((basis.reserve0 + curve.reserve0) / 2);
        assertGt(amountOut, basis.reserve0, "amountOut must exceed the basis reserve");
        assertLt(amountOut, curve.reserve0, "amountOut must stay under the committed reserve");

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        harness.getAmountIn(curve, true, amountOut, fees);
    }

    function test_getAmountIn_outputWithinDisplacedBandBasisReserve_pricesUnchanged() public view {
        assertGt(harness.getAmountIn(_balancedState(), true, 1e21, _feesWithBandBelow(WAD)), 0);
    }

    function test_tryGetDyOn_invalidCoin_reverts() public {
        CryptoSwapMath.CurveState memory st = _balancedState();
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidCoin.selector);
        harness.tryGetDyOn(st, 1, 1, 1e21, st.d);
    }

    function test_tryGetDyOn_freshSolvePricesPastAStaleCachedD() public view {
        uint256 staleD = CryptoSwapMath._getD(ANN, GAMMA, 1e24, 1e24);
        CryptoSwapMath.CurveState memory st = _state(staleD, 3e24, 1e24);
        (uint256 freshD, bool solved) = harness.trySolveReserveD(st);
        assertTrue(solved);
        assertTrue(freshD != staleD);

        (uint256 dyOn, bool okOn) = harness.tryGetDyOn(st, 1, 0, 5e23, freshD);
        (uint256 dy, bool ok) = harness.tryGetDy(st, 1, 0, 5e23);
        assertTrue(ok);
        assertTrue(okOn);
        assertEq(dyOn, dy);
    }

    function testFuzz_tryGetDyOn_freshSolveMatchesTryGetDy(
        uint128 reserve0,
        uint128 reserve1,
        uint256 dx,
        uint256 staleD,
        bool zeroForOne
    ) public view {
        reserve0 = uint128(bound(reserve0, 1e21, 1e27));
        reserve1 = uint128(bound(reserve1, reserve0 / 4, uint256(reserve0) * 4));
        dx = bound(dx, 1, uint256(reserve0) * 100);
        CryptoSwapMath.CurveState memory st = _state(bound(staleD, 1e18, 1e30), reserve0, reserve1);
        _assertFreshSolveMatches(st, zeroForOne ? 0 : 1, zeroForOne ? 1 : 0, dx);
    }

    function _assertFreshSolveMatches(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        internal
        view
    {
        (uint256 freshD, bool solved) = harness.trySolveReserveD(st);
        assertTrue(solved);
        (uint256 dyOn, bool okOn) = harness.tryGetDyOn(st, i, j, dx, freshD);
        (uint256 dy, bool ok) = harness.tryGetDy(st, i, j, dx);
        assertEq(okOn, ok);
        assertEq(dyOn, dy);
    }

    function testFuzz_tryGetDy_consistentDMatchesGetDy(uint128 reserve0, uint128 reserve1, uint128 dx) public view {
        reserve0 = uint128(bound(reserve0, 1e21, 1e27));
        reserve1 = uint128(bound(reserve1, reserve0, uint256(reserve0) * 4));
        dx = uint128(bound(dx, reserve0 / 1e6 + 1, reserve0 / 4 + 1));

        uint256 d = CryptoSwapMath._getD(ANN, GAMMA, reserve0, reserve1);
        CryptoSwapMath.CurveState memory st = _state(d, reserve0, reserve1);

        (uint256 freshD, bool solved) = harness.trySolveReserveD(st);
        assertTrue(solved);
        assertEq(freshD, d);
        (uint256 dy, bool ok) = harness.tryGetDy(st, 0, 1, dx);
        assertTrue(ok);
        assertEq(dy, harness.getDy(st, 0, 1, dx));
    }

    function testFuzz_tryGetDy_acrossTheParameterBoxAgreesWithGetDyOnEveryLeg(
        uint128 reserve0,
        uint128 reserve1,
        uint128 dx,
        uint256 ann,
        uint256 gamma,
        uint256 priceScale,
        bool zeroForOne
    ) public {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        priceScale = bound(priceScale, 1e15, 1e21);
        reserve0 = uint128(bound(reserve0, 1e17, 1e27));
        reserve1 = uint128(bound(reserve1, uint256(reserve0) / 1000 + 1, uint256(reserve0) * 1000));
        dx = uint128(bound(dx, 1, uint256(zeroForOne ? reserve0 : reserve1) * 2));

        _assertConsistentLeg(
            _stateOn(ann, gamma, priceScale, reserve0, reserve1), zeroForOne ? 0 : 1, zeroForOne ? 1 : 0, dx
        );
    }

    function _assertConsistentLeg(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx) internal {
        (uint256 d, bool priced) = CryptoSwapMath._tryGetD(
            st.ann, st.gamma, st.reserve0, FixedPointMathLib.fullMulDiv(st.reserve1, st.priceScale, WAD)
        );
        st.d = d;
        (uint256 freshD, bool solved) = harness.trySolveReserveD(st);
        assertEq(solved, priced, "the fresh solve keeps the cold verdict on the cached reserves");
        assertEq(freshD, d, "the fresh solve is the cold solve of the cached reserves");
        (uint256 dy, bool ok) = harness.tryGetDy(st, i, j, dx);
        if (!ok) {
            assertEq(dy, 0, "a refused leg prices nothing");
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
            harness.getDy(st, i, j, dx);
            return;
        }
        assertTrue(priced, "a leg prices only on priceable reserves");
        assertLt(dy, j == 1 ? st.reserve1 : st.reserve0, "the leg never pays out the whole OUT reserve");
        assertEq(dy, harness.getDy(st, i, j, dx), "the reverting form prices the leg the try form prices");
    }

    function _stateOn(uint256 ann, uint256 gamma, uint256 priceScale, uint128 reserve0, uint128 reserve1)
        internal
        pure
        returns (CryptoSwapMath.CurveState memory)
    {
        return CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }
}
