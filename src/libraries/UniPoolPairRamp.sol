// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MAX_RAMP_TIME,
    MAX_X,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME,
    MIN_X
} from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { WAD } from "./UniPoolConstants.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title UniPoolPairRamp
/// @notice Curve V2 A/gamma ramp engine: ann/gamma live only as (initial, future) values plus a ramp window, read
/// exclusively through {_currentAGamma} (Curve's `_A_gamma()`). The cached `s.invariantD` is version-stamped with
/// the (ann, gamma) it was solved under ({_checkpointD}); a ramp moves those between txs, so any stamp mismatch
/// forces a re-solve. `s.futureAGammaTime` carries the matching debt for the virtual price: every ramp start opens it,
/// even one that leaves the shape unchanged, a stop only moves an open one's end to its own block, and
/// {UniPoolPairRepeg} keeps its non-decrease gate open until the first pass at or after that end re-books the virtual
/// price (Curve V2's pre-`-ng` three-state `future_A_gamma_time`).
library UniPoolPairRamp {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /// @dev Set in `invariantDGamma` when `invariantD` is not a cold solve of the committed reserves (scaled or stale).
    uint64 internal constant CHECKPOINT_UNSOLVED = 1 << 63;

    /// @notice The current (ann, gamma), linearly interpolated mid-ramp — port of Curve's _A_gamma().
    /// @param s The pair's main storage.
    /// @return ann_ The current `ann`.
    /// @return gamma_ The current `gamma`.
    function _currentAGamma(IUniPoolPairCore.Storage storage s) internal view returns (uint256 ann_, uint256 gamma_) {
        uint256 futureAnn = s.futureAnn;
        uint256 futureGamma = s.futureGamma;
        uint256 t1 = s.futureAGammaTime;
        if (block.timestamp < t1) {
            uint256 initialAnn = s.initialAnn;
            uint256 initialGamma = s.initialGamma;
            uint256 totalTime = t1 - s.initialAGammaTime;
            uint256 elapsed = block.timestamp - s.initialAGammaTime;
            ann_ = futureAnn > initialAnn
                ? initialAnn + (futureAnn - initialAnn) * elapsed / totalTime
                : initialAnn - (initialAnn - futureAnn) * elapsed / totalTime;
            gamma_ = futureGamma > initialGamma
                ? initialGamma + (futureGamma - initialGamma) * elapsed / totalTime
                : initialGamma - (initialGamma - futureGamma) * elapsed / totalTime;
        } else {
            ann_ = futureAnn;
            gamma_ = futureGamma;
        }
    }

    /// @notice The current (ann, gamma, D), re-solving D when the cached checkpoint's version stamp mismatches.
    /// @param s The pair's main storage.
    /// @return ann_ The current `ann`.
    /// @return gamma_ The current `gamma`.
    /// @return d_ The invariant `D` consistent with `(ann, gamma)` and the current reserves (the cached checkpoint when
    /// the reserves are outside the curve's priceable domain).
    function currentAGammaAndD(IUniPoolPairCore.Storage storage s)
        public
        view
        returns (uint256 ann_, uint256 gamma_, uint256 d_)
    {
        (ann_, gamma_) = _currentAGamma(s);
        d_ = s.invariantD;
        // serve the cache only while its stamp matches — a ramp moves (ann_, gamma_) between transactions,
        // and a mid-ramp checkpoint STAYS stale after the window closes; d_ == 0 (pre-first-mint) has no checkpoint
        // to reconcile and zero reserves are outside the solver's domain
        if (d_ == 0 || (ann_ == s.invariantDAnn && gamma_ == (s.invariantDGamma & ~CHECKPOINT_UNSOLVED))) {
            return (ann_, gamma_, d_);
        }
        uint256 value0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 value1 = (uint256(s.token1.pricingReserve) * s.precision1).fullMulDiv(s.priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) {
            // absolute-scale-degenerate reserves (dust pools a near-total burn can leave): here tryGetD REVERTS
            // rather than failing as a value, so pre-check the exact constant bounds and keep the cached checkpoint
            return (ann_, gamma_, d_);
        }
        (uint256 dSolved, bool ok) = CryptoSwapMath._tryGetD(ann_, gamma_, value0, value1);
        if (ok) {
            d_ = dSolved;
        }
        // !ok: drained-domain terminal (revival) — keep the cached checkpoint: its only drained-state
        // consumers are getP (drain-insensitive) and getY's typed-reverting domain bands, and the first in-domain
        // re-solve (liquidation refresh) replaces it
    }

    /// @notice The single write path for s.invariantD: stamps the (ann, gamma) the value was solved under so a later
    /// ramp mismatch forces a re-solve.
    /// @param s The pair's main storage.
    /// @param d The invariant `D` solved against the current `(ann, gamma)`.
    function _checkpointD(IUniPoolPairCore.Storage storage s, uint256 d) internal {
        // d must be solved against (or degree-1-scaled from) currentAGamma at call time; the one accepted corner —
        // a burn scaling the drained-domain fallback checkpoint — is value-neutral while the reserves stay
        // unpriceable, and every way back into the domain re-solves and re-checkpoints
        (uint256 ann, uint256 gamma) = _currentAGamma(s);
        _checkpointD(s, d, ann, gamma);
    }

    /// @notice {_checkpointD} for a caller that already read {_currentAGamma} in this call.
    /// @param s The pair's main storage.
    /// @param d The invariant `D` solved against `(ann, gamma)`.
    /// @param ann The `ann` {_currentAGamma} returns at call time.
    /// @param gamma The `gamma` {_currentAGamma} returns at call time.
    function _checkpointD(IUniPoolPairCore.Storage storage s, uint256 d, uint256 ann, uint256 gamma) internal {
        s.invariantD = d;
        s.invariantDAnn = ann.toUint64();
        s.invariantDGamma = gamma.toUint64();
    }

    /// @notice {_checkpointD} for a `D` scaled from the previous checkpoint rather than solved: flagged, so the
    /// readers that verify a checkpoint instead of re-solving never serve it.
    /// @param s The pair's main storage.
    /// @param d The scaled invariant `D`.
    function _checkpointScaledD(IUniPoolPairCore.Storage storage s, uint256 d) internal {
        (uint256 ann, uint256 gamma) = _currentAGamma(s);
        s.invariantD = d;
        s.invariantDAnn = ann.toUint64();
        s.invariantDGamma = gamma.toUint64() | CHECKPOINT_UNSOLVED;
    }

    /// @notice Flags the checkpoint as no longer a solve of the committed reserves (a reserve move without one).
    /// @param s The pair's main storage.
    function _markCheckpointUnsolved(IUniPoolPairCore.Storage storage s) internal {
        s.invariantDGamma = s.invariantDGamma | CHECKPOINT_UNSOLVED;
    }

    /// @notice The checkpoint when it is a cold solve of the committed reserves under `(ann, gamma)`, else zero.
    /// @param s The pair's main storage.
    /// @param ann The current `ann`.
    /// @param gamma The current `gamma`.
    /// @return d_ `s.invariantD`, or zero when the stamp mismatches or the checkpoint is flagged.
    function _solvedCheckpoint(IUniPoolPairCore.Storage storage s, uint256 ann, uint256 gamma)
        internal
        view
        returns (uint256 d_)
    {
        if (ann == s.invariantDAnn && gamma == s.invariantDGamma) d_ = s.invariantD;
    }

    /// @notice Discharges the ramp re-baseline debt; call ONLY after booking a virtual price at the current shape.
    /// @param s The pair's main storage.
    function _dischargeRampDebt(IUniPoolPairCore.Storage storage s) internal {
        uint256 rampDebt = s.futureAGammaTime;
        // mid-ramp (block.timestamp < rampDebt) the debt stays outstanding — every step still moves the curve's
        // shape, so the checkpoint just booked will be stale again next block. Zero is already discharged
        if (rampDebt != 0 && block.timestamp >= rampDebt) {
            s.futureAGammaTime = 0;
        }
    }

    /// @notice Starts (or redirects) a ramp from the CURRENT interpolated (ann, gamma) — port of Curve's
    /// ramp_A_gamma; settles the pending band advance first.
    /// @param futureAnn The `ann` to ramp toward.
    /// @param futureGamma The `gamma` to ramp toward.
    /// @param futureTime The timestamp the ramp completes at.
    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // ramp spacing (Curve ramp_A_gamma): per-block redirects would otherwise compound MAX_A_CHANGE without bound
        require(block.timestamp >= s.initialAGammaTime + MIN_RAMP_TIME, IUniPoolPairCore.UniPoolPairRampTooSoon());
        require(futureTime >= block.timestamp + MIN_RAMP_TIME, IUniPoolPairCore.UniPoolPairRampTimeTooShort());
        require(futureTime <= block.timestamp + MAX_RAMP_TIME, IUniPoolPairCore.UniPoolPairRampTimeTooLong());
        require(
            futureAnn >= MIN_A && futureAnn <= MAX_A && futureGamma >= MIN_GAMMA && futureGamma <= MAX_GAMMA,
            IUniPoolPairCore.UniPoolPairAGammaOutOfBounds()
        );
        // settle the pending band-advance window at the PRE-ramp shape first: `_advanceBand` decays the whole
        // elapsed window toward the spot it reads when it runs, and from here on the ramp moves that spot between
        // transactions, so an idle window priced later would absorb the new shape early
        State.updateState();

        // start from the interpolated value: redirecting an in-progress ramp composes, no jump to a stale start
        (uint256 startAnn, uint256 startGamma) = _currentAGamma(s);
        bool annInBounds = futureAnn <= startAnn * MAX_A_CHANGE && futureAnn * MAX_A_CHANGE >= startAnn;
        bool gammaInBounds =
            futureGamma <= startGamma * MAX_GAMMA_CHANGE && futureGamma * MAX_GAMMA_CHANGE >= startGamma;
        require(annInBounds && gammaInBounds, IUniPoolPairCore.UniPoolPairAGammaChangeTooLarge());

        s.initialAnn = startAnn.toUint64();
        s.initialGamma = startGamma.toUint64();
        s.initialAGammaTime = block.timestamp.toUint64();
        s.futureAnn = futureAnn;
        s.futureGamma = futureGamma;
        s.futureAGammaTime = futureTime;

        emit IUniPoolPairCore.AGammaRampStarted(s.initialAnn, s.initialGamma, futureAnn, futureGamma, futureTime);
        State.emitSync();
    }

    /// @notice Freezes (ann, gamma) at their current interpolated value — port of Curve's stop_ramp_A_gamma.
    function stopRampAGamma() external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // unlike Curve's stop_ramp_A_gamma: refused with no ramp running, where the stop itself would open the
        // re-baseline debt. The test is the ramp window, not a shape change: a ramp and a stop in one block leave an
        // unchanged shape with the debt that ramp opened
        require(block.timestamp < s.futureAGammaTime, IUniPoolPairCore.UniPoolPairNoRampInProgress());
        // no band preamble, unlike {rampAGamma}: the shape freezes at its current value and reserves only move
        // after an update, so the next update reads the spot a settle here would; it would change only how the
        // window's decay composes
        (uint256 ann, uint256 gamma) = _currentAGamma(s);
        s.initialAnn = ann.toUint64();
        s.initialGamma = gamma.toUint64();
        s.futureAnn = ann.toUint64();
        s.futureGamma = gamma.toUint64();
        s.initialAGammaTime = block.timestamp.toUint64();
        s.futureAGammaTime = block.timestamp.toUint64();

        emit IUniPoolPairCore.AGammaRampStopped(s.initialAnn, s.initialGamma);
    }
}
