// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract RepegTweakPriceHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    function seed(uint128 reserve0, uint128 reserve1) external {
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
        s.priceOracle = 2 * WAD;
        s.lastPrices = 2 * WAD;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 0;
        s.adjustmentStep = 2e15;
        s.swapPriceToleranceBps = type(uint16).max;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        Utils._getMainStorage().lpSupply = WAD;
    }

    function tweak() external returns (bool priceable_) {
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }

    function priceScaleView() external view returns (uint256 priceScale_) {
        priceScale_ = Utils._getMainStorage().priceScale;
    }

    function virtualPriceView() external view returns (uint256 virtualPrice_) {
        virtualPrice_ = Utils._getMainStorage().virtualPrice;
    }
}

contract RepegTweakPriceCandidateDomainTest is Test {
    uint128 internal constant IMBALANCED_RESERVE0 = 3e18;
    uint128 internal constant BALANCED_RESERVE0 = 1e22;
    uint128 internal constant RESERVE1 = 1e22;

    RepegTweakPriceHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new RepegTweakPriceHarness();
    }

    function test_tweakPrice_skipsRepegWhenCandidateScaleOutOfDomain() public {
        harness.seed(IMBALANCED_RESERVE0, RESERVE1);

        (, bool currentOk) = CryptoSwapMath._tryGetD(4_000_000, 1e16, 3e18, 1e22);
        assertTrue(currentOk);
        (, bool candidateOk) = CryptoSwapMath._tryGetD(4_000_000, 1e16, 3e18, 1.2e22);
        assertFalse(candidateOk);

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), WAD);
        assertGt(harness.virtualPriceView(), WAD);
    }

    function test_tweakPrice_commitsRepegWhenCandidateScaleInDomain() public {
        harness.seed(BALANCED_RESERVE0, RESERVE1);

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), 1.2e18);
    }
}
