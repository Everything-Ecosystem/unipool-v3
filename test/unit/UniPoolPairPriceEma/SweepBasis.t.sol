// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairFees as Fees } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SweepBasisHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
        s.invariantDAnn = uint64(ann);
        s.invariantDGamma = uint64(gamma);
    }

    function setCurve(uint128 reserve0, uint128 reserve1, uint256 priceScale, uint256 precision0, uint256 precision1)
        external
    {
        s.precision0 = uint64(precision0);
        s.precision1 = uint64(precision1);
        s.priceScale = priceScale;
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        uint256 value0 = uint256(reserve0) * precision0;
        uint256 value1 = (uint256(reserve1) * precision1) * priceScale / 1e18;
        s.invariantD = CryptoSwapMath._getD(s.futureAnn, s.futureGamma, value0, value1);
    }

    function setReserves(uint128 reserve0, uint128 reserve1) external {
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
    }

    function setBand(uint256 priceBuy, uint256 priceSell) external {
        s.priceBuy = priceBuy;
        s.priceSell = priceSell;
    }

    function cache() external {
        PriceEma.cacheCommittedLendingTicks(s, 0, 0);
    }

    function curve() external view returns (CryptoSwapMath.CurveState memory) {
        return Fees._curveState(s);
    }

    function sweepBasis(bool isToken0Out)
        external
        view
        returns (CryptoSwapMath.CurveState memory, uint256, bool, uint256)
    {
        return PriceEma.sweepBasis(Fees._curveState(s), isToken0Out, s.priceBuy, s.priceSell);
    }

    function sweepBasisGas(bool isToken0Out) external view returns (uint256 gas_) {
        CryptoSwapMath.CurveState memory st = Fees._curveState(s);
        uint256 g0 = gasleft();
        PriceEma.sweepBasis(st, isToken0Out, s.priceBuy, s.priceSell);
        gas_ = g0 - gasleft();
    }

    function executionBasis(bool isToken0Out) external view returns (CryptoSwapMath.CurveState memory) {
        return PriceEma.executionBasis(Fees._curveState(s), isToken0Out, s.priceBuy, s.priceSell);
    }

    function freshD(CryptoSwapMath.CurveState memory st) external pure returns (uint256, bool) {
        return CryptoSwapMath._trySolveReserveD(st);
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

    function spot() external view returns (uint256) {
        return PriceEma.spotWad(s, false);
    }
}

contract SweepBasisTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;

    uint128 internal constant R0 = 2_000_000e18;
    uint128 internal constant R1 = 1_370_000e18;
    uint256 internal constant PS = 1_459_854_014_598_540_145;

    SweepBasisHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new SweepBasisHarness(ANN, GAMMA);
        h.setCurve(R0 * 11 / 10, R1, PS, 1, 1);
        uint256 spot = h.spot();
        h.setBand(spot, spot);
    }

    function _assertSameCurve(CryptoSwapMath.CurveState memory a, CryptoSwapMath.CurveState memory b) internal pure {
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)));
    }

    function _isRaw(CryptoSwapMath.CurveState memory basis) internal view returns (bool) {
        CryptoSwapMath.CurveState memory raw = h.curve();
        return basis.reserve0 == raw.reserve0 && basis.reserve1 == raw.reserve1;
    }

    function test_sweepBasis_collapsedBandKeepsTheRawCurveAndItsFreshD() public view {
        (CryptoSwapMath.CurveState memory basis, uint256 reserveD, bool spotOk, uint256 spot) = h.sweepBasis(true);
        _assertSameCurve(basis, h.executionBasis(true));
        assertTrue(_isRaw(basis));
        (uint256 fresh, bool solved) = h.freshD(basis);
        assertTrue(solved);
        assertEq(reserveD, fresh);
        assertTrue(spotOk);
        assertEq(spot, h.spot());
    }

    function test_sweepBasis_displacedAnchorRebasesAndCarriesNoReserveD() public {
        uint256 spot = h.spot();
        h.setBand(spot * 101 / 100, spot * 99 / 100);
        for (uint256 k; k < 2; ++k) {
            bool isToken0Out = k == 0;
            (CryptoSwapMath.CurveState memory basis, uint256 reserveD, bool spotOk, uint256 spot0) =
                h.sweepBasis(isToken0Out);
            _assertSameCurve(basis, h.executionBasis(isToken0Out));
            assertFalse(_isRaw(basis));
            assertEq(reserveD, 0);
            assertTrue(spotOk);
            assertEq(spot0, spot);
        }
    }

    function test_sweepBasis_staleCheckpointNeverBecomesTheReserveD() public {
        h.setReserves(R0 * 12 / 10, R1);
        uint256 spot = h.spot();
        h.setBand(spot * 2, spot * 2);
        (CryptoSwapMath.CurveState memory basis, uint256 reserveD,,) = h.sweepBasis(true);
        _assertSameCurve(basis, h.executionBasis(true));
        assertTrue(_isRaw(basis));
        (uint256 fresh, bool solved) = h.freshD(basis);
        assertTrue(solved);
        assertEq(reserveD, fresh);
        assertTrue(reserveD != basis.d);
    }

    function test_sweepBasis_drainedTerminalCarriesNoReserveDAndTheResidualRefuses() public {
        h.setReserves(R0 * 3, 1);
        (CryptoSwapMath.CurveState memory basis, uint256 reserveD, bool spotOk,) = h.sweepBasis(true);
        _assertSameCurve(basis, h.executionBasis(true));
        assertTrue(_isRaw(basis));
        assertGt(basis.d, 0);
        assertEq(reserveD, 0);
        assertFalse(spotOk);
        (uint256 dy, bool ok) = h.tryGetDy(basis, 1, 0, 1e24);
        assertEq(dy, 0);
        assertFalse(ok);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_sweepBasis_cacheHitEqualsTheMissAndSkipsTheSolve() public {
        (CryptoSwapMath.CurveState memory missBasis, uint256 missD, bool missOk, uint256 missSpot) = h.sweepBasis(true);
        uint256 cold = h.sweepBasisGas(true);
        h.cache();
        (CryptoSwapMath.CurveState memory hitBasis, uint256 hitD, bool hitOk, uint256 hitSpot) = h.sweepBasis(true);
        uint256 warm = h.sweepBasisGas(true);
        _assertSameCurve(hitBasis, missBasis);
        assertEq(hitD, missD);
        assertEq(hitOk, missOk);
        assertEq(hitSpot, missSpot);
        assertLt(warm + 2000, cold);
    }

    function test_sweepBasis_cacheOfAnotherStateIsNeverServed() public {
        SweepBasisHarness uncached = new SweepBasisHarness(ANN, GAMMA);
        uncached.setCurve(R0 * 11 / 10, R1, PS, 1, 1);
        h.cache();
        h.setReserves(R0 * 12 / 10, R1);
        uncached.setReserves(R0 * 12 / 10, R1);
        uint256 spot = uncached.spot();
        h.setBand(spot * 2, spot * 2);
        uncached.setBand(spot * 2, spot * 2);

        (CryptoSwapMath.CurveState memory basis, uint256 reserveD, bool spotOk, uint256 spot0) = h.sweepBasis(true);
        (CryptoSwapMath.CurveState memory wantBasis, uint256 wantD, bool wantOk, uint256 wantSpot) =
            uncached.sweepBasis(true);
        _assertSameCurve(basis, wantBasis);
        assertEq(reserveD, wantD);
        assertEq(spotOk, wantOk);
        assertEq(spot0, wantSpot);
        assertEq(spot0, spot);
        (uint256 fresh, bool solved) = h.freshD(basis);
        assertTrue(solved);
        assertEq(reserveD, fresh);
    }

    function testFuzz_sweepBasis_matchesExecutionBasisAndPricesTheResidualAlike(
        uint128 reserve0,
        uint128 reserve1,
        uint256 buyBps,
        uint256 sellBps,
        uint256 dx,
        bool isToken0Out,
        bool staleCheckpoint,
        bool warm
    ) public {
        reserve0 = uint128(bound(reserve0, 1e21, 1e27));
        reserve1 = uint128(bound(reserve1, reserve0 / 4, uint256(reserve0) * 4));
        h.setCurve(reserve0, reserve1, 1e18, 1, 1);
        if (staleCheckpoint) h.setReserves(uint128(uint256(reserve0) * 1001 / 1000), reserve1);
        uint256 spot = h.spot();
        h.setBand(spot + spot * bound(buyBps, 0, 2000) / 10_000, spot - spot * bound(sellBps, 0, 2000) / 10_000);
        if (warm) h.cache();

        _assertBasisAndResidual(isToken0Out, spot, bound(dx, 1, uint256(reserve0) * 10));
    }

    function _assertBasisAndResidual(bool isToken0Out, uint256 spot, uint256 dx) internal view {
        (CryptoSwapMath.CurveState memory basis, uint256 reserveD, bool spotOk, uint256 spot0) =
            h.sweepBasis(isToken0Out);
        _assertSameCurve(basis, h.executionBasis(isToken0Out));
        assertTrue(spotOk);
        assertEq(spot0, spot);
        if (reserveD == 0) {
            assertFalse(_isRaw(basis));
            return;
        }
        (uint256 fresh, bool solved) = h.freshD(basis);
        assertTrue(solved);
        assertEq(reserveD, fresh);
        _assertResidualAlike(basis, isToken0Out ? 1 : 0, isToken0Out ? 0 : 1, dx, reserveD);
    }

    function _assertResidualAlike(
        CryptoSwapMath.CurveState memory basis,
        uint256 i,
        uint256 j,
        uint256 dx,
        uint256 reserveD
    ) internal view {
        (uint256 dyOn, bool okOn) = h.tryGetDyOn(basis, i, j, dx, reserveD);
        (uint256 dy, bool ok) = h.tryGetDy(basis, i, j, dx);
        assertEq(okOn, ok);
        assertEq(dyOn, dy);
    }
}
