// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_X,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { CryptoSwapReferenceVectors as Vectors } from "./CryptoSwapReferenceVectors.sol";

contract ReferenceModelHarness {
    function getD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_) {
        d_ = CryptoSwapMath._getD(ann, gamma, x0, x1);
    }

    function getY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_) {
        y_ = CryptoSwapMath._getY(ann, gamma, x, d);
    }

    function getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256 p_) {
        p_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }

    function tryGetDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 dxMin)
        external
        pure
        returns (uint256 dx_, bool ok_)
    {
        (dx_, ok_) = CryptoSwapMath.tryGetDx(st, i, j, dy, dxMin);
    }
}

contract ReferenceModelTest is Test {
    uint256 internal constant D_SHIFT = 60;
    uint256 internal constant D_WEI = 16;
    uint256 internal constant Y_SHIFT = 50;
    uint256 internal constant Y_WEI = 256;
    uint256 internal constant K0_FLOOR_WEI = 64;
    uint256 internal constant PRICE_RESOLUTION = 9e15;
    uint256 internal constant EDGE_PPM = 1e6;

    ReferenceModelHarness internal _harness;

    function setUp() public {
        placePinnedLibraries();
        _harness = new ReferenceModelHarness();
    }

    function test_getD_staysWithinTheRootWindowOfTheExactInvariant() public view {
        Vectors.InvariantVector[] memory vectors = Vectors._invariantVectors();
        assertGe(vectors.length, 250);
        for (uint256 i; i < vectors.length; ++i) {
            Vectors.InvariantVector memory vector = vectors[i];
            uint256 d = _harness.getD(vector.ann, vector.gamma, vector.x0, vector.x1);
            uint256 window = (d >> D_SHIFT) + D_WEI;
            assertGe(d + window, vector.dCeil, _at("D is under its window of the exact root", i));
            assertLe(d, vector.dFloor + window, _at("D is over its window of the exact root", i));
        }
    }

    function test_getP_bracketsTheExactMarginalPriceAroundTheExactInvariant() public view {
        Vectors.InvariantVector[] memory vectors = Vectors._invariantVectors();
        assertGe(vectors.length, 250);
        for (uint256 i; i < vectors.length; ++i) {
            Vectors.InvariantVector memory vector = vectors[i];
            uint256 under = _harness.getP(vector.ann, vector.gamma, vector.x0, vector.x1, vector.dFloor - K0_FLOOR_WEI);
            uint256 over = _harness.getP(vector.ann, vector.gamma, vector.x0, vector.x1, vector.dCeil);
            uint256 slack = vector.priceCeil / PRICE_RESOLUTION + 2;
            assertLe(
                FixedPointMathLib.min(under, over),
                vector.priceFloor + slack,
                _at("both prices around the exact root are over the exact price", i)
            );
            assertGe(
                FixedPointMathLib.max(under, over) + slack,
                vector.priceCeil,
                _at("both prices around the exact root are under the exact price", i)
            );
        }
    }

    function test_getY_staysWithinTheColdBalanceWindowOfTheExactBalance() public view {
        Vectors.BalanceVector[] memory vectors = Vectors._balanceVectors();
        assertGe(vectors.length, 250);
        for (uint256 i; i < vectors.length; ++i) {
            Vectors.BalanceVector memory vector = vectors[i];
            uint256 y = _harness.getY(vector.ann, vector.gamma, vector.x, vector.d);
            uint256 window = (FixedPointMathLib.max(FixedPointMathLib.max(vector.x, vector.d), y) >> Y_SHIFT) + Y_WEI;
            assertGe(y + window, vector.yCeil, _at("y is under its window of the exact balance", i));
            assertLe(y, vector.yFloor + window, _at("y is over its window of the exact balance", i));
        }
    }

    function test_tryGetDx_answersBetweenTheExactInputsOfTheSolveWindows() public view {
        Vectors.ExactOutVector[] memory vectors = Vectors._exactOutVectors();
        assertGe(vectors.length, 64);
        for (uint256 i; i < vectors.length; ++i) {
            Vectors.ExactOutVector memory vector = vectors[i];
            (uint256 dx, bool ok) = _harness.tryGetDx(_state(vector), vector.coinIn, 1 - vector.coinIn, vector.dy, 0);
            assertTrue(ok, _at("the output is reachable", i));
            assertGe(dx, vector.dxLow, _at("dx is under the exact input of the lowest solve", i));
            assertLe(dx, vector.dxHigh, _at("dx is over the exact input of the highest solve", i));
        }
    }

    function test_dVectors_reachEveryCornerOfTheAdmittedBox() public pure {
        Vectors.InvariantVector[] memory vectors = Vectors._invariantVectors();
        uint256 reached;
        for (uint256 i; i < vectors.length; ++i) {
            (bool isCorner, uint256 corner) = _corner(vectors[i]);
            if (isCorner) reached |= 1 << corner;
        }
        assertEq(reached, 0xffff, "MIN/MAX A x MIN/MAX gamma x either coin scarce at the band edge x smallest/largest");
    }

    function _corner(Vectors.InvariantVector memory vector) private pure returns (bool isCorner_, uint256 corner_) {
        if (vector.ann != MIN_A && vector.ann != MAX_A) return (false, 0);
        if (vector.gamma != MIN_GAMMA && vector.gamma != MAX_GAMMA) return (false, 0);
        (uint256 high, uint256 low) = vector.x0 > vector.x1 ? (vector.x0, vector.x1) : (vector.x1, vector.x0);
        uint256 edge = WAD * WAD / 2 / CryptoSwapMath._limMul(vector.gamma);
        if (low * WAD / vector.dCeil > edge + edge / EDGE_PPM) return (false, 0);
        bool smallest = vector.dCeil < MIN_D + MIN_D / EDGE_PPM;
        bool largest = high > MAX_X - MAX_X / EDGE_PPM || vector.dCeil > MAX_D - MAX_D / EDGE_PPM;
        if (!smallest && !largest) return (false, 0);
        isCorner_ = true;
        corner_ = (vector.ann == MAX_A ? 1 : 0) | (vector.gamma == MAX_GAMMA ? 2 : 0) | (vector.x0 > vector.x1 ? 4 : 0)
            | (largest ? 8 : 0);
    }

    function _state(Vectors.ExactOutVector memory vector) private pure returns (CryptoSwapMath.CurveState memory) {
        return CryptoSwapMath.CurveState({
            ann: vector.ann,
            gamma: vector.gamma,
            priceScale: vector.priceScale,
            d: 0,
            precision0: vector.precision0,
            precision1: vector.precision1,
            reserve0: vector.reserve0,
            reserve1: vector.reserve1
        });
    }

    function _at(string memory what, uint256 index) private pure returns (string memory message_) {
        message_ = string.concat(what, " (vector ", vm.toString(index), ")");
    }
}
