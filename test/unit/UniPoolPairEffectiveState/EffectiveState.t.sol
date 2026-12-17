// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairEffectiveState as E } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

/// @dev Exposes the pure library + curve math externally so reverts surface as test failures, mirroring the
/// harness pattern in the repo's PriceEma / ExecMath tests.
contract EffectiveStateHarness {
    error HarnessPriceOutOfRange();

    function reconstructForCredit(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        external
        pure
        returns (uint256, uint256)
    {
        (bool ok, uint256 x0, uint256 x1) = E._tryReconstructForCredit(ann, gamma, d, targetP);
        if (!ok) revert HarnessPriceOutOfRange();
        return (x0, x1);
    }

    function reconstructForDebt(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        external
        pure
        returns (uint256, uint256)
    {
        (bool ok, uint256 x0, uint256 x1) = E._tryReconstructForDebt(ann, gamma, d, targetP);
        if (!ok) revert HarnessPriceOutOfRange();
        return (x0, x1);
    }

    function tryReconstructForCredit(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        external
        pure
        returns (bool, uint256, uint256)
    {
        return E._tryReconstructForCredit(ann, gamma, d, targetP);
    }

    function tryReconstructForDebt(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        external
        pure
        returns (bool, uint256, uint256)
    {
        return E._tryReconstructForDebt(ann, gamma, d, targetP);
    }

    function window(uint256 ann, uint256 gamma, uint256 d) external pure returns (uint256 pLo, uint256 pHi) {
        (,, pLo, pHi) = E._canonicalBracket(ann, gamma, d);
    }

    function bracket(uint256 ann, uint256 gamma, uint256 d) external pure returns (E.Bracket memory) {
        return E.bracket(ann, gamma, d);
    }

    function priceAt(uint256 ann, uint256 gamma, uint256 d, uint256 x0) external pure returns (uint256) {
        uint256 x1 = CryptoSwapMath._getY(ann, gamma, x0, d);
        return CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }

    function getD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256) {
        return CryptoSwapMath._getD(ann, gamma, x0, x1);
    }

    function getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }
}

/**
 * @custom:feature EFFECTIVE Curve V2 state reconstruction from the lending price band.
 * @notice Proves the invariants of the numeric "price → reserves on the live D-invariant" reconstruction:
 *   - AT-SPOT IDENTITY: target = live spot ⇒ effective state == live reserves (the s=0 anchor).
 *   - BAND ORDERING: p_dn <= mid <= p_up ⇒ effective x0 (and implied price) ordered the same way.
 *   - MONOTONICITY: higher target price ⇒ higher effective x0 / implied price.
 *   - NO REVERT across the representable price range; bisection always lands.
 *   - SOLVENCY DIRECTION: credit reconstruction never implies a price below target (collateral never over-valued);
 *     debt reconstruction never implies a price above target (debt never under-stated). Asserted as a DIRECTION,
 *     not a symmetric bound.
 */
contract TestUniPoolPairEffectiveState is Test {
    using FixedPointMathLib for uint256;

    // Curve params: A=100 (ann = 100·4·A_MULTIPLIER), gamma = 1e16 — the repo's UniPoolFactoryConstants defaults.
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant BPS = 10_000;

    EffectiveStateHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new EffectiveStateHarness();
    }

    /* ─────────────────────────── helpers
    ─────────────────────────── */

    /// @dev A live, in-domain value-unit reserve pair and its cached D, from a fuzzed ratio.
    function _liveState(uint256 r0, uint256 r1) internal pure returns (uint256 x0, uint256 x1, uint256 d) {
        // value-unit balances in a wide-but-safe band around 1e24; ratio kept inside the curve's MIN_X_RATIO.
        x0 = bound(r0, 1e22, 1e26);
        x1 = bound(r1, 1e22, 1e26);
        // keep the larger/smaller ratio comfortably inside the 1e-4 floor (use 1e-2)
        (uint256 hi, uint256 lo) = x0 >= x1 ? (x0, x1) : (x1, x0);
        if (lo < hi / 100) lo = hi / 100;
        (x0, x1) = x0 >= x1 ? (hi, lo) : (lo, hi);
        d = CryptoSwapMath._getD(ANN, GAMMA, x0, x1);
    }

    /* ─────────────────────── at-spot identity
    ────────────────────── */

    /// @custom:scenario s=0, target = live spot ⇒ reconstruction returns the live reserves (within tolerance).
    function testFuzz_atSpotIdentity(uint256 r0, uint256 r1) public view {
        (uint256 x0, uint256 x1, uint256 d) = _liveState(r0, r1);
        uint256 pSpot = CryptoSwapMath._getP(ANN, GAMMA, x0, x1, d);

        (uint256 ec0, uint256 ec1) = h.reconstructForCredit(ANN, GAMMA, d, pSpot);
        (uint256 ed0, uint256 ed1) = h.reconstructForDebt(ANN, GAMMA, d, pSpot);

        // effective x0 recovers the live x0 to bisection tolerance (relative); credit >= live >= debt by direction
        assertApproxEqRel(ec0, x0, 1e9, "credit x0 != live x0"); // 1e-9
        assertApproxEqRel(ed0, x0, 1e9, "debt x0 != live x0");
        assertGe(ec0, ed0, "credit x0 below debt x0");

        // and the reconstructed coin1 matches getY(live x0) which matches live x1 (Newton residual)
        assertApproxEqRel(ec1, x1, 1e9, "credit x1 != live x1");
        assertApproxEqRel(ed1, x1, 1e9, "debt x1 != live x1");
    }

    /* ───────────────────────── band ordering
    ─────────────────────── */

    /// @custom:scenario p_dn <= mid <= p_up ⇒ effective x0(p_dn) <= x0(mid) <= x0(p_up), implied prices ordered.
    function testFuzz_bandOrdering(uint256 r0, uint256 r1, uint16 spreadBps) public view {
        (uint256 x0, uint256 x1, uint256 d) = _liveState(r0, r1);
        uint256 mid = CryptoSwapMath._getP(ANN, GAMMA, x0, x1, d);
        uint256 s = bound(spreadBps, 0, 1000); // up to 10%

        uint256 pUp = mid * (BPS + s) / BPS;
        uint256 pDn = mid * (BPS - s) / BPS;

        // skip if the band falls outside the curve's representable price window (reconstruct would revert)
        (uint256 pLo, uint256 pHi) = h.window(ANN, GAMMA, d);
        if (pDn < pLo || pUp > pHi) return;

        (uint256 up0,) = h.reconstructForCredit(ANN, GAMMA, d, pUp);
        (uint256 m0,) = h.reconstructForCredit(ANN, GAMMA, d, mid);
        (uint256 dn0,) = h.reconstructForCredit(ANN, GAMMA, d, pDn);

        // x0 is monotone in target price (get_p increasing in x0)
        assertGe(up0, m0, "x0(p_up) < x0(mid)");
        assertGe(m0, dn0, "x0(mid) < x0(p_dn)");

        // implied prices are ordered the same way
        uint256 impUp = h.priceAt(ANN, GAMMA, d, up0);
        uint256 impDn = h.priceAt(ANN, GAMMA, d, dn0);
        assertGe(impUp, impDn, "implied price(p_up) < implied price(p_dn)");
    }

    /* ───────────────────────── monotonicity
    ──────────────────────── */

    /// @custom:scenario Higher target ⇒ higher effective x0 and higher implied price (strict family monotone).
    function testFuzz_monotoneInTarget(uint256 r0, uint256 r1, uint256 pa, uint256 pb) public view {
        (,, uint256 d) = _liveState(r0, r1);
        (uint256 pLo, uint256 pHi) = h.window(ANN, GAMMA, d);
        // need a non-degenerate window
        if (pHi <= pLo + 2) return;

        uint256 t1 = bound(pa, pLo, pHi);
        uint256 t2 = bound(pb, pLo, pHi);
        if (t1 > t2) (t1, t2) = (t2, t1);

        (uint256 x0a,) = h.reconstructForCredit(ANN, GAMMA, d, t1);
        (uint256 x0b,) = h.reconstructForCredit(ANN, GAMMA, d, t2);
        assertLe(x0a, x0b, "higher target gave lower x0");

        uint256 impA = h.priceAt(ANN, GAMMA, d, x0a);
        uint256 impB = h.priceAt(ANN, GAMMA, d, x0b);
        assertLe(impA, impB + impB / 1e12 + 1, "implied price not monotone in target");
    }

    /* ─────────────────────── no revert + on-curve
    ────────────────── */

    /// @custom:scenario Across the full representable price window the reconstruction never reverts and the
    /// returned (x0, x1) lie on the live D-invariant (x1 == get_y(x0, D)) — they are a real curve point.
    function testFuzz_noRevertOnCurve(uint256 r0, uint256 r1, uint256 pSel) public view {
        (,, uint256 d) = _liveState(r0, r1);
        (uint256 pLo, uint256 pHi) = h.window(ANN, GAMMA, d);
        uint256 target = bound(pSel, pLo, pHi);

        (uint256 c0, uint256 c1) = h.reconstructForCredit(ANN, GAMMA, d, target);
        (uint256 d0, uint256 d1) = h.reconstructForDebt(ANN, GAMMA, d, target);

        // on-curve: returned x1 equals get_y(returned x0) exactly (that is how the lib builds it)
        assertEq(c1, CryptoSwapMath._getY(ANN, GAMMA, c0, d), "credit not on curve");
        assertEq(d1, CryptoSwapMath._getY(ANN, GAMMA, d0, d), "debt not on curve");
    }

    /* ──────────────── solvency direction (the key bias)
    ──────────── */

    /// @custom:scenario CREDIT reconstruction implies a coin0 price NO LOWER than target (collateral never
    /// over-valued); DEBT reconstruction implies a coin0 price NO HIGHER than target (debt never under-stated).
    /// Asserted as a STRICT direction (zero slack): the code holds these EXACTLY — credit returns the `hi`
    /// endpoint where p(hi) >= target by the loop invariant; debt returns the `lo` endpoint where p(lo) <= target.
    function testFuzz_solvencyDirection(uint256 r0, uint256 r1, uint256 pSel) public view {
        (,, uint256 d) = _liveState(r0, r1);
        (uint256 pLo, uint256 pHi) = h.window(ANN, GAMMA, d);
        uint256 target = bound(pSel, pLo, pHi);

        (uint256 c0,) = h.reconstructForCredit(ANN, GAMMA, d, target);
        (uint256 d0,) = h.reconstructForDebt(ANN, GAMMA, d, target);

        uint256 impCredit = h.priceAt(ANN, GAMMA, d, c0);
        uint256 impDebt = h.priceAt(ANN, GAMMA, d, d0);

        // CREDIT: implied price >= target, exactly (the `hi` endpoint always holds p(hi) >= target).
        assertGe(impCredit, target, "credit under target: collateral over-valued");
        // DEBT: implied price <= target, exactly (the `lo` endpoint always holds p(lo) <= target).
        assertLe(impDebt, target, "debt over target: debt under-stated");
        // and the credit endpoint (upper bracket) is at or above the debt endpoint (lower bracket): the two are
        // the [lo, hi] sides of the same bisection, so credit x0 >= debt x0 always.
        assertGe(c0, d0, "credit x0 below debt x0");
    }

    /* ─────────────── out-of-range targets revert cleanly
    ─────────── */

    /// @custom:scenario A target below the window's floor or above its ceiling reverts (no silent wrong reserves).
    function testFuzz_outOfRangeFailsAsValue(uint256 r0, uint256 r1) public view {
        (,, uint256 d) = _liveState(r0, r1);
        (uint256 pLo, uint256 pHi) = h.window(ANN, GAMMA, d);

        if (pLo > 1) {
            (bool okLo,,) = h.tryReconstructForCredit(ANN, GAMMA, d, pLo - 1);
            assertFalse(okLo, "below the bracket fails as a value");
        }
        (bool okHi,,) = h.tryReconstructForCredit(ANN, GAMMA, d, pHi + 1);
        assertFalse(okHi, "above the bracket fails as a value");
    }

    /* ─────────────── adversarial solvency probes (permanent)
    ─────────────── */

    /// @dev Shared strict-solvency assertion for an in-range target on a given (ann, gamma, d) curve: credit
    /// implied price >= target exactly, debt implied price <= target exactly, credit x0 >= debt x0.
    function _assertSolvent(uint256 ann, uint256 gamma, uint256 d, uint256 target) internal view {
        (uint256 c0,) = h.reconstructForCredit(ann, gamma, d, target);
        (uint256 d0,) = h.reconstructForDebt(ann, gamma, d, target);
        uint256 impCredit = h.priceAt(ann, gamma, d, c0);
        uint256 impDebt = h.priceAt(ann, gamma, d, d0);
        assertGe(impCredit, target, "credit under target: collateral over-valued");
        assertLe(impDebt, target, "debt over target: debt under-stated");
        assertGe(c0, d0, "credit x0 below debt x0");
    }

    /// @custom:scenario EXTREME concentrated band: a target ratio at the curve's representable edges (~1e14..1e16
    /// WAD relative to the bracket window) still satisfies the strict solvency direction.
    function testFuzz_extremeRatioSolvency(uint256 r0, uint256 r1, uint256 ratioSel) public view {
        (,, uint256 d) = _liveState(r0, r1);
        (uint256 pLo, uint256 pHi) = h.window(ANN, GAMMA, d);
        if (pHi <= pLo + 2) return;
        // place the target near a window edge by a concentrated fraction of the window width
        uint256 frac = bound(ratioSel, 1e14, 1e16); // WAD fraction of window, 1e-4 .. 1e-2
        uint256 width = pHi - pLo;
        // target hugs either the floor or ceiling of the representable window
        uint256 lowEdge = pLo + width.fullMulDiv(frac, WAD);
        uint256 highEdge = pHi - width.fullMulDiv(frac, WAD);
        if (lowEdge < pLo) lowEdge = pLo;
        if (highEdge > pHi) highEdge = pHi;
        _assertSolvent(ANN, GAMMA, d, lowEdge);
        _assertSolvent(ANN, GAMMA, d, highEdge);
    }

    /// @custom:scenario HETEROGENEOUS curve params: sweep ann over [MIN_A, MAX_A] and gamma over [MIN_GAMMA,
    /// MAX_GAMMA]. Some combinations push getD/getY/getP outside their valid domain — try/catch skips those and
    /// asserts strict solvency for every combination that yields a usable curve.
    function testFuzz_hetParamsSolvency(uint256 r0, uint256 r1, uint256 annSel, uint256 gammaSel, uint256 pSel)
        public
        view
    {
        uint256 ann = bound(annSel, MIN_A, MAX_A);
        uint256 gamma = bound(gammaSel, MIN_GAMMA, MAX_GAMMA);

        // build an in-domain reserve pair, then derive D under THESE params (may revert for some combos)
        uint256 x0 = bound(r0, 1e22, 1e26);
        uint256 x1 = bound(r1, 1e22, 1e26);
        (uint256 big, uint256 small) = x0 >= x1 ? (x0, x1) : (x1, x0);
        if (small < big / 100) small = big / 100;
        (x0, x1) = x0 >= x1 ? (big, small) : (small, big);

        uint256 d;
        try h.getD(ann, gamma, x0, x1) returns (uint256 d_) {
            d = d_;
        } catch {
            return; // params/reserves not a valid curve under these params
        }

        (uint256 pLo, uint256 pHi) = h.window(ann, gamma, d);
        if (pHi <= pLo + 2) return;

        _assertSolvent(ann, gamma, d, bound(pSel, pLo, pHi));
    }

    /// @custom:scenario DUST invariant: small value-unit balances (~1e15..1e17) still reconstruct with the strict
    /// solvency direction held.
    function testFuzz_dustD(uint256 r0, uint256 r1, uint256 pSel) public view {
        uint256 x0 = bound(r0, 1e15, 1e17);
        uint256 x1 = bound(r1, 1e15, 1e17);
        (uint256 big, uint256 small) = x0 >= x1 ? (x0, x1) : (x1, x0);
        if (small < big / 100) small = big / 100;
        (x0, x1) = x0 >= x1 ? (big, small) : (small, big);

        // dust balances can push D / the bracket probes below the curve's valid domain (MIN_D, MIN_X ratio);
        // skip those combos and assert strict solvency only where the curve is usable.
        uint256 d;
        try h.getD(ANN, GAMMA, x0, x1) returns (uint256 d_) {
            d = d_;
        } catch {
            return;
        }

        uint256 pLo;
        uint256 pHi;
        try h.window(ANN, GAMMA, d) returns (uint256 lo, uint256 hi) {
            (pLo, pHi) = (lo, hi);
        } catch {
            return;
        }
        if (pHi <= pLo + 2) return;

        uint256 target = bound(pSel, pLo, pHi);
        try h.reconstructForCredit(ANN, GAMMA, d, target) returns (uint256, uint256) {
            _assertSolvent(ANN, GAMMA, d, target);
        } catch {
            return;
        }
    }

    struct BoxCurve {
        uint256 ann;
        uint256 gamma;
        uint256 x0;
        uint256 x1;
        uint256 d;
        uint256 pLo;
        uint256 pHi;
    }

    function _boxCurve(uint256 annSel, uint256 gammaSel, uint256 r0, uint256 r1)
        internal
        view
        returns (BoxCurve memory c)
    {
        c.ann = bound(annSel, MIN_A, MAX_A);
        c.gamma = bound(gammaSel, MIN_GAMMA, MAX_GAMMA);
        c.x0 = bound(r0, 1e18, 1e32);
        c.x1 = c.x0.fullMulDiv(bound(r1, 100, 1e6), 1e4);
        try h.getD(c.ann, c.gamma, c.x0, c.x1) returns (uint256 d) {
            c.d = d;
        } catch {
            vm.assume(false);
        }
        (c.pLo, c.pHi) = h.window(c.ann, c.gamma, c.d);
    }

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_box_inWindowTargetReconstructsOnCurveAndSolvent(
        uint256 annSel,
        uint256 gammaSel,
        uint256 r0,
        uint256 r1,
        uint256 pSel
    ) public view {
        BoxCurve memory c = _boxCurve(annSel, gammaSel, r0, r1);
        uint256 target = bound(pSel, c.pLo, c.pHi);
        (uint256 c0, uint256 c1) = h.reconstructForCredit(c.ann, c.gamma, c.d, target);
        (uint256 d0, uint256 d1) = h.reconstructForDebt(c.ann, c.gamma, c.d, target);
        assertEq(c1, CryptoSwapMath._getY(c.ann, c.gamma, c0, c.d), "credit not on curve");
        assertEq(d1, CryptoSwapMath._getY(c.ann, c.gamma, d0, c.d), "debt not on curve");
        assertGe(h.priceAt(c.ann, c.gamma, c.d, c0), target, "credit under target: collateral over-valued");
        assertLe(h.priceAt(c.ann, c.gamma, c.d, d0), target, "debt over target: debt under-stated");
        assertGe(c0, d0, "credit x0 below debt x0");
    }

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_box_monotoneInTarget(
        uint256 annSel,
        uint256 gammaSel,
        uint256 r0,
        uint256 r1,
        uint256 pa,
        uint256 pb
    ) public view {
        BoxCurve memory c = _boxCurve(annSel, gammaSel, r0, r1);
        uint256 t1 = bound(pa, c.pLo, c.pHi);
        uint256 t2 = bound(pb, c.pLo, c.pHi);
        if (t1 > t2) (t1, t2) = (t2, t1);
        (uint256 x0a,) = h.reconstructForCredit(c.ann, c.gamma, c.d, t1);
        (uint256 x0b,) = h.reconstructForCredit(c.ann, c.gamma, c.d, t2);
        assertLe(x0a, x0b, "higher target gave lower x0");
    }

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_box_outOfWindowFailsAsValue(uint256 annSel, uint256 gammaSel, uint256 r0, uint256 r1)
        public
        view
    {
        BoxCurve memory c = _boxCurve(annSel, gammaSel, r0, r1);
        (bool okLoC,,) = h.tryReconstructForCredit(c.ann, c.gamma, c.d, c.pLo - 1);
        (bool okLoD,,) = h.tryReconstructForDebt(c.ann, c.gamma, c.d, c.pLo - 1);
        (bool okHiC,,) = h.tryReconstructForCredit(c.ann, c.gamma, c.d, c.pHi + 1);
        (bool okHiD,,) = h.tryReconstructForDebt(c.ann, c.gamma, c.d, c.pHi + 1);
        assertFalse(okLoC || okLoD, "below the window fails as a value");
        assertFalse(okHiC || okHiD, "above the window fails as a value");
    }

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_box_atSpotTargetBracketsTheLiveState(uint256 annSel, uint256 gammaSel, uint256 r0, uint256 r1)
        public
        view
    {
        BoxCurve memory c = _boxCurve(annSel, gammaSel, r0, r1);
        uint256 pSpot = CryptoSwapMath._getP(c.ann, c.gamma, c.x0, c.x1, c.d);
        vm.assume(pSpot >= c.pLo && pSpot <= c.pHi);
        (uint256 ec0,) = h.reconstructForCredit(c.ann, c.gamma, c.d, pSpot);
        (uint256 ed0,) = h.reconstructForDebt(c.ann, c.gamma, c.d, pSpot);
        uint256 tol = pSpot.fullMulDiv(E.PRICE_TOL_WAD, WAD) + 1;
        assertLe(
            h.priceAt(c.ann, c.gamma, c.d, ec0) - pSpot, tol, "credit implied price within the bisection tolerance"
        );
        assertLe(pSpot - h.priceAt(c.ann, c.gamma, c.d, ed0), tol, "debt implied price within the bisection tolerance");
        assertApproxEqRel(ec0, c.x0, 1e12, "credit x0 recovers the live x0");
        assertApproxEqRel(ed0, c.x0, 1e12, "debt x0 recovers the live x0");
    }
}
