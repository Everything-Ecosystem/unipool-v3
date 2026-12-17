// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    A_MULTIPLIER,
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
import { BigSign } from "../../utils/BigSign.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract UnitSpotAndSweepTailHarness {
    function getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256 p_) {
        p_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }

    function getPUnit(uint256 gamma, uint256 nnag2, uint256 k0, uint256 u0, uint256 u1)
        external
        pure
        returns (uint256 p_)
    {
        p_ = CryptoSwapMath._getPUnit(gamma, nnag2, k0, u0, u1);
    }

    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function tryGetYAnalytic(uint256 ann, uint256 gamma, uint256 x, uint256 d)
        external
        pure
        returns (uint256 y_, bool ok_)
    {
        (y_, ok_) = CryptoSwapMath.tryGetYAnalytic(ann, gamma, x, d);
    }

    function getYAnalytic(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_) {
        y_ = CryptoSwapMath.getYAnalytic(ann, gamma, x, d);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._trySolveReserveD(st);
    }

    function tryGetDyOn(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 reserveD)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDyOn(st, i, j, dx, reserveD);
    }

    function tryDyAtY(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 y)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath._tryDyAtY(st, i, j, dx, y);
    }
}

contract CryptoSwapMathUnitSpotAndSweepTailTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant CERTIFIABLE_SHARE = 1 << 40;
    uint256 internal constant UNIT_TOLERANCE_DEN = 1e7;

    UnitSpotAndSweepTailHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new UnitSpotAndSweepTailHarness();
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

    function _unitPoint(uint256 ann, uint256 gamma, uint256 k0) internal pure returns (uint256 low_, uint256 high_) {
        uint256 g1k0 = gamma + WAD - k0;
        uint256 excess = (WAD - k0).fullMulDiv(g1k0, gamma).fullMulDiv(g1k0, gamma);
        uint256 sigma = WAD + excess.fullMulDiv(A_MULTIPLIER * WAD, ann * k0);
        uint256 root = FixedPointMathLib.sqrtWad(sigma.fullMulDiv(sigma, WAD) - k0);
        high_ = (sigma + root) / 2;
        low_ = k0.fullMulDiv(WAD, 4 * high_);
    }

    function _assertUnitSpotIsTheSpot(uint256 ann, uint256 gamma, uint256 k0, uint256 d)
        internal
        view
        returns (bool sampled_)
    {
        (uint256 low, uint256 high) = _unitPoint(ann, gamma, k0);
        if (low < CERTIFIABLE_SHARE) return false;
        uint256 nnag2 = ann.fullMulDiv(gamma * gamma, A_MULTIPLIER);
        uint256 x0 = low.fullMulDiv(d, WAD);
        uint256 x1 = high.fullMulDiv(d, WAD);
        uint256 scarce0 = h.getP(ann, gamma, x0, x1, d);
        uint256 scarce1 = h.getP(ann, gamma, x1, x0, d);
        assertApproxEqAbs(
            h.getPUnit(gamma, nnag2, k0, low, high), scarce0, scarce0 / UNIT_TOLERANCE_DEN + 2, "coin0 scarce"
        );
        assertApproxEqAbs(
            h.getPUnit(gamma, nnag2, k0, high, low), scarce1, scarce1 / UNIT_TOLERANCE_DEN + 2, "coin1 scarce"
        );
        sampled_ = true;
    }

    function test_getPUnit_equalsGetPOnThePointScaledByAnyInvariant() public view {
        uint256[2][7] memory curves = _curves();
        uint256[13] memory k0s = [
            WAD - 1,
            WAD - 1e3,
            WAD - 1e6,
            WAD - 1e9,
            WAD - 1e12,
            WAD - 1e14,
            999e15,
            99e16,
            9e17,
            5e17,
            1e17,
            1e15,
            1e13
        ];
        uint256[4] memory invariants = [MIN_D, 1e24, 1e30, MAX_D];
        for (uint256 i; i < curves.length; ++i) {
            uint256 sampled;
            for (uint256 k; k < k0s.length; ++k) {
                for (uint256 m; m < invariants.length; ++m) {
                    if (_assertUnitSpotIsTheSpot(curves[i][0], curves[i][1], k0s[k], invariants[m])) ++sampled;
                }
            }
            assertGe(sampled, 8, "every curve was sampled from the peg outward on every invariant");
        }
    }

    function test_getPUnit_isOneAtThePegAndMovesWithTheScarceCoin() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            uint256 nnag2 = curves[i][0].fullMulDiv(curves[i][1] * curves[i][1], A_MULTIPLIER);
            assertEq(h.getPUnit(curves[i][1], nnag2, WAD, WAD / 2, WAD / 2), WAD, "the peg prices at par");
            (uint256 low, uint256 high) = _unitPoint(curves[i][0], curves[i][1], 5e17);
            assertLt(h.getPUnit(curves[i][1], nnag2, 5e17, low, high), WAD, "coin0 scarce: coin1 is cheap");
            assertGt(h.getPUnit(curves[i][1], nnag2, 5e17, high, low), WAD, "coin1 scarce: coin1 is dear");
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_getPUnit_equalsGetPOnTheScaledPoint(uint256 annSeed, uint256 gammaSeed, uint256 k0, uint256 d)
        public
        view
    {
        uint256 ann = FixedPointMathLib.max(bound(annSeed, MIN_A, MAX_A) >> (annSeed % 17), MIN_A);
        uint256 gamma = FixedPointMathLib.max(bound(gammaSeed, MIN_GAMMA, MAX_GAMMA) >> (gammaSeed % 25), MIN_GAMMA);
        k0 = FixedPointMathLib.max(bound(k0, 1e12, WAD - 1) >> (k0 % 20), 1e12);
        d = FixedPointMathLib.max(bound(d, MIN_D, MAX_D) >> (d % 50), MIN_D);
        bool sampled;
        for (uint256 i; i < 64 && !sampled; ++i) {
            sampled = _assertUnitSpotIsTheSpot(ann, gamma, k0, d);
            k0 = WAD - (WAD - k0) / 4;
        }
        assertTrue(sampled, "toward the peg every curve holds a point with both shares above the floor");
    }

    function _state(uint256 priceScale, uint256 precision0, uint256 precision1, uint256 reserve0, uint256 reserve1)
        internal
        view
        returns (CryptoSwapMath.CurveState memory st_)
    {
        st_ = CryptoSwapMath.CurveState({
            ann: DefaultPairConfig.ANN,
            gamma: DefaultPairConfig.GAMMA,
            priceScale: priceScale,
            d: 0,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
        bool ok;
        (st_.d, ok) = h.trySolveReserveD(st_);
        assertTrue(ok, "the state prices");
    }

    function _value(CryptoSwapMath.CurveState memory st, uint256 coin, uint256 raw)
        internal
        pure
        returns (uint256 value_)
    {
        value_ = coin == 0 ? raw * st.precision0 : (raw * st.precision1).fullMulDiv(st.priceScale, WAD);
    }

    function _assertTailPaysTheLeg(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dx) internal view {
        uint256 reserveIn = i == 0 ? st.reserve0 : st.reserve1;
        (uint256 solved, bool okY) = h.tryGetY(st.ann, st.gamma, _value(st, i, reserveIn + dx), st.d);
        assertTrue(okY);
        (uint256 onD, bool okOnD) = h.tryGetDyOn(st, i, 1 - i, dx, st.d);
        assertTrue(okOnD);
        assertGt(onD, 0);
        (uint256 atY, bool okAtY) = h.tryDyAtY(st, i, 1 - i, dx, solved);
        assertTrue(okAtY);
        assertEq(atY, onD, "the tail on the solved balance pays what the leg on the invariant pays");
    }

    function _assertSweepTailPaysTheLeg(CryptoSwapMath.CurveState memory st) internal view {
        for (uint256 i; i < 2; ++i) {
            uint256 reserveIn = i == 0 ? st.reserve0 : st.reserve1;
            _assertTailPaysTheLeg(st, i, reserveIn / 97_001);
            _assertTailPaysTheLeg(st, i, reserveIn / 131);
            _assertTailPaysTheLeg(st, i, reserveIn / 13);
            uint256 heldOut = _value(st, 1 - i, i == 0 ? st.reserve1 : st.reserve0);
            (uint256 refused, bool ok) = h.tryDyAtY(st, i, 1 - i, 1, heldOut + 1);
            assertFalse(ok, "a balance above the output side's holding is refused");
            assertEq(refused, 0);
        }
    }

    function test_tryDyAtY_paysWhatTryGetDyOnPaysOnTheBalanceItSolves() public view {
        _assertSweepTailPaysTheLeg(_state(WAD, 1, 1, 2_000_000e18, 1_700_000e18));
        _assertSweepTailPaysTheLeg(_state(2000e18 + 777, 1e12, 1, 2_000_000e6, 900e18));
        _assertSweepTailPaysTheLeg(_state(5e17 + 13, 1, 1e10, 1_000_000e18, 2_100_000e8));
    }

    function _convergenceTolerance(uint256 x, uint256 d, uint256 y) internal pure returns (uint256 tolerance_) {
        tolerance_ = FixedPointMathLib.max(FixedPointMathLib.max(x, d), y) / 1e14;
        if (tolerance_ < 100) tolerance_ = 100;
    }

    function _assertAnalyticIsTheColdSolve(uint256 ann, uint256 gamma, uint256 x, uint256 d)
        internal
        view
        returns (bool solved_)
    {
        (uint256 cold, bool okCold) = h.tryGetY(ann, gamma, x, d);
        (uint256 analytic, bool okAnalytic) = h.tryGetYAnalytic(ann, gamma, x, d);
        assertEq(okAnalytic, okCold, "the same verdict");
        if (!okCold) {
            assertEq(analytic, 0);
            return false;
        }
        uint256 tolerance = _convergenceTolerance(x, d, cold);
        assertApproxEqAbs(analytic, cold, 2 * tolerance, "the same balance up to the solve's tolerance");
        assertGe(BigSign.signF(ann, gamma, x, analytic + tolerance, d), 0, "the exact balance is not above it");
        assertLe(BigSign.signF(ann, gamma, x, analytic - tolerance, d), 0, "the exact balance is not under it");
        assertEq(h.getYAnalytic(ann, gamma, x, d), analytic, "the reverting door agrees");
        solved_ = true;
    }

    function test_tryGetYAnalytic_thePublicDoorAnswersTheColdSolveWithinItsTolerance() public view {
        uint256[2][7] memory curves = _curves();
        uint256[8] memory shares = [uint256(2e16), 6e16, 25e16, 49e16, 5e17, 8e17, 15e17, 3e18];
        for (uint256 i; i < curves.length; ++i) {
            uint256 solvedCount;
            for (uint256 k; k < shares.length; ++k) {
                if (_assertAnalyticIsTheColdSolve(curves[i][0], curves[i][1], 2e24 * shares[k] / WAD, 2e24)) {
                    ++solvedCount;
                }
            }
            assertGe(solvedCount, 4, "the curve was solved on both sides of the peg");
        }
    }

    function test_tryGetYAnalytic_thePublicDoorRefusesAsAValue_andTheRevertingDoorRevertsThere() public {
        uint256[2][4] memory refused =
            [[uint256(0), 2e24], [uint256(1e24), MIN_D - 1], [uint256(1e24), MAX_D + 1], [uint256(1e30), 2e24]];
        for (uint256 k; k < refused.length; ++k) {
            (uint256 y, bool ok) =
                h.tryGetYAnalytic(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, refused[k][0], refused[k][1]);
            assertFalse(ok, "outside the solve's domain");
            assertEq(y, 0);
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.getYAnalytic(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, refused[k][0], refused[k][1]);
        }
    }

    function test_tryGetYAnalytic_thePublicDoorRevertsOnACurveParameterPastItsRange() public {
        uint256[2][4] memory past = [
            [MIN_A - 1, uint256(DefaultPairConfig.GAMMA)],
            [MAX_A + 1, uint256(DefaultPairConfig.GAMMA)],
            [uint256(DefaultPairConfig.ANN), MIN_GAMMA - 1],
            [uint256(DefaultPairConfig.ANN), MAX_GAMMA + 1]
        ];
        for (uint256 k; k < past.length; ++k) {
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.tryGetYAnalytic(past[k][0], past[k][1], 1e24, 2e24);
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.getYAnalytic(past[k][0], past[k][1], 1e24, 2e24);
        }
    }
}
