// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import {
    A_MULTIPLIER,
    IWAD,
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MAX_ITER,
    MAX_X,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    MIN_X,
    MIN_X_RATIO,
    SEEDED_MAX_ITER
} from "./CryptoSwapConstants.sol";
import { WAD } from "./UniPoolConstants.sol";

/**
 * @title CryptoSwapMath
 * @notice Curve V2 ("cryptoswap", twocrypto-ng) math for a 2-coin pool: the invariant and single-balance Newton
 * solvers, spot price, price-scale-normalized value, exact-in/out swap pricing and the imbalance-scaled dynamic
 * fee rate.
 * @dev Solvers work in WAD value units (coin 1 pre-scaled by the price scale) with `ann` pre-scaled as
 * `A·4·A_MULTIPLIER`; {_getDy}/{_getDx}/{_getDynamicFeePips} convert raw reserves internally and are fee-free — the
 * swap layer applies UniPool's fee split. Newton solves are capped at {MAX_ITER} and revert rather than return
 * an unconverged value.
 */
library CryptoSwapMath {
    /// @dev WAD², the resolution K0 is carried at inside {_newtonDStep} (see there).
    uint256 private constant WAD_SQ = 1e36;

    /// @dev Cap on the root residual's staging exponent: keeps `v·WAD` and the squared term inside a word at
    /// `MIN_GAMMA`.
    uint256 private constant ROOT_K_MAX = 195;

    /// @dev Half-width, as a right shift of the value, of the window a cold Newton iterate is accepted in.
    uint256 private constant ROOT_WINDOW_SHIFT = 60;

    /// @dev Absolute floor (wei) of that window.
    uint256 private constant ROOT_WINDOW_WEI = 16;

    using FixedPointMathLib for uint256;

    /// @dev Newton iteration failed to converge within {MAX_ITER}.
    error CryptoSwapConvergence();
    /// @dev Inputs are outside the curve's safe domain (A, gamma, D, balances or their ratio out of bounds).
    error CryptoSwapInvalidInput();
    /// @dev A swap leg must move between the two distinct coins (indices 0 and 1).
    error CryptoSwapInvalidCoin();
    /// @dev The Newton solve returned a balance inconsistent with the reserves (stale cached `D` vs drained
    /// reserves); typed instead of an underflow panic.
    error CryptoSwapInvalidSolve();

    /**
     * @notice Curve V2 pricing state for a 2-coin pool, in raw token units plus the curve parameters.
     * @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
     * @param gamma Gamma (WAD).
     * @param priceScale The price scale: coin 0 per coin 1 (WAD).
     * @param d The cached invariant `D` for the current `(reserve0, reserve1)` (WAD value unit).
     * @param precision0 `10^(18 - decimals0)` for coin 0.
     * @param precision1 `10^(18 - decimals1)` for coin 1.
     * @param reserve0 Raw reserve of coin 0.
     * @param reserve1 Raw reserve of coin 1.
     */
    struct CurveState {
        uint256 ann;
        uint256 gamma;
        uint256 priceScale;
        uint256 d;
        uint256 precision0;
        uint256 precision1;
        uint256 reserve0;
        uint256 reserve1;
    }

    /**
     * @notice {tryGetDx}'s search state, threaded as ONE memory pointer (stack depth with legacy codegen).
     * @param st The Curve pricing state.
     * @param i The input coin index (0 or 1).
     * @param j The output coin index (0 or 1).
     * @param dy The raw output amount of coin `j` to reach.
     * @param d The fresh invariant of `st`'s reserves.
     * @param bad The highest input known to fall short of `dy`.
     * @param good The lowest input known to reach `dy`, or to lie past the `y` solve's domain while `fenced`.
     * @param badIn The value-unit IN balance after `bad` (zero until probed).
     * @param goodIn The value-unit IN balance after `good` (zero until probed).
     * @param fenced Whether `good` lies past the `y` solve's domain instead of reaching.
     */
    struct DxSearch {
        CurveState st;
        uint256 i;
        uint256 j;
        uint256 dy;
        uint256 d;
        uint256 bad;
        uint256 good;
        uint256 badIn;
        uint256 goodIn;
        bool fenced;
    }

    /// @notice Computes the invariant `D` for balances `(x0, x1)`. Port of Curve `newton_D`, cold-started.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0 (WAD).
    /// @param x1 Value-unit balance of coin 1 (WAD).
    /// @return d_ The invariant `D`.
    function _getD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) internal pure returns (uint256 d_) {
        bool ok;
        (d_, ok) = _tryGetD(ann, gamma, x0, x1);
        if (!ok) revert CryptoSwapInvalidInput();
    }

    /// @notice As {_getD}, but the relative balance-geometry rejections (pre-Newton ratio floor, `D` collapse,
    /// post-Newton `x/D` band) return `(0, false)` and the absolute-scale `[MIN_D, MAX_D]` domain rejection
    /// returns the solved `(d_, false)` instead of reverting — the failure-as-value forms drained-state
    /// classifiers consume (only a zero `d_` carries drain orientation); absolute failures (`ann`/`gamma` range,
    /// largest-balance scale, non-convergence at or above `MIN_D`) revert.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0 (WAD).
    /// @param x1 Value-unit balance of coin 1 (WAD).
    /// @return d_ The invariant `D` (on failure: zero for geometry, the out-of-domain solve for the `D` band).
    /// @return ok_ Whether the balances are inside the solve's acceptance domain.
    function _tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) internal pure returns (uint256 d_, bool ok_) {
        if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA) revert CryptoSwapInvalidInput();

        // sort descending; the product is order-invariant. The ratio check also guarantees lo > 0
        (uint256 hi, uint256 lo) = x0 >= x1 ? (x0, x1) : (x1, x0);
        if (hi < MIN_X || hi > MAX_X) revert CryptoSwapInvalidInput();
        if (lo * WAD / hi < MIN_X_RATIO) return (0, false);

        d_ = 2 * FixedPointMathLib.sqrt(hi * lo); // seed D ≈ 2·sqrt(x0·x1)

        for (uint256 i; i < MAX_ITER; ++i) {
            uint256 dPrev = d_;
            if (d_ == 0) return (0, false);

            d_ = _newtonDStep(ann, gamma, hi, lo, d_);

            uint256 diff = d_ > dPrev ? d_ - dPrev : dPrev - d_;
            if (diff * 10 ** 14 < FixedPointMathLib.max(10 ** 16, d_)) return _classifyD(gamma, hi, lo, d_);
        }
        // below MIN_D the tolerance floors at 100 wei, which a high-gamma step's rounding can cycle around without
        // meeting: that iterate is out of the [MIN_D, MAX_D] domain whatever its last wei, so it is classified as a
        // converged one would be
        if (d_ != 0 && d_ < MIN_D) return _classifyD(gamma, hi, lo, d_);
        revert CryptoSwapConvergence();
    }

    /// @notice As {_tryGetD}, Newton-seeded at a caller-supplied `dSeed` (0 ⇒ cold) — Curve's warm `newton_D`, the
    /// seed clamped into the root's bracket `[2·√(x0·x1), x0 + x1]`. Only an in-domain warm root is
    /// returned; a warm attempt that misses within {SEEDED_MAX_ITER} or lands outside the acceptance domain is
    /// re-solved from the cold seed, so every failure is {_tryGetD}'s. A warm root sits within the Newton tolerance
    /// of the cold one, not bit-identical to it.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0 (WAD).
    /// @param x1 Value-unit balance of coin 1 (WAD).
    /// @param dSeed The Newton warm start for `D` (0 ⇒ cold solve).
    /// @return d_ The invariant `D` (on failure: {_tryGetD}'s value).
    /// @return ok_ Whether the balances are inside the solve's acceptance domain.
    function _tryGetDSeeded(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        internal
        pure
        returns (uint256 d_, bool ok_)
    {
        if (dSeed != 0) {
            // {_tryGetD}'s input gates, verbatim
            if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA) revert CryptoSwapInvalidInput();
            (uint256 hi, uint256 lo) = x0 >= x1 ? (x0, x1) : (x1, x0);
            if (hi < MIN_X || hi > MAX_X) revert CryptoSwapInvalidInput();
            if (lo * WAD / hi < MIN_X_RATIO) return (0, false);

            // warm start as in Curve's newton_D with K0_prev, capped at S and floored at the cold seed 2·√(x0·x1):
            // the root lies between the constant-product and constant-sum invariants, so a seed outside that
            // bracket (a stale checkpoint) would only start the iteration where the cold solve never runs
            d_ = FixedPointMathLib.min(FixedPointMathLib.max(dSeed, 2 * FixedPointMathLib.sqrt(hi * lo)), hi + lo);
            for (uint256 j; j < SEEDED_MAX_ITER; ++j) {
                uint256 dPrev = d_;
                if (d_ == 0) break;
                d_ = _newtonDStep(ann, gamma, hi, lo, d_);

                uint256 diff = d_ > dPrev ? d_ - dPrev : dPrev - d_;
                if (diff * 10 ** 14 < FixedPointMathLib.max(10 ** 16, d_)) {
                    (, bool inDomain) = _classifyD(gamma, hi, lo, d_);
                    if (inDomain) return (d_, true);
                    break;
                }
            }
            // the warm attempt missed or left the domain: discard it and restart cold (identical failure surface)
        }
        return _tryGetD(ann, gamma, x0, x1);
    }

    /// @notice {_tryGetD}'s verdict on a settled iterate: the post-Newton `x/D` band, then the `[MIN_D, MAX_D]` band.
    /// @param gamma Gamma (WAD).
    /// @param hi The larger value-unit balance (WAD).
    /// @param lo The smaller value-unit balance (WAD).
    /// @param d The settled iterate (nonzero).
    /// @return d_ The invariant `D` (zero on a band rejection, `d` on a `[MIN_D, MAX_D]` rejection).
    /// @return ok_ Whether both bands accept `d`.
    function _classifyD(uint256 gamma, uint256 hi, uint256 lo, uint256 d) private pure returns (uint256 d_, bool ok_) {
        // each balance/D ratio sits in {_tryGetY}'s band, so a priced state is one get_y solves at either balance:
        // [5e15, 5e19] (WAD) at or below MAX_GAMMA_SMALL, rising to [gamma/4, limMul/2] above it
        uint256 limMul = _limMul(gamma);
        uint256 lower = 10 ** 36 / 2 / limMul;
        uint256 upper = limMul / 2;
        uint256 f0 = hi * WAD / d;
        uint256 f1 = lo * WAD / d;
        if (f0 < lower || f0 > upper || f1 < lower || f1 > upper) return (0, false);
        // never accept a D the consumers' static [MIN_D, MAX_D] bands ({_tryGetY}/{_getP}) reject — an
        // out-of-domain solve must fail here as a value, not surface later from a committed checkpoint;
        // the solved `d` rides along (the sole nonzero-`d_` failure) so classifiers can split absolute
        // scale from drain geometry ({UniPoolPairPriceEma._trySolveDAndSpot})
        if (d < MIN_D || d > MAX_D) return (d, false);
        return (d, true);
    }

    /// @notice One reference `newton_D` step, in its own stack frame so {_tryGetD} fits the EVM's 16-slot reach
    /// without `via_ir`.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param hi The larger value-unit balance (WAD).
    /// @param lo The smaller value-unit balance (WAD).
    /// @param d The current iterate of the invariant.
    /// @return dNext_ The next iterate.
    function _newtonDStep(uint256 ann, uint256 gamma, uint256 hi, uint256 lo, uint256 d)
        private
        pure
        returns (uint256 dNext_)
    {
        uint256 s = hi + lo;
        // K0 = 4·x0·x1·WAD² / D², carried at WAD² (1e36) — NOT WAD. At WAD its last bit is ~1.1e-18 relative,
        // and the step is order-1 sensitive to it, so that bit is worth ~4.6e6 wei of D at D ≈ 4e24. Because K0 is
        // rebuilt from the current iterate every round, a WAD-resolution K0 leaves the integer map with NO fixed
        // point: it limit-cycles ~1.4e6 wide, and {UniPoolPairRepeg._accrueProfit} then reads that as an LP loss.
        uint256 k0 = (4 * WAD_SQ).fullMulDiv(hi, d).fullMulDiv(lo, d);

        uint256 mul1;
        uint256 negFPrime;
        {
            // g1k0 = |gamma + WAD − K0| + 1, at K0's scale
            uint256 g1k0Base = (gamma + WAD) * WAD;
            uint256 g1k0 = g1k0Base > k0 ? g1k0Base - k0 + 1 : k0 - g1k0Base + 1;

            // mul1 = WAD·D/gamma · g1k0/gamma · g1k0·A_MULTIPLIER / ann — the extra WAD in each divisor absorbs
            // g1k0's WAD² scale, so mul1 keeps its original magnitude
            mul1 = WAD.fullMulDiv(d, gamma);
            mul1 = mul1.fullMulDiv(g1k0, gamma * WAD);
            mul1 = mul1.fullMulDiv(g1k0 * A_MULTIPLIER, ann * WAD);

            // mul2 = 4·K0 / g1k0 — scale-free, both operands are at WAD²
            uint256 mul2 = (4 * WAD).fullMulDiv(k0, g1k0);
            // −f'(D) is a checked subtraction (positive in the valid domain)
            negFPrime = s + s.fullMulDiv(mul2, WAD) + mul1.fullMulDiv(2 * WAD, k0) - mul2.fullMulDiv(d, WAD);
        }

        // newton step: D −= f/f', expanded into D_plus − D_minus
        uint256 dPlus = d.fullMulDiv(negFPrime + s, negFPrime);
        uint256 dMinus = d.fullMulDiv(d, negFPrime);
        // divide LAST: `mul1 / negFPrime` truncated the ratio to a ~1e14 integer before scaling, which is the
        // second half of the same defect — either channel left coarse pins the residual near a third of a
        // virtual-price lattice cell no matter how exact the other is
        uint256 corr = d.fullMulDiv(mul1, negFPrime) / WAD;
        if (WAD_SQ > k0) {
            dMinus += corr.fullMulDiv(WAD_SQ - k0, k0);
        } else {
            dMinus -= corr.fullMulDiv(k0 - WAD_SQ, k0);
        }

        dNext_ = dPlus > dMinus ? dPlus - dMinus : (dMinus - dPlus) / 2;
    }

    /// @notice Solves the invariant for one balance `y` given the other balance `x` and invariant `d`. Port of
    /// Curve's Newton `get_y`.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @return y_ The value-unit balance of the solved-for coin (WAD).
    function _getY(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal pure returns (uint256 y_) {
        bool ok;
        (y_, ok) = _tryGetY(ann, gamma, x, d);
        if (!ok) revert CryptoSwapInvalidInput();
    }

    /// @notice As {_getY}, but the x/D-geometry rejections (`d` range, pre-Newton `k0i` drift bound, post-Newton
    /// `y/D` band) return `(0, false)` instead of reverting; `ann`/`gamma` range and non-convergence still revert.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @return y_ The value-unit balance of the solved-for coin (zero when `ok == false`).
    /// @return ok_ Whether the inputs are inside the solve's acceptance domain.
    function _tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal pure returns (uint256 y_, bool ok_) {
        if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA) revert CryptoSwapInvalidInput();
        if (d < MIN_D || d > MAX_D) return (0, false);

        // lim_mul bounds how far y_ may drift, keeping Newton in its convergent region
        uint256 limMul = _limMul(gamma);

        // gate before seeding: the drift bound rejects x == 0, which the seed would divide by
        uint256 k0i = (2 * WAD).fullMulDiv(x, d);
        if (k0i < 10 ** 36 / limMul || k0i > limMul) return (0, false);
        y_ = d.fullMulDiv(d, x * 4); // seed y_ ≈ D²/(4·x)

        uint256 convergenceLimit = FixedPointMathLib.max(FixedPointMathLib.max(x / 10 ** 14, d / 10 ** 14), 100);

        for (uint256 j; j < MAX_ITER; ++j) {
            uint256 yPrev = y_;

            bool skipCheck;
            (y_, skipCheck) = _newtonYStep(ann, gamma, x, d, k0i, y_);
            if (skipCheck) continue;

            uint256 diff = y_ > yPrev ? y_ - yPrev : yPrev - y_;
            if (diff < FixedPointMathLib.max(convergenceLimit, y_ / 10 ** 14)) {
                uint256 frac = y_ * WAD / d;
                if (frac < 10 ** 36 / 2 / limMul || frac > limMul / 2) return (0, false);
                return (y_, true);
            }
        }
        revert CryptoSwapConvergence();
    }

    /// @notice {_tryGetY}'s drift limit (Curve `lim_mul`): accepted balances sit in `[1e36/2/limMul, limMul/2]`·D.
    /// @param gamma Gamma (WAD).
    /// @return limMul_ The drift limit (WAD).
    function _limMul(uint256 gamma) internal pure returns (uint256 limMul_) {
        limMul_ = 100 * WAD;
        if (gamma > MAX_GAMMA_SMALL) limMul_ = limMul_ * MAX_GAMMA_SMALL / gamma;
    }

    /// @notice As {_getY}, Newton-seeded at a caller-supplied `ySeed` (0 ⇒ cold); a warm attempt that misses within
    /// {SEEDED_MAX_ITER}, or a seed above `K0 = 1 + gamma/2`, is re-solved from the cold seed, so result and failure
    /// surface match {_getY}.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @param ySeed The Newton warm start for the solved-for balance (0 ⇒ cold solve).
    /// @return y_ The value-unit balance of the solved-for coin (WAD).
    function _getYSeeded(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 ySeed)
        internal
        pure
        returns (uint256 y_)
    {
        bool ok;
        (y_, ok) = _tryGetYSeeded(ann, gamma, x, d, ySeed);
        if (!ok) revert CryptoSwapInvalidInput();
    }

    /// @notice As {_getYSeeded}, with a solve-domain rejection returned as `ok == false` ({_tryGetY}'s contract).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @param ySeed The Newton warm start for the solved-for balance (0 ⇒ cold solve).
    /// @return y_ The value-unit balance of the solved-for coin (zero when `ok == false`).
    /// @return ok_ Whether the inputs are inside the solve's acceptance domain.
    function _tryGetYSeeded(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 ySeed)
        internal
        pure
        returns (uint256 y_, bool ok_)
    {
        if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA) revert CryptoSwapInvalidInput();
        if (d < MIN_D || d > MAX_D) return (0, false);

        if (ySeed != 0) {
            // {_tryGetY}'s domain gates, verbatim
            uint256 limMul = _limMul(gamma);
            uint256 k0i = (2 * WAD).fullMulDiv(x, d);
            if (k0i < 10 ** 36 / limMul || k0i > limMul) return (0, false);

            uint256 convergenceLimit = FixedPointMathLib.max(FixedPointMathLib.max(x / 10 ** 14, d / 10 ** 14), 100);

            // a seed above K0 = 1 + gamma/2 can only restart from the cold seed ({_newtonYStep}): skip the warm
            // attempt instead of spending its budget on that restart
            if ((k0i * 2).fullMulDiv(ySeed, d) > WAD + gamma / 2) return _tryGetY(ann, gamma, x, d);

            y_ = ySeed;
            for (uint256 j; j < SEEDED_MAX_ITER; ++j) {
                uint256 yPrev = y_;
                bool skipCheck;
                (y_, skipCheck) = _newtonYStep(ann, gamma, x, d, k0i, y_);
                if (skipCheck) continue;

                uint256 diff = y_ > yPrev ? y_ - yPrev : yPrev - y_;
                if (diff < FixedPointMathLib.max(convergenceLimit, y_ / 10 ** 14)) {
                    uint256 frac = y_ * WAD / d;
                    if (frac < 10 ** 36 / 2 / limMul || frac > limMul / 2) return (0, false);
                    return (y_, true);
                }
            }
            // the warm attempt missed: discard it and restart cold (bounded waste, identical failure surface)
        }
        return _tryGetY(ann, gamma, x, d);
    }

    /// @notice As {_getYSeeded} with the Cardano analytic root ({_cardanoYSeed}) as the seed; published so a consumer
    /// reaches the analytic solve across the library seam instead of inlining its Newton/Cardano closure.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @return y_ The value-unit balance of the solved-for coin (WAD).
    function getYAnalytic(uint256 ann, uint256 gamma, uint256 x, uint256 d) public pure returns (uint256 y_) {
        return _getYSeeded(ann, gamma, x, d, _cardanoYSeed(ann, gamma, x, d));
    }

    /// @notice As {getYAnalytic}, with a solve-domain rejection returned as `ok_ == false` ({_tryGetY}'s contract).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @return y_ The value-unit balance of the solved-for coin (zero when `ok_ == false`).
    /// @return ok_ Whether the inputs are inside the solve's acceptance domain.
    function tryGetYAnalytic(uint256 ann, uint256 gamma, uint256 x, uint256 d)
        public
        pure
        returns (uint256 y_, bool ok_)
    {
        return _tryGetYAnalytic(ann, gamma, x, d);
    }

    /// @notice As {getYAnalytic}, with a solve-domain rejection returned as `ok == false` ({_tryGetY}'s contract).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @return y_ The value-unit balance of the solved-for coin (zero when `ok == false`).
    /// @return ok_ Whether the inputs are inside the solve's acceptance domain.
    function _tryGetYAnalytic(uint256 ann, uint256 gamma, uint256 x, uint256 d)
        internal
        pure
        returns (uint256 y_, bool ok_)
    {
        return _tryGetYSeeded(ann, gamma, x, d, _cardanoYSeed(ann, gamma, x, d));
    }

    /// @notice The Cardano analytic root of the fixed-`D` `get_y` cubic, as a Newton seed only — 0 on any domain
    /// or conditioning gate, never a value to use unpolished ({_tryGetYSeeded}'s output contract is
    /// seed-independent).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @return ySeed_ The analytic root `Y·d` (WAD value unit), or 0 when gated (cold Newton).
    function _cardanoYSeed(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal pure returns (uint256 ySeed_) {
        if (x == 0 || d < MIN_D || d > MAX_D) return 0;
        uint256 xr = x.fullMulDiv(WAD, d);
        // the reconstruction window [D/64, 4D] plus margin — outside it the cold CP seed is competitive anyway,
        // and the bound is what keeps every staging product below int256 range
        if (xr < WAD / 128 || xr > 8 * WAD) return 0;
        (int256 b, int256 c, int256 e) = _cardanoCoeffs(ann, gamma, xr);
        int256 yWad = _cardanoRoot(b, c, e);
        if (yWad <= 0) return 0;
        ySeed_ = SafeCastLib.toUint256(yWad).fullMulDiv(d, WAD);
    }

    /// @notice The monic cubic's coefficients `Y³ + b·Y² + c·Y + e` (the raw cubic divided by `−16X³`), signed
    /// WAD.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param xr `X = x/D` (WAD).
    /// @return b_ The `Y²` coefficient (WAD).
    /// @return c_ The `Y` coefficient (WAD).
    /// @return e_ The constant coefficient (WAD).
    function _cardanoCoeffs(uint256 ann, uint256 gamma, uint256 xr)
        private
        pure
        returns (int256 b_, int256 c_, int256 e_)
    {
        // bounds with X ∈ [1/128, 8] and params inside the CryptoSwapConstants window (4·A·γ² ≤ 1.6e21 WAD):
        // |b_|, |c_| ≤ ~1.7e24, |e_| ≤ ~4.7e22 — every staged product below stays far inside int256
        uint256 g1 = WAD + gamma;
        uint256 n4a = ann * (gamma * gamma) / (A_MULTIPLIER * WAD); // 4·A·γ² (WAD); ann·γ² ≤ 1.6e42, safe
        uint256 den2 = 16 * xr.fullMulDiv(xr, WAD); // 16X² (WAD)
        uint256 den3 = den2.fullMulDiv(4 * xr, WAD); // 64X³ (WAD)

        // b_ = (n4a − 4X(1+2g1)) / 16X²
        int256 numB = SafeCastLib.toInt256(n4a) - SafeCastLib.toInt256(4 * xr.fullMulDiv(WAD + 2 * g1, WAD));
        b_ = numB * IWAD / SafeCastLib.toInt256(den2);

        // c_ = (g1(2+g1) + n4a(X−1)) / 16X²
        int256 numC = SafeCastLib.toInt256(g1.fullMulDiv(2 * WAD + g1, WAD));
        numC = numC + SafeCastLib.toInt256(n4a) * (SafeCastLib.toInt256(xr) - IWAD) / IWAD;
        c_ = numC * IWAD / SafeCastLib.toInt256(den2);

        // e_ = −g1² / 64X³
        e_ = -SafeCastLib.toInt256(g1.fullMulDiv(g1, den3));
    }

    /// @notice Cardano on the depressed cubic (`yWad ≤ 0` means gated), gated on `p > 0` where the cubic is
    /// strictly increasing — exactly one real root, no branch ambiguity. Signed WAD throughout.
    /// @param b The `Y²` coefficient (WAD).
    /// @param c The `Y` coefficient (WAD).
    /// @param e The constant coefficient (WAD).
    /// @return yWad_ The real root `Y` (WAD; `≤ 0` means gated).
    function _cardanoRoot(int256 b, int256 c, int256 e) private pure returns (int256 yWad_) {
        int256 bSq = b * b / IWAD;
        int256 p = c - bSq / 3;
        // the 1e6 floor (1e-12 real) also skips the near-triple-root zone where the staging underflows
        if (p < 1e6) return 0;
        int256 q = 2 * (bSq * b / IWAD) / 27 - (b * c / IWAD) / 3 + e;

        // Δ = q²/4 + p³/27 (> 0 since p > 0). |q| ≤ ~1e33 ⇒ q² ≤ 1e66 (safe); p ≤ ~1.3e24 ⇒ p·p ≤
        // 1.7e48 (safe)
        uint256 pAbs = SafeCastLib.toUint256(p);
        uint256 qAbs = SafeCastLib.toUint256(q < 0 ? -q : q);
        uint256 delta = (qAbs * qAbs / WAD) / 4 + (pAbs * pAbs / 27).fullMulDiv(pAbs, 1e36);
        uint256 s = FixedPointMathLib.sqrtWad(delta);

        // cancellation-free branch: w and −q share a sign, |w| = |q|/2 + √Δ
        int256 u = SafeCastLib.toInt256(FixedPointMathLib.cbrtWad(qAbs / 2 + s));
        if (q > 0) u = -u;
        if (u == 0) return 0;

        int256 t = u + (-p * IWAD) / (3 * u); // v = −p/(3u), Vieta mate
        yWad_ = t - b / 3;
    }

    /// @notice One reference `newton_y` step, in its own stack frame so {_tryGetY} fits the EVM's 16-slot reach
    /// without `via_ir`.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @param k0i The warm-start ratio `2·WAD·x/d`.
    /// @param y The current iterate.
    /// @return yNext_ The next iterate.
    /// @return skipCheck_ True when the round moved `y` without a Newton step (the reference halving on a
    /// non-positive derivative, or a cold-seed restart from above `K0 = 1 + gamma/2` or the zero-derivative band);
    /// the caller skips that round's convergence check.
    function _newtonYStep(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 k0i, uint256 y)
        private
        pure
        returns (uint256 yNext_, bool skipCheck_)
    {
        uint256 k0 = (k0i * 2).fullMulDiv(y, d);
        // K0 == 1 + gamma is a false fixed point of the step (a pole in the derivative estimate) that no root can
        // reach (roots have K0 <= 1); restart from the cold seed, whose S >= D trajectory cannot cross back — a
        // halved y does whenever x + y/2 < D and cycles the warm budget away
        if (k0 > WAD + gamma / 2) return (d.fullMulDiv(d, x * 4), true);
        uint256 s = x + y;

        uint256 mul1;
        uint256 mul2;
        {
            uint256 g1k0 = gamma + WAD - k0 + 1;

            mul1 = WAD.fullMulDiv(d, gamma);
            mul1 = mul1.fullMulDiv(g1k0, gamma);
            mul1 = mul1.fullMulDiv(g1k0 * A_MULTIPLIER, ann);
            mul2 = WAD + (2 * WAD).fullMulDiv(k0, g1k0); // 1 + 2·K0/g1k0
        }

        uint256 yfPrime = WAD * y + s * mul2 + mul1;
        uint256 dyfPrime = d * mul2;
        // non-positive derivative: halve y; skipCheck_ makes the caller skip this round's convergence check
        // (mirrors the reference `newton_y` continue) — the yPlus < yMinus halving below falls through to the check
        if (yfPrime < dyfPrime) return (y / 2, true);
        yfPrime -= dyfPrime;
        // `fPrime = yfPrime / y` would truncate to ZERO: the reference divides by it three times (a 0x12 panic in the
        // ~1e-20-wide band just above the zero-derivative point); restart from the cold seed
        if (yfPrime < y) return (d.fullMulDiv(d, x * 4), true);
        uint256 fPrime = yfPrime / y;

        // y −= f/f', expanded into y_plus − y_minus
        uint256 yMinus = mul1 / fPrime;
        uint256 yPlus = (yfPrime + WAD * d) / fPrime + yMinus.fullMulDiv(WAD, k0);
        yMinus += WAD * s / fPrime;

        yNext_ = yPlus < yMinus ? y / 2 : yPlus - yMinus;
    }

    /// @notice Spot price of coin 1 in coin-0 units (WAD) on the canonical coin0-per-coin1 axis, before the
    /// pool's price scale is applied (the caller multiplies by `price_scale`). Port of Curve `get_p`.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0 (WAD).
    /// @param x1 Value-unit balance of coin 1 (WAD).
    /// @param d The invariant `D` for `(x0, x1)` (WAD).
    /// @return p_ The spot price of coin 1 in coin 0 (WAD).
    function _getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) internal pure returns (uint256 p_) {
        if (d < MIN_D || d > MAX_D) revert CryptoSwapInvalidInput();

        // K0 = 4·x0·x1 / D², in 1e36 precision
        uint256 k0 = (4 * x0).fullMulDiv(x1, d).fullMulDiv(10 ** 36, d);

        // GK0 = 2·K0³/1e72 + (gamma+WAD)² − K0²/1e36·(2·gamma + 3·WAD)/WAD  (positive in the valid domain)
        uint256 gk0 = (2 * k0).fullMulDiv(k0, 10 ** 36).fullMulDiv(k0, 10 ** 36) + (gamma + WAD) * (gamma + WAD)
            - k0.fullMulDiv(k0, 10 ** 36).fullMulDiv(2 * gamma + 3 * WAD, WAD);

        // 4·A·gamma²
        uint256 nnag2 = ann.fullMulDiv(gamma * gamma, A_MULTIPLIER);

        uint256 denominator = gk0 + nnag2.fullMulDiv(x0, d).fullMulDiv(k0, 10 ** 36);
        uint256 numeratorInner = gk0 + nnag2.fullMulDiv(x1, d).fullMulDiv(k0, 10 ** 36);

        p_ = x0.fullMulDiv(numeratorInner, x1).fullMulDiv(WAD, denominator);
    }

    /// @notice {_getP} on a point given per unit of `D`, whose `K0` the caller already holds: `get_p` is homogeneous
    /// in `(x0, x1, D)`, so the balances enter as fractions of `D` and `K0` is not re-derived from them.
    /// @param gamma Gamma (WAD).
    /// @param nnag2 `4·A·gamma²` as {_getP} derives it (`ann·gamma²/A_MULTIPLIER`, 1e36 precision).
    /// @param k0 The point's `K0 = 4·x0·x1/D²` (WAD).
    /// @param u0 Coin 0's balance over `D` (WAD, nonzero).
    /// @param u1 Coin 1's balance over `D` (WAD, nonzero).
    /// @return p_ The spot price of coin 1 in coin 0 (WAD).
    function _getPUnit(uint256 gamma, uint256 nnag2, uint256 k0, uint256 u0, uint256 u1)
        internal
        pure
        returns (uint256 p_)
    {
        uint256 k36 = k0 * WAD;
        uint256 k2 = k36.fullMulDiv(k36, WAD_SQ);
        // GK0 as {_getP}, in 1e36 precision
        uint256 gk0 =
            (2 * k2).fullMulDiv(k36, WAD_SQ) + (gamma + WAD) * (gamma + WAD) - k2.fullMulDiv(2 * gamma + 3 * WAD, WAD);
        uint256 nnag2k0 = nnag2.fullMulDiv(k36, WAD_SQ);
        uint256 denominator = gk0 + nnag2k0.fullMulDiv(u0, WAD);
        uint256 numeratorInner = gk0 + nnag2k0.fullMulDiv(u1, WAD);
        p_ = u0.fullMulDiv(numeratorInner, u1).fullMulDiv(WAD, denominator);
    }

    /// @notice The price-scale-normalized pool value `xcp = D / (2·sqrt(price_scale))`. Port of Curve `get_xcp`.
    /// @param d The invariant `D` (WAD).
    /// @param priceScale The price scale (WAD). Must be > 0.
    /// @return xcp_ The price-scale-normalized pool value.
    function _getXcp(uint256 d, uint256 priceScale) internal pure returns (uint256 xcp_) {
        if (priceScale == 0) revert CryptoSwapInvalidInput();
        xcp_ = d * WAD / 2 / FixedPointMathLib.sqrt(WAD * priceScale);
    }

    /// @notice The Curve V2 imbalance-scaled fee rate in pips: interpolates between `midFeePips` (balanced pool)
    /// and `outFeePips` (imbalanced pool) by the balance measure `K = 4·x0·x1/(x0+x1)²`, rounded up. Port of Curve
    /// twocrypto-ng `_fee`.
    /// @param midFeePips The fee at perfect balance (pips).
    /// @param outFeePips The fee at deep imbalance (pips).
    /// @param feeGamma The dynamic-fee `fee_gamma` (WAD); LARGER blends towards `midFeePips`, not away.
    /// @param x0 Value-unit balance of coin 0 (WAD).
    /// @param x1 Value-unit balance of coin 1 (WAD).
    /// @return feePips_ The fee rate (pips).
    function _getFeeRate(uint256 midFeePips, uint256 outFeePips, uint256 feeGamma, uint256 x0, uint256 x1)
        internal
        pure
        returns (uint256 feePips_)
    {
        uint256 b = x0 + x1;
        if (b == 0) revert CryptoSwapInvalidInput();
        // per Curve `_fee`: K = N^N·x0·x1/(x0+x1)² with N = 2
        uint256 k = (4 * WAD).fullMulDiv(x0, b).fullMulDiv(x1, b);
        // by AM-GM, K ≤ WAD (the floored staging can only lower it): the subtraction cannot underflow
        uint256 f = feeGamma.fullMulDiv(WAD, feeGamma + (WAD - k));
        // round up: favour the pool
        feePips_ = (midFeePips * f + outFeePips * (WAD - f) + WAD - 1) / WAD;
    }

    /// @notice The dynamic swap fee (pips) for an exact-in trade of gross `dx` of coin `i`: {_getFeeRate} on the
    /// hypothetical fee-free post-swap balances (input grown by the whole `dx`, output re-solved at the cached
    /// `d`); an unpriceable post-state returns `outFeePips` instead of reverting, but on a drained terminal the cached
    /// `d` can solve to a near-balanced output and return about `midFeePips`. Depends only on the pre-swap
    /// state and `dx`, never on wall/curve routing (fee invariance).
    /// @param st The Curve pricing state (raw reserves + curve parameters + cached `d`).
    /// @param i The input coin index (0 or 1).
    /// @param dx The raw GROSS input amount of coin `i`.
    /// @param midFeePips The fee at perfect balance (pips).
    /// @param outFeePips The fee at deep imbalance (pips).
    /// @param feeGamma The dynamic-fee `fee_gamma` (WAD); LARGER blends towards `midFeePips`, not away.
    /// @return feePips_ The fee rate (pips).
    function _getDynamicFeePips(
        CurveState memory st,
        uint256 i,
        uint256 dx,
        uint256 midFeePips,
        uint256 outFeePips,
        uint256 feeGamma
    ) internal pure returns (uint256 feePips_) {
        if (i > 1) revert CryptoSwapInvalidCoin();

        uint256[2] memory bal = [st.reserve0, st.reserve1];
        bal[i] += dx;
        uint256 xi = _toValueUnit(bal[i], i, st);
        (uint256 y, bool ok) = _tryGetY(st.ann, st.gamma, xi, st.d);
        if (!ok) return outFeePips;
        feePips_ = _getFeeRate(midFeePips, outFeePips, feeGamma, xi, y);
    }

    /// @notice Exact-in swap pricing, fee-free (the swap layer applies the fee split on top): the raw output of
    /// coin `j` for a raw input `dx` of coin `i`. Port of Curve `get_dy`. Reverts when the current reserves are
    /// unpriceable (drained/one-sided terminal); use {tryGetDy} to refuse the leg as a value instead.
    /// @param st The Curve pricing state (raw reserves + curve parameters + cached `d`).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dx The raw input amount of coin `i`.
    /// @return dy_ The raw output amount of coin `j`.
    function _getDy(CurveState memory st, uint256 i, uint256 j, uint256 dx) internal pure returns (uint256 dy_) {
        bool ok;
        (dy_, ok) = tryGetDy(st, i, j, dx);
        // stale cached `d` (drained terminal) or an inconsistent solve: typed, not a 0x11 panic
        if (!ok) revert CryptoSwapInvalidSolve();
    }

    /// @notice As {_getDy}, but returns `ok_ == false` instead of reverting when the FRESHLY-solved `d` (never
    /// the cached `st.d`) cannot price the leg — a drained/one-sided terminal, or a `dx` past the solver's
    /// liquidity limit (where {UniPoolPairRamp.currentAGammaAndD} serves the
    /// pre-drain invariant) — lets a residual-swap caller refuse the curve leg.
    /// @param st The Curve pricing state (raw reserves + curve parameters + cached `d`).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dx The raw input amount of coin `i`.
    /// @return dy_ The raw output amount of coin `j` (zero when `ok_ == false`).
    /// @return ok_ Whether the cached `d` prices this leg (false ⇒ stale/one-sided terminal, caller must refuse).
    function tryGetDy(CurveState memory st, uint256 i, uint256 j, uint256 dx)
        public
        pure
        returns (uint256 dy_, bool ok_)
    {
        if (i == j || i > 1 || j > 1) revert CryptoSwapInvalidCoin();

        // price against a `d` FRESH-solved from the current reserves, never the cached `st.d`. In a
        // drained/one-sided terminal the cached D is the pre-drain invariant ({UniPoolPairRamp.currentAGammaAndD}
        // keeps it), and the `y > xj` guard below catches only the drain-FURTHER direction — refilling the drained
        // input side keeps `y < xj` and would sell the seized-collateral surplus at the pre-drain price. Outside the
        // priceable domain there is no invariant to re-solve: refuse the leg
        (uint256 d, bool solved) = _trySolveReserveD(st);
        if (!solved) return (0, false);
        return _tryGetDyAtD(st, i, j, dx, d);
    }

    /// @notice {tryGetDy} on an invariant the caller ALREADY solved from `st`'s current reserves
    /// ({_trySolveReserveD}, or a solve of the identical inputs) — never the cached `st.d`.
    /// @param st The Curve pricing state (raw reserves + curve parameters).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dx The raw input amount of coin `i`.
    /// @param reserveD The invariant freshly solved from `st.reserve0`/`st.reserve1`.
    /// @return dy_ The raw output amount of coin `j` (zero when `ok_ == false`).
    /// @return ok_ Whether `reserveD` prices this leg (false ⇒ past the liquidity limit, caller must refuse).
    function tryGetDyOn(CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 reserveD)
        public
        pure
        returns (uint256 dy_, bool ok_)
    {
        if (i == j || i > 1 || j > 1) revert CryptoSwapInvalidCoin();
        return _tryGetDyAtD(st, i, j, dx, reserveD);
    }

    /// @notice Exact-out twin of {tryGetDy}: the SMALLEST raw input `dx >= dxMin` of coin `i` whose {tryGetDy}
    /// output reaches `dy`. Curve `get_dx` (floored, on the same fresh `d`) seeds a bounded search over {tryGetDy}'s
    /// own solve, so the answer inverts the exact-in leg to the wei instead of carrying a solver tolerance;
    /// `ok_ == false` wherever {tryGetDy} refuses (unpriceable reserves, an output the OUT side cannot supply).
    /// @param st The Curve pricing state (raw reserves + curve parameters + cached `d`).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dy The raw output amount of coin `j` to reach.
    /// @param dxMin The smallest input the caller admits (the search never answers below it).
    /// @return dx_ The smallest admissible raw input whose exact-in output reaches `dy` (zero when `ok_ == false`).
    /// @return ok_ Whether such an input exists on the priceable curve.
    function tryGetDx(CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 dxMin)
        public
        pure
        returns (uint256 dx_, bool ok_)
    {
        if (i == j || i > 1 || j > 1) revert CryptoSwapInvalidCoin();
        (uint256 d, bool solved) = _trySolveReserveD(st);
        if (!solved) return (0, false);
        (uint256 seed, bool seeded) = _dxSeed(st, i, j, dy, d);
        if (!seeded) return (0, false);
        return _refineDx(st, i, j, dy, d, FixedPointMathLib.max(seed, dxMin), dxMin);
    }

    /// @notice Curve `get_dx` (floored) on a caller-solved `d` — {tryGetDx}'s search seed, failing as a value.
    /// @param st The Curve pricing state.
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dy The raw output amount of coin `j`.
    /// @param d The fresh invariant of `st`'s reserves.
    /// @return seed_ The floored raw input of coin `i` (zero when its solve lands under the IN balance, or not ok).
    /// @return ok_ Whether the OUT side can supply `dy` inside the `y` solve's domain.
    function _dxSeed(CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 d)
        private
        pure
        returns (uint256 seed_, bool ok_)
    {
        uint256[2] memory bal = [st.reserve0, st.reserve1];
        if (dy >= bal[j]) return (0, false);
        bal[j] -= dy;
        uint256 xi = _toValueUnit(bal[i], i, st);
        uint256 xj = _toValueUnit(bal[j], j, st);
        (uint256 y, bool okY) = _tryGetY(st.ann, st.gamma, xj, d);
        if (!okY) return (0, false);
        // `d` is solved from these reserves: `y < xi` is the solve's noise on a target under its resolution, which
        // the search settles from a zero seed
        seed_ = y > xi ? _fromValueUnit(y - xi, i, st) : 0;
        ok_ = true;
    }

    /// @notice {tryGetDx}'s search from the `get_dx` seed, gallop then bisection; only the `y` solve's domain ends it.
    /// @param st The Curve pricing state.
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dy The raw output amount of coin `j` to reach.
    /// @param d The fresh invariant of `st`'s reserves.
    /// @param seed The floored `get_dx` input, already floored at `dxMin`.
    /// @param dxMin The smallest input the caller admits.
    /// @return dx_ The smallest input at or above `dxMin` reaching `dy` (zero when `ok_ == false`).
    /// @return ok_ Whether an input inside the `y` solve's domain reaches `dy`.
    function _refineDx(CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 d, uint256 seed, uint256 dxMin)
        private
        pure
        returns (uint256 dx_, bool ok_)
    {
        DxSearch memory s;
        s.st = st;
        (s.i, s.j, s.dy, s.d) = (i, j, dy, d);
        (s.bad, s.good) = (seed, seed);
        (bool reaches, bool inDomain, uint256 xi) = _probeDx(s, seed);
        if (reaches || !inDomain) {
            // a seed past the domain is a fence: near the liquidity limit the seed's own solve can overshoot it
            (s.goodIn, s.fenced) = (xi, !reaches);
            _gallopDown(s, dxMin);
        } else {
            s.badIn = xi;
            _gallopUp(s);
        }
        _bisectDx(s);
        if (s.fenced) return (0, false);
        return (s.good, true);
    }

    /// @notice {_refineDx}'s gallop down from `s.good` to an input in the domain that falls short, or to `dxMin`.
    /// @param s The search state, advanced in place.
    /// @param dxMin The smallest input the caller admits.
    function _gallopDown(DxSearch memory s, uint256 dxMin) private pure {
        uint256 seed = s.good;
        for (uint256 step = 1; s.good != dxMin; step <<= 1) {
            uint256 probe = seed > dxMin + step ? seed - step : dxMin;
            (bool reaches, bool inDomain, uint256 xi) = _probeDx(s, probe);
            if (!reaches && !(s.fenced && !inDomain)) {
                (s.bad, s.badIn) = (probe, xi);
                return;
            }
            (s.good, s.goodIn, s.fenced) = (probe, xi, !reaches);
        }
        s.bad = s.good;
    }

    /// @notice {_refineDx}'s gallop up from `s.bad` to an input that reaches `dy` or lies past the `y` solve's domain.
    /// @param s The search state, advanced in place.
    function _gallopUp(DxSearch memory s) private pure {
        uint256 seed = s.bad;
        // ends: the solve's drift gate refuses every IN value past `limMul/2 · d`, which any solved state reaches by
        // `seed + 2^176`
        for (uint256 step = 1;; step <<= 1) {
            uint256 probe = seed + step;
            (bool reaches, bool inDomain, uint256 xi) = _probeDx(s, probe);
            if (reaches || !inDomain) {
                (s.good, s.goodIn, s.fenced) = (probe, xi, !reaches);
                return;
            }
            (s.bad, s.badIn) = (probe, xi);
        }
    }

    /// @notice {_refineDx}'s bisection of `(s.bad, s.good)`; while fenced, a probe past the domain lowers the fence.
    /// @param s The search state, advanced in place.
    function _bisectDx(DxSearch memory s) private pure {
        while (s.good - s.bad > 1) {
            uint256 mid = s.bad + (s.good - s.bad) / 2;
            (bool reaches, bool inDomain, uint256 xi) = _probeDx(s, mid);
            if (reaches || (s.fenced && !inDomain)) (s.good, s.goodIn, s.fenced) = (mid, xi, !reaches);
            else (s.bad, s.badIn) = (mid, xi);
        }
    }

    /// @notice {tryGetDx}'s probe of `dx`, read from `s.bad` or `s.good` when it leaves the same IN balance.
    /// @param s The search state.
    /// @param dx The raw input probed.
    /// @return reaches_ Whether the exact-in output of `dx` is priced and reaches `dy`.
    /// @return inDomain_ Whether the `y` solve accepts the post-leg IN balance (false past the liquidity limit).
    /// @return xi_ The value-unit IN balance after `dx`.
    function _probeDx(DxSearch memory s, uint256 dx) private pure returns (bool reaches_, bool inDomain_, uint256 xi_) {
        xi_ = _toValueUnit((s.i == 0 ? s.st.reserve0 : s.st.reserve1) + dx, s.i, s.st);
        // the leg reads `dx` only through `xi_` (positive on a solved state): an IN balance already probed keeps its
        // verdict, and `s.bad` is inside the domain whenever the domain verdict is read
        if (xi_ == s.badIn) return (false, true, xi_);
        if (xi_ == s.goodIn) return (!s.fenced, !s.fenced, xi_);
        (reaches_, inDomain_) = _reachesAt(s.st, s.i, s.j, s.dy, s.d, dx, xi_);
    }

    /// @notice {_tryGetDyAtD}'s leg at the IN balance `xi` against `dy`, the `y` solve's domain verdict kept apart.
    /// @param st The Curve pricing state.
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dy The raw output amount of coin `j` to reach.
    /// @param d The fresh invariant of `st`'s reserves.
    /// @param dx The raw input whose post-leg IN balance is `xi`.
    /// @param xi The value-unit IN balance after `dx`.
    /// @return reaches_ Whether the exact-in output at `xi` is priced and reaches `dy`.
    /// @return inDomain_ Whether the `y` solve accepts `xi` (false past the curve's liquidity limit).
    function _reachesAt(CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 d, uint256 dx, uint256 xi)
        private
        pure
        returns (bool reaches_, bool inDomain_)
    {
        uint256 y;
        (y, inDomain_) = _tryGetY(st.ann, st.gamma, xi, d);
        if (!inDomain_) return (false, false);
        (uint256 got, bool priced) = _tryDyAtY(st, i, j, dx, y);
        reaches_ = priced && got >= dy;
    }

    /// @notice {tryGetDy}'s pricing on a caller-solved `d`: the body of {tryGetDyOn}, probed by {_reachesAt}.
    /// @param st The Curve pricing state (raw reserves + curve parameters).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dx The raw input amount of coin `i`.
    /// @param d The fresh invariant of `st`'s reserves.
    /// @return dy_ The raw output amount of coin `j` (zero when `ok_ == false`).
    /// @return ok_ Whether `d` prices this leg.
    function _tryGetDyAtD(CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 d)
        private
        pure
        returns (uint256 dy_, bool ok_)
    {
        uint256[2] memory bal = [st.reserve0, st.reserve1];
        bal[i] += dx;

        uint256 xi = _toValueUnit(bal[i], i, st);
        uint256 xj = _toValueUnit(bal[j], j, st);

        uint256 y;
        {
            // the `y` solve fails as a value too: a post-swap balance outside the x/D band is the same liquidity
            // limit the drain-further guard reports, never a raw revert ({UniPoolPairSweep._applyCurveSegment}
            // types it); scoped so the flag frees its stack slot before the tail (legacy codegen)
            bool okY;
            (y, okY) = _tryGetY(st.ann, st.gamma, xi, d);
            if (!okY) return (0, false);
        }
        // `y > xj` is an inconsistent solve (the drain-further direction): refuse as a value
        if (y > xj) return (0, false);
        uint256 diff = xj - y;
        // round down (the -1 wei): favour the pool, matching Curve `get_dy`
        dy_ = diff == 0 ? 0 : _fromValueUnit(diff - 1, j, st);
        ok_ = true;
    }

    /// @notice {_tryGetDyAtD} on a `y` the caller solved with {_tryGetY} for the post-leg IN balance and invariant.
    /// @param st The Curve pricing state (raw reserves + curve parameters).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dx The raw input amount of coin `i`.
    /// @param y The solved value-unit balance of coin `j`.
    /// @return dy_ The raw output amount of coin `j` (zero when `ok_ == false`).
    /// @return ok_ Whether `y` prices this leg.
    function _tryDyAtY(CurveState memory st, uint256 i, uint256 j, uint256 dx, uint256 y)
        internal
        pure
        returns (uint256 dy_, bool ok_)
    {
        uint256[2] memory bal = [st.reserve0, st.reserve1];
        bal[i] += dx;
        uint256 xj = _toValueUnit(bal[j], j, st);
        // `y > xj` is an inconsistent solve (the drain-further direction): refuse as a value
        if (y > xj) return (0, false);
        uint256 diff = xj - y;
        // round down (the -1 wei): favour the pool, matching Curve `get_dy`
        dy_ = diff == 0 ? 0 : _fromValueUnit(diff - 1, j, st);
        ok_ = true;
    }

    /// @notice Solves the invariant `D` for the state's CURRENT reserves — the fresh `D` a residual must price
    /// against, distinct from the cached `st.d` a drained terminal leaves stale ({UniPoolPairRamp.currentAGammaAndD}).
    /// @param st The Curve pricing state.
    /// @return d_ The freshly-solved invariant (meaningful only when `ok_`).
    /// @return ok_ Whether the current reserves are inside the curve's priceable domain.
    function _trySolveReserveD(CurveState memory st) internal pure returns (uint256 d_, bool ok_) {
        uint256 x0 = _toValueUnit(st.reserve0, 0, st);
        uint256 x1 = _toValueUnit(st.reserve1, 1, st);
        // pre-check the absolute-scale bound {_tryGetD} REVERTS on (a near-total burn / large seized surplus can
        // leave a degenerate largest balance) so the freshness probe fails as a value, not a revert
        uint256 hi = FixedPointMathLib.max(x0, x1);
        if (hi < MIN_X || hi > MAX_X) return (0, false);
        (d_, ok_) = _tryGetD(st.ann, st.gamma, x0, x1);
    }

    /// @notice Exact-out swap pricing, fee-free: the floored raw input of coin `i` required for a raw output `dy`
    /// of coin `j`. Port of Curve `get_dx`; the swap layer rounds the charge up. Prices against the caller-supplied
    /// `st.d` and never re-solves it (unlike {tryGetDy}) — the caller must have established that `st.d` is the
    /// invariant of `st`'s reserves ({UniPoolPairFees.getAmountIn}'s raw-reserve probe).
    /// @param st The Curve pricing state (raw reserves + curve parameters + cached `d`).
    /// @param i The input coin index (0 or 1).
    /// @param j The output coin index (0 or 1).
    /// @param dy The raw output amount of coin `j`.
    /// @return dx_ The raw input amount of coin `i` (floored).
    function _getDx(CurveState memory st, uint256 i, uint256 j, uint256 dy) internal pure returns (uint256 dx_) {
        if (i == j || i > 1 || j > 1) revert CryptoSwapInvalidCoin();

        uint256[2] memory bal = [st.reserve0, st.reserve1];
        // an output that would leave the OUT side at or below empty is an inconsistent solve, not an
        // implementation fault: typed, not a 0x11 panic (the convention {_getDy} and the `y < xi` guard below
        // already hold). `st` is the band EXECUTION BASIS at the displaced anchor
        // ({UniPoolPairPriceEma.executionBasis}), whose reconstructed reserves can sit strictly BELOW the
        // committed `pricingReserve` the borrow-cost gate checks, so a `dy` the pool can honour still lands here
        if (dy >= bal[j]) revert CryptoSwapInvalidSolve();
        bal[j] -= dy;

        uint256 xi = _toValueUnit(bal[i], i, st);
        uint256 xj = _toValueUnit(bal[j], j, st);

        uint256 y = _getY(st.ann, st.gamma, xj, st.d);

        // `y < xi` is an invalid solve (mirror of {_getDy}'s guard): typed, not a 0x11 panic
        if (y < xi) revert CryptoSwapInvalidSolve();
        dx_ = _fromValueUnit(y - xi, i, st);
    }

    /// @notice As {_tryGetD}, served from `dCandidate` when it lies inside Newton's own window around the exact
    /// invariant of `(x0, x1)` ({_dWithin}); any other candidate solves cold. Same verdict, same failure surface.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0 (WAD).
    /// @param x1 Value-unit balance of coin 1 (WAD).
    /// @param dCandidate A checkpoint of `D` solved on these balances (0 ⇒ cold solve).
    /// @return d_ The invariant `D` ({_tryGetD}'s failure values).
    /// @return ok_ Whether the balances are inside the solve's acceptance domain.
    function _tryGetDVerified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        internal
        pure
        returns (uint256 d_, bool ok_)
    {
        if (dCandidate != 0) {
            // {_tryGetD}'s input gates, verbatim
            if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA) revert CryptoSwapInvalidInput();
            (uint256 hi, uint256 lo) = x0 >= x1 ? (x0, x1) : (x1, x0);
            if (hi < MIN_X || hi > MAX_X) revert CryptoSwapInvalidInput();
            if (lo * WAD / hi < MIN_X_RATIO) return (0, false);
            uint256 slack = (dCandidate >> ROOT_WINDOW_SHIFT) + ROOT_WINDOW_WEI;
            if (_dWithin(ann, gamma, hi, lo, dCandidate, slack, slack)) return _classifyD(gamma, hi, lo, dCandidate);
        }
        return _tryGetD(ann, gamma, x0, x1);
    }

    /// @notice Whether `d` lies in `[D* − below, D* + above]` around the exact invariant `D*` of `(x0, x1)`: an
    /// accepted `d` always does (one-sided staged residual, {_rootResidual}); a true one may still be refused.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0 (WAD, at most `MAX_X`).
    /// @param x1 Value-unit balance of coin 1 (WAD, at most `MAX_X`).
    /// @param d The candidate invariant.
    /// @param below The admitted distance under the exact root (wei).
    /// @param above The admitted distance over the exact root (wei).
    /// @return within_ Whether `d` is accepted.
    function _dWithin(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, uint256 below, uint256 above)
        internal
        pure
        returns (bool within_)
    {
        if (d <= above || d + below >= 1 << 128 || x0 > MAX_X || x1 > MAX_X || x0 == 0 || x1 == 0) return false;
        uint256 k = _rootK(x0 + x1);
        // decreasing in D: H⁺(d + below) ≤ 0 ⇒ D* ≤ d + below, and H⁻(d − above) ≥ 0 ⇒ d − above ≤
        // D*
        within_ = _rootResidual(ann, gamma, x0, x1, d + below, true, k) <= 0
            && _rootResidual(ann, gamma, x0, x1, d - above, false, k) >= 0;
    }

    /// @notice Whether `y` lies in `[y* − below, y* + above]` around the exact solved balance `y*` at `(x, d)`,
    /// inside {_tryGetY}'s domain gates: an accepted `y` always does; a true one may still be refused.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x The known value-unit balance of the other coin (WAD).
    /// @param d The invariant `D`, held constant (WAD).
    /// @param y The candidate solved balance.
    /// @param below The admitted distance under the exact root (wei).
    /// @param above The admitted distance over the exact root (wei).
    /// @return within_ Whether `y` is accepted.
    function _yWithin(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 y, uint256 below, uint256 above)
        internal
        pure
        returns (bool within_)
    {
        if (ann < MIN_A || ann > MAX_A || gamma < MIN_GAMMA || gamma > MAX_GAMMA) return false;
        if (d < MIN_D || d > MAX_D || y <= above || y + below > d << 6) return false;
        uint256 limMul = _limMul(gamma);
        uint256 k0i = (2 * WAD).fullMulDiv(x, d);
        if (k0i < 10 ** 36 / limMul || k0i > limMul) return false;
        uint256 k = _rootK(d << 6);
        // increasing in y: H⁻(y + below) ≥ 0 ⇒ y* ≤ y + below, and H⁺(y − above) ≤ 0 ⇒ y − above ≤
        // y*
        within_ = _rootResidual(ann, gamma, x, y + below, d, false, k) >= 0
            && _rootResidual(ann, gamma, x, y - above, d, true, k) <= 0;
    }

    /// @notice The staging exponent of {_rootResidual} for balances bounded by `bound` (fixed inputs only).
    /// @param bound `x0 + x1` for the invariant, `64·D` for a solved balance.
    /// @return k_ The exponent.
    function _rootK(uint256 bound) internal pure returns (uint256 k_) {
        k_ = 253 - FixedPointMathLib.log2(bound);
        if (k_ > ROOT_K_MAX) k_ = ROOT_K_MAX;
    }

    /// @notice The normalised invariant residual `H = 16·A·p·(σ − 1) − v·(1 + v/γ)²` (`p = x0·x1/D²`, `σ
    /// = S/D`,
    /// `v = 1 − 4p`), the sign of Curve's `F`, staged at `2^k` with every rounding towards `up`.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER`.
    /// @param gamma Gamma (WAD).
    /// @param x0 Value-unit balance of coin 0.
    /// @param x1 Value-unit balance of coin 1.
    /// @param d The invariant.
    /// @param up True for an upper bound of `H·2^k`, false for a lower bound.
    /// @param k The staging exponent ({_rootK}).
    /// @return r_ The staged residual: decreasing in `d`, increasing in each balance, `±2^250` outside the bracket.
    function _rootResidual(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, bool up, uint256 k)
        internal
        pure
        returns (int256 r_)
    {
        assembly ("memory-safe") {
            for { } 1 { } {
                {
                    let s := add(x0, x1)
                    // past S (≥ 2√P): σ < 1 and v > 0, so H < 0 — decided before squaring so an oversized D
                    // cannot wrap
                    if gt(d, s) {
                        r_ := sub(0, 0x400000000000000000000000000000000000000000000000000000000000000)
                        break
                    }
                    let p4 := mul(4, mul(x0, x1))
                    let d2 := mul(d, d)
                    // at or under 2√P: v ≤ 0 and σ ≥ 1, so H ≥ 0, zero only at the balanced root D = S = 2√P
                    if iszero(gt(d2, p4)) {
                        r_ := mul(
                            iszero(and(eq(d2, p4), eq(d, s))),
                            0x400000000000000000000000000000000000000000000000000000000000000
                        )
                        break
                    }
                    // at S: σ = 1 and v > 0, so H < 0
                    if eq(d, s) {
                        r_ := sub(0, 0x400000000000000000000000000000000000000000000000000000000000000)
                        break
                    }
                }
                let one := shl(k, 1)
                // u_i = x_i·2^k / D, rounded towards `up`
                let u0 := shl(k, x0)
                u0 := add(div(u0, d), and(up, iszero(iszero(mod(u0, d)))))
                let u1 := shl(k, x1)
                u1 := add(div(u1, d), and(up, iszero(iszero(mod(u1, d)))))
                // p = u0·u1 / 2^k from the 512-bit product (lo in x0, hi in x1), towards `up`
                x0 := mul(u0, u1)
                x1 := mulmod(u0, u1, not(0))
                x1 := sub(sub(x1, x0), lt(x1, x0))
                d := add(or(shl(sub(256, k), x1), shr(k, x0)), and(up, iszero(iszero(and(x0, sub(one, 1))))))
                // σ − 1, floored at 0
                u0 := add(u0, u1)
                u0 := mul(gt(u0, one), sub(u0, one))
                // T1 = (p·(σ − 1)/2^k)·4·ann / A_MULTIPLIER (10 000), towards `up`
                x0 := mul(d, u0)
                x1 := mulmod(d, u0, not(0))
                x1 := sub(sub(x1, x0), lt(x1, x0))
                u1 := mul(
                    add(or(shl(sub(256, k), x1), shr(k, x0)), and(up, iszero(iszero(and(x0, sub(one, 1)))))),
                    shl(2, ann)
                )
                let t1 := add(div(u1, 10000), and(up, iszero(iszero(mod(u1, 10000)))))
                // v = 1 − 4p on the SAME p (an upper p pairs with a lower v), floored at 0
                d := shl(2, d)
                u0 := mul(gt(one, d), sub(one, d))
                // T2 = (v·rr/2^k)·rr/2^k with rr = 2^k + v·WAD/gamma, rounded AGAINST `up`
                up := iszero(up)
                u1 := mul(u0, 1000000000000000000)
                u1 := add(one, add(div(u1, gamma), and(up, iszero(iszero(mod(u1, gamma))))))
                x0 := mul(u0, u1)
                x1 := mulmod(u0, u1, not(0))
                x1 := sub(sub(x1, x0), lt(x1, x0))
                u0 := add(or(shl(sub(256, k), x1), shr(k, x0)), and(up, iszero(iszero(and(x0, sub(one, 1))))))
                x0 := mul(u0, u1)
                x1 := mulmod(u0, u1, not(0))
                x1 := sub(sub(x1, x0), lt(x1, x0))
                u0 := add(or(shl(sub(256, k), x1), shr(k, x0)), and(up, iszero(iszero(and(x0, sub(one, 1))))))
                r_ := sub(t1, u0)
                break
            }
        }
    }

    /// @notice Scales a raw balance of coin `coin` into the WAD value unit (coin 1 by the price scale; floor).
    /// @param bal The raw token balance.
    /// @param coin The coin index (0 or 1).
    /// @param st The Curve pricing state.
    /// @return value_ The value-unit balance (WAD).
    function _toValueUnit(uint256 bal, uint256 coin, CurveState memory st) private pure returns (uint256 value_) {
        if (coin == 0) {
            value_ = bal * st.precision0;
        } else {
            value_ = (bal * st.precision1).fullMulDiv(st.priceScale, WAD);
        }
    }

    /// @notice Converts a WAD value-unit amount of coin `coin` back into raw token units (floored).
    /// @param value The value-unit amount (WAD).
    /// @param coin The coin index (0 or 1).
    /// @param st The Curve pricing state.
    /// @return raw_ The raw token amount.
    function _fromValueUnit(uint256 value, uint256 coin, CurveState memory st) private pure returns (uint256 raw_) {
        if (coin == 0) {
            raw_ = value / st.precision0;
        } else {
            raw_ = value.fullMulDiv(WAD, st.priceScale) / st.precision1;
        }
    }
}
