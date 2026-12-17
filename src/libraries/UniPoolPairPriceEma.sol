// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MAX_D, MAX_X, MIN_D, MIN_X } from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { BPS, RAY, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "./UniPoolPairEffectiveState.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";

/// @title UniPoolPairPriceEma
/// @notice The manipulation-resistant lending price band: stored anchors `priceBuy ≥ spot ≥ priceSell` bracket the
/// Curve V2 marginal spot in the curve's own orientation (`get_p · priceScale`: token1 priced in token0, the same
/// axis as `priceScale`/`lastPrices`, on 18-dec normalized balances, decimals-free), advanced once per block by
/// linear decay plus a one-way clamp, and pushed outward by a swap whose curve leg priced on an anchor to where that
/// leg stopped when the committed spot did not pass it ({UniPoolPairSwap}); separate from the repeg EMA
/// ({UniPoolPairRepeg}).
/// @dev Prices are WAD ({TickMath.PRICE_DIVISOR} unit) on the normalized value axis; the band brackets the MARGINAL
/// spot ({spotWad}), not a balance ratio. A token1 loan prices on this axis directly, a token0 loan on its WAD
/// reciprocal ({_lendingPriceCore}). A raw token amount meets a price only through an explicit `precision` bridge at
/// the amount boundary ({UniPoolPairBorrow._calcCollateralAmount}). The decay is linear, not an EMA.
library UniPoolPairPriceEma {
    using FixedPointMathLib for uint256;

    /// @notice Why the curve solve could not price — the two failures demand opposite liquidation reactions.
    /// @param Priced The reserves priced successfully.
    /// @param OutOfRatio Relative-geometry rejection (~20x+ value imbalance; ~200x+ up to `MAX_GAMMA_SMALL`): the
    /// smaller value side is the drained one.
    /// @param OutOfBounds Absolute-scale rejection (balanced dust/astronomical reserves): no orientation exists.
    enum Priceability {
        Priced,
        OutOfRatio,
        OutOfBounds
    }

    /// @notice One raw solve of a reserve pair (before {_spotOf}'s zero-spot demotion), carried so a later read of the
    /// same state reuses it instead of solving again.
    /// @param known Whether the solve is set.
    /// @param reserve0 The token0 pricing reserve solved.
    /// @param reserve1 The token1 pricing reserve solved.
    /// @param status The solve's classification.
    /// @param d The solved invariant `D`; zero unless `status` is `Priced`.
    /// @param liveSpotWad The solved value-unit `get_p` (WAD, before the price scale); zero unless `status` is
    /// `Priced`.
    /// @param key The spot cache key the solve ran COLD under ({_spotCacheKey}); zero when the cache served it.
    struct CurveSolve {
        bool known;
        uint128 reserve0;
        uint128 reserve1;
        Priceability status;
        uint256 d;
        uint256 liveSpotWad;
        bytes32 key;
    }

    /// @dev keccak256("unipool-v3.transient.spot-cache-key") — the transaction's spot cache: the solve key
    /// ({_spotCacheKey}) of the state held in the three value slots below. EIP-1153: zero at tx start, rolled back
    /// with the frame, per pair (the delegatecall context).
    bytes32 private constant SPOT_CACHE_KEY_TSLOT = 0x8ec2c8807faa1a86f9d27134738ff4d3d2ae6556dcf4ac06c048ed32b5443604;
    /// @dev keccak256("unipool-v3.transient.spot-cache-status") — the cached {Priceability}.
    bytes32 private constant SPOT_CACHE_STATUS_TSLOT =
        0x1c4d7aa54e449711f469c280fd017e0d1cb0ea855475c5c4dde724218667eff8;
    /// @dev keccak256("unipool-v3.transient.spot-cache-d") — the cached invariant `D`.
    bytes32 private constant SPOT_CACHE_D_TSLOT = 0xb74d55e156451a53b7c911975d16a49c326f832e7350c1ece70f946cddf7814d;
    /// @dev keccak256("unipool-v3.transient.spot-cache-getp") — the cached value-unit `get_p`.
    bytes32 private constant SPOT_CACHE_GETP_TSLOT = 0x86c10c18c0c4e6eae82e0cc308ce1dad3431d8882c78ca4dac1d385de7df4331;

    /// @notice Curve V2 spot (WAD) — get_p·priceScale on the cached `D`; the band's orientation ({spotWad} re-solves
    /// `D`).
    /// @param s The pair's main storage.
    /// @return spot_ The spot price (WAD).
    function _spotPriceWad(IUniPoolPairCore.Storage storage s) internal view returns (uint256 spot_) {
        uint256 x0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 x1 = (uint256(s.token1.pricingReserve) * s.precision1).fullMulDiv(s.priceScale, WAD);
        (uint256 ann, uint256 gamma, uint256 d) = Ramp.currentAGammaAndD(s);
        uint256 getP = CryptoSwapMath._getP(ann, gamma, x0, x1, d);
        spot_ = getP.fullMulDiv(s.priceScale, WAD);
    }

    /// @notice Linear decay of a band anchor toward the spot (unit-agnostic).
    /// @param price The current anchor price.
    /// @param pSpot The spot price that prevailed over `elapsed` (zero-order hold).
    /// @param elapsed Seconds since the last update.
    /// @param decay The decay window (seconds, > 0).
    /// @return newPrice_ The decayed anchor price (between `price` and `pSpot`).
    function _calcDecayedPrice(uint256 price, uint256 pSpot, uint256 elapsed, uint256 decay)
        internal
        pure
        returns (uint256 newPrice_)
    {
        if (elapsed >= decay) return pSpot;
        if (elapsed == 0) return price;
        // step form price ± |pSpot − price|·elapsed/decay: fullMulDiv covers prices near MAX_PRICE; round down —
        // each anchor decays from its own side toward the spot, so flooring (and lazily compounded re-application,
        // (1−a)(1−b) ≥ 1−a−b) only ever keeps it on that side
        newPrice_ = pSpot > price
            ? price + (pSpot - price).fullMulDiv(elapsed, decay)
            : price - (price - pSpot).fullMulDiv(elapsed, decay);
    }

    /// @notice Once-per-block band advance: linear decay of both anchors toward the pre-op spot, then a one-way clamp.
    /// @param s The pair's main storage.
    /// @param elapsed Seconds since the last update.
    /// @return classified_ Whether the committed curve was priced this call (false on the same-block/pre-genesis
    /// skips, where `status_` carries no information); {UniPoolPairState.updateState}, the only caller, keeps only
    /// `spot_`.
    /// @return status_ The committed curve's priceability.
    /// @return spot_ The pre-op spot the anchors decayed toward (WAD); zero when the advance did not run or the curve
    /// is unpriceable.
    function _advanceBand(IUniPoolPairCore.Storage storage s, uint256 elapsed)
        internal
        returns (bool classified_, Priceability status_, uint256 spot_)
    {
        // same-block freeze: the clamp never captures an intra-block spot (a raw push, even split across txs) —
        // only a spot that survived a block boundary of arbitrage exposure; within the block only an anchored swap
        // leg moves an anchor, outward ({UniPoolPairSwap})
        if (elapsed == 0 || s.invariantD == 0) return (false, Priceability.Priced, 0);
        // must not revert: runs in every {UniPoolPairState.updateState} preamble BEFORE reserve mutation —
        // an unpriceable curve ({_trySolveDAndSpot} not Priced) skips the advance instead of re-bricking the
        // drained-curve liquidation cascade
        // the ONE solve of the pre-op reserves this transaction pays: cached, so the liquidation plan, the walk and
        // every later committed-spot read are served from it ({_solveCommittedCached})
        CryptoSwapMath.CurveState memory curve = _curveFromStorage(s);
        (Priceability solved,, uint256 getP) = _solveCommittedCached(s, curve);
        (status_, spot_) = _spotOf(solved, getP, curve.priceScale, false);
        classified_ = true;
        if (status_ != Priceability.Priced) return (classified_, status_, 0);
        (s.priceBuy, s.priceSell) = _decayBand(s.priceBuy, s.priceSell, spot_, elapsed, s.priceDecay);
    }

    /// @notice The band anchors as {_advanceBand} would leave them at `block.timestamp` — what every gate reached
    /// through an `updateState` preamble prices against.
    /// @param s The pair's main storage.
    /// @return priceBuy_ The projected upper anchor (WAD).
    /// @return priceSell_ The projected lower anchor (WAD).
    function previewBand(IUniPoolPairCore.Storage storage s)
        public
        view
        returns (uint256 priceBuy_, uint256 priceSell_)
    {
        (priceBuy_, priceSell_) = (s.priceBuy, s.priceSell);
        uint256 elapsed = block.timestamp - s.lastUpdateTimestamp;
        if (elapsed == 0 || s.invariantD == 0) return (priceBuy_, priceSell_);
        (Priceability status, uint256 spot) = _trySpotCommitted(s, false);
        if (status != Priceability.Priced) return (priceBuy_, priceSell_);
        (priceBuy_, priceSell_) = _decayBand(priceBuy_, priceSell_, spot, elapsed, s.priceDecay);
    }

    /// @notice {previewBand}'s twin for {_lendingTicks}: MUST mirror it; adds the tick grid, one load with the clock.
    /// @param s The pair's main storage.
    /// @return priceBuy_ The projected upper anchor (WAD).
    /// @return priceSell_ The projected lower anchor (WAD).
    /// @return grid_ The pair's tick grid.
    function _previewBandAndGrid(IUniPoolPairCore.Storage storage s)
        private
        view
        returns (uint256 priceBuy_, uint256 priceSell_, TickGrid grid_)
    {
        (priceBuy_, priceSell_) = (s.priceBuy, s.priceSell);
        uint256 lastUpdate = s.lastUpdateTimestamp;
        grid_ = s.tickGrid;
        uint256 elapsed = block.timestamp - lastUpdate;
        if (elapsed == 0 || s.invariantD == 0) return (priceBuy_, priceSell_, grid_);
        (Priceability status, uint256 spot) = _trySpotCommitted(s, false);
        if (status != Priceability.Priced) return (priceBuy_, priceSell_, grid_);
        (priceBuy_, priceSell_) = _decayBand(priceBuy_, priceSell_, spot, elapsed, s.priceDecay);
    }

    /// @notice The band advance's arithmetic, shared by {_advanceBand} and its preview so the two cannot drift.
    /// @dev A spot floored to zero on the WAD lattice holds both anchors: `Priced` bounds the value-unit `get_p`
    /// away from zero, not `get_p · priceScale / WAD`, and a zero anchor would saturate the token0 borrow price
    /// ({_lendingPriceCore}'s WAD reciprocal), refusing every token0 borrow. The sub-lattice twin of the
    /// unpriceable-curve skip. Only a scale below {UniPoolPairConstants.MIN_PRICE_SCALE}, on a pair created before
    /// that floor, can reach it.
    /// @param priceBuy The band's upper anchor before the advance (WAD).
    /// @param priceSell The band's lower anchor before the advance (WAD).
    /// @param spot The pre-op spot both anchors decay toward (WAD, rounded down).
    /// @param elapsed Seconds since the last update.
    /// @param decay The decay window (seconds).
    /// @return priceBuy_ The advanced upper anchor (WAD).
    /// @return priceSell_ The advanced lower anchor (WAD).
    function _decayBand(uint256 priceBuy, uint256 priceSell, uint256 spot, uint256 elapsed, uint256 decay)
        private
        pure
        returns (uint256 priceBuy_, uint256 priceSell_)
    {
        // anchors must stay nonzero: a token0 loan prices on their WAD reciprocal
        if (spot == 0) return (priceBuy, priceSell);
        // one-way clamp (max on priceBuy, min on priceSell): manipulation can only WIDEN the band — conservative
        // for every consumer
        priceBuy_ = FixedPointMathLib.max(_calcDecayedPrice(priceBuy, spot, elapsed, decay), spot);
        priceSell_ = FixedPointMathLib.min(_calcDecayedPrice(priceSell, spot, elapsed, decay), spot);
    }

    /// @notice Lending price (WAD): conservative pick of band anchor vs marginal spot; reciprocal for a token0 loan.
    /// @param liveSpot The live marginal spot in the band's orientation (WAD) — the `min`/`max` backstop operand.
    /// @param priceBuy The band's upper anchor (WAD).
    /// @param priceSell The band's lower anchor (WAD).
    /// @param isToken0Borrowed Whether the loan side being priced borrows token0.
    /// @param favorBorrower True to minimize the loan's own price (liquidation, availability); false to maximize it
    /// (borrow validation).
    /// @return price_ The loan's lending price (WAD).
    function _lendingPriceCore(
        uint256 liveSpot,
        uint256 priceBuy,
        uint256 priceSell,
        bool isToken0Borrowed,
        bool favorBorrower
    ) internal pure returns (uint256 price_) {
        // a token1 loan's own price IS the band axis and a token0 loan's is its reciprocal, so minimizing a token0
        // loan's price means MAXIMIZING the band-axis pick; the live-spot min/max backstop bounds the price even
        // mid-transaction (the band re-anchors at most once per block; an anchored swap leg only widens it)
        uint256 spot = (isToken0Borrowed != favorBorrower)
            ? FixedPointMathLib.min(priceSell, liveSpot)
            : FixedPointMathLib.max(priceBuy, liveSpot);
        // token1 loan prices on the band axis; token0 loan on its WAD reciprocal (rounded up: favours the protocol);
        // a zero pick (a spot floored below the lattice) has no finite reciprocal: saturate, it ticks to `maxTick`
        price_ = isToken0Borrowed ? (spot == 0 ? type(uint256).max : WAD.fullMulDivUp(WAD, spot)) : spot;
    }

    /// @notice Band-only form of {_lendingPriceCore}: the backstop operand IS the edge the `min`/`max` would pick,
    /// so the price collapses to the frozen band — the threshold for reserves the curve cannot price.
    /// @param priceBuy The band's upper anchor (WAD).
    /// @param priceSell The band's lower anchor (WAD).
    /// @param isToken0Borrowed Whether the loan side being priced borrows token0.
    /// @param favorBorrower True to minimize the loan's own price; false to maximize it.
    /// @return price_ The loan's lending price (WAD) from the band alone.
    function _bandOnlyLendingPrice(uint256 priceBuy, uint256 priceSell, bool isToken0Borrowed, bool favorBorrower)
        internal
        pure
        returns (uint256 price_)
    {
        // a band frozen at the last priceable state is HARSHER than `Priced` on the liquidation path
        // (`favorBorrower == true`): the backstop operand IS the edge, so the `min`/`max` collapses to the band and
        // the live spot can no longer pull the price toward the borrower. With `priceSell = 90` and a spot of 50 a
        // token1 loan prices at 90, not 50 — and a higher lending price liquidates MORE ticks
        // ({_lendingTick} maps it monotonically to `tick_`). It can therefore OVER-liquidate relative to `Priced`,
        // never under
        uint256 bandEdge = (isToken0Borrowed != favorBorrower) ? priceSell : priceBuy;
        price_ = _lendingPriceCore(bandEdge, priceBuy, priceSell, isToken0Borrowed, favorBorrower);
    }

    /// @notice Marginal spot in the band's orientation (WAD) from a value-unit get_p — what the band brackets.
    /// @param getPWad The value-unit Curve V2 spot `get_p` (WAD, before the price scale).
    /// @param priceScale The pool's price scale (WAD).
    /// @param roundUp Whether to round the result up.
    /// @return spot_ The marginal spot (WAD): token1 priced in token0 on the normalized value axis.
    function _spotFromGetP(uint256 getPWad, uint256 priceScale, bool roundUp) internal pure returns (uint256 spot_) {
        // spot = getP·priceScale/WAD — the `priceScale`/`lastPrices` axis, no precision term, so the same tick means
        // the same economic price on every decimal layout (raw amounts are bridged at the amount boundary, never
        // here); peg-exact vs `value0·WAD/value1`; the borrow gate rounds toward the higher loan price: up for a
        // token1 loan, down for a token0 loan (its reciprocal)
        spot_ = roundUp ? getPWad.fullMulDivUp(priceScale, WAD) : getPWad.fullMulDiv(priceScale, WAD);
    }

    /// @param curve An execution basis an anchored leg walked, still on the cached `d` it was rebuilt on.
    /// @param isToken0Out Whether the leg was token0-out (it walked `priceSell` down, else `priceBuy` up).
    /// @return spot_ The marginal spot where the walk stopped (WAD, the band's orientation).
    function _walkEndSpot(CryptoSwapMath.CurveState memory curve, bool isToken0Out)
        internal
        pure
        returns (uint256 spot_)
    {
        // round outward, the direction the leg walked: the next leg this way starts no nearer the spot than this one
        // stopped — the pool's favour
        spot_ = _spotFromGetP(_getPOnCachedD(curve), curve.priceScale, !isToken0Out);
    }

    /// @param anchor The consumed band anchor (WAD): `priceSell` for a token0-out leg, `priceBuy` otherwise.
    /// @param walkEnd The spot where the anchored leg stopped (WAD, {_walkEndSpot}).
    /// @param spot The committed spot after the swap (WAD, same axis; 0 when unpriced).
    /// @param isToken0Out Whether the leg was token0-out.
    /// @return anchor_ `walkEnd` when it lies outside both `anchor` and `spot`, else `anchor` unchanged.
    function _walkedAnchor(uint256 anchor, uint256 walkEnd, uint256 spot, bool isToken0Out)
        internal
        pure
        returns (uint256 anchor_)
    {
        // the next leg this way starts at the farther of the anchor and the spot ({_executionPick}): the walk end is
        // written only where it is the farther still, so a spot that overtook it never enters the anchor (no wick
        // capture); outward only, and never to zero: a token0 loan prices on the anchors' WAD reciprocal
        if (isToken0Out) anchor_ = walkEnd != 0 && walkEnd < anchor && walkEnd < spot ? walkEnd : anchor;
        else anchor_ = walkEnd > anchor && walkEnd > spot ? walkEnd : anchor;
    }

    /// @notice Execution basis for a swap's curve leg: effective reserves reconstructed at the consumed-side band
    /// anchor: the band's bid and ask as an execution basis.
    /// @param curve The live Curve V2 pricing state (raw reserves).
    /// @param isToken0Out Whether token0 is the taker OUT token (⇒ the spot falls, consuming toward `priceSell`).
    /// @param priceBuy The band's upper anchor (WAD).
    /// @param priceSell The band's lower anchor (WAD).
    /// @return curve_ The curve-leg pricing state: a COPY with effective reserves at the anchor, or a copy of
    /// `curve` when inactive.
    function executionBasis(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint256 priceBuy,
        uint256 priceSell
    ) public pure returns (CryptoSwapMath.CurveState memory curve_) {
        curve_ = _executionBasis(curve, isToken0Out, isToken0Out ? priceSell : priceBuy, false, 0);
    }

    /// @notice {executionBasis} for a caller that already solved `curve`'s RAW reserves: that solve stands in for
    /// the priceability probe, so the basis costs no Newton solve of its own.
    /// @param curve The live Curve V2 pricing state (raw reserves).
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param priceBuy The band's upper anchor (WAD).
    /// @param priceSell The band's lower anchor (WAD).
    /// @param solvedD The invariant freshly solved from `curve`'s raw reserves; zero when they did not price.
    /// @return curve_ The curve-leg pricing state, exactly as {executionBasis} returns it.
    function executionBasisAtSolvedD(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint256 priceBuy,
        uint256 priceSell,
        uint256 solvedD
    ) public pure returns (CryptoSwapMath.CurveState memory curve_) {
        curve_ = _executionBasis(curve, isToken0Out, isToken0Out ? priceSell : priceBuy, true, solvedD);
    }

    /// @param curve The live Curve V2 pricing state (raw reserves).
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param anchor The consumed-side band anchor (`priceSell` for token0-out, `priceBuy` otherwise, WAD).
    /// @param solved Whether the caller already solved `curve`'s raw reserves (false ⇒ probed here).
    /// @param solvedD The caller's solve when `solved`: nonzero iff the raw reserves priced.
    /// @return curve_ The curve-leg pricing state ({executionBasis}).
    function _executionBasis(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint256 anchor,
        bool solved,
        uint256 solvedD
    ) private pure returns (CryptoSwapMath.CurveState memory curve_) {
        _copyRaw(curve_, curve);
        if (!_basisInDomain(curve)) return curve_;
        // the cached `d` being IN band does not make the RESERVES priceable: a drain leaves the pre-drain checkpoint
        // in place ({UniPoolPairRamp.currentAGammaAndD} keeps it), and rebasing off it would hand
        // {CryptoSwapMath.tryGetDy}'s fresh-`D` probe a SYNTHETIC state that solves while the committed reserves do
        // not — the residual would trade at the pre-drain anchor instead of being refused. Fresh-solve the RAW
        // reserves against the very predicate the residual is later checked with, and price the leg raw when it
        // fails, so the refusal lands in `tryGetDy` where the design puts it. A caller's own solve of these raw
        // reserves is that same predicate ({CryptoSwapMath._trySolveReserveD} is pure in them)
        bool priceable = solvedD != 0;
        if (!solved) (, priceable) = CryptoSwapMath._trySolveReserveD(curve);
        if (!priceable) return curve_;
        uint256 pick = _executionPick(_getPOnCachedD(curve), curve.priceScale, isToken0Out, anchor);
        if (pick == 0) return curve_;
        _applyExecutionBasis(curve_, isToken0Out, pick);
    }

    /// @notice {executionBasis} for the sweep, on ONE solve of the pre-swap reserves (the transaction's spot cache
    /// when it holds them): the solve is the basis's freshness probe, prices the residual and classifies the walls.
    /// @param curve The live Curve V2 pricing state (raw committed reserves).
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param priceBuy The band's upper anchor (WAD).
    /// @param priceSell The band's lower anchor (WAD).
    /// @return curve_ The curve-leg pricing state, exactly as {executionBasis} returns it.
    /// @return reserveD_ The invariant solved from `curve_`'s own reserves; zero when it carries none (unpriceable
    /// or rebased) and the residual solves its own ({CryptoSwapMath.tryGetDy}).
    /// @return spotOk_ False only when the curve is unpriceable AND neither side is one-sidedly drained.
    /// @return spot_ The pre-swap spot (WAD), or the one-sided drain's extreme-spot sentinel ({_spotOrDrainSentinel}).
    function sweepBasis(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 priceBuy, uint256 priceSell)
        public
        view
        returns (CryptoSwapMath.CurveState memory curve_, uint256 reserveD_, bool spotOk_, uint256 spot_)
    {
        _copyRaw(curve_, curve);
        (Priceability status, uint256 d, uint256 liveSpotWad) = _trySolveDAndSpot(curve);
        (spotOk_, spot_) = _spotOrDrainSentinel(curve, status, liveSpotWad);
        // {executionBasis}'s freshness probe, same predicate: an unpriceable state prices the leg raw and hands the
        // residual NO invariant, so the refusal still lands in `tryGetDy`
        if (status != Priceability.Priced) return (curve_, 0, spotOk_, spot_);
        reserveD_ = d;
        if (!_basisInDomain(curve)) return (curve_, reserveD_, spotOk_, spot_);
        // the pick reads `get_p` on the CACHED `d`; a checkpoint the solve reproduced is already priced
        uint256 pick = _executionPick(
            curve.d == d ? liveSpotWad : _getPOnCachedD(curve),
            curve.priceScale,
            isToken0Out,
            isToken0Out ? priceSell : priceBuy
        );
        // a rebase swaps in effective reserves the solve never saw: the residual must solve those itself
        if (pick != 0 && _applyExecutionBasis(curve_, isToken0Out, pick)) reserveD_ = 0;
    }

    /// @param curve_ The basis state to fill with `curve`'s fields (mutated in place).
    /// @param curve The live Curve V2 pricing state.
    function _copyRaw(CryptoSwapMath.CurveState memory curve_, CryptoSwapMath.CurveState memory curve) private pure {
        // field-wise copy, never `curve_ = curve` (memory aliasing): the caller's state must keep the RAW
        // reserves — {UniPoolPairFees.getAmountIn} resolves the dynamic fee on it AFTER building the basis,
        // and an aliased mutation would price the fee on the basis state, splitting it from
        // {UniPoolPairFees.getAmountOut}
        curve_.ann = curve.ann;
        curve_.gamma = curve.gamma;
        curve_.priceScale = curve.priceScale;
        curve_.d = curve.d;
        curve_.precision0 = curve.precision0;
        curve_.precision1 = curve.precision1;
        curve_.reserve0 = curve.reserve0;
        curve_.reserve1 = curve.reserve1;
    }

    /// @param curve The live Curve V2 pricing state (raw reserves).
    /// @return inDomain_ Whether the cached `d` and the reserves admit a basis at all; false prices the leg raw.
    function _basisInDomain(CryptoSwapMath.CurveState memory curve) private pure returns (bool inDomain_) {
        // NO collapsed-band skip: intra-block the clamp holds the anchors while the spot moves, and a same-block
        // reversal must still pay against the at-rest anchor (the charge cannot be dodged within
        // the block); the per-direction anchor-vs-spot check in {_executionPick} is the only inactivity test
        // failure-as-value throughout ({UniPoolPairFees.validateSpreads}' skip pattern): an unpriceable or
        // unbracketable state prices the leg on the raw curve instead of reverting the swap. A rebuilt balance past
        // `MAX_X` is not caught: {CryptoSwapMath.tryGetDy}'s fresh-`D` probe refuses that leg
        // the `D` band is {CryptoSwapMath._getP}'s exact revert condition ({_getPOnCachedD} calls the reverting
        // form): a near-total burn checkpoints a scaled sub-MIN_D `D`, which must price the leg raw, not revert
        inDomain_ = curve.d >= MIN_D && curve.d <= MAX_D && curve.reserve0 != 0 && curve.reserve1 != 0;
    }

    /// @param curve The live Curve V2 pricing state (raw reserves, cached `d` inside {_basisInDomain}).
    /// @return getP_ The value-unit `get_p` of the raw reserves on the cached `d` (WAD, before the price scale).
    function _getPOnCachedD(CryptoSwapMath.CurveState memory curve) private pure returns (uint256 getP_) {
        (uint256 value0, uint256 value1) = _valueBalances(curve);
        getP_ = CryptoSwapMath._getP(curve.ann, curve.gamma, value0, value1, curve.d);
    }

    /// @notice The execution-basis pick (WAD): the consumed-side anchor whenever it is displaced beyond the spot
    /// (the full anchor, no interpolation).
    /// @param getP The value-unit `get_p` of the raw reserves on the cached `d` (WAD, before the price scale).
    /// @param priceScale The pool's price scale (WAD).
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param anchor The consumed-side band anchor (`priceSell` for token0-out, `priceBuy` otherwise, WAD).
    /// @return pick_ The pick (WAD); zero when inactive (closed side / unpriceable state).
    function _executionPick(uint256 getP, uint256 priceScale, bool isToken0Out, uint256 anchor)
        internal
        pure
        returns (uint256 pick_)
    {
        if (getP == 0) return 0;
        // compare on the lattice both anchors are WRITTEN on ({_advanceBand} and {UniPoolPairMint}'s genesis band
        // both floor the spot): a band fully decayed onto its own write ties by construction, whereas the ceil image
        // declared it displaced by the wei the two lattices disagree on and ran the tier-0 reconstruct for a move
        // below its own tolerance; the dead zone is one lattice cell (1/spot relative), never a tradeable price
        uint256 spot = _spotFromGetP(getP, priceScale, false);
        if (isToken0Out) {
            if (anchor >= spot) return 0;
            pick_ = anchor;
        } else {
            if (anchor <= spot) return 0;
            pick_ = anchor;
        }
    }

    /// @notice Writes the effective reserves at `pick` into `curve_` in place; a failed solve or a zero or
    /// `uint128`-overflowing reserve leaves it raw (a balance past `MAX_X` is written).
    /// @param curve_ The pricing state to rebase (mutated in place).
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param pick The execution-basis pick (WAD, nonzero).
    /// @return rebased_ Whether `curve_` now carries the effective reserves.
    function _applyExecutionBasis(CryptoSwapMath.CurveState memory curve_, bool isToken0Out, uint256 pick)
        private
        pure
        returns (bool rebased_)
    {
        // back to the value-unit get_p (÷ priceScale, the inverse of {_spotFromGetP}); round the target toward the
        // consumed anchor's side — the pool's favour
        uint256 targetP =
            isToken0Out ? pick.fullMulDiv(WAD, curve_.priceScale) : pick.fullMulDivUp(WAD, curve_.priceScale);
        // debt form for token0-out (implied get_p ≤ target ⇔ implied spot ≤ pick), credit for token1-out: the
        // basis is never more taker-favourable than the pick
        (bool ok, uint256 x0, uint256 x1) = _reconstructBasis(curve_, !isToken0Out, targetP);
        if (!ok) return false;
        uint256 r0 = x0 / curve_.precision0;
        uint256 r1 = x1.fullMulDiv(WAD, curve_.priceScale) / curve_.precision1;
        if (r0 == 0 || r1 == 0 || r0 > type(uint128).max || r1 > type(uint128).max) return false;
        // forge-lint: disable-next-line(unsafe-typecast)
        curve_.reserve0 = uint128(r0);
        // forge-lint: disable-next-line(unsafe-typecast)
        curve_.reserve1 = uint128(r1);
        rebased_ = true;
    }

    /// @notice Effective value-unit reserves at `targetP` on the live `D`: the closed-probe fast solve
    /// ({UniPoolPairEffectiveState.tryFastReconstruct}) warm-started from the live balance product, the canonical
    /// bisection on a miss.
    /// @param curve The live Curve V2 pricing state (raw reserves, already accepted by {executionBasis}'s probe).
    /// @param favorCredit The solvency clamp side: implied price `≥ targetP` (credit) or `≤ targetP` (debt).
    /// @param targetP The target `get_p` (WAD, pre-scale).
    /// @return ok_ Whether `targetP` was reconstructed (false only when the bisection finds it unbracketed).
    /// @return x0_ Effective value-unit balance of coin0 (zero when `ok_ == false`).
    /// @return x1_ Effective value-unit balance of coin1, `= get_y(x0_)` (zero when `ok_ == false`).
    function _reconstructBasis(CryptoSwapMath.CurveState memory curve, bool favorCredit, uint256 targetP)
        private
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        // a tier-1 hit is re-anchored on the canonical get_y/get_p on the same solvency side as the bisection's
        // chosen endpoint (INV-EFFSTATE-7), so the output contract above is unchanged; a miss is a fallback signal,
        // never a bracket verdict — the bisection still decides that. Both value units are ≤ MAX_X once the
        // caller's freshness probe accepted the reserves, so the warm-start product cannot overflow
        uint256 uWarm =
            (curve.reserve0 * curve.precision0) * (curve.reserve1 * curve.precision1).fullMulDiv(curve.priceScale, WAD);
        (ok_, x0_, x1_,) = EffState.tryFastReconstruct(curve.ann, curve.gamma, curve.d, targetP, favorCredit, uWarm);
        if (ok_) return (ok_, x0_, x1_);
        (ok_, x0_, x1_) = favorCredit
            ? EffState._tryReconstructForCredit(curve.ann, curve.gamma, curve.d, targetP)
            : EffState._tryReconstructForDebt(curve.ann, curve.gamma, curve.d, targetP);
    }

    /// @notice Solves the committed reserves once for this transaction into its spot cache (a cache already holding
    /// the state is left as is), then each side's lending tick ({lendingTicks}) at them, off that same solve.
    /// @param s The pair's main storage.
    /// @param multiplier0 The token0 side's interest multiplier (RAY); zero skips the side.
    /// @param multiplier1 The token1 side's interest multiplier (RAY); zero skips the side.
    /// @return status_ The committed reserves' priceability; `OutOfRatio` prices no tick.
    /// @return tick0_ The token0 side's lending tick (`int24.min` when skipped or `OutOfRatio`).
    /// @return tick1_ The token1 side's lending tick (`int24.min` when skipped or `OutOfRatio`).
    function cacheCommittedLendingTicks(IUniPoolPairCore.Storage storage s, uint256 multiplier0, uint256 multiplier1)
        public
        returns (Priceability status_, int24 tick0_, int24 tick1_)
    {
        CryptoSwapMath.CurveState memory curve = _curveFromStorage(s);
        uint256 liveSpotWad;
        (status_,, liveSpotWad) = _solveCommittedCached(s, curve);
        uint256 liveSpot;
        (status_, liveSpot) = _spotOf(status_, liveSpotWad, curve.priceScale, true);
        (tick0_, tick1_) = _lendingTicks(s, status_, liveSpot, multiplier0, multiplier1);
    }

    /// @notice Each side's lending tick at the given (committed or projected) reserves: the tick of the side's
    /// borrower-favoring lending price ({_lendingPriceCore}), rounded down. ONE solve prices both sides, which differ
    /// only in the band edge they pick; served from the transaction's spot cache when that state was already solved.
    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve to price.
    /// @param reserve1 The token1 pricing reserve to price.
    /// @param multiplier0 The token0 side's interest multiplier (RAY); zero skips the side.
    /// @param multiplier1 The token1 side's interest multiplier (RAY); zero skips the side.
    /// @return status_ The reserves' priceability: `Priced` backstops the band with the live spot, `OutOfBounds`
    /// prices off the band alone, `OutOfRatio` prices no tick.
    /// @return tick0_ The token0 side's lending tick (`int24.min` when skipped or `OutOfRatio`).
    /// @return tick1_ The token1 side's lending tick (`int24.min` when skipped or `OutOfRatio`).
    /// @return solve_ The raw solve the ticks priced off ({_projectedSolve}).
    function lendingTicks(
        IUniPoolPairCore.Storage storage s,
        uint128 reserve0,
        uint128 reserve1,
        uint256 multiplier0,
        uint256 multiplier1
    ) public view returns (Priceability status_, int24 tick0_, int24 tick1_, CurveSolve memory solve_) {
        // the given reserves, NOT storage: they may be a projection, and the failure-as-value solve classifies them
        solve_ = _projectedSolve(s, reserve0, reserve1);
        uint256 liveSpot;
        (status_, liveSpot) = _spotOf(solve_.status, solve_.liveSpotWad, s.priceScale, true);
        (tick0_, tick1_) = _lendingTicks(s, status_, liveSpot, multiplier0, multiplier1);
    }

    /// @notice Live marginal spot (WAD, the band's orientation) on the committed reserves; reverts on an
    /// unpriceable/drained curve.
    /// @param s The pair's main storage.
    /// @param roundUp Whether to round the marginal spot up.
    /// @return spot_ The live marginal spot (WAD).
    function spotWad(IUniPoolPairCore.Storage storage s, bool roundUp) public view returns (uint256 spot_) {
        spot_ = spotWadAt(s, s.token0.pricingReserve, s.token1.pricingReserve, roundUp);
    }

    /// @notice {spotWad} plus the invariant `D` the same solve produced, for a caller that hands the solve on
    /// instead of having it repeated ({UniPoolPairFees.getAmountInAtSolvedD}).
    /// @param s The pair's main storage.
    /// @param roundUp Whether to round the marginal spot up.
    /// @return spot_ The live marginal spot (WAD).
    /// @return d_ The invariant `D` freshly solved from the committed reserves (nonzero: they priced).
    function spotWadAndD(IUniPoolPairCore.Storage storage s, bool roundUp)
        public
        view
        returns (uint256 spot_, uint256 d_)
    {
        CryptoSwapMath.CurveState memory curve = _curveFromStorage(s);
        (Priceability solved, uint256 d, uint256 liveSpotWad) = _trySolveCommitted(s, curve);
        Priceability status;
        (status, spot_) = _spotOf(solved, liveSpotWad, curve.priceScale, roundUp);
        if (status != Priceability.Priced) revert CryptoSwapMath.CryptoSwapInvalidInput();
        d_ = d;
    }

    /// @notice {spotWad} on the reserves the caller supplies — the previewed post-cascade pair for the availability
    /// views; reverts on an unpriceable curve, exactly as the committed form does.
    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve to price at.
    /// @param reserve1 The token1 pricing reserve to price at.
    /// @param roundUp Whether to round the marginal spot up.
    /// @return spot_ The marginal spot at those reserves (WAD).
    function spotWadAt(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1, bool roundUp)
        public
        view
        returns (uint256 spot_)
    {
        CryptoSwapMath.CurveState memory curve = _curveFromStorage(s);
        (curve.reserve0, curve.reserve1) = (reserve0, reserve1);
        Priceability status;
        (status, spot_) = _trySpot(curve, roundUp);
        // reverting form for the non-cascading borrow/availability sites: a drained pool cannot be borrowed against
        if (status != Priceability.Priced) revert CryptoSwapMath.CryptoSwapInvalidInput();
    }

    /// @notice {spotWadAndD} on the reserves the caller supplies — the previewed post-cascade pair for the borrow
    /// preview, which hands the capacity model the solve the borrow gate's caller hands it.
    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve to price at.
    /// @param reserve1 The token1 pricing reserve to price at.
    /// @param roundUp Whether to round the marginal spot up.
    /// @return spot_ The marginal spot at those reserves (WAD).
    /// @return d_ The invariant `D` freshly solved from those reserves (nonzero: they priced).
    function spotWadAndDAt(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1, bool roundUp)
        public
        view
        returns (uint256 spot_, uint256 d_)
    {
        CryptoSwapMath.CurveState memory curve = _curveFromStorage(s);
        (curve.reserve0, curve.reserve1) = (reserve0, reserve1);
        (Priceability solved, uint256 d, uint256 liveSpotWad) = _trySolveDAndSpot(curve);
        Priceability status;
        (status, spot_) = _spotOf(solved, liveSpotWad, curve.priceScale, roundUp);
        if (status != Priceability.Priced) revert CryptoSwapMath.CryptoSwapInvalidInput();
        d_ = d;
    }

    /// @notice {_spotPriceWad} as the caller's preamble would leave it: a cascade that liquidated any tick
    /// re-baselines the cached `D` to the post-cascade reserves ({UniPoolPairRepeg.refreshCheckpoint}), so the
    /// previewed spot must re-solve exactly when the commit would have.
    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve the preamble leaves.
    /// @param reserve1 The token1 pricing reserve the preamble leaves.
    /// @param refreshed Whether the previewed cascade liquidated at least one tick.
    /// @return spot_ The raw spot (WAD, coin0 per coin1) the post-preamble state prices at.
    function previewSpotPriceWad(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1, bool refreshed)
        public
        view
        returns (uint256 spot_)
    {
        spot_ = refreshed ? spotWadAt(s, reserve0, reserve1, false) : _spotPriceWad(s);
    }

    /// @notice `invariantD` as the caller's preamble would leave it: the same re-solve
    /// {UniPoolPairRepeg.refreshCheckpoint} commits after a cascade that liquidated any tick, which keeps the
    /// committed `D` when the post-cascade reserves do not price.
    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve the preamble leaves.
    /// @param reserve1 The token1 pricing reserve the preamble leaves.
    /// @param refreshed Whether the previewed cascade liquidated at least one tick.
    /// @return d_ The cached invariant `D` the post-preamble state holds.
    function previewInvariantD(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1, bool refreshed)
        public
        view
        returns (uint256 d_)
    {
        d_ = s.invariantD;
        if (refreshed) {
            (Priceability status, uint256 d,) = _trySolveDAndSpot(_projectedCurve(s, reserve0, reserve1));
            if (status == Priceability.Priced) d_ = d;
        }
    }

    /// @notice As {spotWad}, but an unpriceable curve returns ok_ == false ({UniPoolPairFees.validateSpreads}).
    /// @param s The pair's main storage.
    /// @param roundUp Whether to round the marginal spot up.
    /// @return ok_ False when the committed reserves are outside the curve's priceable domain.
    /// @return spot_ The live marginal spot (WAD); zero when `ok_ == false`.
    function _trySpotWad(IUniPoolPairCore.Storage storage s, bool roundUp)
        internal
        view
        returns (bool ok_, uint256 spot_)
    {
        Priceability status;
        (status, spot_) = _trySpotCommitted(s, roundUp);
        ok_ = status == Priceability.Priced;
    }

    /// @notice The committed curve's priceability, without the spot.
    /// @param s The pair's main storage.
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    function _committedStatus(IUniPoolPairCore.Storage storage s) internal view returns (Priceability status_) {
        (status_,,) = _trySolveCommitted(s, _curveFromStorage(s));
    }

    /// @notice {_projectedSolve} behind the library boundary, for {UniPoolPairLiquidatePreview}'s verdict on a plan's
    /// end reserves: called there rather than inlined, the `D` solve stays out of that library's bytecode, which it
    /// would otherwise push past EIP-170.
    /// @param s The pair's main storage.
    /// @param reserve0 The projected token0 pricing reserve.
    /// @param reserve1 The projected token1 pricing reserve.
    /// @return solve_ The projected curve's solve; its `key` is set only when it ran cold.
    function projectedSolve(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1)
        public
        view
        returns (CurveSolve memory solve_)
    {
        solve_ = _projectedSolve(s, reserve0, reserve1);
    }

    /// @notice The raw solve of hypothetical pricing reserves (a liquidation plan's projection), served from the
    /// transaction's spot cache when that state was already solved. Its `status == Priced` is the predicate
    /// {UniPoolPairRepeg.refreshCheckpoint} confirms on the commit.
    /// @param s The pair's main storage.
    /// @param reserve0 The projected token0 pricing reserve.
    /// @param reserve1 The projected token1 pricing reserve.
    /// @return solve_ The projected curve's solve; its `key` is set only when it ran cold.
    function _projectedSolve(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1)
        internal
        view
        returns (CurveSolve memory solve_)
    {
        // the RAW solve's verdict, NOT {_trySpot}'s: {UniPoolPairRepeg.refreshCheckpoint} admits the commit on
        // `_tryGetD` alone, so a curve it would price whose `_getP` reads zero has to stay priceable —
        // {_trySpot}'s zero-spot demotion belongs to the spread guard, not to the liquidation plan
        CryptoSwapMath.CurveState memory curve = _projectedCurve(s, reserve0, reserve1);
        (uint256 value0, uint256 value1) = _valueBalances(curve);
        bytes32 key = _spotCacheKey(curve.ann, curve.gamma, value0, value1);
        bool hit;
        (hit, solve_.status, solve_.d, solve_.liveSpotWad) = _cachedSpotSolve(key);
        if (!hit) {
            (solve_.status, solve_.d, solve_.liveSpotWad) = _solveDAndSpot(curve.ann, curve.gamma, value0, value1, 0);
            solve_.key = key;
        }
        (solve_.known, solve_.reserve0, solve_.reserve1) = (true, reserve0, reserve1);
    }

    /// @notice Whether the spread {UniPoolPairFees.validateSpreads} measures AFTER the commit would still sit inside
    /// `swapPriceToleranceBps`, evaluated on the reserves that commit would leave.
    /// @dev The quote-side twin of that guard, and it must mirror its three decisions, not only its comparison: the
    /// `type(uint16).max` sentinel disables it; an unpriceable projected curve SKIPS (the swap filled off the walls
    /// and never moved the spot, so refusing there would reject what the pair settles); and only the LAGGED anchor
    /// is checked, since testing the fresh one blocks swaps that heal the price back toward the band. The anchors
    /// come from {previewBand} — the entry preamble advances them before the guard runs, so reading the stored
    /// slots would make the quote STRICTER than its own execution.
    ///
    /// NOT modeled: the optional repeg. {UniPoolPairSwap._swap} and {UniPoolPairLimitOrder.fillTick} run the guard
    /// inside {UniPoolPairRepeg.tweakPriceGuarded}, which on a committed repeg moves `priceScale` AND re-solves `D`,
    /// so the execution weighs a spot this projection cannot see (it prices the committed `priceScale`).
    /// The repeg is gated on the oracle drifting past `adjustmentStep` and on the profit guard, so the residual is a
    /// band of one repeg step's effect on the spot (`max(adjustmentStep, norm/5)` of `priceScale`, capped at half the
    /// tolerance) around the tolerance boundary on a repegging trade; everywhere else the two verdicts agree. Closing
    /// it means sharing ONE scale decision between the commit and this preview, not a second copy of the gate here.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param reserveInDelta The in-side credit the commit would apply.
    /// @param residualOut The out-side drain the commit would apply.
    /// @return ok_ True when the projected spread clears the tolerance (or the guard does not apply).
    function spreadWithinTolerance(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 reserveInDelta,
        uint256 residualOut
    ) public view returns (bool ok_) {
        uint16 tolBps = s.swapPriceToleranceBps;
        if (tolBps == type(uint16).max) return true;
        uint256 inReserve = uint256(isToken0Out ? s.token1.pricingReserve : s.token0.pricingReserve) + reserveInDelta;
        uint256 outReserve = uint256(isToken0Out ? s.token0.pricingReserve : s.token1.pricingReserve) - residualOut;
        // a projection past the ledger domain is the execution's own checked-add panic, never an ExcessiveSpread
        // state: leave that verdict to the gates that own it
        if (inReserve > type(uint128).max || outReserve > type(uint128).max) return true;
        // SAFETY: both reserves are at most `type(uint128).max` past the early return above
        // forge-lint: disable-next-item(unsafe-typecast)
        (uint128 reserve0, uint128 reserve1) =
            isToken0Out ? (uint128(outReserve), uint128(inReserve)) : (uint128(inReserve), uint128(outReserve));
        (bool priceable, uint256 pReal) = _tryProjectedSpot(s, reserve0, reserve1);
        if (!priceable) return true;
        (uint256 priceBuy, uint256 priceSell) = previewBand(s);
        uint256 anchor = isToken0Out ? priceBuy : priceSell;
        ok_ = pReal.dist(anchor) * BPS <= uint256(tolBps) * pReal.min(anchor);
    }

    /// @notice A hypothetical curve's spot, solved exactly as {_trySpotWad} solves the committed one — the quote-side
    /// spread guard's input.
    /// @dev Routes through {_trySpot}, never the raw {_trySolveDAndSpot}: that one returns `_getP`'s VALUE-UNIT
    /// price, and {UniPoolPairFees.validateSpreads} weighs its `pReal` against `priceBuy`/`priceSell`, which are real
    /// WAD prices. Skipping {_trySpot} compares an unscaled spot to a scaled anchor and fabricates a spread of
    /// `priceScale`. `roundUp: false` is that guard's own rounding.
    /// @param s The pair's main storage.
    /// @param reserve0 The projected token0 pricing reserve.
    /// @param reserve1 The projected token1 pricing reserve.
    /// @return priceable_ True iff the projected curve classifies `Priced`.
    /// @return spot_ The projected marginal spot (WAD, coin0 per coin1); zero unless `priceable_`.
    function _tryProjectedSpot(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1)
        internal
        view
        returns (bool priceable_, uint256 spot_)
    {
        Priceability status;
        (status, spot_) = _trySpot(_projectedCurve(s, reserve0, reserve1), false);
        priceable_ = status == Priceability.Priced;
    }

    /// @notice {_curveFromStorage} at a projection's reserves — the one place every hypothetical-curve reader
    /// assembles its state, so they cannot drift apart.
    /// @param s The pair's main storage.
    /// @param reserve0 The projected token0 pricing reserve.
    /// @param reserve1 The projected token1 pricing reserve.
    /// @return curve_ The projected Curve V2 state (ramp-aware `ann`/`gamma`, committed `priceScale`, `d` = 0).
    function _projectedCurve(IUniPoolPairCore.Storage storage s, uint128 reserve0, uint128 reserve1)
        private
        view
        returns (CryptoSwapMath.CurveState memory curve_)
    {
        // built in place, not as a patched {_curveFromStorage}: that read both committed reserves only to overwrite
        // them, ~0.6k gas on every lending-tick read
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        curve_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: s.priceScale,
            d: 0,
            precision0: s.precision0,
            precision1: s.precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    /// @notice Each requested side's lending tick off a solve's classification.
    /// @param s The pair's main storage.
    /// @param status The solve's classification.
    /// @param liveSpot The solved marginal spot, rounded up (WAD); zero unless `status == Priced`.
    /// @param multiplier0 The token0 side's interest multiplier (RAY); zero skips the side.
    /// @param multiplier1 The token1 side's interest multiplier (RAY); zero skips the side.
    /// @return tick0_ The token0 side's lending tick (`int24.min` when skipped or `OutOfRatio`).
    /// @return tick1_ The token1 side's lending tick (`int24.min` when skipped or `OutOfRatio`).
    function _lendingTicks(
        IUniPoolPairCore.Storage storage s,
        Priceability status,
        uint256 liveSpot,
        uint256 multiplier0,
        uint256 multiplier1
    ) private view returns (int24 tick0_, int24 tick1_) {
        (tick0_, tick1_) = (type(int24).min, type(int24).min);
        // a drained curve carries an orientation, not a price: what it means is the caller's decision
        if (status == Priceability.OutOfRatio) return (tick0_, tick1_);
        // the band `updateState` leaves at this block, never the stored anchors: an entry point prices after that
        // advance (elapsed 0, the anchors as stored), a view before it
        (uint256 priceBuy, uint256 priceSell, TickGrid grid) = _previewBandAndGrid(s);
        if (multiplier0 != 0) tick0_ = _lendingTick(true, status, liveSpot, priceBuy, priceSell, multiplier0, grid);
        if (multiplier1 != 0) tick1_ = _lendingTick(false, status, liveSpot, priceBuy, priceSell, multiplier1, grid);
    }

    /// @notice One side's lending tick: its borrower-favoring lending price, net of the side's interest, rounded down.
    /// @param isToken0 Whether the borrowed side being priced is token0.
    /// @param status The solve's classification, `Priced` or `OutOfBounds`.
    /// @param liveSpot The solved marginal spot, rounded up (WAD); zero unless `status == Priced`.
    /// @param priceBuy The band's upper anchor as `updateState` leaves it at this block (WAD).
    /// @param priceSell The band's lower anchor as `updateState` leaves it at this block (WAD).
    /// @param multiplier The side's interest multiplier (RAY).
    /// @param grid The pair's tick grid.
    /// @return tick_ The tick of the side's lending price.
    function _lendingTick(
        bool isToken0,
        Priceability status,
        uint256 liveSpot,
        uint256 priceBuy,
        uint256 priceSell,
        uint256 multiplier,
        TickGrid grid
    ) private pure returns (int24 tick_) {
        // favorBorrower = true prices at the lenient band edge or the live spot, whichever favours the borrower
        // more. An OutOfBounds rejection is absolute SCALE, not geometry: the band still holds the
        // last priceable ratio, and a burn/seizure that shrinks the pool moves no price, so the FROZEN band prices
        // the side — keeps the interest-driven trigger live, the only one that can fire while the band is frozen
        // ({_advanceBand} skips here)
        uint256 lendingPrice = status == Priceability.Priced
            ? _lendingPriceCore(liveSpot, priceBuy, priceSell, isToken0, true)
            : _bandOnlyLendingPrice(priceBuy, priceSell, isToken0, true);
        // round down: a current price of 995 (rounded up) must not reach a tick priced at 1000
        tick_ = Ticks._calcTickAtPrice(lendingPrice, multiplier, RAY, false, grid);
    }

    /// @notice Public twin of {_committedStatus}, so sibling libraries delegatecall the solve instead of inlining
    /// the Newton iteration into their own runtime (EIP-170 budget).
    /// @param s The pair's main storage.
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    function committedStatus(IUniPoolPairCore.Storage storage s) public view returns (Priceability status_) {
        status_ = _committedStatus(s);
    }

    /// @notice Failure-as-value spot on a (possibly mid-cascade) curve state ({spotWadAt}, {previewBand},
    /// {lendingTicks}); served from the transaction's spot cache when the state was already solved.
    /// @param curve The Curve V2 state to price (its `d` is re-solved; reserves may be mid-cascade).
    /// @param roundUp Whether to round the marginal spot up.
    /// @return status_ `Priced`, or why the reserves are outside the curve's priceable domain.
    /// @return spot_ The marginal spot (WAD, the band's orientation); zero unless `status_ == Priced`.
    function _trySpot(CryptoSwapMath.CurveState memory curve, bool roundUp)
        internal
        view
        returns (Priceability status_, uint256 spot_)
    {
        (Priceability solved,, uint256 liveSpotWad) = _trySolveDAndSpot(curve);
        (status_, spot_) = _spotOf(solved, liveSpotWad, curve.priceScale, roundUp);
    }

    /// @notice {_trySpot} on the committed reserves, their solved checkpoint verified in place of a re-solve.
    /// @param s The pair's main storage.
    /// @param roundUp Whether to round the marginal spot up.
    /// @return status_ `Priced`, or why the reserves are outside the curve's priceable domain.
    /// @return spot_ The marginal spot (WAD, the band's orientation); zero unless `status_ == Priced`.
    function _trySpotCommitted(IUniPoolPairCore.Storage storage s, bool roundUp)
        private
        view
        returns (Priceability status_, uint256 spot_)
    {
        CryptoSwapMath.CurveState memory curve = _curveFromStorage(s);
        (Priceability solved,, uint256 liveSpotWad) = _trySolveCommitted(s, curve);
        (status_, spot_) = _spotOf(solved, liveSpotWad, curve.priceScale, roundUp);
    }

    /// @notice The band-orientation spot of a solved state.
    /// @param status The solve's classification.
    /// @param liveSpotWad The solved value-unit `get_p` (WAD, before the price scale).
    /// @param priceScale The pool's price scale (WAD).
    /// @param roundUp Whether to round the marginal spot up.
    /// @return status_ `status`, or `OutOfBounds` for a priced state whose `get_p` is zero.
    /// @return spot_ The marginal spot (WAD, the band's orientation); zero unless `status_ == Priced`.
    function _spotOf(Priceability status, uint256 liveSpotWad, uint256 priceScale, bool roundUp)
        private
        pure
        returns (Priceability status_, uint256 spot_)
    {
        if (status != Priceability.Priced) return (status, 0);
        // a zero value-unit get_p carries no orientation: OutOfBounds, never OutOfRatio. The post-scale floor to
        // zero (a scale below {UniPoolPairConstants.MIN_PRICE_SCALE} only) stays Priced: the spread guard refuses it
        // as an unbounded spread and the band advance holds ({_decayBand}), so demoting it here would let a flooring
        // sell skip the guard
        if (liveSpotWad == 0) return (Priceability.OutOfBounds, 0);
        status_ = status;
        spot_ = _spotFromGetP(liveSpotWad, priceScale, roundUp);
    }

    /// @notice A solved state's spot, failure-as-value with drained-orientation classification — the sweep's
    /// stale/traversal classifier ({sweepBasis}); mirrors the {_advanceBand}/{UniPoolPairFees.validateSpreads} pattern.
    /// @param curve The Curve V2 state the solve priced.
    /// @param status The solve's classification.
    /// @param liveSpotWad The solved value-unit `get_p` (WAD, before the price scale).
    /// @return ok_ False only when the curve is unpriceable AND neither side is one-sidedly drained.
    /// @return spot_ The spot price (WAD); on a one-sided drain the extreme-spot sentinel — 0 (token0 drained,
    /// getP's own `x0 == 0` limit) or `type(uint256).max` (token1 drained, the rising mirror) — so the dead
    /// side's walls classify stale/traversed and stay harvestable after a terminal drain.
    function _spotOrDrainSentinel(CryptoSwapMath.CurveState memory curve, Priceability status, uint256 liveSpotWad)
        private
        pure
        returns (bool ok_, uint256 spot_)
    {
        if (status == Priceability.Priced && liveSpotWad != 0) {
            return (true, liveSpotWad.fullMulDiv(curve.priceScale, WAD));
        }
        if ((curve.reserve0 == 0) != (curve.reserve1 == 0)) {
            return (true, curve.reserve0 == 0 ? 0 : type(uint256).max);
        }
        return (false, 0);
    }

    /// @notice Curve state from committed reserves and ramp-aware (ann, gamma); d stays 0 for {_trySolveDAndSpot}.
    /// @param s The pair's main storage.
    /// @return curve_ The assembled Curve V2 state: committed pricing reserves, ramp-aware `ann`/`gamma`, `d` = 0.
    function _curveFromStorage(IUniPoolPairCore.Storage storage s)
        private
        view
        returns (CryptoSwapMath.CurveState memory curve_)
    {
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        curve_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: s.priceScale,
            d: 0,
            precision0: s.precision0,
            precision1: s.precision1,
            reserve0: s.token0.pricingReserve,
            reserve1: s.token1.pricingReserve
        });
    }

    /// @notice Storage form of {_lendingPriceCore} for the non-cascading lending sites.
    /// @param s The pair's main storage.
    /// @param isToken0Borrowed Whether the loan side being priced borrows token0.
    /// @param favorBorrower True to minimize the loan's own price; false to maximize it.
    /// @return price_ The loan's lending price (WAD).
    function _lendingPrice(IUniPoolPairCore.Storage storage s, bool isToken0Borrowed, bool favorBorrower)
        internal
        view
        returns (uint256 price_)
    {
        // live spot rounded up, except down for a token0 borrow validation: its price is the reciprocal
        price_ = _lendingPriceCore(
            spotWad(s, !isToken0Borrowed || favorBorrower), s.priceBuy, s.priceSell, isToken0Borrowed, favorBorrower
        );
    }

    /// @notice {_solveCommittedCached} on value-unit balances the caller already holds — the post-op checkpoint
    /// solves
    /// ({UniPoolPairRepeg.tweakPrice}, {UniPoolPairRepeg.refreshCheckpoint}) write the state they commit, so the
    /// committed-spot reads that follow in the transaction are served from it.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (ramp-aware).
    /// @param gamma Gamma (WAD, ramp-aware).
    /// @param value0 The value-unit balance of coin0.
    /// @param value1 The value-unit balance of coin1 (at the price scale).
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    /// @return d_ The re-solved invariant `D` (WAD value unit); zero unless `status_ == Priced`.
    /// @return liveSpotWad_ The value-unit spot `get_p` (WAD, before the price scale); zero unless `status_ == Priced`.
    function _solveValuesCached(uint256 ann, uint256 gamma, uint256 value0, uint256 value1)
        internal
        returns (Priceability status_, uint256 d_, uint256 liveSpotWad_)
    {
        bytes32 key = _spotCacheKey(ann, gamma, value0, value1);
        bool hit;
        (hit, status_, d_, liveSpotWad_) = _cachedSpotSolve(key);
        if (hit) return (status_, d_, liveSpotWad_);
        (status_, d_, liveSpotWad_) = _solveDAndSpot(ann, gamma, value0, value1, 0);
        _setSpotCache(key, status_, d_, liveSpotWad_);
    }

    /// @notice Records a priced cold solve the caller already holds under the spot cache's key — the committed
    /// candidate of {UniPoolPairRepeg._tryRepeg}, whose balances are the ones the committed state reads
    /// ({_valueBalances}).
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (ramp-aware).
    /// @param gamma Gamma (WAD, ramp-aware).
    /// @param value0 The value-unit balance of coin0.
    /// @param value1 The value-unit balance of coin1 (at the price scale being committed).
    /// @param d The invariant `D` a successful {CryptoSwapMath._tryGetD} returned for `(ann, gamma, value0, value1)`.
    /// @return liveSpotWad_ The cached value-unit spot `get_p` (WAD, before the price scale).
    function _cacheSolvedValues(uint256 ann, uint256 gamma, uint256 value0, uint256 value1, uint256 d)
        internal
        returns (uint256 liveSpotWad_)
    {
        liveSpotWad_ = CryptoSwapMath._getP(ann, gamma, value0, value1, d);
        _setSpotCache(_spotCacheKey(ann, gamma, value0, value1), Priceability.Priced, d, liveSpotWad_);
    }

    /// @notice Records a cold solve the caller holds ({_projectedSolve}) under the key it ran for: exactly what that
    /// solve would have written on its own miss, so a reader it serves gets what its own miss would compute — the
    /// liquidation plan's solve of the reserves a commit is about to checkpoint ({UniPoolPairRepeg.refreshCheckpoint}).
    /// @param solve The solve to record; one the cache served (zero `key`) records nothing.
    function _seedSpotCache(CurveSolve memory solve) internal {
        if (solve.key != bytes32(0)) _setSpotCache(solve.key, solve.status, solve.d, solve.liveSpotWad);
    }

    /// @notice {_solveDAndSpot} served from the transaction's spot cache when it holds this exact state.
    /// @param curve The Curve V2 state whose reserves are priced (the input `d` is ignored).
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    /// @return d_ The re-solved invariant `D` (WAD value unit); zero unless `status_ == Priced`.
    /// @return liveSpotWad_ The value-unit spot `get_p` (WAD, before the price scale); zero unless `status_ == Priced`.
    function _trySolveDAndSpot(CryptoSwapMath.CurveState memory curve)
        private
        view
        returns (Priceability status_, uint256 d_, uint256 liveSpotWad_)
    {
        (uint256 value0, uint256 value1) = _valueBalances(curve);
        bool hit;
        (hit, status_, d_, liveSpotWad_) = _cachedSpotSolve(_spotCacheKey(curve.ann, curve.gamma, value0, value1));
        if (!hit) (status_, d_, liveSpotWad_) = _solveDAndSpot(curve.ann, curve.gamma, value0, value1, 0);
    }

    /// @notice {_trySolveDAndSpot} on the committed reserves: a miss verifies the solved checkpoint
    /// ({UniPoolPairRamp._solvedCheckpoint}) instead of re-solving, read only once the cache has missed.
    /// @param s The pair's main storage.
    /// @param curve The committed Curve V2 state ({_curveFromStorage}).
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    /// @return d_ The invariant `D` (WAD value unit); zero unless `status_ == Priced`.
    /// @return liveSpotWad_ The value-unit spot `get_p` (WAD, before the price scale); zero unless `status_ == Priced`.
    function _trySolveCommitted(IUniPoolPairCore.Storage storage s, CryptoSwapMath.CurveState memory curve)
        private
        view
        returns (Priceability status_, uint256 d_, uint256 liveSpotWad_)
    {
        (uint256 value0, uint256 value1) = _valueBalances(curve);
        bool hit;
        (hit, status_, d_, liveSpotWad_) = _cachedSpotSolve(_spotCacheKey(curve.ann, curve.gamma, value0, value1));
        if (hit) return (status_, d_, liveSpotWad_);
        (status_, d_, liveSpotWad_) =
            _solveDAndSpot(curve.ann, curve.gamma, value0, value1, Ramp._solvedCheckpoint(s, curve.ann, curve.gamma));
    }

    /// @notice {_trySolveCommitted} that writes a miss into the transaction's spot cache (the view readers cannot).
    /// @param s The pair's main storage.
    /// @param curve The committed Curve V2 state ({_curveFromStorage}).
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    /// @return d_ The invariant `D` (WAD value unit); zero unless `status_ == Priced`.
    /// @return liveSpotWad_ The value-unit spot `get_p` (WAD, before the price scale); zero unless `status_ == Priced`.
    function _solveCommittedCached(IUniPoolPairCore.Storage storage s, CryptoSwapMath.CurveState memory curve)
        private
        returns (Priceability status_, uint256 d_, uint256 liveSpotWad_)
    {
        (uint256 value0, uint256 value1) = _valueBalances(curve);
        bytes32 key = _spotCacheKey(curve.ann, curve.gamma, value0, value1);
        bool hit;
        (hit, status_, d_, liveSpotWad_) = _cachedSpotSolve(key);
        if (hit) return (status_, d_, liveSpotWad_);
        (status_, d_, liveSpotWad_) =
            _solveDAndSpot(curve.ann, curve.gamma, value0, value1, Ramp._solvedCheckpoint(s, curve.ann, curve.gamma));
        _setSpotCache(key, status_, d_, liveSpotWad_);
    }

    /// @notice Writes the transaction's spot cache.
    /// @param key The solve key of the state being cached ({_spotCacheKey}).
    /// @param status The classification to cache.
    /// @param d The invariant `D` to cache.
    /// @param liveSpotWad The value-unit `get_p` to cache.
    function _setSpotCache(bytes32 key, Priceability status, uint256 d, uint256 liveSpotWad) private {
        assembly ("memory-safe") {
            tstore(SPOT_CACHE_KEY_TSLOT, key)
            tstore(SPOT_CACHE_STATUS_TSLOT, status)
            tstore(SPOT_CACHE_D_TSLOT, d)
            tstore(SPOT_CACHE_GETP_TSLOT, liveSpotWad)
        }
    }

    /// @notice The spot cache's key: the solve's COMPLETE input — the value-unit balances (reserves, precisions and
    /// price scale folded in) and the ramp-live `ann`/`gamma` — so the cache can never serve a state it was not
    /// solved
    /// for; anything that moves one of them simply misses.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (ramp-aware).
    /// @param gamma Gamma (WAD, ramp-aware).
    /// @param value0 The value-unit balance of coin0.
    /// @param value1 The value-unit balance of coin1 (at the price scale).
    /// @return key_ The cache key.
    function _spotCacheKey(uint256 ann, uint256 gamma, uint256 value0, uint256 value1)
        private
        pure
        returns (bytes32 key_)
    {
        key_ = keccak256(abi.encode(value0, value1, ann, gamma));
    }

    /// @param curve The Curve V2 state whose reserves are priced.
    /// @return value0_ The value-unit balance of coin0 (Curve `xp[0]`).
    /// @return value1_ The value-unit balance of coin1 at the curve's price scale (Curve `xp[1]`).
    function _valueBalances(CryptoSwapMath.CurveState memory curve)
        private
        pure
        returns (uint256 value0_, uint256 value1_)
    {
        value0_ = curve.reserve0 * curve.precision0;
        value1_ = (curve.reserve1 * curve.precision1).fullMulDiv(curve.priceScale, WAD);
    }

    /// @notice Reads the transaction's spot cache.
    /// @param key The solve key of the state wanted ({_spotCacheKey}).
    /// @return hit_ Whether the cache holds exactly that state.
    /// @return status_ The cached classification (meaningful only when `hit_`).
    /// @return d_ The cached invariant `D` (meaningful only when `hit_`).
    /// @return liveSpotWad_ The cached value-unit `get_p` (meaningful only when `hit_`).
    function _cachedSpotSolve(bytes32 key)
        private
        view
        returns (bool hit_, Priceability status_, uint256 d_, uint256 liveSpotWad_)
    {
        bytes32 stored;
        assembly ("memory-safe") {
            stored := tload(SPOT_CACHE_KEY_TSLOT)
        }
        if (stored != key) return (false, Priceability.Priced, 0, 0);
        uint256 status;
        assembly ("memory-safe") {
            status := tload(SPOT_CACHE_STATUS_TSLOT)
            d_ := tload(SPOT_CACHE_D_TSLOT)
            liveSpotWad_ := tload(SPOT_CACHE_GETP_TSLOT)
        }
        hit_ = true;
        status_ = Priceability(status);
    }

    /// @notice Re-solves D from the value-unit balances and prices the pre-scale spot get_p; any domain failure is a
    /// status.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (ramp-aware).
    /// @param gamma Gamma (WAD, ramp-aware).
    /// @param value0 The value-unit balance of coin0.
    /// @param value1 The value-unit balance of coin1 (at the price scale).
    /// @param dCandidate A checkpoint solved on these balances, verified instead of re-solved (0 ⇒ cold solve).
    /// @return status_ `Priced`, `OutOfRatio` (relative geometry) or `OutOfBounds` (absolute scale).
    /// @return d_ The re-solved invariant `D` (WAD value unit); zero unless `status_ == Priced`.
    /// @return liveSpotWad_ The value-unit spot `get_p` (WAD, before the price scale); zero unless `status_ == Priced`.
    function _solveDAndSpot(uint256 ann, uint256 gamma, uint256 value0, uint256 value1, uint256 dCandidate)
        private
        pure
        returns (Priceability status_, uint256 d_, uint256 liveSpotWad_)
    {
        uint256 hi = FixedPointMathLib.max(value0, value1);
        // tryGetD REVERTS outside [MIN_X, MAX_X] (pre-checked as in {UniPoolPairRamp.currentAGammaAndD}):
        // {_advanceBand}'s updateState preamble and {UniPoolPairRepeg}'s drained-domain skips must never revert, and
        // absolute scale carries no drain orientation
        if (hi < MIN_X || hi > MAX_X) {
            return (Priceability.OutOfBounds, 0, 0);
        }
        bool ok;
        (d_, ok) = dCandidate == 0
            ? CryptoSwapMath._tryGetD(ann, gamma, value0, value1)
            : CryptoSwapMath._tryGetDVerified(ann, gamma, value0, value1, dCandidate);
        // tryGetD's zero-`d_` rejections are all relative geometry (~20x+ value imbalance) — the only failure
        // whose orientation is meaningful ({UniPoolPairLiquidate._outOfRatioOrientationTick}); its [MIN_D, MAX_D]
        // domain rejection reports the solved `d_` (balanced dust/astronomical pools) — absolute scale, not a drain
        if (!ok) {
            return (d_ == 0 ? Priceability.OutOfRatio : Priceability.OutOfBounds, 0, 0);
        }
        status_ = Priceability.Priced;
        liveSpotWad_ = CryptoSwapMath._getP(ann, gamma, value0, value1, d_);
    }
}
