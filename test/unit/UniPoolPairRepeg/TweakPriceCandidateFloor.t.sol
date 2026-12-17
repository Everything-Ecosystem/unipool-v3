// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

/// @notice Seeds a balanced pair at a caller-chosen price scale with the repeg oracle already collapsed, and the
/// profit gate open, so `_tryRepeg` builds the candidate `floor(0.8 · priceScale)` (a zero oracle makes
/// `norm == WAD` and `adjustmentStep == WAD / 5`).
contract RepegCandidateFloorHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    function seed(uint256 priceScale, uint256 oracle) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = uint128(1e18);
        // x1 = reserve1 · precision1 · priceScale / WAD must land on x0 = 1e18
        s.token1.pricingReserve = uint128(1e18 * WAD / priceScale);
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = priceScale;
        s.initialAnn = ANN;
        s.futureAnn = ANN;
        s.initialGamma = GAMMA;
        s.futureGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = 0;
        s.priceOracle = oracle;
        s.lastPrices = oracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 2e12;
        s.adjustmentStep = 2e15;
        s.swapPriceToleranceBps = type(uint16).max;
        // d ≈ 2e18 on the balanced seed; a supply slightly under xcp books ~1e-5 of profit, opening the gate
        uint256 xcp = 2e18 * WAD / 2 / _sqrt(WAD * priceScale);
        Utils._getMainStorage().lpSupply = xcp * WAD / (WAD + 1e13);
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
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

    function _sqrt(uint256 x) private pure returns (uint256 z_) {
        z_ = x;
        uint256 y = (x + 1) / 2;
        while (y < z_) {
            z_ = y;
            y = (x / y + y) / 2;
        }
    }
}

contract RepegTweakPriceCandidateFloorTest is Test {
    RepegCandidateFloorHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new RepegCandidateFloorHarness();
        assertEq(Constants.MIN_PRICE_SCALE, 20_000, "the floor the tests pin");
    }

    function test_tweakPrice_skipsCandidateBelowPriceFloor() public {
        harness.seed(24_999, 0);

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), 24_999, "scale untouched");
        assertGt(harness.virtualPriceView(), WAD, "pre-repeg checkpoint persisted");
    }

    function test_tweakPrice_commitsCandidateAtPriceFloor() public {
        harness.seed(25_000, 0);

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), Constants.MIN_PRICE_SCALE, "boundary candidate commits");
    }

    function test_tweakPrice_skipsZeroCandidateInsteadOfPanicking() public {
        harness.seed(1, 0);

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), 1, "scale untouched");
    }
}
