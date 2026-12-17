// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRamp as Ramp } from "../../../src/libraries/UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract CheckpointStampHarness {
    using FixedPointMathLib for uint256;

    uint128 internal constant RESERVE = 1e22;

    function seed(
        uint64 initialAnn,
        uint64 futureAnn,
        uint64 initialGamma,
        uint64 futureGamma,
        uint64 initialAGammaTime,
        uint64 futureAGammaTime,
        uint256 priceOracle
    ) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = RESERVE;
        s.token1.pricingReserve = RESERVE;
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = WAD;
        s.initialAnn = initialAnn;
        s.futureAnn = futureAnn;
        s.initialGamma = initialGamma;
        s.futureGamma = futureGamma;
        s.initialAGammaTime = initialAGammaTime;
        s.futureAGammaTime = futureAGammaTime;
        s.priceOracle = priceOracle;
        s.lastPrices = priceOracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 0;
        s.adjustmentStep = 2e15;
        s.swapPriceToleranceBps = type(uint16).max;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        s.lpSupply = WAD;
    }

    function setReserve1(uint128 reserve1) external {
        Utils._getMainStorage().token1.pricingReserve = reserve1;
    }

    function tweak() external returns (bool priceable_) {
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }

    function forceRepegWrapper() external returns (bool committed_) {
        committed_ = Repeg.forceRepeg();
    }

    function refresh() external returns (bool ok_) {
        ok_ = Repeg.refreshCheckpoint(Utils._getMainStorage(), WAD);
    }

    function stamps() external view returns (uint256 d_, uint256 ann_, uint256 gamma_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (d_, ann_, gamma_) = (s.invariantD, s.invariantDAnn, s.invariantDGamma);
    }

    function currentAGamma() external view returns (uint256 ann_, uint256 gamma_) {
        (ann_, gamma_) = Ramp._currentAGamma(Utils._getMainStorage());
    }

    function coldD() external view returns (uint256 d_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        uint256 x1 = uint256(s.token1.pricingReserve).fullMulDiv(s.priceScale, WAD);
        bool ok;
        (d_, ok) = CryptoSwapMath._tryGetD(ann, gamma, s.token0.pricingReserve, x1);
        require(ok);
    }
}

contract RepegCheckpointStampTest is Test {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint256 internal constant NOW = 1_700_000_000;

    CheckpointStampHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(NOW);
        harness = new CheckpointStampHarness();
    }

    function testFuzz_tweakPrice_stampsTheCheckpointWithTheCurrentAGamma(uint256 rampSeed, bool repeg) public {
        _seedRamp(rampSeed, repeg ? 2 * WAD : WAD);

        assertTrue(harness.tweak());

        _assertStampsCurrentAGamma();
    }

    function testFuzz_forceRepeg_stampsTheCheckpointWithTheCurrentAGamma(uint256 rampSeed, bool repeg) public {
        _seedRamp(rampSeed, repeg ? 2 * WAD : WAD);

        assertEq(harness.forceRepegWrapper(), repeg);

        _assertStampsCurrentAGamma();
    }

    function testFuzz_refreshCheckpoint_stampsTheCheckpointWithTheCurrentAGamma(uint256 rampSeed, uint256 reserveSeed)
        public
    {
        _seedRamp(rampSeed, WAD);
        harness.setReserve1(uint128(bound(reserveSeed, 0.8e22, 1.2e22)));

        assertTrue(harness.refresh());

        _assertStampsCurrentAGamma();
    }

    function _seedRamp(uint256 seed, uint256 oracle) internal {
        uint64 futureAnn = uint64(bound(seed, ANN / 2, ANN * 2));
        uint64 futureGamma = uint64(bound(seed >> 64, GAMMA / 2, GAMMA * 2));
        uint256 mode = (seed >> 128) % 3;
        uint64 start = uint64(NOW - 1 days);
        uint64 end;
        if (mode == 0) end = uint64(NOW + bound(seed >> 136, 1, 1 days));
        else if (mode == 1) end = uint64(NOW - bound(seed >> 136, 0, 1 hours));
        harness.seed(ANN, futureAnn, GAMMA, futureGamma, start, end, oracle);
    }

    function _assertStampsCurrentAGamma() internal view {
        (uint256 d, uint256 stampAnn, uint256 stampGamma) = harness.stamps();
        (uint256 ann, uint256 gamma) = harness.currentAGamma();
        assertEq(stampAnn, ann);
        assertEq(stampGamma, gamma);
        assertEq(d, harness.coldD());
    }
}
