// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA, MIN_X_RATIO } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract SpotAtPriceScaleFloorHarness {
    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256, bool) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }
}

contract CryptoSwapMathSpotAtPriceScaleFloorTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant SMALL = 1e24;

    SpotAtPriceScaleFloorHarness internal harness;

    function setUp() public {
        harness = new SpotAtPriceScaleFloorHarness();
    }

    function _acceptedGetP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1)
        internal
        view
        returns (bool ok_, uint256 getP_)
    {
        uint256 d;
        try harness.tryGetD(ann, gamma, x0, x1) returns (uint256 solved, bool accepted) {
            (d, ok_) = (solved, accepted);
        } catch {
            return (false, 0);
        }
        if (ok_) getP_ = harness.getP(ann, gamma, x0, x1, d);
    }

    function _ratioEdgeGetP(uint256 ann, uint256 gamma) internal view returns (uint256 getP_) {
        for (uint256 ratio = MIN_X_RATIO; ratio < WAD; ratio = ratio * 102 / 100) {
            (bool ok, uint256 getP) = _acceptedGetP(ann, gamma, SMALL, SMALL * WAD / ratio);
            if (ok) return getP;
        }
        revert("fixture: no accepted token1-heavy state");
    }

    function test_constants_minPriceScaleIsTwiceTheRatioFloorReciprocal() public pure {
        assertEq(Constants.MIN_PRICE_SCALE, 2 * WAD / MIN_X_RATIO);
        assertEq(Constants.MIN_PRICE_SCALE, 20_000);
        assertGt(Constants.MIN_PRICE_SCALE, OnePercentGrid.MIN_PRICE);
    }

    function testFuzz_getP_spotNonzeroAtMinPriceScale(
        uint256 ann,
        uint256 gamma,
        uint256 small,
        uint256 ratio,
        bool token1Heavy
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        small = bound(small, 1e18, 1e28);
        ratio = bound(ratio, MIN_X_RATIO, WAD);
        uint256 large = small * WAD / ratio;
        (uint256 x0, uint256 x1) = token1Heavy ? (small, large) : (large, small);

        (bool ok, uint256 getP) = _acceptedGetP(ann, gamma, x0, x1);
        vm.assume(ok);

        assertGe(getP.fullMulDiv(Constants.MIN_PRICE_SCALE, WAD), 1, "an accepted state floored the spot to zero");
    }

    function test_getP_ratioEdgeSpotNonzeroAtMinPriceScale() public view {
        uint256[3] memory anns = [MIN_A, 4_000_000, MAX_A];
        uint256[2] memory gammas = [MIN_GAMMA, MAX_GAMMA];
        for (uint256 i; i < anns.length; ++i) {
            for (uint256 j; j < gammas.length; ++j) {
                uint256 getP = _ratioEdgeGetP(anns[i], gammas[j]);
                assertGe(getP.fullMulDiv(Constants.MIN_PRICE_SCALE, WAD), 1, "the ratio edge floored the spot");
            }
        }
    }

    function test_getP_ratioEdgeSpotFloorsToZeroAtTickMinPrice() public view {
        uint256 getP = _ratioEdgeGetP(4_000_000, MIN_GAMMA);
        assertEq(
            getP.fullMulDiv(OnePercentGrid.MIN_PRICE, WAD), 0, "the old floor kept the ratio-edge spot on the lattice"
        );
    }
}
