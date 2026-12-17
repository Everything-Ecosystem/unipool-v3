// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../../src/libraries/UniPoolPairSweepPlan.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract TierTwoSnapHarness {
    function canonical(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256, bool)
    {
        return SweepPlan._canonicalInputToPriceForTest(c, isToken0Out, b);
    }
}

contract SweepTierTwoSnapTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant PRICE_SCALE = 2e18;
    uint128 internal constant VALUE = 2_000_000e18;

    TierTwoSnapHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new TierTwoSnapHarness();
    }

    function _balanced(uint256 excess) internal pure returns (CryptoSwapMath.CurveState memory c_) {
        uint256 ann = DefaultPairConfig.ANN;
        uint256 gamma = DefaultPairConfig.GAMMA;
        (uint256 d,) = CryptoSwapMath._tryGetD(ann, gamma, VALUE, VALUE);
        c_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: PRICE_SCALE,
            d: d,
            precision0: 1,
            precision1: 1,
            reserve0: VALUE + excess,
            reserve1: VALUE / 2 + excess
        });
    }

    function _product(CryptoSwapMath.CurveState memory c) internal pure returns (uint256 u_) {
        u_ = c.reserve0 * (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, 1e18);
    }

    function test_deciding_tierTwoSolve_snapsToTheTargetsCanonicalPoint() public view {
        CryptoSwapMath.CurveState memory onCurve = _balanced(0);
        CryptoSwapMath.CurveState memory above = _balanced(1);
        assertLe(_product(onCurve), onCurve.d.fullMulDiv(onCurve.d, 4), "the balanced point lies on the curve");
        assertGt(_product(above), above.d.fullMulDiv(above.d, 4), "one wei more on each side lies above the curve");
        for (uint256 i = 1; i <= 8; ++i) {
            uint256 b = PRICE_SCALE - PRICE_SCALE * i / 100;
            uint256 target = Sweep._targetPwad(b, PRICE_SCALE);
            (bool warmHit,,) =
                EffState.tryFastCanonical(onCurve.ann, onCurve.gamma, onCurve.d, target, false, _product(onCurve));
            (bool coldHit,,) =
                EffState.tryFastCanonical(above.ann, above.gamma, above.d, target, false, _product(above));
            assertTrue(warmHit, "tier 1 hits from the balanced point");
            assertFalse(coldHit, "tier 1 misses above the curve: the tier-2 solve positions");
            (uint256 inOnCurve, bool okOnCurve) = h.canonical(onCurve, true, b);
            (uint256 inAbove, bool okAbove) = h.canonical(above, true, b);
            assertTrue(okOnCurve && okAbove, "both position");
            assertEq(
                inAbove + above.reserve1,
                inOnCurve + onCurve.reserve1,
                "the deciding positioning lands on the target's canonical point, whichever tier solved it"
            );
        }
    }
}
