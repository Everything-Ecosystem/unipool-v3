// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../../src/libraries/UniPoolPairSweepPlan.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

/// @dev External boundary so `curveInputToPriceForTest` (an `internal` library fn) can be driven and its post-move
/// price checked. Builds a realistic 2-coin Curve V2 state (the default test config's `ann` and `gamma`,
/// a balanced 2:1 pool ⇒ price_scale 2e18, D solved on the value units), then runs the seam and applies the segment.
contract SweepSeamHarness {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;

    /// @dev Build the balanced 2:1 curve state (2M coin0 : 1M coin1, precision 1, the default test `ann`/`gamma`).
    function curve() public pure returns (CryptoSwapMath.CurveState memory st) {
        uint256 ann = 100 * 4 * 10_000; // DefaultPairConfig.ANN
        uint256 gamma = 1e16; // DefaultPairConfig.GAMMA
        uint256 r0 = 2_000_000e18;
        uint256 r1 = 1_000_000e18;
        uint256 priceScale = (r0 * WAD) / r1; // 2e18 (value units balanced at genesis)
        uint256 value0 = r0;
        uint256 value1 = (r1).fullMulDiv(priceScale, WAD);
        uint256 d = CryptoSwapMath._getD(ann, gamma, value0, value1);
        st = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: 1,
            precision1: 1,
            reserve0: r0,
            reserve1: r1
        });
    }

    /// @dev The WAD spot (coin0/coin1) of a memory curve — same transform as {UniPoolPairPriceEma._spotPriceWad}.
    function spotWad(CryptoSwapMath.CurveState memory c) public pure returns (uint256) {
        uint256 x0 = c.reserve0 * c.precision0;
        uint256 x1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        uint256 getP = CryptoSwapMath._getP(c.ann, c.gamma, x0, x1, c.d);
        return getP.fullMulDiv(c.priceScale, WAD);
    }

    /// @dev Run the seam for a target tick `B` and (if reachable) APPLY the resulting net input on the correct side,
    /// returning the post-move WAD spot + netIn + ok. This is exactly the segment move the sweep performs to reach a
    /// tick (fee-free here, matching the seam's net-basis).
    function reachTick(bool isToken0Out, int24 tick)
        external
        pure
        returns (uint256 postSpot, uint256 netIn, bool ok, uint256 targetB)
    {
        CryptoSwapMath.CurveState memory c = curve();
        targetB = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        (netIn, ok) = SweepPlan._curveInputToPriceForTest(c, isToken0Out, targetB);
        if (!ok || netIn == 0) {
            return (spotWad(c), netIn, ok, targetB);
        }
        // apply the net segment on the IN coin and price the OUT coin with getDy (the sweep's exact move).
        uint256 inCoin = isToken0Out ? 1 : 0;
        uint256 outCoin = isToken0Out ? 0 : 1;
        uint256 outAmt = CryptoSwapMath._getDy(c, inCoin, outCoin, netIn);
        if (inCoin == 0) {
            c.reserve0 += netIn;
            c.reserve1 -= outAmt;
        } else {
            c.reserve1 += netIn;
            c.reserve0 -= outAmt;
        }
        postSpot = spotWad(c);
    }
}

/// @title Unit test for the Curve V2 residual seam `_curveInputToPrice`.
/// @notice Proves the seam (reconstruct + convert) lands the post-move Curve V2 spot within tolerance of the target
/// `B`, on the SOLVENCY-CORRECT side per direction (falling: spot moves to `<= B` so the falling tick is reached;
/// rising:
/// spot moves to `>= B`), and cleanly reports out-of-window targets as unreachable (`ok == false`) rather than
/// reverting.
contract SweepSeamTest is Test {
    using FixedPointMathLib for uint256;

    SweepSeamHarness harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new SweepSeamHarness();
    }

    /// @dev Genesis spot of the harness curve is ~2 WAD (2:1). The spot tick (largest B <= spot) is ~69.
    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(harness.spotWad(harness.curve()), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    /// @notice FALLING seam: a token0-out (spot-falling) target B just below spot ⇒ the seam moves the price to reach
    /// B, landing at spot <= B (debt-favouring: never short of the tick) within a tight tolerance.
    function test_fallingSeamReachesTickFromAbove() public view {
        int24 tick = _spotTick(); // B(tick) <= spot ⇒ falling reaches it
        (uint256 postSpot, uint256 netIn, bool ok, uint256 b) = harness.reachTick(true, tick);
        assertTrue(ok, "falling target in range");
        assertGt(netIn, 0, "a segment is needed to fall to B");
        // reached: post spot is AT-OR-BELOW B (the falling tick is reached, not undershot). Tolerance for the 1-wei
        // reconstruct bracket + getDy floor.
        assertLe(postSpot, b + b / 1e6, "falling seam reached B (spot <= B within tol)");
        // and it did not overshoot wildly: still within ~0.5% below B (a single-tick move).
        assertGe(postSpot + b / 200, b, "falling seam did not overshoot far past B");
    }

    /// @notice RISING seam: a token1-out (spot-rising) target B just above spot ⇒ the seam moves the price up to
    /// reach
    /// B, landing at spot >= B (credit-favouring: never short of the tick) within a tight tolerance.
    function test_risingSeamReachesTickFromBelow() public view {
        int24 tick = _spotTick() + 1; // B(tick) > spot ⇒ rising reaches it
        (uint256 postSpot, uint256 netIn, bool ok, uint256 b) = harness.reachTick(false, tick);
        assertTrue(ok, "rising target in range");
        assertGt(netIn, 0, "a segment is needed to rise to B");
        assertGe(postSpot + b / 1e6, b, "rising seam reached B (spot >= B within tol)");
        assertLe(postSpot, b + b / 200, "rising seam did not overshoot far past B");
    }

    /// @notice A target already reached in the sweep direction yields a ZERO segment (no move): a falling target ABOVE
    /// spot (price already below it) needs no input.
    function test_zeroSegmentWhenAlreadyPastTarget() public view {
        // a tick ABOVE spot is "already reached" for a FALLING sweep (spot is already below that higher B): netIn 0.
        int24 tickAboveSpot = _spotTick() + 3;
        (, uint256 netIn, bool ok,) = harness.reachTick(true, tickAboveSpot);
        assertTrue(ok, "in range");
        assertEq(netIn, 0, "falling: no segment needed for a target already above spot");
    }

    /// @notice An out-of-window target (far beyond the reconstruction's representable price bracket) is reported
    /// unreachable (`ok == false`) with a clean zero, NOT a revert — the sweep leaves that tick resting.
    function test_outOfWindowReportsUnreachableNoRevert() public view {
        // MAX_TICK's B is astronomically far above spot ⇒ beyond the [D/64, 4D] reconstruction bracket.
        (uint256 postSpot, uint256 netIn, bool ok,) = harness.reachTick(false, OnePercentGrid.MAX_TICK);
        assertFalse(ok, "far-out target reported unreachable");
        assertEq(netIn, 0, "unreachable means zero segment");
        assertGt(postSpot, 0, "no revert; spot readable");

        // likewise a MIN_TICK target for a falling sweep is out of the low end of the bracket.
        (, uint256 netIn2, bool ok2,) = harness.reachTick(true, OnePercentGrid.MIN_TICK);
        assertFalse(ok2, "far-low target reported unreachable");
        assertEq(netIn2, 0, "unreachable means zero segment (low end)");
    }
}
