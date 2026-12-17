// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

contract SpotSlopeHarness {
    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256 p_) {
        p_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }
}

contract CryptoSwapMathSpotIsTheInvariantSlopeTest is Test {
    uint256 internal constant STEP_DEN = 1e7;
    uint256 internal constant TOLERANCE = 1e12;
    uint256 internal constant MIN_SAMPLES = 6;

    SpotSlopeHarness internal h;

    function setUp() public {
        h = new SpotSlopeHarness();
    }

    function _curves() internal pure returns (uint256[2][7] memory curves_) {
        curves_ = [
            [MIN_A, MIN_GAMMA],
            [MIN_A, MAX_GAMMA],
            [MAX_A, MIN_GAMMA],
            [MAX_A, MAX_GAMMA],
            [MIN_A, MAX_GAMMA_SMALL],
            [MAX_A, MAX_GAMMA_SMALL],
            [uint256(DefaultPairConfig.ANN), uint256(DefaultPairConfig.GAMMA)]
        ];
    }

    function _smallerShares() internal pure returns (uint256[11] memory shares_) {
        shares_ = [uint256(6e15), 2e16, 6e16, 12e16, 25e16, 40e16, 47e16, 495e15, 4995e14, 49_995e13, 5e17];
    }

    function _slope(uint256 ann, uint256 gamma, uint256 smaller, uint256 d)
        internal
        view
        returns (uint256 slope_, uint256 larger_, bool ok_)
    {
        uint256 step = smaller / STEP_DEN;
        uint256[5] memory solved;
        for (uint256 i; i < 5; ++i) {
            bool ok;
            (solved[i], ok) = h.tryGetY(ann, gamma, smaller + i * step - 2 * step, d);
            if (!ok) return (0, 0, false);
        }
        uint256 near = (solved[1] - solved[3]) * WAD / (2 * step);
        uint256 far = (solved[0] - solved[4]) * WAD / (4 * step);
        slope_ = (4 * near - far) / 3;
        larger_ = solved[2];
        ok_ = true;
    }

    function _assertSpotIsTheSlope(uint256 ann, uint256 gamma, uint256 smaller, uint256 d)
        internal
        view
        returns (bool sampled_)
    {
        (uint256 slope, uint256 larger, bool ok) = _slope(ann, gamma, smaller, d);
        if (!ok) return false;
        string memory at = string.concat(
            " at ann=",
            vm.toString(ann),
            " gamma=",
            vm.toString(gamma),
            " smaller=",
            vm.toString(smaller),
            " d=",
            vm.toString(d)
        );
        assertApproxEqRel(
            h.getP(ann, gamma, larger, smaller, d), slope, TOLERANCE, string.concat("coin1 scarce: dx0 per dx1", at)
        );
        assertApproxEqRel(
            h.getP(ann, gamma, smaller, larger, d),
            WAD * WAD / slope,
            TOLERANCE,
            string.concat("coin0 scarce: the reciprocal slope", at)
        );
        sampled_ = true;
    }

    function _assertSpotIsTheSlopeAlongTheCurve(uint256 ann, uint256 gamma, uint256 d) internal view {
        uint256[11] memory shares = _smallerShares();
        uint256 sampled;
        for (uint256 i; i < shares.length; ++i) {
            if (_assertSpotIsTheSlope(ann, gamma, d * shares[i] / WAD, d)) ++sampled;
        }
        assertGe(sampled, MIN_SAMPLES, "the curve was sampled from its solve floor to the peg");
    }

    function test_getP_matchesTheSlopeOfTheInvariantOffPegAtEveryCornerOfTheBox() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            _assertSpotIsTheSlopeAlongTheCurve(curves[i][0], curves[i][1], 1e24);
        }
    }

    function test_getP_matchesTheSlopeOfTheInvariantOnASmallAndALargeInvariant() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            _assertSpotIsTheSlopeAlongTheCurve(curves[i][0], curves[i][1], 1e20);
            _assertSpotIsTheSlopeAlongTheCurve(curves[i][0], curves[i][1], MAX_D / 100);
        }
    }

    function test_getP_matchesTheSlopeWhereTheConcentratedRegionEndsOnTheSteepestBend() public view {
        uint256 d = 1e24;
        uint256[6] memory offsets = [uint256(2e13), 5e13, 1e14, 2e14, 5e14, 2e15];
        for (uint256 i; i < offsets.length; ++i) {
            assertTrue(_assertSpotIsTheSlope(MAX_A, MIN_GAMMA, d * (5e17 - offsets[i]) / WAD, d), "sampled");
            assertTrue(_assertSpotIsTheSlope(MAX_A, 1e12, d * (5e17 - 10 * offsets[i]) / WAD, d), "sampled");
        }
    }

    function test_getP_swappingTheBalancesInvertsTheSpot() public view {
        uint256[2][7] memory curves = _curves();
        uint256 d = 1e24;
        for (uint256 i; i < curves.length; ++i) {
            (uint256 larger, bool ok) = h.tryGetY(curves[i][0], curves[i][1], d * 12e16 / WAD, d);
            assertTrue(ok);
            uint256 p = h.getP(curves[i][0], curves[i][1], larger, d * 12e16 / WAD, d);
            uint256 mirrored = h.getP(curves[i][0], curves[i][1], d * 12e16 / WAD, larger, d);
            assertGt(p, WAD, "the scarce coin prices above par");
            assertLt(mirrored, WAD, "the abundant coin prices below par");
            assertApproxEqRel(p * mirrored / WAD, WAD, 1e6, "the two spots are reciprocal");
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_getP_matchesTheSlopeOfTheInvariantAcrossTheBox(
        uint256 ann,
        uint256 gamma,
        uint256 share,
        uint256 d
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        share = bound(share, 13 * _lowestSolvableShare(gamma) / 10, 5e17);
        d = bound(d, 1e20, MAX_D / 100);
        assertTrue(_assertSpotIsTheSlope(ann, gamma, d * share / WAD, d), "the curve solves inside its band");
    }

    function _lowestSolvableShare(uint256 gamma) internal pure returns (uint256 share_) {
        uint256 limMul = 100 * WAD;
        if (gamma > MAX_GAMMA_SMALL) limMul = limMul * MAX_GAMMA_SMALL / gamma;
        share_ = 10 ** 36 / 2 / limMul;
    }
}
