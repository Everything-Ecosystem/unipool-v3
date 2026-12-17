// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_D, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";

contract SeededGuardsHarness {
    function coldY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function seededY(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 seed)
        external
        pure
        returns (uint256 y, bool ok)
    {
        return CryptoSwapMath._tryGetYSeeded(ann, gamma, x, d, seed);
    }

    function dOf(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d, bool ok) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }
}

/// @notice Regression tests for the two cold-seed restart guards in {CryptoSwapMath._newtonYStep} (and the seed
/// pre-check in {CryptoSwapMath._tryGetYSeeded}) that only a WARM seed can reach — the cold seed starts at K0 = 1
/// and descends, so the reference `newton_y` never meets either:
/// - K0 == 1 + gamma is a false fixed point of the step (a pole in the derivative estimate collapses the step under
///   the acceptance tolerance), one-sided: from above every iterate crawls onto it, from just below the seed is
///   accepted without moving. Unguarded, a seed within ±3e10 wei of `(1 + gamma)·D²/(4x)` is returned as-is, 1%
///   (balanced), 16% (3:1) and 43% (20:1) off the true root, and the post-solve `y/D` band does not catch it.
/// - just above the zero-derivative point, `fPrime = yfPrime / y` truncates to zero and the three divisions by it
///   panic (0x12). At D = 1e24: a ~5k-integer band ~1% below the root, near balance only.
contract CryptoSwapMathSeededGuardsTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;

    uint256 constant ANN = 100 * 4 * 10_000;

    uint256 constant GAMMA = 1e16;

    SeededGuardsHarness internal h;

    uint256 internal constant X = 1.2e24;

    uint256 internal constant D = 2e24;

    uint256 internal constant COLD_Y = 803_794_936_043_707_638_278_202;

    uint256 internal constant LAST_SEED_WHOSE_K0_FLOORS_TO_ZERO = 833_333;

    uint256 internal constant STEEP_GAMMA = 1e17;

    uint256 internal constant STEEP_X = 1e17;

    uint256 internal constant STEEP_D = 1e18;

    uint256 internal constant STEEP_COLD_Y = 1_056_665_900_425_749_980;

    uint256 internal constant SMALL_D = 1e18;

    uint256 internal constant SMALL_COLD_Y = 249_999_463_057_474_702;

    uint256 internal constant FIRST_SEED_OVERFLOWING_THE_K0_GATE = 1 << 254;

    function setUp() public {
        h = new SeededGuardsHarness();
    }

    /* ─────────────────────────── helpers */

    /// @dev `K0 = 4·x·y/D² == 1 + gamma  ⇒  y = (1 + gamma)·D²/(4x)`.
    function _ySingular(uint256 x, uint256 d) internal pure returns (uint256) {
        uint256 onePlusGamma = WAD + GAMMA;
        return onePlusGamma.fullMulDiv(d, 4 * x).fullMulDiv(d, WAD);
    }

    /// @dev The solver's own acceptance tolerance ({CryptoSwapMath._tryGetY}'s `convergenceLimit` plus `y/1e14`).
    function _tol(uint256 x, uint256 d, uint256 y) internal pure returns (uint256) {
        return FixedPointMathLib.max(FixedPointMathLib.max(x, d) / 1e14, 100) + y / 1e14;
    }

    function _assertSeedLandsOnRoot(uint256 x, uint256 d, uint256 seed, string memory label) internal view {
        (uint256 yCold, bool okCold) = h.coldY(ANN, GAMMA, x, d);
        assertTrue(okCold, "cold reference solvable");
        (uint256 ySeeded, bool okSeeded) = h.seededY(ANN, GAMMA, x, d, seed);
        assertTrue(okSeeded, label);
        uint256 diff = ySeeded > yCold ? ySeeded - yCold : yCold - ySeeded;
        assertLe(diff, _tol(x, d, yCold), label);
    }

    function _singularSeedsLandOnRoot(uint256 x, uint256 d) internal view {
        uint256 ySing = _ySingular(x, d);
        uint256[8] memory deltas = [uint256(0), 1e9, 1e10, 3e10, 1e11, 1e13, 1e15, 1e17];
        for (uint256 k = 0; k < deltas.length; k++) {
            _assertSeedLandsOnRoot(x, d, ySing + deltas[k], "seed above the K0 == 1 + gamma point");
            if (deltas[k] != 0) {
                _assertSeedLandsOnRoot(x, d, ySing - deltas[k], "seed below the K0 == 1 + gamma point");
            }
        }
    }

    /* ─────────────────────────── K0 == 1 + gamma false fixed
    point */

    /// @notice Seeds within ±1e11 wei of the singular `y` land on the cold root on balanced, 3:1 (both sides) and
    /// 20:1 pools; unguarded, they were returned as-is.
    function test_singularSeeds_landOnColdRoot() public view {
        (uint256 d, bool ok) = h.dOf(ANN, GAMMA, 3e24, 1e24);
        assertTrue(ok, "3:1 pool solvable");
        _singularSeedsLandOnRoot(1e24, d);
        _singularSeedsLandOnRoot(3e24, d);

        (d, ok) = h.dOf(ANN, GAMMA, 1e24, 1e24);
        assertTrue(ok, "balanced pool solvable");
        _singularSeedsLandOnRoot(1e24, d);

        (d, ok) = h.dOf(ANN, GAMMA, 20e24, 1e24);
        assertTrue(ok, "20:1 pool solvable");
        _singularSeedsLandOnRoot(1e24, d);
    }

    /// @notice Any seed within ±1e17 wei of the singular `y` (the crawl basin above it spans ~1e16 at y ≈ 1e24), on
    /// any pool ratio in [1:20, 20:1], lands on the cold root (or fails exactly where the cold solve fails).
    function testFuzz_seedNearSingularity_landsOnColdRoot(uint256 ratioBps, int256 delta) public view {
        ratioBps = bound(ratioBps, 500, 200_000);
        delta = bound(delta, -1e17, 1e17);
        uint256 x0 = 1e24;
        uint256 x1 = x0.fullMulDiv(ratioBps, 10_000);
        (uint256 d, bool okD) = h.dOf(ANN, GAMMA, x0, x1);
        vm.assume(okD && d >= MIN_D && d <= MAX_D);

        uint256[2] memory xs = [x0, x1];
        for (uint256 i = 0; i < 2; i++) {
            uint256 ySing = _ySingular(xs[i], d);
            uint256 seed = delta >= 0 ? ySing + uint256(delta) : ySing - uint256(-delta);
            (uint256 yCold, bool okCold) = h.coldY(ANN, GAMMA, xs[i], d);
            (uint256 ySeeded, bool okSeeded) = h.seededY(ANN, GAMMA, xs[i], d, seed);
            assertEq(okSeeded, okCold, "ok parity");
            if (!okCold) continue;
            uint256 diff = ySeeded > yCold ? ySeeded - yCold : yCold - ySeeded;
            assertLe(diff, _tol(xs[i], d, yCold), "near-singular seed lands on the cold root");
        }
    }

    /* ─────────────────────────── fPrime == 0 band */

    /// @notice Seeds inside the band where the derivative estimate truncates to zero converge instead of panicking
    /// with a division by zero. The band edges are measured (D = 1e24, x/D = 0.5 and 0.474).
    function test_fPrimeZeroBandSeeds_converge() public view {
        uint256 d = 1e24;
        uint256[2] memory xs = [uint256(500e21), 474e21];
        uint256[2] memory bandStart = [uint256(494_895_765_191_800_523_401_615), 519_041_464_768_974_300_360_103];
        uint256[2] memory bandWidth = [uint256(4951), 6655];
        for (uint256 i = 0; i < 2; i++) {
            _assertSeedLandsOnRoot(xs[i], d, bandStart[i], "band start");
            _assertSeedLandsOnRoot(xs[i], d, bandStart[i] + bandWidth[i] / 2, "band middle");
            _assertSeedLandsOnRoot(xs[i], d, bandStart[i] + bandWidth[i] - 1, "band end");
        }
    }

    function _dustTol(uint256 y) internal pure returns (uint256) {
        return FixedPointMathLib.max(FixedPointMathLib.max(X, D) / 1e14, 100) + y / 1e14;
    }

    function test_tryGetYSeeded_seedWhoseK0FloorsToZeroRevertsAndOneWeiMoreLandsOnTheColdRoot() public {
        (uint256 yCold, bool okCold) = h.coldY(ANN, GAMMA, X, D);
        assertTrue(okCold);
        assertEq(yCold, COLD_Y);

        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.seededY(ANN, GAMMA, X, D, LAST_SEED_WHOSE_K0_FLOORS_TO_ZERO);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.seededY(ANN, GAMMA, X, D, 1);

        (uint256 y, bool ok) = h.seededY(ANN, GAMMA, X, D, LAST_SEED_WHOSE_K0_FLOORS_TO_ZERO + 1);
        assertTrue(ok);
        assertEq(y, COLD_Y);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_tryGetYSeeded_everySeedWhoseK0FloorsToZeroReverts(uint256 seed) public {
        seed = bound(seed, 1, LAST_SEED_WHOSE_K0_FLOORS_TO_ZERO);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.seededY(ANN, GAMMA, X, D, seed);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_tryGetYSeeded_everySeedFromTheK0FloorUpLandsOnTheColdRoot(uint256 seed, uint256 bits)
        public
        view
    {
        bits = bound(bits, 20, 256);
        uint256 top = bits == 256 ? type(uint256).max : (uint256(1) << bits) - 1;
        seed = bound(seed, LAST_SEED_WHOSE_K0_FLOORS_TO_ZERO + 1, top);
        (uint256 y, bool ok) = h.seededY(ANN, GAMMA, X, D, seed);
        assertTrue(ok);
        uint256 diff = y > COLD_Y ? y - COLD_Y : COLD_Y - y;
        assertLe(diff, _dustTol(COLD_Y));
    }

    function test_tryGetYSeeded_zeroK0SeedThatTheHalvingStepTakesFirstLandsOnTheColdRoot() public view {
        (uint256 yCold, bool okCold) = h.coldY(ANN, STEEP_GAMMA, STEEP_X, STEEP_D);
        assertTrue(okCold);
        assertEq(yCold, STEEP_COLD_Y);
        for (uint256 seed = 1; seed < 3; ++seed) {
            (uint256 y, bool ok) = h.seededY(ANN, STEEP_GAMMA, STEEP_X, STEEP_D, seed);
            assertTrue(ok);
            assertEq(y, STEEP_COLD_Y);
        }
    }

    function test_tryGetYSeeded_oneWeiSeedStallsUnderTheToleranceFloorAndIsRefusedWhereTheColdSolveAnswers()
        public
        view
    {
        (uint256 yCold, bool okCold) = h.coldY(MIN_A, MIN_GAMMA, SMALL_D, SMALL_D);
        assertTrue(okCold);
        assertEq(yCold, SMALL_COLD_Y);

        (uint256 y, bool ok) = h.seededY(MIN_A, MIN_GAMMA, SMALL_D, SMALL_D, 1);
        assertFalse(ok);
        assertEq(y, 0);

        (y, ok) = h.seededY(MIN_A, MIN_GAMMA, SMALL_D, SMALL_D, 2);
        assertTrue(ok);
        assertEq(y, SMALL_COLD_Y);
    }

    function test_tryGetYSeeded_seedOverflowingTheK0GateRevertsAndOneWeiLessGoesCold() public {
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.seededY(MIN_A, MIN_GAMMA, SMALL_D, SMALL_D, FIRST_SEED_OVERFLOWING_THE_K0_GATE);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.seededY(MIN_A, MIN_GAMMA, SMALL_D, SMALL_D, type(uint256).max);

        (uint256 y, bool ok) = h.seededY(MIN_A, MIN_GAMMA, SMALL_D, SMALL_D, FIRST_SEED_OVERFLOWING_THE_K0_GATE - 1);
        assertTrue(ok);
        assertEq(y, SMALL_COLD_Y);
    }
}

