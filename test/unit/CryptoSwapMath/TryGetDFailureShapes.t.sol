// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    MIN_X_RATIO
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

contract TryGetDFailureShapesHarness {
    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function tryGetDSeeded(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDSeeded(ann, gamma, x0, x1, dSeed);
    }

    function tryGetDVerified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
    }

    function tryGetDGas(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external view returns (uint256 gas_) {
        uint256 before = gasleft();
        CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
        gas_ = before - gasleft();
    }
}

contract CryptoSwapMathTryGetDFailureShapesTest is Test {
    uint256 internal constant HI = 1e24;

    TryGetDFailureShapesHarness internal h;

    function setUp() public {
        h = new TryGetDFailureShapesHarness();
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

    function _bandCurves() internal pure returns (uint256[2][6] memory curves_) {
        curves_ = [
            [uint256(DefaultPairConfig.ANN), uint256(DefaultPairConfig.GAMMA)],
            [MAX_A, MAX_GAMMA_SMALL],
            [MAX_A, MIN_GAMMA],
            [MAX_A, MAX_GAMMA],
            [MIN_A, MAX_GAMMA],
            [uint256(40_000), uint256(5e16)]
        ];
    }

    function _lowerShare(uint256 gamma) internal pure returns (uint256 lower_) {
        uint256 limMul = 100 * WAD;
        if (gamma > MAX_GAMMA_SMALL) limMul = limMul * MAX_GAMMA_SMALL / gamma;
        lower_ = 10 ** 36 / 2 / limMul;
    }

    function _upperShare(uint256 gamma) internal pure returns (uint256 upper_) {
        uint256 limMul = 100 * WAD;
        if (gamma > MAX_GAMMA_SMALL) limMul = limMul * MAX_GAMMA_SMALL / gamma;
        upper_ = limMul / 2;
    }

    function _window(uint256 d) internal pure returns (uint256 window_) {
        window_ = (d >> 60) + 16;
    }

    function _assertEverySolveReturns(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, bool ok)
        internal
        view
    {
        (uint256 cold, bool okCold) = h.tryGetD(ann, gamma, x0, x1);
        assertEq(cold, d, "the cold solve");
        assertEq(okCold, ok);
        (uint256 warm, bool okWarm) = h.tryGetDSeeded(ann, gamma, x0, x1, x0);
        assertEq(warm, d, "the seeded solve");
        assertEq(okWarm, ok);
        (uint256 verified, bool okVerified) = h.tryGetDVerified(ann, gamma, x0, x1, d);
        assertEq(verified, d, "the verified checkpoint");
        assertEq(okVerified, ok);
    }

    function test_tryGetD_balancedStateSolvesToTwiceItsBalance_acceptedAtBothEndsOfTheDomainOfD() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            _assertEverySolveReturns(curves[i][0], curves[i][1], MAX_D / 2, MAX_D / 2, MAX_D, true);
            _assertEverySolveReturns(curves[i][0], curves[i][1], MIN_D / 2, MIN_D / 2, MIN_D, true);
        }
    }

    function test_tryGetD_balancedStateOneWeiPastTheDomainOfDFailsWithItsSolvedValue() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            _assertEverySolveReturns(curves[i][0], curves[i][1], MAX_D / 2 + 1, MAX_D / 2 + 1, MAX_D + 2, false);
            _assertEverySolveReturns(curves[i][0], curves[i][1], MIN_D / 2 - 1, MIN_D / 2 - 1, MIN_D - 2, false);
        }
    }

    function test_tryGetD_stateAboveMaxDFailsWithTheSolvedValueNotZero() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            (uint256 d, bool ok) = h.tryGetD(curves[i][0], curves[i][1], 6e32, 6e32);
            assertFalse(ok, "past the domain of D");
            assertEq(d, 12e32, "the solved value rides along");

            (d, ok) = h.tryGetD(curves[i][0], curves[i][1], 9e32, 7e32);
            assertFalse(ok, "past the domain of D off the peg");
            assertGt(d, MAX_D, "the solved value rides along");
            assertGe(d + _window(d), 2 * FixedPointMathLib.sqrt(9e32 * 7e32), "not under the constant product");
            assertLe(d, 16e32 + _window(d), "not over the constant sum");
        }
    }

    function test_tryGetD_stateUnderMinDFailsWithTheSolvedValueNotZero() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            (uint256 d, bool ok) = h.tryGetD(curves[i][0], curves[i][1], 4e16, 3e16);
            assertFalse(ok, "under the domain of D");
            assertLt(d, MIN_D, "the solved value rides along");
            assertGe(d + _window(d), 2 * FixedPointMathLib.sqrt(4e16 * 3e16), "not under the constant product");
            assertLe(d, 7e16 + _window(d), "not over the constant sum");
        }
    }

    function test_tryGetD_underTheRatioFloorReturnsZeroBeforeIterating() public view {
        uint256 atTheFloor = HI * MIN_X_RATIO / WAD;
        assertEq(atTheFloor * WAD / HI, MIN_X_RATIO);
        assertEq((atTheFloor - 1) * WAD / HI, MIN_X_RATIO - 1);
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            (uint256 d, bool ok) = h.tryGetD(curves[i][0], curves[i][1], HI, atTheFloor - 1);
            assertFalse(ok, "one wei under the ratio floor");
            assertEq(d, 0, "relative geometry fails as zero");
            (d, ok) = h.tryGetD(curves[i][0], curves[i][1], atTheFloor - 1, HI);
            assertFalse(ok, "on either side");
            assertEq(d, 0);

            assertLt(
                h.tryGetDGas(curves[i][0], curves[i][1], HI, atTheFloor - 1) * 4,
                h.tryGetDGas(curves[i][0], curves[i][1], HI, atTheFloor),
                "the ratio floor is inclusive: a state on it is iterated, one under it is not"
            );

            (d, ok) = h.tryGetD(curves[i][0], curves[i][1], HI, atTheFloor);
            if (ok) {
                assertGe(atTheFloor * WAD / d, _lowerShare(curves[i][1]), "accepted only inside the band");
            } else {
                assertEq(d, 0, "refused by the band, as relative geometry");
            }
        }
    }

    function _smallestAccepted(uint256 ann, uint256 gamma) internal view returns (uint256 lo_) {
        uint256 refused = HI * MIN_X_RATIO / WAD;
        lo_ = HI;
        (, bool ok) = h.tryGetD(ann, gamma, HI, refused);
        assertFalse(ok, "premise: the band, not the ratio floor, ends this curve's domain");
        while (lo_ - refused > 1) {
            uint256 mid = refused + (lo_ - refused) / 2;
            (, ok) = h.tryGetD(ann, gamma, HI, mid);
            if (ok) lo_ = mid;
            else refused = mid;
        }
    }

    function test_tryGetD_theBandsLowerEdgeIsInclusive_andOneWeiUnderItFailsAsZero() public view {
        uint256[2][6] memory curves = _bandCurves();
        for (uint256 i; i < curves.length; ++i) {
            (uint256 ann, uint256 gamma) = (curves[i][0], curves[i][1]);
            uint256 lo = _smallestAccepted(ann, gamma);
            (uint256 d, bool ok) = h.tryGetD(ann, gamma, HI, lo);
            assertTrue(ok, "the smallest accepted balance");
            assertEq(lo * WAD / d, _lowerShare(gamma), "its share of D is exactly the band's lower edge");
            assertLt(HI * WAD / d, _upperShare(gamma), "the larger balance is inside the band: the lower edge binds");

            assertGe((lo - 1) * WAD / HI, MIN_X_RATIO, "one wei under it still clears the ratio floor");
            (uint256 under, bool okUnder) = h.tryGetD(ann, gamma, HI, lo - 1);
            assertFalse(okUnder, "one wei under the band");
            assertEq(under, 0, "relative geometry fails as zero, never as a solved value");
            (under, okUnder) = h.tryGetD(ann, gamma, lo - 1, HI);
            assertFalse(okUnder, "on either side");
            assertEq(under, 0);
            (under, okUnder) = h.tryGetDSeeded(ann, gamma, HI, lo - 1, d);
            assertFalse(okUnder, "whatever the seed");
            assertEq(under, 0);
            (under, okUnder) = h.tryGetDVerified(ann, gamma, HI, lo - 1, d);
            assertFalse(okUnder, "whatever the checkpoint");
            assertEq(under, 0);
        }
    }

    function test_tryGetD_theBandsLowerEdgeRisesWithGammaAboveTheKnee() public pure {
        assertEq(_lowerShare(MIN_GAMMA), 5e15);
        assertEq(_lowerShare(MAX_GAMMA_SMALL), 5e15);
        assertEq(_lowerShare(MAX_GAMMA), MAX_GAMMA / 4);
        assertEq(_upperShare(MAX_GAMMA_SMALL), 50e18);
        assertEq(_upperShare(MAX_GAMMA), 5e18);
    }
}
