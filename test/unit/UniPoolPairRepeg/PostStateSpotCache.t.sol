// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract PostStateSpotCacheHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    function seed(uint128 reserve0, uint128 reserve1, uint256 priceOracle) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = WAD;
        s.initialAnn = ANN;
        s.futureAnn = ANN;
        s.initialGamma = GAMMA;
        s.futureGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = uint64(block.timestamp);
        s.priceOracle = priceOracle;
        s.lastPrices = priceOracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 0;
        s.adjustmentStep = 2e15;
        s.swapPriceToleranceBps = type(uint16).max;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        Utils._getMainStorage().lpSupply = WAD;
    }

    function setReserves(uint128 reserve0, uint128 reserve1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
    }

    function setPriceScale(uint256 priceScale) external {
        Utils._getMainStorage().priceScale = priceScale;
    }

    function tweak() external returns (bool priceable_) {
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }

    function refresh() external returns (bool ok_) {
        ok_ = Repeg.refreshCheckpoint(Utils._getMainStorage(), WAD);
    }

    function status() external view returns (uint8 status_) {
        status_ = uint8(PriceEma.committedStatus(Utils._getMainStorage()));
    }

    function spotAndD() external view returns (uint256 spot_, uint256 d_) {
        (spot_, d_) = PriceEma.spotWadAndD(Utils._getMainStorage(), false);
    }

    function spotAndDGas() external view returns (uint256 spot_, uint256 d_, uint256 gas_) {
        uint256 g0 = gasleft();
        (spot_, d_) = PriceEma.spotWadAndD(Utils._getMainStorage(), false);
        gas_ = g0 - gasleft();
    }

    function guardSpotGas() external view returns (uint256 spot_, uint256 gas_) {
        uint256 g0 = gasleft();
        (, spot_) = PriceEma._trySpotWad(Utils._getMainStorage(), false);
        gas_ = g0 - gasleft();
    }

    function checkpointD() external view returns (uint256 d_) {
        d_ = Utils._getMainStorage().invariantD;
    }

    function priceScaleView() external view returns (uint256 priceScale_) {
        priceScale_ = Utils._getMainStorage().priceScale;
    }

    function lastPricesView() external view returns (uint256 lastPrices_) {
        lastPrices_ = Utils._getMainStorage().lastPrices;
    }
}

contract RepegPostStateSpotCacheTest is Test {
    using SafeCastLib for uint256;

    uint8 internal constant PRICED = 0;
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;

    uint128 internal constant R0 = 2e22;
    uint128 internal constant R1 = 1.5e22;

    PostStateSpotCacheHarness internal harness;
    PostStateSpotCacheHarness internal fresh;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new PostStateSpotCacheHarness();
        fresh = new PostStateSpotCacheHarness();
    }

    function test_tweakPrice_servesThePostSwapSpotFromItsOwnSolve() public {
        harness.seed(R0, R1, WAD);
        fresh.seed(R0, R1, WAD);
        fresh.spotAndD();
        (uint256 coldSpot, uint256 coldD, uint256 cold) = fresh.spotAndDGas();

        assertTrue(harness.tweak());
        (uint256 spot, uint256 d, uint256 warm) = harness.spotAndDGas();

        assertEq(spot, coldSpot);
        assertEq(d, coldD);
        assertEq(harness.checkpointD(), coldD);
        assertEq(harness.lastPricesView(), coldSpot);
        assertLt(warm + 2000, cold);
    }

    function test_tweakPrice_committedRepegServesTheGuardItsOwnSolve() public {
        harness.seed(1e22, 1e22, 2 * WAD);
        fresh.seed(1e22, 1e22, 2 * WAD);
        (uint256 preRepegSpot,) = fresh.spotAndD();
        fresh.setPriceScale(1.2e18);
        fresh.guardSpotGas();
        (uint256 coldGuardSpot, uint256 coldGuardGas) = fresh.guardSpotGas();

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), 1.2e18);
        (uint256 guardSpot, uint256 guardGas) = harness.guardSpotGas();

        assertEq(guardSpot, coldGuardSpot);
        assertTrue(guardSpot != preRepegSpot);
        assertLt(guardGas + 2000, coldGuardGas);
        _assertSameSpotAndD();
    }

    function test_tweakPrice_cachesTheOutOfRatioVerdict() public {
        harness.seed(1e17, 1e22, WAD);
        fresh.seed(1e17, 1e22, WAD);

        assertFalse(harness.tweak());
        assertEq(harness.status(), OUT_OF_RATIO);
        assertEq(fresh.status(), OUT_OF_RATIO);
        assertEq(harness.checkpointD(), 0);
    }

    function test_tweakPrice_cachesTheOutOfBoundsVerdictOfBothScaleBands() public {
        harness.seed(1e8, 1e8, WAD);
        assertFalse(harness.tweak());
        assertEq(harness.status(), OUT_OF_BOUNDS);

        harness.seed(4e16, 4e16, WAD);
        assertFalse(harness.tweak());
        assertEq(harness.status(), OUT_OF_BOUNDS);
        fresh.seed(4e16, 4e16, WAD);
        assertEq(fresh.status(), OUT_OF_BOUNDS);
    }

    function test_refreshCheckpoint_servesTheCommittedSpotFromItsOwnSolve() public {
        harness.seed(R0, R1, WAD);
        fresh.seed(R0, R1, WAD);
        harness.setReserves(R0, 1.2e22);
        fresh.setReserves(R0, 1.2e22);
        fresh.spotAndD();
        (uint256 coldSpot, uint256 coldD, uint256 cold) = fresh.spotAndDGas();

        assertTrue(harness.refresh());
        (uint256 spot, uint256 d, uint256 warm) = harness.spotAndDGas();

        assertEq(spot, coldSpot);
        assertEq(d, coldD);
        assertEq(harness.checkpointD(), coldD);
        assertEq(harness.lastPricesView(), coldSpot);
        assertLt(warm + 2000, cold);
    }

    function test_refreshCheckpoint_cachesTheOutOfRatioVerdict() public {
        harness.seed(R0, R1, WAD);
        harness.setReserves(1e17, R1);

        assertFalse(harness.refresh());
        assertEq(harness.status(), OUT_OF_RATIO);
        assertEq(harness.checkpointD(), 0);
    }

    function testFuzz_tweakPrice_cacheEqualsAColdSolveOfThePostState(uint256 seed0, uint256 seed1) public {
        (uint128 reserve0, uint128 reserve1) = _reservePair(seed0, seed1);
        harness.seed(reserve0, reserve1, WAD);
        fresh.seed(reserve0, reserve1, WAD);

        bool priceable = harness.tweak();

        uint8 coldStatus = fresh.status();
        assertEq(harness.status(), coldStatus);
        assertEq(priceable, coldStatus == PRICED);
        _assertSameSpotAndD();
        if (priceable) {
            (, uint256 d) = harness.spotAndD();
            assertEq(harness.checkpointD(), d);
        }
    }

    function testFuzz_tweakPrice_committedRepegCheckpointsAColdSolveOfTheCommittedBalances(
        uint256 seed0,
        uint256 seed1,
        uint256 scaleSeed
    ) public {
        uint256 priceScale = bound(scaleSeed, 0.5e18, 2e18);
        uint256 reserve0 = bound(seed0, 1e20, 1e26);
        uint256 reserve1 = reserve0 * WAD / priceScale + bound(seed1, 0, reserve0 / 100);
        harness.seed(reserve0.toUint128(), reserve1.toUint128(), 2 * priceScale);
        harness.setPriceScale(priceScale);
        fresh.seed(reserve0.toUint128(), reserve1.toUint128(), 2 * priceScale);

        assertTrue(harness.tweak());
        uint256 committedScale = harness.priceScaleView();
        assertTrue(committedScale != priceScale);
        fresh.setPriceScale(committedScale);

        (, uint256 coldD) = fresh.spotAndD();
        assertEq(harness.checkpointD(), coldD);
        _assertSameSpotAndD();
    }

    function testFuzz_refreshCheckpoint_cacheEqualsAColdSolveOfTheCommittedState(uint256 seed0, uint256 seed1) public {
        (uint128 reserve0, uint128 reserve1) = _reservePair(seed0, seed1);
        harness.seed(R0, R1, WAD);
        fresh.seed(R0, R1, WAD);
        harness.setReserves(reserve0, reserve1);
        fresh.setReserves(reserve0, reserve1);

        bool ok = harness.refresh();

        uint8 coldStatus = fresh.status();
        assertEq(harness.status(), coldStatus);
        assertEq(ok, coldStatus == PRICED);
        _assertSameSpotAndD();
    }

    function _reservePair(uint256 seed0, uint256 seed1) internal pure returns (uint128 reserve0_, uint128 reserve1_) {
        uint256 exponent0 = 6 + seed0 % 28;
        uint256 exponent1 = exponent0 + seed1 % 9 - 4;
        reserve0_ = (10 ** exponent0 * (1000 + (seed0 >> 8) % 9000) / 1000).toUint128();
        reserve1_ = (10 ** exponent1 * (1000 + (seed1 >> 8) % 9000) / 1000).toUint128();
    }

    function _assertSameSpotAndD() internal view {
        (bool okWarm, bytes memory warm) = address(harness).staticcall(abi.encodeCall(harness.spotAndD, ()));
        (bool okCold, bytes memory cold) = address(fresh).staticcall(abi.encodeCall(fresh.spotAndD, ()));
        assertEq(okWarm, okCold);
        assertEq(warm, cold);
    }
}
