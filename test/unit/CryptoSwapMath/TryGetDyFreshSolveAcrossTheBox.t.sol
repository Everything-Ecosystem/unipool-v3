// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { StaleDResidualHarness } from "./StaleDResidual.t.sol";

contract CryptoSwapMathTryGetDyFreshSolveAcrossTheBoxTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant HI = 1e24;

    StaleDResidualHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new StaleDResidualHarness();
    }

    function _state(uint256[2] memory curve, uint256 priceScale, uint256 precision1, uint128 reserve0, uint128 reserve1)
        internal
        pure
        returns (CryptoSwapMath.CurveState memory st_, bool priced_)
    {
        uint256 x1 = (uint256(reserve1) * precision1).fullMulDiv(priceScale, WAD);
        uint256 d;
        (d, priced_) = CryptoSwapMath._tryGetD(curve[0], curve[1], reserve0, x1);
        st_ = CryptoSwapMath.CurveState({
            ann: curve[0],
            gamma: curve[1],
            priceScale: priceScale,
            d: d,
            precision0: 1,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _assertPaired(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dx) internal returns (bool ok_) {
        uint256 dy;
        (dy, ok_) = harness.tryGetDy(st, i, 1 - i, dx);
        if (!ok_) {
            assertEq(dy, 0, "a refused leg prices nothing");
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
            harness.getDy(st, i, 1 - i, dx);
            return false;
        }
        assertEq(dy, harness.getDy(st, i, 1 - i, dx), "the reverting form prices what the try form prices");
        assertLt(dy, i == 0 ? st.reserve1 : st.reserve0, "never the whole OUT reserve");
    }

    function _assertFreshSolveIsTheCachedOne(CryptoSwapMath.CurveState memory st) internal view {
        (uint256 freshD, bool solved) = harness.trySolveReserveD(st);
        assertTrue(solved, "the cached reserves are priceable");
        assertEq(freshD, st.d, "the fresh solve is the cold solve of the cached reserves");
    }

    function _assertPricesAsGetDy(CryptoSwapMath.CurveState memory st, uint256 divisor) internal {
        _assertFreshSolveIsTheCachedOne(st);
        assertTrue(_assertPaired(st, 0, st.reserve0 / divisor), "a priceable state prices a coin0 leg in its domain");
        assertTrue(_assertPaired(st, 1, st.reserve1 / divisor), "a priceable state prices a coin1 leg in its domain");
    }

    function _assertRefusedAsGetDy(CryptoSwapMath.CurveState memory st, uint256 dx) internal {
        (, bool solved) = harness.trySolveReserveD(st);
        assertFalse(solved, "the cached reserves are not priceable");
        for (uint256 i; i < 2; ++i) {
            (uint256 dy, bool ok) = harness.tryGetDy(st, i, 1 - i, dx);
            assertFalse(ok, "an unpriceable state refuses every leg");
            assertEq(dy, 0);
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
            harness.getDy(st, i, 1 - i, dx);
        }
    }

    function _corners() internal pure returns (uint256[2][5] memory curves_) {
        curves_ = [[ANN, GAMMA], [MIN_A, MIN_GAMMA], [MAX_A, MIN_GAMMA], [MIN_A, MAX_GAMMA], [MAX_A, MAX_GAMMA_SMALL]];
    }

    function test_tryGetDy_theSmallestPriceablePoolPricesAsGetDy_andOneWeiLessRefusesEveryLeg() public {
        uint256[2][5] memory curves = _corners();
        for (uint256 k; k < curves.length; ++k) {
            (CryptoSwapMath.CurveState memory st, bool priced) =
                _state(curves[k], WAD, 1, uint128(MIN_D / 2), uint128(MIN_D / 2));
            assertTrue(priced);
            assertEq(st.d, MIN_D, "premise: the invariant sits on the floor of its domain");
            _assertPricesAsGetDy(st, 1000);
            _assertPricesAsGetDy(st, 1e6);

            (st, priced) = _state(curves[k], WAD, 1, uint128(MIN_D / 2 - 1), uint128(MIN_D / 2 - 1));
            assertFalse(priced);
            _assertRefusedAsGetDy(st, MIN_D / 1000);
        }
    }

    function _smallestPriced(uint256[2] memory curve) internal pure returns (uint128 lo_) {
        uint256 refused = 1;
        lo_ = HI;
        while (lo_ - refused > 1) {
            uint256 mid = refused + (lo_ - refused) / 2;
            (, bool ok) = CryptoSwapMath._tryGetD(curve[0], curve[1], HI, mid);
            if (ok) lo_ = uint128(mid);
            else refused = mid;
        }
    }

    function test_tryGetDy_theMostImbalancedPriceablePoolPricesOnlyTheRestoringLeg_andOneWeiMoreImbalanceRefuses()
        public
    {
        uint256[2][5] memory curves = _corners();
        for (uint256 k; k < curves.length; ++k) {
            uint128 lo = _smallestPriced(curves[k]);
            (CryptoSwapMath.CurveState memory st, bool priced) = _state(curves[k], WAD, 1, HI, lo);
            assertTrue(priced);
            _assertFreshSolveIsTheCachedOne(st);
            assertTrue(_assertPaired(st, 1, lo), "the leg that restores balance prices");
            assertFalse(_assertPaired(st, 0, HI / 1000), "draining the scarce side past the band edge is refused");

            (st, priced) = _state(curves[k], WAD, 1, HI, lo - 1);
            assertFalse(priced);
            _assertRefusedAsGetDy(st, lo);
        }
    }

    function test_tryGetDy_offThePegAndAcrossDecimalsTheFreshSolveIsTheColdSolveOfTheValueUnits() public {
        uint256[2][5] memory curves = _corners();
        uint256[3] memory scales = [uint256(1e15), 2e18, 1e21];
        uint256[2] memory precisions = [uint256(1), 1e12];
        for (uint256 k; k < curves.length; ++k) {
            for (uint256 s; s < scales.length; ++s) {
                for (uint256 p; p < precisions.length; ++p) {
                    uint128 reserve1 = uint128(uint256(HI).fullMulDiv(WAD, scales[s] * precisions[p]));
                    (CryptoSwapMath.CurveState memory st, bool priced) =
                        _state(curves[k], scales[s], precisions[p], HI, reserve1 * 3 / 2);
                    assertTrue(priced, "a state near balance in value units is priceable");
                    _assertPricesAsGetDy(st, 1000);
                }
            }
        }
    }
}
