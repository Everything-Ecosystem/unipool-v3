// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";

contract TryGetYBandEdgesHarness {
    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function getY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_) {
        y_ = CryptoSwapMath._getY(ann, gamma, x, d);
    }

    function tryGetYGas(uint256 ann, uint256 gamma, uint256 x, uint256 d) external view returns (uint256 gas_) {
        uint256 before = gasleft();
        CryptoSwapMath._tryGetY(ann, gamma, x, d);
        gas_ = before - gasleft();
    }
}

contract CryptoSwapMathTryGetYBandEdgesTest is Test {
    uint256 internal constant D = 2e24;
    uint256 internal constant X_PER_K0I_UNIT = D / (2 * WAD);

    TryGetYBandEdgesHarness internal h;

    function setUp() public {
        h = new TryGetYBandEdgesHarness();
    }

    function _curves() internal pure returns (uint256[2][5] memory curves_) {
        curves_ = [
            [uint256(4_000_000), uint256(1e16)],
            [MIN_A, MIN_GAMMA],
            [MAX_A, MAX_GAMMA_SMALL],
            [MIN_A, MAX_GAMMA],
            [MAX_A, MAX_GAMMA]
        ];
    }

    function _limMul(uint256 gamma) internal pure returns (uint256 limMul_) {
        limMul_ = 100 * WAD;
        if (gamma > MAX_GAMMA_SMALL) limMul_ = limMul_ * MAX_GAMMA_SMALL / gamma;
    }

    function _assertAccepted(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal view returns (uint256 y_) {
        bool ok;
        (y_, ok) = h.tryGetY(ann, gamma, x, d);
        assertTrue(ok, "accepted on the closed edge");
        assertGt(y_, 0);
        assertEq(h.getY(ann, gamma, x, d), y_, "the reverting form returns the same balance where the try form accepts");
    }

    function _assertRefused(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal {
        (uint256 y, bool ok) = h.tryGetY(ann, gamma, x, d);
        assertFalse(ok, "refused one step past the edge");
        assertEq(y, 0, "the x/D geometry fails as zero");
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.getY(ann, gamma, x, d);
    }

    function test_tryGetY_theColdSolveAcceptsBothEndsOfTheDomainOfDAndRefusesOneWeiPastEither() public {
        uint256[2][5] memory curves = _curves();
        for (uint256 k; k < curves.length; ++k) {
            (uint256 ann, uint256 gamma) = (curves[k][0], curves[k][1]);
            _assertAccepted(ann, gamma, MIN_D / 2, MIN_D);
            _assertAccepted(ann, gamma, MAX_D / 2, MAX_D);
            _assertRefused(ann, gamma, MIN_D / 2, MIN_D - 1);
            _assertRefused(ann, gamma, MAX_D / 2, MAX_D + 1);
            _assertRefused(ann, gamma, MAX_D / 2, type(uint256).max);
        }
    }

    function test_tryGetY_theDriftFloorIsInclusive_andOneWeiUnderItFailsAsZero() public {
        uint256[2][5] memory curves = _curves();
        for (uint256 k; k < curves.length; ++k) {
            (uint256 ann, uint256 gamma) = (curves[k][0], curves[k][1]);
            uint256 floorK0i = 10 ** 36 / _limMul(gamma);
            uint256 x = floorK0i * X_PER_K0I_UNIT;
            assertEq((2 * WAD) * x / D, floorK0i, "premise: the balance sits on the drift floor");
            assertEq((2 * WAD) * (x - 1) / D, floorK0i - 1, "premise: one wei under it is under the floor");
            _assertAccepted(ann, gamma, x, D);
            _assertRefused(ann, gamma, x - 1, D);
        }
    }

    function test_tryGetY_theDriftCeilingIsInclusive_andOneUnitOverItIsRefusedBeforeIterating() public {
        uint256[2][5] memory curves = _curves();
        for (uint256 k; k < curves.length; ++k) {
            (uint256 ann, uint256 gamma) = (curves[k][0], curves[k][1]);
            uint256 limMul = _limMul(gamma);
            uint256 onTheCeiling = (limMul + 1) * X_PER_K0I_UNIT - 1;
            assertEq((2 * WAD) * onTheCeiling / D, limMul, "premise: the largest balance on the drift ceiling");
            assertEq((2 * WAD) * (onTheCeiling + 1) / D, limMul + 1, "premise: one wei more is over it");
            _assertRefused(ann, gamma, onTheCeiling, D);
            _assertRefused(ann, gamma, onTheCeiling + 1, D);
            assertLt(
                h.tryGetYGas(ann, gamma, onTheCeiling + 1, D) * 4,
                h.tryGetYGas(ann, gamma, onTheCeiling, D),
                "the ceiling is inclusive: a balance on it is iterated and refused by the y/D band, one over it is not"
            );
        }
    }

    function _bandEdgeVectors() internal pure returns (uint256[3][3] memory vectors_) {
        vectors_ = [
            [uint256(4_000_000), uint256(1e16), uint256(36_961_372_887_175_255_132_538_305)],
            [MIN_A, MAX_GAMMA, uint256(7_842_688_635_076_445_887_510_764)],
            [MAX_A, MAX_GAMMA, uint256(1_905_411_197_156_718_109_372_650)]
        ];
    }

    function _assertAnyAcceptedShareInsideTheBand(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal {
        (uint256 y, bool ok) = h.tryGetY(ann, gamma, x, d);
        if (!ok) {
            assertEq(y, 0, "the x/D geometry fails as zero");
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.getY(ann, gamma, x, d);
            return;
        }
        assertGe(y * WAD / d, 10 ** 36 / 2 / _limMul(gamma), "an accepted share is at or above the band's lower edge");
        assertLe(y * WAD / d, _limMul(gamma) / 2, "an accepted share is at or below the band's upper edge");
        assertEq(h.getY(ann, gamma, x, d), y, "the reverting form returns the same balance where the try form accepts");
    }

    function test_tryGetY_theSolvedShareOnTheBandsLowerEdgeIsAccepted_andAnAcceptedNeighbourStaysInsideTheBand()
        public
    {
        uint256[3][3] memory vectors = _bandEdgeVectors();
        for (uint256 k; k < vectors.length; ++k) {
            (uint256 ann, uint256 gamma, uint256 x) = (vectors[k][0], vectors[k][1], vectors[k][2]);
            uint256 lowerShare = 10 ** 36 / 2 / _limMul(gamma);
            assertLe((2 * WAD) * (x + 1) / D, _limMul(gamma), "premise: both balances clear the drift ceiling");
            uint256 y = _assertAccepted(ann, gamma, x, D);
            assertEq(y * WAD / D, lowerShare, "the solved share sits exactly on the band's lower edge");
            _assertAnyAcceptedShareInsideTheBand(ann, gamma, x + 1, D);
        }
    }

    function test_tryGetY_onTheDriftFloorTheSolvedShareStaysUnderTheBandsUpperEdge() public view {
        uint256[2][5] memory curves = _curves();
        for (uint256 k; k < curves.length; ++k) {
            (uint256 ann, uint256 gamma) = (curves[k][0], curves[k][1]);
            uint256 x = 10 ** 36 / _limMul(gamma) * X_PER_K0I_UNIT;
            uint256 y = _assertAccepted(ann, gamma, x, D);
            assertLt(y * WAD / D, _limMul(gamma) / 2, "the largest balance the drift floor admits is under the band");
            assertLe(4 * x * y / D, D, "it keeps K0 <= 1, as every root does");
        }
    }
}
