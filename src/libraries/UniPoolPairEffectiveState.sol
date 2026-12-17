// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { A_MULTIPLIER, MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { WAD } from "./UniPoolConstants.sol";

/// @title UniPoolPairEffectiveState
/// @notice Numeric "price → reserves" inversion on the live Curve V2 invariant: the effective value-unit reserves
/// `(x0, x1)` on the fixed-`D` curve whose spot `get_p` equals a target price.
/// @dev Inputs/outputs are WAD value units (the `get_p` unit); the caller converts raw reserves ↔ value units and
/// WAD price ↔ `get_p` unit outside this library ({CryptoSwapMath}, {UniPoolPairPriceEma._spotPriceWad}).
library UniPoolPairEffectiveState {
    using FixedPointMathLib for uint256;

    /// @dev The bracket's `x0` cap from below: `D / 64` ({bracket} rises above it with the solve floor).
    uint256 internal constant BRACKET_LO_DIV = 64;
    /// @dev The bracket's `x0` cap from above: `D · 4` ({bracket} falls below it with the solve floor).
    uint256 internal constant BRACKET_HI_MUL = 4;
    /// @dev The bracket floor's margin over {CryptoSwapMath._tryGetY}'s balance floor: `NUM/DEN = 1.5`.
    uint256 internal constant BRACKET_FLOOR_NUM = 3;
    /// @dev See {BRACKET_FLOOR_NUM}.
    uint256 internal constant BRACKET_FLOOR_DEN = 2;
    /// @dev Bisection iteration cap. 256 halvings drive a uint256-wide bracket to a single wei.
    uint256 internal constant MAX_BISECT = 256;
    /// @dev Relative price tolerance for an exact-enough hit (WAD): 1e-12.
    uint256 internal constant PRICE_TOL_WAD = 1e6;
    /// @dev Relative price tolerance of the positioning solver ({solvePositioning}): 1e-9. Positioning error is
    /// pool-favouring by the directional invariant, so the sweep trades tolerance for far fewer probes per solve.
    uint256 internal constant POSITIONING_TOL_WAD = 1e9;
    /// @dev Fast-path cap: geometric walk-down steps from a degenerate warm start ({_fastSolve}).
    uint256 internal constant FAST_WALK_CAP = 32;
    /// @dev Fast-path cap: geometric bracketing steps around the warm start ({_fastSolve}).
    uint256 internal constant FAST_BRACKET_CAP = 32;
    /// @dev Fast-path cap: the slower walk-down retried from the warm start when the geometric one jumps over every
    /// valid point, each step a quarter longer than the last ({_fastSolve}); it reaches `u = 1` in about 31 steps.
    uint256 internal constant FAST_WALK_RETRY_CAP = 64;
    /// @dev Fast-path cap: bracketing back-offs, each retrying a quarter of a step that left the valid range
    /// ({_fastSolve}).
    uint256 internal constant FAST_BACKOFF_CAP = 64;
    /// @dev Fast-path cap: Illinois regula-falsi iterations of the closed-probe solve ({_fastSolve}).
    uint256 internal constant FAST_FALSI_CAP = 64;
    /// @dev {tryFastReconstruct}'s relative width tolerance on the balance product (1e-14).
    uint256 internal constant FAST_TOL_DIV = 1e14;
    /// @dev {tryFastCanonical}'s relative width tolerance on the balance product (1e-10).
    uint256 internal constant CANON_GUESS_TOL_DIV = 1e10;
    /// @dev Fast-path cap: canonical side nudges when re-anchoring a fast root ({_anchorSide}).
    uint256 internal constant FAST_NUDGE_CAP = 6;

    /// @notice Effective reserves on the live D at get_p = targetP, clamped so the implied price is >= target
    /// (credit); an unbracketed target returns ok_ == false rather than reverting.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot — coin 1 in coin-0 units (WAD, pre-scale).
    /// @return ok_ False when `targetP` is not bracketed by the representable price window.
    /// @return x0_ Effective value-unit balance of coin0 (zero when `ok_ == false`).
    /// @return x1_ Effective value-unit balance of coin1, `= get_y(x0_)` (zero when `ok_ == false`).
    function _tryReconstructForCredit(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        internal
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        return _tryReconstruct(ann, gamma, d, targetP, true);
    }

    /// @notice As {_tryReconstructForCredit}, with the residual rounded to favour debt solvency
    /// (debt never under-stated).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot — coin 1 in coin-0 units (WAD, pre-scale).
    /// @return ok_ False when `targetP` is not bracketed by the representable price window.
    /// @return x0_ Effective value-unit balance of coin0 (zero when `ok_ == false`).
    /// @return x1_ Effective value-unit balance of coin1, `= get_y(x0_)` (zero when `ok_ == false`).
    function _tryReconstructForDebt(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        internal
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        return _tryReconstruct(ann, gamma, d, targetP, false);
    }

    /// @notice The moving `[lo, hi]` root-find bracket, threaded as one memory pointer within a frame (shallow frames,
    /// legacy codegen); it crosses the {solvePositioning} seam by value.
    /// @param lo The bracket floor (value-unit `x0`).
    /// @param hi The bracket ceiling (value-unit `x0`).
    /// @param pLo `get_p(lo)` — the directional invariant keeps `pLo ≤ target` at every step.
    /// @param pHi `get_p(hi)` — the directional invariant keeps `pHi ≥ target` at every step.
    /// @param fLo The lo side's secant weight `target − pLo`, Illinois-halved when the lo endpoint stagnates.
    /// @param fHi The hi side's secant weight `pHi − target`, Illinois-halved when the hi endpoint stagnates.
    /// @param side The endpoint the last step replaced (0 = none yet, 1 = lo, 2 = hi).
    /// @param yLo `get_y(lo)` when known, else 0 — seeds the next probe's Newton ({CryptoSwapMath._tryGetYSeeded}).
    /// @param yHi `get_y(hi)` when known, else 0.
    struct Bracket {
        uint256 lo;
        uint256 hi;
        uint256 pLo;
        uint256 pHi;
        uint256 fLo;
        uint256 fHi;
        uint256 side;
        uint256 yLo;
        uint256 yHi;
    }

    /// @notice The reconstruction bracket: the `x0` in `[D/BRACKET_LO_DIV, D·BRACKET_HI_MUL]` where both balances
    /// clear {_bracketFloor}, with its endpoint `get_y`/`get_p` on the analytic-seeded solve.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @return b_ The bracket: `lo`/`hi`, `pLo`/`pHi` and `yLo`/`yHi` set, the solver weights zero.
    function bracket(uint256 ann, uint256 gamma, uint256 d) public pure returns (Bracket memory b_) {
        uint256 floor = _bracketFloor(gamma, d);
        b_.lo = FixedPointMathLib.max(d / BRACKET_LO_DIV, floor);
        b_.yLo = CryptoSwapMath._getYSeeded(ann, gamma, b_.lo, d, CryptoSwapMath._cardanoYSeed(ann, gamma, b_.lo, d));
        b_.pLo = CryptoSwapMath._getP(ann, gamma, b_.lo, b_.yLo, d);

        b_.hi = d * BRACKET_HI_MUL;
        bool ok;
        (b_.yHi, ok) = CryptoSwapMath._tryGetYAnalytic(ann, gamma, b_.hi, d);
        if (!ok || b_.yHi < floor) {
            // the invariant is symmetric in (x0, x1): get_y(floor) is the x0 whose get_y is the floor
            b_.hi = CryptoSwapMath._getYSeeded(ann, gamma, floor, d, CryptoSwapMath._cardanoYSeed(ann, gamma, floor, d));
            b_.yHi =
                CryptoSwapMath._getYSeeded(ann, gamma, b_.hi, d, CryptoSwapMath._cardanoYSeed(ann, gamma, b_.hi, d));
        }
        b_.pHi = CryptoSwapMath._getP(ann, gamma, b_.hi, b_.yHi, d);
    }

    /// @notice {bracket}'s lower end alone, computed exactly as {bracket} computes it.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @return lo_ The bracket floor (value-unit `x0`).
    /// @return yLo_ `get_y(lo_)` on the analytic-seeded solve.
    /// @return pLo_ `get_p(lo_)`.
    function bracketLo(uint256 ann, uint256 gamma, uint256 d)
        public
        pure
        returns (uint256 lo_, uint256 yLo_, uint256 pLo_)
    {
        lo_ = FixedPointMathLib.max(d / BRACKET_LO_DIV, _bracketFloor(gamma, d));
        yLo_ = CryptoSwapMath._getYSeeded(ann, gamma, lo_, d, CryptoSwapMath._cardanoYSeed(ann, gamma, lo_, d));
        pLo_ = CryptoSwapMath._getP(ann, gamma, lo_, yLo_, d);
    }

    /// @notice {bracket}'s upper end alone, computed exactly as {bracket} computes it.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @return hi_ The bracket ceiling (value-unit `x0`).
    /// @return yHi_ `get_y(hi_)` on the analytic-seeded solve.
    /// @return pHi_ `get_p(hi_)`.
    function bracketHi(uint256 ann, uint256 gamma, uint256 d)
        public
        pure
        returns (uint256 hi_, uint256 yHi_, uint256 pHi_)
    {
        uint256 floor = _bracketFloor(gamma, d);
        hi_ = d * BRACKET_HI_MUL;
        bool ok;
        (yHi_, ok) = CryptoSwapMath._tryGetYAnalytic(ann, gamma, hi_, d);
        if (!ok || yHi_ < floor) {
            // the invariant is symmetric in (x0, x1): get_y(floor) is the x0 whose get_y is the floor
            hi_ = CryptoSwapMath._getYSeeded(ann, gamma, floor, d, CryptoSwapMath._cardanoYSeed(ann, gamma, floor, d));
            yHi_ = CryptoSwapMath._getYSeeded(ann, gamma, hi_, d, CryptoSwapMath._cardanoYSeed(ann, gamma, hi_, d));
        }
        pHi_ = CryptoSwapMath._getP(ann, gamma, hi_, yHi_, d);
    }

    /// @notice {bracket} priced on the cold `get_y` the canonical bisection probes with, so its endpoint prices are
    /// exactly the `p(lo)`/`p(hi)` its directional invariant is stated in.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @return lo_ The bracket floor (value-unit `x0`).
    /// @return hi_ The bracket ceiling (value-unit `x0`).
    /// @return pLo_ `get_p(lo_)` on the cold solve.
    /// @return pHi_ `get_p(hi_)` on the cold solve.
    function _canonicalBracket(uint256 ann, uint256 gamma, uint256 d)
        internal
        pure
        returns (uint256 lo_, uint256 hi_, uint256 pLo_, uint256 pHi_)
    {
        uint256 floor = _bracketFloor(gamma, d);
        lo_ = FixedPointMathLib.max(d / BRACKET_LO_DIV, floor);
        pLo_ = _priceAt(ann, gamma, d, lo_);
        hi_ = d * BRACKET_HI_MUL;
        (uint256 yHi, bool ok) = CryptoSwapMath._tryGetY(ann, gamma, hi_, d);
        if (!ok || yHi < floor) {
            // the invariant is symmetric in (x0, x1): get_y(floor) is the x0 whose get_y is the floor
            hi_ = CryptoSwapMath._getY(ann, gamma, floor, d);
            yHi = CryptoSwapMath._getY(ann, gamma, hi_, d);
        }
        pHi_ = CryptoSwapMath._getP(ann, gamma, hi_, yHi, d);
    }

    /// @notice {CryptoSwapMath._tryGetY}'s balance floor `D·1e36/2/limMul`, widened by the `BRACKET_FLOOR` margin.
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @return floor_ The smallest balance a bracket endpoint may hold (value units).
    function _bracketFloor(uint256 gamma, uint256 d) internal pure returns (uint256 floor_) {
        floor_ =
            d.fullMulDiv(BRACKET_FLOOR_NUM * (10 ** 36 / 2 / CryptoSwapMath._limMul(gamma)), BRACKET_FLOOR_DEN * WAD);
    }

    /// @notice Illinois regula-falsi: narrows a caller-supplied valid bracket to the x0 where get_p = targetP. The
    /// tier-2 positioning seam, value-in/value-out — an in-place narrow cannot cross the delegatecall.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot — coin 1 in coin-0 units (WAD, pre-scale).
    /// @param b The VALID input bracket.
    /// @return b_ The final bracket around the root (`b`, narrowed; the caller adopts it).
    function solvePositioning(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, Bracket memory b)
        public
        pure
        returns (Bracket memory b_)
    {
        b_ = b;
        // requires a valid bracket: b.pLo == get_p(b.lo) <= targetP <= get_p(b.hi) == b.pHi (the weight
        // subtractions underflow otherwise); the sweep's seed assembly guarantees it — no range gate here
        b_.fLo = targetP - b_.pLo;
        b_.fHi = b_.pHi - targetP;
        b_.side = 0;
        uint256 tol = targetP.fullMulDiv(POSITIONING_TOL_WAD, WAD);
        // hard invariant (as {_tryReconstruct}): p(lo) <= target <= p(hi) at every step — exit b_.lo = debt side,
        // b_.hi = credit side; unlike the canonical lattice, nearby targets may return x0 ordered against them
        // within tolerance (sweep-only dust; strict-monotonicity consumers use the canonical entrypoints)
        for (uint256 i; i < MAX_BISECT && b_.hi - b_.lo > 1; ++i) {
            _illinoisStep(ann, gamma, d, targetP, b_, i % 4 == 3);
            if (b_.pHi - b_.pLo <= tol) break;
        }
    }

    /// @notice One safeguarded falsi step: probe secant (or midpoint when bisect), replace the endpoint on its side.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target price (WAD, pre-scale `getP` unit).
    /// @param b The bracket, narrowed in place by one probe.
    /// @param bisect Whether to force the plain-midpoint step (the every-4th-iteration progress guarantee).
    function _illinoisStep(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, Bracket memory b, bool bisect)
        private
        pure
    {
        uint256 mid;
        if (bisect || b.fLo == 0 || b.fHi == 0) {
            mid = b.lo + (b.hi - b.lo) / 2;
        } else {
            mid = b.lo + b.fLo.fullMulDiv(b.hi - b.lo, b.fLo + b.fHi);
        }
        // clamp strictly inside the bracket: every step shrinks `hi - lo` by at least one
        if (mid <= b.lo) mid = b.lo + 1;
        else if (mid >= b.hi) mid = b.hi - 1;

        // seed-independent Newton ({CryptoSwapMath._tryGetYSeeded} restarts cold on a miss): interpolated from the
        // endpoints' y, Cardano analytic root for a fresh endpoint; the probe's own y re-arms the moved side
        uint256 ySeed = _interpY(b, mid);
        if (ySeed == 0) ySeed = CryptoSwapMath._cardanoYSeed(ann, gamma, mid, d);
        uint256 yMid = CryptoSwapMath._getYSeeded(ann, gamma, mid, d, ySeed);
        uint256 pMid = CryptoSwapMath._getP(ann, gamma, mid, yMid, d);
        if (pMid <= targetP) {
            b.lo = mid;
            b.pLo = pMid;
            b.fLo = targetP - pMid;
            b.yLo = yMid;
            if (b.side == 1) b.fHi = (b.fHi + 1) / 2; // illinois: lo moved twice running — halve the stagnant hi
            b.side = 1;
        } else {
            b.hi = mid;
            b.pHi = pMid;
            b.fHi = pMid - targetP;
            b.yHi = yMid;
            if (b.side == 2) b.fLo = (b.fLo + 1) / 2; // illinois: hi moved twice running — halve the stagnant lo
            b.side = 2;
        }
    }

    /// @notice The probe's Newton seed: get_y(mid) interpolated from the endpoints' y; 0 (cold) when degenerate.
    /// @param b The bracket (its `yLo`/`yHi` are consumed; `get_y` decreases in `x0`, so `yLo ≥ yHi` when valid).
    /// @param mid The probe's `x0`.
    /// @return ySeed_ The interpolated Newton seed (0 ⇒ cold).
    function _interpY(Bracket memory b, uint256 mid) private pure returns (uint256 ySeed_) {
        // get_y decreases in x0 ⇒ yLo >= yHi when both are known and valid
        if (b.yLo == 0 || b.yHi == 0 || b.yLo < b.yHi) return 0;
        ySeed_ = b.yHi + (b.yLo - b.yHi).fullMulDiv(b.hi - mid, b.hi - b.lo);
    }

    /// @notice Tier-1 closed-probe fast solve; ok_ == false is a miss (caller falls back), never out-of-range.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot — coin 1 in coin-0 units (WAD, pre-scale).
    /// @param favorCredit The solvency clamp side: true ⇒ implied price `≥ targetP` (credit), false ⇒ `≤`
    /// (debt).
    /// @param uWarm The warm-start balance product `x0·x1` (value units; 0 ⇒ cold mid-domain start).
    /// @return ok_ Whether the fast path found and anchored a root (false ⇒ caller falls back, NOT out-of-range).
    /// @return x0_ Effective value-unit balance of coin0 (zero on a miss).
    /// @return x1_ Effective value-unit balance of coin1, `= get_y(x0_)` (zero on a miss).
    /// @return p_ The anchored point's canonical `get_p` (zero on a miss) — re-arms the caller's warm-start memo.
    function tryFastReconstruct(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 uWarm)
        public
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_, uint256 p_)
    {
        // u = x0·x1 coordinates need no inner Newton per probe — {_fastPoint} has the closed-form algebra
        // (Curve whitepaper N=2)
        (bool found, uint256 x0) = _fastSolve(ann, gamma, d, targetP, uWarm, FAST_TOL_DIV);
        if (!found) return (false, 0, 0, 0);
        // the fast root must live inside the canonical bracket ({bracket}; output-domain parity with the bisection):
        // its lo and 4D caps here, its floor-bound hi on the anchored x1 below (get_y decreases in x0)
        uint256 floor = _bracketFloor(gamma, d);
        if (x0 < FixedPointMathLib.max(d / BRACKET_LO_DIV, floor) || x0 > d * BRACKET_HI_MUL) return (false, 0, 0, 0);
        // a hit is re-anchored canonically ({_anchorSide}) so no cheap-probe rounding leaks into the output
        // contract: x1 = get_y(x0), canonical get_p on the solvency-correct side of targetP
        Anchor memory a = Anchor({ ann: ann, gamma: gamma, d: d, targetP: targetP, favorCredit: favorCredit });
        (ok_, x0_, x1_, p_) = _anchorSide(a, x0);
        if (x1_ < floor) return (false, 0, 0, 0);
    }

    /// @notice The anchor context, threaded as one memory pointer (shallow frames, legacy codegen).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param d The invariant `D` (WAD value unit).
    /// @param targetP The target price (WAD, pre-scale `getP` unit).
    /// @param favorCredit The solvency clamp side (credit: implied price `≥` target; debt: `≤`).
    struct Anchor {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 targetP;
        bool favorCredit;
    }

    /// @notice Canonical re-anchor of a fast root: x1 = get_y(x0), nudged to the solvency-correct side of the target.
    /// @param a The anchor context (params + target + clamp side).
    /// @param x0 The fast root's value-unit coin0 balance (the anchor's starting point).
    /// @return ok_ Whether a side-correct anchored point was found within the nudge cap.
    /// @return x0_ The anchored value-unit balance of coin0.
    /// @return x1_ The anchored value-unit balance of coin1, `= get_y(x0_)`.
    /// @return p_ The anchored point's canonical `get_p`.
    function _anchorSide(Anchor memory a, uint256 x0)
        private
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_, uint256 p_)
    {
        // first anchor Newton runs off the Cardano analytic seed; each nudge (1e-9 of x0) re-seeds from its own y
        uint256 ySeed = CryptoSwapMath._cardanoYSeed(a.ann, a.gamma, x0, a.d);
        for (uint256 i; i < FAST_NUDGE_CAP; ++i) {
            (uint256 y, bool okY) = CryptoSwapMath._tryGetYSeeded(a.ann, a.gamma, x0, a.d, ySeed);
            if (!okY) return (false, 0, 0, 0);
            uint256 pC = CryptoSwapMath._getP(a.ann, a.gamma, x0, y, a.d);
            if (a.favorCredit ? pC >= a.targetP : pC <= a.targetP) return (true, x0, y, pC);
            uint256 step = FixedPointMathLib.max(x0 / 1e9, 1);
            x0 = a.favorCredit ? x0 + step : x0 - step;
            ySeed = y;
        }
        return (false, 0, 0, 0);
    }

    /// @notice The solve's `u`-independent context, computed once per solve (one memory pointer, legacy codegen).
    /// @param gamma Gamma (WAD).
    /// @param d The invariant `D` (WAD value unit).
    /// @param dSq4 `D²/4` — the `u` domain ceiling (balance product at the balanced point).
    /// @param nnag2 `ann·γ²/A_MULTIPLIER` — {CryptoSwapMath._getP}'s NNAG2 mass-term factor.
    /// @param kw1 `ann·γ²/(4·A_MULTIPLIER)` — the `K(u)` prefactor of the closed-form `s(u)`.
    /// @param targetP The target price (WAD, pre-scale `getP` unit).
    /// @param tolDiv The relative width tolerance's divisor on the balance product.
    struct FastCtx {
        uint256 gamma;
        uint256 d;
        uint256 dSq4;
        uint256 nnag2;
        uint256 kw1;
        uint256 targetP;
        uint256 tolDiv;
    }

    /// @notice One constructed probe point (see {_fastPoint}).
    /// @param valid Whether the construction is valid at this `u` (domain + positivity gates).
    /// @param x0 The constructed value-unit coin0 balance.
    /// @param h The on-curve residual `x0·x1 − u` (0 ⇔ the point sits on the `D`-invariant).
    struct FastPt {
        bool valid;
        uint256 x0;
        int256 h;
    }

    /// @notice The moving falsi bracket in `u`-space (one memory pointer, legacy codegen).
    /// @param ua The retained endpoint `u_a`.
    /// @param ha `H(u_a)`.
    /// @param ub The opposing endpoint `u_b` (sign of `H` differs from `ha`).
    /// @param hb `H(u_b)`.
    /// @param stickA Consecutive retentions of the `a` endpoint (Illinois weight-halving trigger).
    /// @param stickB Consecutive retentions of the `b` endpoint.
    struct FastSolve {
        uint256 ua;
        int256 ha;
        uint256 ub;
        int256 hb;
        uint256 stickA;
        uint256 stickB;
    }

    /// @notice Scalar root-find H(u) = x0(u)·x1(u) − u = 0: walk-down, geometric bracketing, Illinois regula falsi.
    /// On a flat curve the construction is valid only from close to the root outwards, so the walk-down retries in
    /// finer steps when it jumps over every valid point, and the bracketing backs off a step that leaves the range.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param d The invariant `D` (WAD value unit).
    /// @param targetP The target price (WAD, pre-scale `getP` unit).
    /// @param uWarm The warm-start balance product (0 ⇒ cold mid-domain start).
    /// @param tolDiv The relative width tolerance's divisor on the balance product ({FAST_TOL_DIV}).
    /// @return found_ Whether a root was isolated within the caps.
    /// @return x0_ The root's constructed value-unit coin0 balance (pre-anchor).
    function _fastSolve(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, uint256 uWarm, uint256 tolDiv)
        private
        pure
        returns (bool found_, uint256 x0_)
    {
        // absolute param window (the {CryptoSwapMath._tryGetY} gate): inside it every fast-point bound below holds
        // (γ ≥ MIN_GAMMA ⇒ gk0 ≥ γ² ≥ 1e20 keeps the mg mulDiv below 2^256); outside, the fallback handles
        // it
        if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA || d < MIN_D || d > MAX_D) {
            return (false, 0);
        }
        FastCtx memory c = FastCtx({
            gamma: gamma,
            d: d,
            dSq4: d.fullMulDiv(d, 4),
            nnag2: ann.fullMulDiv(gamma * gamma, A_MULTIPLIER),
            kw1: ann.fullMulDiv(gamma * gamma, 4 * A_MULTIPLIER),
            targetP: targetP,
            tolDiv: tolDiv
        });
        FastSolve memory w;
        w.ua = uWarm == 0 || uWarm > c.dSq4 ? c.dSq4 / 2 : uWarm;

        // the warm start can sit where the target-p construction degenerates (exact peg: no p ≠ 1 point exists at
        // u_max) — walk down geometrically until the construction is valid
        {
            FastPt memory a;
            uint256 step = FixedPointMathLib.max(w.ua / 4096, 1);
            for (uint256 i; i < FAST_WALK_CAP; ++i) {
                a = _fastPoint(c, w.ua);
                if (a.valid) break;
                w.ua = w.ua > step ? w.ua - step : 1;
                step *= 2;
            }
            if (!a.valid) {
                // a doubling step can jump from above the valid range to below it: walk again from the warm start,
                // each step a quarter longer than the last, so some probe lands inside it
                w.ua = uWarm == 0 || uWarm > c.dSq4 ? c.dSq4 / 2 : uWarm;
                step = FixedPointMathLib.max(w.ua / 4096, 1);
                for (uint256 i; i < FAST_WALK_RETRY_CAP; ++i) {
                    a = _fastPoint(c, w.ua);
                    if (a.valid || w.ua == 1) break;
                    w.ua = w.ua > step ? w.ua - step : 1;
                    step += step / 4 + 1;
                }
                if (!a.valid) return (false, 0);
            }
            if (a.h == 0) return (true, a.x0);
            w.ha = a.h;
        }

        // bracket: walk geometrically in the direction sign(H) suggests until H changes sign
        {
            uint256 step = FixedPointMathLib.max(w.ua / 512, 1);
            bool goUp = w.ha > 0;
            uint256 u = w.ua;
            bool bracketed;
            for (uint256 i; i < FAST_BRACKET_CAP + FAST_BACKOFF_CAP; ++i) {
                uint256 last = u;
                if (goUp) {
                    u = u + step > c.dSq4 ? c.dSq4 : u + step;
                } else {
                    u = u > step ? u - step : 1;
                }
                FastPt memory b = _fastPoint(c, u);
                if (!b.valid) {
                    // the step jumped past the root and out of the valid range at once: go back to the last valid
                    // point and retry a quarter of the step
                    if (step < 4) return (false, 0);
                    (u, step) = (last, step / 4);
                    continue;
                }
                // an exact on-curve hit while bracketing IS the root: the peg target (`targetP == WAD`) has its root
                // at the domain ceiling `u = D²/4`, where no sign change exists above it to bracket against
                if (b.h == 0) return (true, b.x0);
                if ((b.h < 0) != (w.ha < 0)) {
                    (w.ub, w.hb, bracketed) = (u, b.h, true);
                    break;
                }
                step *= 2;
                if ((goUp && u == c.dSq4) || (!goUp && u == 1)) break;
            }
            if (!bracketed) return (false, 0);
        }

        // illinois regula falsi: convergence is ON-CURVE consistency |H| → 0 (the constructed point satisfies the
        // price relation by construction; H measures how far it sits off the D-invariant)
        for (uint256 i; i < FAST_FALSI_CAP; ++i) {
            uint256 um = _falsi(w);
            FastPt memory m = _fastPoint(c, um);
            if (!m.valid) return (false, 0);
            if (m.h == 0) return (true, m.x0);
            if ((m.h < 0) == (w.ha < 0)) {
                (w.ua, w.ha) = (um, m.h);
                w.stickA = 0;
                w.stickB++;
            } else {
                (w.ub, w.hb) = (um, m.h);
                w.stickB = 0;
                w.stickA++;
            }
            uint256 width = FixedPointMathLib.max(w.ua, w.ub) - FixedPointMathLib.min(w.ua, w.ub);
            if (width <= FixedPointMathLib.max(um / c.tolDiv, 4)) return (true, m.x0);
        }
        return (false, 0);
    }

    /// @notice Falsi step um = ua + |ha|·(ub−ua)/(|ha|+|hb|); stalled-endpoint weight halved per retention
    /// (Illinois).
    /// @param w The moving falsi bracket.
    /// @return um_ The next probe's `u` (strictly inside the bracket; midpoint on degenerate weights).
    function _falsi(FastSolve memory w) private pure returns (uint256 um_) {
        uint256 loB = FixedPointMathLib.min(w.ua, w.ub);
        uint256 hiB = FixedPointMathLib.max(w.ua, w.ub);
        uint256 absA = uint256(w.ha < 0 ? -w.ha : w.ha);
        uint256 absB = uint256(w.hb < 0 ? -w.hb : w.hb);
        if (w.stickB > 1 && absB > 1) absB >>= FixedPointMathLib.min(w.stickB - 1, 200);
        if (w.stickA > 1 && absA > 1) absA >>= FixedPointMathLib.min(w.stickA - 1, 200);
        uint256 den = absA + absB;
        if (den == 0) return loB + (hiB - loB) / 2;
        uint256 span = w.ua < w.ub ? w.ub - w.ua : w.ua - w.ub;
        uint256 step = absA.fullMulDiv(span, den);
        um_ = w.ua < w.ub ? w.ua + step : w.ua - step;
        if (um_ <= loB || um_ >= hiB) um_ = loB + (hiB - loB) / 2;
    }

    /// @notice The target-price point at balance product u — on-curve only when h == 0 ({CryptoSwapMath._getP}
    /// algebra).
    /// @param c The solve's `u`-independent context.
    /// @param u The probed balance product (value units).
    /// @return r_ The constructed point (`valid == false` on any domain/positivity rejection).
    function _fastPoint(FastCtx memory c, uint256 u) private pure returns (FastPt memory r_) {
        if (u == 0 || u > c.dSq4) return r_;
        uint256 k36 = (4 * u).fullMulDiv(1e36, c.d) / c.d;
        if (k36 == 0 || k36 > 1e36) return r_;

        // GK0 = 2·K0³ + (γ+1)² − K0²·(2γ+3)  (1e36; positive in the valid domain — 0 rejects the probe)
        uint256 gk0;
        {
            uint256 gw = c.gamma + WAD;
            uint256 cube = (2 * k36).fullMulDiv(k36, 1e36).fullMulDiv(k36, 1e36);
            uint256 sq = k36.fullMulDiv(k36, 1e36).fullMulDiv(2 * c.gamma + 3 * WAD, WAD);
            uint256 add = cube + gw * gw;
            if (add <= sq) return r_;
            gk0 = add - sq;
        }

        // mass term M = NNAG2·u·K0/(D·1e36)  (symmetric in getP: p = (x0·GK0 + M)/(x1·GK0 + M))
        uint256 m = c.nnag2.fullMulDiv(u, c.d).fullMulDiv(k36, 1e36);

        // s(u) = D + (D²/4 − u)/(K·D), K = A·γ²·K0/(γ+1−K0)²  (Curve N=2 invariant, closed form)
        uint256 s;
        {
            uint256 k18 = k36 / WAD;
            uint256 gw = c.gamma + WAD;
            uint256 g1k0 = gw > k18 ? gw - k18 + 1 : k18 - gw + 1;
            uint256 kwad = c.kw1.fullMulDiv(k18, g1k0 * g1k0);
            if (kwad == 0) return r_;
            s = c.d + (c.dSq4 - u).fullMulDiv(WAD, kwad * c.d);
        }
        // domain clamp aligned with the canonical x0-bracket (x0 ≤ 4D ⇒ s stays ~4D-bounded): beyond it the point
        // is
        // outside the reconstruction window anyway, and the bound is what makes the h-cast below provably safe
        if (s > 5 * c.d) return r_;

        // linear solve at fixed target: x1 = (s·W ∓ (M/GK0)·|p−W|)/(W+p), x0 = s − x1
        uint256 x1;
        {
            uint256 mg = m.fullMulDiv(WAD, gk0);
            uint256 sw = s * WAD;
            if (c.targetP >= WAD) {
                uint256 dp = c.targetP - WAD;
                // saturating: a term that would overflow the mulDiv dwarfs s·W by construction — reject the probe
                // (same invalid semantics), never revert
                if (dp != 0 && mg >= type(uint256).max / dp) return r_;
                uint256 term = mg.fullMulDiv(dp, WAD);
                if (term >= sw) return r_;
                x1 = (sw - term) / (WAD + c.targetP);
            } else {
                x1 = (sw + mg.fullMulDiv(WAD - c.targetP, WAD)) / (WAD + c.targetP);
            }
        }
        if (x1 == 0 || x1 >= s) return r_;

        r_.x0 = s - x1;
        // casting to 'int256' is safe: the s ≤ 5D clamp bounds x0·x1 ≤ (5D/2)² ≤ 6.25e66 (MAX_D = 1e33) and
        // u ≤ D²/4 ≤ 2.5e65 — both far below 2^255
        // forge-lint: disable-next-line(unsafe-typecast)
        r_.h = int256(r_.x0 * x1) - int256(u);
        r_.valid = true;
    }

    /// @dev {canonicalPoint}'s lattice step `q = max(D >> CANON_SHIFT, 1)`, ≈ 3.7e-9·D.
    uint256 internal constant CANON_SHIFT = 28;

    /// @notice The clamp side's lattice point `j·q` next to the root: credit the least `j` priced `>=` the target.
    /// @dev Debt: the greatest `j` priced `<=` it ({_latticePrice}).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot (WAD, pre-scale).
    /// @param favorCredit The solvency clamp side: true ⇒ price `>= targetP`, false ⇒ `<= targetP`.
    /// @param xGuess Any value-unit `x0` near the root (a positioning solve's landing).
    /// @return ok_ False when no lattice point in the bracket's caps is on the clamp side, or a walked one is unpriced.
    /// @return x0_ The canonical value-unit balance of coin0.
    /// @return x1_ Its `get_y`, the value-unit balance of coin1.
    function canonicalPoint(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 xGuess)
        public
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        Lattice memory l = Lattice({
            ann: ann,
            gamma: gamma,
            d: d,
            targetP: targetP,
            favorCredit: favorCredit,
            q: FixedPointMathLib.max(d >> CANON_SHIFT, 1),
            jMin: 0,
            jMax: 0
        });
        // the bracket's caps ({bracket}): the lattice never leaves the balances a positioning may use
        l.jMin = FixedPointMathLib.divUp(FixedPointMathLib.max(d / BRACKET_LO_DIV, _bracketFloor(gamma, d)), l.q);
        l.jMax = d * BRACKET_HI_MUL / l.q;
        if (l.jMin > l.jMax) return (false, 0, 0);
        // rounded toward the root: a guess on the clamp side within one step of the root settles in two prices
        uint256 j = favorCredit ? xGuess / l.q : FixedPointMathLib.divUp(xGuess, l.q);
        if (j < l.jMin) j = l.jMin;
        if (j > l.jMax) j = l.jMax;
        // `good` on the clamp side, `bad` off it: on a monotone lattice the canonical point is `good` once adjacent
        (bool on, uint256 y, bool priced) = _onSide(l, j);
        if (!priced) return (false, 0, 0);
        uint256 good;
        uint256 bad;
        uint256 yGood;
        uint256 step = 1;
        if (on) {
            (good, yGood) = (j, y);
            while (true) {
                uint256 c = _latticeStep(l, good, step, false);
                if (c == good) return (true, good * l.q, yGood);
                (on, y, priced) = _onSide(l, c);
                if (!priced) return (false, 0, 0);
                if (!on) {
                    bad = c;
                    break;
                }
                (good, yGood) = (c, y);
                step <<= 1;
            }
        } else {
            bad = j;
            while (true) {
                uint256 c = _latticeStep(l, bad, step, true);
                // a lattice end off the clamp side: no canonical point
                if (c == bad) return (false, 0, 0);
                (on, y, priced) = _onSide(l, c);
                if (!priced) return (false, 0, 0);
                if (on) {
                    (good, yGood) = (c, y);
                    break;
                }
                bad = c;
                step <<= 1;
            }
        }
        while (good > bad ? good - bad > 1 : bad - good > 1) {
            uint256 mid = good > bad ? bad + (good - bad) / 2 : good + (bad - good) / 2;
            (on, y, priced) = _onSide(l, mid);
            if (!priced) return (false, 0, 0);
            if (on) (good, yGood) = (mid, y);
            else bad = mid;
        }
        return (true, good * l.q, yGood);
    }

    /// @notice {canonicalPoint} of the tier-1 fast root ({_fastSolve}), in place of its anchor ({_anchorSide}).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot (WAD, pre-scale).
    /// @param favorCredit The solvency clamp side.
    /// @param uWarm The warm-start balance product (0 ⇒ cold mid-domain start).
    /// @return ok_ False on a fast-path miss (the caller falls back) or no canonical point.
    /// @return x0_ The canonical value-unit balance of coin0.
    /// @return x1_ Its `get_y`.
    function tryFastCanonical(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 uWarm)
        public
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        // the guess only starts the lattice walk: a width far under one lattice step lands on the same canonical point
        (bool found, uint256 x0) = _fastSolve(ann, gamma, d, targetP, uWarm, CANON_GUESS_TOL_DIV);
        if (!found) return (false, 0, 0);
        return canonicalPoint(ann, gamma, d, targetP, favorCredit, x0);
    }

    /// @notice The lattice context of {canonicalPoint} (one memory pointer, legacy codegen).
    /// @param ann Pre-scaled amplification.
    /// @param gamma Gamma (WAD).
    /// @param d The invariant `D`.
    /// @param targetP The target price (WAD, pre-scale `getP` unit).
    /// @param favorCredit The solvency clamp side.
    /// @param q The lattice step.
    /// @param jMin The lowest lattice index inside the bracket.
    /// @param jMax The highest lattice index inside the bracket.
    struct Lattice {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 targetP;
        bool favorCredit;
        uint256 q;
        uint256 jMin;
        uint256 jMax;
    }

    /// @notice Whether lattice point `j` prices on the clamp side ({canonicalPoint}).
    /// @param l The lattice context.
    /// @param j The lattice index.
    /// @return on_ Whether `j·q`'s price is on the clamp side of the target.
    /// @return y_ `get_y(j·q)`.
    /// @return priced_ False when `get_y` refuses the point.
    function _onSide(Lattice memory l, uint256 j) private pure returns (bool on_, uint256 y_, bool priced_) {
        uint256 p;
        (p, y_, priced_) = _latticePrice(l.ann, l.gamma, l.d, j * l.q);
        on_ = priced_ && (l.favorCredit ? p >= l.targetP : p <= l.targetP);
    }

    /// @notice A lattice point's price: `get_p(x0, get_y(x0))`, `get_y` polished from the Cardano seed.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param d The invariant `D` (WAD value unit).
    /// @param x0 The value-unit balance of coin0.
    /// @return p_ The point's `get_p` (WAD, pre-scale; 0 when unpriced).
    /// @return y_ `get_y(x0)` (0 when unpriced).
    /// @return priced_ False when `get_y` refuses `x0`.
    function _latticePrice(uint256 ann, uint256 gamma, uint256 d, uint256 x0)
        internal
        pure
        returns (uint256 p_, uint256 y_, bool priced_)
    {
        (y_, priced_) = CryptoSwapMath._tryGetYAnalytic(ann, gamma, x0, d);
        if (priced_) p_ = CryptoSwapMath._getP(ann, gamma, x0, y_, d);
    }

    /// @notice `j` moved `step` lattice points onto (`toClampSide`) or off the clamp side, clamped to the lattice.
    /// @param l The lattice context (credit: the clamp side lies above the root, debt: below).
    /// @param j The lattice index.
    /// @param step The distance.
    /// @param toClampSide Whether to move toward the clamp side.
    /// @return c_ The moved index (`j` itself when the lattice ends there).
    function _latticeStep(Lattice memory l, uint256 j, uint256 step, bool toClampSide)
        private
        pure
        returns (uint256 c_)
    {
        if (l.favorCredit != toClampSide) c_ = j > l.jMin + step ? j - step : l.jMin;
        else c_ = j + step < l.jMax ? j + step : l.jMax;
    }

    /// @notice The canonical bisection behind the entrypoints above; ok_ == false when targetP is not bracketed.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param targetP The target `getP` spot — coin 1 in coin-0 units (WAD, pre-scale).
    /// @param favorCredit The solvency clamp side: true ⇒ implied price `≥ targetP` (credit), false ⇒ `≤`
    /// (debt).
    /// @return ok_ False when `targetP` is not bracketed by the representable price window.
    /// @return x0_ Effective value-unit balance of coin0 (zero when `ok_ == false`).
    /// @return x1_ Effective value-unit balance of coin1, `= get_y(x0_)` (zero when `ok_ == false`).
    function _tryReconstruct(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit)
        private
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        // get_p is increasing in x0: pLo = p(lo) is the minimum, pHi = p(hi) the maximum representable price
        (uint256 lo, uint256 hi, uint256 pLo, uint256 pHi) = _canonicalBracket(ann, gamma, d);
        if (targetP < pLo || targetP > pHi) return (false, 0, 0);

        // hard invariant: p(lo) <= target <= p(hi) at every step (an endpoint only moves to a probe on its own
        // side) — the solvency direction is provable; the price tolerance is soft, no convergence revert exists
        // deterministic midpoints keep the result strictly monotone in the target (the bisection lattice, pinned
        // by the fuzz) — the property {solvePositioning} deliberately trades away
        for (uint256 i; i < MAX_BISECT && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 pMid = _priceAt(ann, gamma, d, mid);
            if (pMid <= targetP) {
                lo = mid; // p(lo) stays <= target
                pLo = pMid;
            } else {
                hi = mid; // p(hi) stays >= target
                pHi = pMid;
            }
            if (pHi - pLo <= targetP.fullMulDiv(PRICE_TOL_WAD, WAD)) break;
        }

        // lo has p(lo) <= target (favours debt: implied price not above target ⇒ debt never under-stated);
        // hi has p(hi) >= target (favours credit: implied price not below target ⇒ collateral never over-valued)
        x0_ = favorCredit ? hi : lo;
        x1_ = CryptoSwapMath._getY(ann, gamma, x0_, d);
        ok_ = true;
    }

    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (live curve).
    /// @param gamma Gamma (WAD, live curve).
    /// @param d The live invariant `D` (WAD value unit).
    /// @param x0 The value-unit coin0 balance to probe.
    /// @return p_ The canonical spot `get_p` at `(x0, get_y(x0))` on the fixed-`D` curve (WAD, pre-scale).
    function _priceAt(uint256 ann, uint256 gamma, uint256 d, uint256 x0) private pure returns (uint256 p_) {
        uint256 x1 = CryptoSwapMath._getY(ann, gamma, x0, d);
        p_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }
}
