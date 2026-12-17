// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairFees as Fees } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SpotCacheHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
        s.priceDecay = 120;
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
        s.priceBuy = PriceEma.spotWad(s, false);
        s.priceSell = s.priceBuy;
    }

    function setReserves(uint128 reserve0, uint128 reserve1) external {
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
    }

    function setPriceScale(uint256 priceScale) external {
        s.priceScale = priceScale;
    }

    function setRamp(uint256 initialAnn, uint256 initialGamma, uint256 startTime, uint256 endTime) external {
        s.initialAnn = uint64(initialAnn);
        s.initialGamma = uint64(initialGamma);
        s.initialAGammaTime = uint64(startTime);
        s.futureAGammaTime = uint64(endTime);
    }

    function cache() external {
        PriceEma.cacheCommittedLendingTicks(s, 0, 0);
    }

    function advanceBand(uint256 elapsed) external {
        PriceEma._advanceBand(s, elapsed);
    }

    function spot(bool roundUp) external view returns (uint256) {
        return PriceEma.spotWad(s, roundUp);
    }

    function spotGas(bool roundUp) external view returns (uint256 spot_, uint256 gas_) {
        uint256 g0 = gasleft();
        spot_ = PriceEma.spotWad(s, roundUp);
        gas_ = g0 - gasleft();
    }

    function trySpot() external view returns (bool ok_, uint256 spot_) {
        (,, ok_, spot_) = PriceEma.sweepBasis(Fees._curveState(s), true, s.priceBuy, s.priceSell);
    }

    function status() external view returns (uint8) {
        return uint8(PriceEma.committedStatus(s));
    }

    function projected(uint128 reserve0, uint128 reserve1) external view returns (bool) {
        return PriceEma._projectedSolve(s, reserve0, reserve1).status == PriceEma.Priceability.Priced;
    }

    function band() external view returns (uint256, uint256) {
        return (s.priceBuy, s.priceSell);
    }
}

contract SpotCacheTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint8 internal constant PRICED = 0;
    uint8 internal constant OUT_OF_RATIO = 1;

    uint128 internal constant R0 = 2_000_000e18;
    uint128 internal constant R1 = 1_370_000e18;
    uint256 internal constant PS = 1_459_854_014_598_540_145;

    SpotCacheHarness internal h;
    SpotCacheHarness internal fresh;

    function setUp() public {
        placePinnedLibraries();
        h = new SpotCacheHarness(ANN, GAMMA);
        fresh = new SpotCacheHarness(ANN, GAMMA);
        h.setCurve(R0, R1, PS, 1, 1);
        fresh.setCurve(R0, R1, PS, 1, 1);
    }

    function test_cachedSpot_matchesFreshSolve() public {
        uint256 before = h.spot(true);
        uint256 beforeDown = h.spot(false);
        h.cache();
        assertEq(h.spot(true), before);
        assertEq(h.spot(false), beforeDown);
        assertEq(h.status(), PRICED);
        (bool ok, uint256 tried) = h.trySpot();
        assertTrue(ok);
        assertEq(tried, beforeDown);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_cachedSpot_skipsTheSolve() public {
        h.spot(true);
        (, uint256 cold) = h.spotGas(true);
        h.cache();
        (, uint256 warm) = h.spotGas(true);
        assertLt(warm + 2000, cold);
    }

    function test_cache_missesAfterReserveChange() public {
        h.cache();
        uint256 cached = h.spot(true);
        h.setReserves(R0 * 11 / 10, R1);
        fresh.setReserves(R0 * 11 / 10, R1);
        assertEq(h.spot(true), fresh.spot(true));
        assertTrue(h.spot(true) != cached);
        assertEq(h.status(), fresh.status());
    }

    function test_cache_missesAfterPriceScaleChange() public {
        h.cache();
        uint256 cached = h.spot(true);
        h.setPriceScale(PS * 102 / 100);
        fresh.setPriceScale(PS * 102 / 100);
        assertEq(h.spot(true), fresh.spot(true));
        assertTrue(h.spot(true) != cached);
    }

    function test_cache_missesAfterRampMovesAnnGamma() public {
        h.setReserves(R0 * 11 / 10, R1);
        fresh.setReserves(R0 * 11 / 10, R1);
        h.setRamp(ANN / 2, GAMMA / 2, vm.getBlockTimestamp(), vm.getBlockTimestamp() + 1000);
        fresh.setRamp(ANN / 2, GAMMA / 2, vm.getBlockTimestamp(), vm.getBlockTimestamp() + 1000);
        vm.warp(vm.getBlockTimestamp() + 100);
        h.cache();
        uint256 cached = h.spot(true);
        assertEq(cached, fresh.spot(true));
        vm.warp(vm.getBlockTimestamp() + 500);
        assertEq(h.spot(true), fresh.spot(true));
        assertTrue(h.spot(true) != cached);
    }

    function test_cache_committedDoesNotServeProjected() public {
        h.cache();
        assertEq(h.status(), PRICED);
        assertTrue(h.projected(R0, R1));
        assertFalse(h.projected(1e12, R1));
        assertEq(h.projected(R0 * 9 / 10, R1), fresh.projected(R0 * 9 / 10, R1));
    }

    function test_cache_unpriceableStateCachesItsStatus() public {
        h.setReserves(1e12, R1);
        h.cache();
        assertEq(h.status(), OUT_OF_RATIO);
        (bool ok,) = h.trySpot();
        assertFalse(ok);
        h.setReserves(R0, R1);
        assertEq(h.status(), PRICED);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_advanceBand_cachesThePreOpSolve() public {
        h.spot(true);
        (, uint256 cold) = h.spotGas(true);
        h.advanceBand(12);
        (uint256 buy, uint256 sell) = h.band();
        assertGe(buy, sell);
        (uint256 warmSpot, uint256 warm) = h.spotGas(true);
        assertEq(warmSpot, fresh.spot(true));
        assertLt(warm + 2000, cold);
    }
}
