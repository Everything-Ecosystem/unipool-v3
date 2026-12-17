// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract PricingGuardBranchesHarness {
    function getDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256 dy_)
    {
        dy_ = CryptoSwapMath._getDy(st, i, j, dx);
    }

    function tryGetDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDy(st, i, j, dx);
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

    function getDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy)
        external
        pure
        returns (uint256 dx_)
    {
        dx_ = CryptoSwapMath._getDx(st, i, j, dy);
    }

    function getD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_) {
        d_ = CryptoSwapMath._getD(ann, gamma, x0, x1);
    }

    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function getXcp(uint256 d, uint256 priceScale) external pure returns (uint256 xcp_) {
        xcp_ = CryptoSwapMath._getXcp(d, priceScale);
    }
}

contract CryptoSwapMathPricingGuardBranchesTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant RESERVE0 = 2_000_000e18;
    uint256 internal constant RESERVE1 = 1_700_000e18;

    PricingGuardBranchesHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new PricingGuardBranchesHarness();
    }

    function _state(uint256 d) internal pure returns (CryptoSwapMath.CurveState memory st_) {
        st_ = CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: WAD,
            d: d,
            precision0: 1,
            precision1: 1,
            reserve0: RESERVE0,
            reserve1: RESERVE1
        });
    }

    function _fresh() internal view returns (CryptoSwapMath.CurveState memory st_) {
        st_ = _state(h.getD(ANN, GAMMA, RESERVE0, RESERVE1));
    }

    function _reserve(uint256 coin) internal pure returns (uint256 reserve_) {
        reserve_ = coin == 0 ? RESERVE0 : RESERVE1;
    }

    function _legsOutsideThePair() internal pure returns (uint256[2][6] memory legs_) {
        legs_ = [[uint256(0), 0], [uint256(1), 1], [uint256(2), 0], [uint256(0), 2], [uint256(2), 1], [uint256(1), 2]];
    }

    function test_getDx_cachedInvariantUnderTheReservesSolvesBelowTheInputBalance_revertsInvalidSolve() public {
        uint256 staleD = h.getD(ANN, GAMMA, RESERVE0 * 9 / 10, RESERVE1 * 9 / 10);
        CryptoSwapMath.CurveState memory stale = _state(staleD);
        CryptoSwapMath.CurveState memory fresh = _fresh();
        assertLt(staleD, fresh.d);
        for (uint256 i; i < 2; ++i) {
            uint256 dy = _reserve(1 - i) / 1000;
            (uint256 solved, bool ok) = h.tryGetY(ANN, GAMMA, _reserve(1 - i) - dy, staleD);
            assertTrue(ok, "premise: the stale curve solves the reduced balance");
            assertLt(solved, _reserve(i), "premise: under the input side's balance");

            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
            h.getDx(stale, i, 1 - i, dy);
            assertGt(h.getDx(fresh, i, 1 - i, dy), 0, "the reserves' own invariant prices the same leg");
        }
    }

    function test_tryGetDyOn_suppliedDAboveTheReservesSolvesAboveTheOutputBalance_isRefused() public view {
        uint256 oversized = h.getD(ANN, GAMMA, RESERVE0 * 11 / 10, RESERVE1 * 11 / 10);
        CryptoSwapMath.CurveState memory fresh = _fresh();
        assertGt(oversized, fresh.d);
        for (uint256 i; i < 2; ++i) {
            uint256 dx = _reserve(i) / 1000;
            (uint256 solved, bool okY) = h.tryGetY(ANN, GAMMA, _reserve(i) + dx, oversized);
            assertTrue(okY, "premise: the larger curve solves the grown balance");
            assertGt(solved, _reserve(1 - i), "premise: above the output side's balance");

            (uint256 dy, bool ok) = h.tryGetDyOn(fresh, i, 1 - i, dx, oversized);
            assertFalse(ok, "an output balance above the reserve is an inconsistent solve");
            assertEq(dy, 0);
            (dy, ok) = h.tryDyAtY(fresh, i, 1 - i, dx, solved);
            assertFalse(ok, "the same refusal on a supplied balance");
            assertEq(dy, 0);

            (dy, ok) = h.tryGetDyOn(fresh, i, 1 - i, dx, fresh.d);
            assertTrue(ok, "the reserves' own invariant prices the same leg");
            assertGt(dy, 0);
        }
    }

    function test_getDy_inputPastTheLiquidityLimitRevertsInvalidSolveWhereTheTryFormRefuses() public {
        CryptoSwapMath.CurveState memory fresh = _fresh();
        for (uint256 i; i < 2; ++i) {
            uint256 dx = 60 * fresh.d;
            (uint256 dy, bool ok) = h.tryGetDy(fresh, i, 1 - i, dx);
            assertFalse(ok, "the grown balance is past the solve's reach");
            assertEq(dy, 0);
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
            h.getDy(fresh, i, 1 - i, dx);
        }
    }

    function test_tryGetDy_revertsOnACoinOutsideThePairOrTheSameCoinTwice() public {
        CryptoSwapMath.CurveState memory fresh = _fresh();
        uint256[2][6] memory legs = _legsOutsideThePair();
        for (uint256 k; k < legs.length; ++k) {
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidCoin.selector);
            h.tryGetDy(fresh, legs[k][0], legs[k][1], 1e18);
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidCoin.selector);
            h.getDy(fresh, legs[k][0], legs[k][1], 1e18);
        }
    }

    function test_getDx_revertsOnACoinOutsideThePairOrTheSameCoinTwice() public {
        CryptoSwapMath.CurveState memory fresh = _fresh();
        uint256[2][6] memory legs = _legsOutsideThePair();
        for (uint256 k; k < legs.length; ++k) {
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidCoin.selector);
            h.getDx(fresh, legs[k][0], legs[k][1], 1e18);
        }
    }

    function test_getXcp_revertsOnAZeroPriceScale() public {
        assertEq(h.getXcp(2e24, 1), 1e42 / 1e9, "the smallest scale still prices");
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.getXcp(2e24, 0);
    }

    function test_getXcp_isDOverTwiceTheRootOfThePriceScale() public view {
        assertEq(h.getXcp(2e24, WAD), 1e24, "at par: half of D");
        assertEq(h.getXcp(2e24, 4e18), 5e23, "a scale of four halves it again");
        assertEq(h.getXcp(2e24, 25e16), 2e24, "a scale of a quarter doubles it");
        assertEq(h.getXcp(0, WAD), 0);

        uint256[3] memory scales = [uint256(2e18), 2000e18 + 777, 20_000];
        for (uint256 k; k < scales.length; ++k) {
            uint256 xcp = h.getXcp(2e24, scales[k]);
            assertApproxEqRel(xcp * xcp, 1e48 * WAD / scales[k], 1e9, "xcp squared times the scale is (D/2) squared");
        }
    }
}
