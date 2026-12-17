// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPair } from "../interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_X } from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { BPS, PIPS, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Swap-fee resolution, fee-inclusive Curve V2 amounts and the swap commit gates for `UniPoolPair`.
/// @notice One deployed home for the rate {UniPoolPairSwap.swap}, {UniPoolPairLimitOrder.fillTick} and their quotes
/// charge, the amounts the Quoter, router and borrow-cost gate price with it, and the spread/priceability gates.
library UniPoolPairFees {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /// @notice Pre-sweep rate inputs a tick fill re-rates its partial charge on ({fillFeeSnapshot}).
    /// @param fees The pair's swap-fee parameters.
    /// @param curve The Curve V2 pricing state (zero-valued on the static path, which never reads it).
    struct FillFeeSnapshot {
        FeeParams fees;
        CryptoSwapMath.CurveState curve;
    }

    /// @notice Fee rate for {UniPoolPairSwap.swap}/{UniPoolPairSwap.quoteAmountOut}: resolved ONCE on the pre-swap
    /// state + the whole gross `amountIn`.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @return totalSwapFeePips_ The total fee rate (pips).
    function swapFeePips(IUniPoolPairCore.Storage storage s, bool isToken0Out, uint128 amountIn)
        public
        view
        returns (uint24 totalSwapFeePips_)
    {
        (totalSwapFeePips_,) = fillFeeSnapshot(s, isToken0Out, amountIn);
    }

    /// @notice {swapFeePips} plus the snapshot {fillChargedGross} must re-rate a partial charge on, so quote and
    /// execution rate the same pre-sweep state.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @return totalSwapFeePips_ The total fee rate (pips).
    /// @return snapshot_ The pre-sweep rate inputs.
    function fillFeeSnapshot(IUniPoolPairCore.Storage storage s, bool isToken0Out, uint128 amountIn)
        public
        view
        returns (uint24 totalSwapFeePips_, FillFeeSnapshot memory snapshot_)
    {
        snapshot_.fees = _feeParams(s);
        _projectRateBand(s, snapshot_.fees);
        uint256 i = isToken0Out ? 1 : 0;
        if (!_isStaticRate(snapshot_.fees)) snapshot_.curve = _curveState(s);
        totalSwapFeePips_ = _totalSwapFeePips(snapshot_.curve, i, amountIn, snapshot_.fees);
    }

    /// @notice Gross charged for a partial tick fill's `netUsed`: the {getAmountIn} covering rate, clamped at
    /// `amountIn` ({UniPoolPairLimitOrder.fillTick}'s partial-fill charge).
    /// @param snapshot The PRE-sweep rate inputs ({fillFeeSnapshot}).
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param netUsed The NET IN-token amount the wall consumed.
    /// @param offeredRatePips The total rate resolved on the offered gross (the static path's exact rate).
    /// @param amountIn The offered gross (the charge ceiling).
    /// @return gross_ The gross IN-token amount to charge (`<= amountIn`).
    function fillChargedGross(
        FillFeeSnapshot memory snapshot,
        bool isToken0Out,
        uint256 netUsed,
        uint24 offeredRatePips,
        uint128 amountIn
    ) public pure returns (uint128 gross_) {
        if (_isStaticRate(snapshot.fees)) {
            // static rate: grossUp(netUsed <= net) <= amountIn — no clamp needed
            return _grossUp(netUsed, offeredRatePips).toUint128();
        }
        // dx-consistent rate: the covering rate of the charged gross itself, NOT the un-paid offer (anti rate-shop);
        // the amountIn clamp still nets the pool at least the offered-rate fee on netUsed. `pure` is load-bearing:
        // the exec caller runs this AFTER {UniPoolPairSweep.fillAtTick} has moved the surcharge inputs, so re-reading
        // storage here would charge a rate its own view twin cannot see
        gross_ = uint128(
            FixedPointMathLib.min(_coveringGross(snapshot.curve, isToken0Out ? 1 : 0, netUsed, snapshot.fees), amountIn)
        );
    }

    /// @notice Gross input required for an exact output, rounded up — enough for {UniPoolPairSwap.swap} up to
    /// rounding dust on a nearly empty input side; reverts on a curve the cached `D` no longer prices (the exact-in
    /// quote's {CryptoSwapMath.tryGetDy} twin).
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountOut The amount of tokens received as output.
    /// @param fees The pair's swap-fee parameters.
    /// @return amountIn_ The amount of input tokens required for the swap.
    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) public pure returns (uint128 amountIn_) {
        // freshness probe on the RAW reserves, and it must stay ABOVE the basis build: {CryptoSwapMath._getDx}
        // prices against the cached `curve.d` and never re-solves it, while a drained/one-sided terminal keeps
        // that checkpoint as the PRE-drain invariant ({UniPoolPairRamp.currentAGammaAndD}). The same probe below
        // this point would report clean — {UniPoolPairPriceEma._applyExecutionBasis} RECONSTRUCTS the basis
        // reserves from `curve.d`, so re-solving from them just recovers it. Refuse instead of quoting the
        // seized-collateral surplus at the pre-drain price ({CryptoSwapMath.tryGetDy}'s exact-in refusal): a failed
        // probe reaches {_getAmountIn} as a zero `solvedD`, which it refuses
        (uint256 solvedD, bool fresh) = CryptoSwapMath._trySolveReserveD(curve);
        amountIn_ = _getAmountIn(curve, isToken0Out, amountOut, fees, fresh ? solvedD : 0);
    }

    /// @notice {getAmountIn} for a caller that already solved `curve`'s RAW reserves: that solve stands in for the
    /// freshness probe and the basis probe, so the quote costs no Newton `D` solve; the leg still prices on
    /// `curve.d`, exactly as {getAmountIn}.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountOut The amount of tokens received as output.
    /// @param fees The pair's swap-fee parameters.
    /// @param solvedD The invariant freshly solved from `curve`'s raw reserves; zero when they did not price.
    /// @return amountIn_ The amount of input tokens required for the swap.
    function getAmountInAtSolvedD(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees,
        uint256 solvedD
    ) public pure returns (uint128 amountIn_) {
        amountIn_ = _getAmountIn(curve, isToken0Out, amountOut, fees, solvedD);
    }

    /// @notice {getAmountInAtSolvedD}, also returning the execution basis its curve leg priced on.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountOut The amount of tokens received as output.
    /// @param fees The pair's swap-fee parameters.
    /// @param solvedD The invariant freshly solved from `curve`'s raw reserves; zero when they did not price.
    /// @return amountIn_ The amount of input tokens required for the swap.
    /// @return basis_ The execution basis of `curve` in this direction, for {getAmountInOnBasis}.
    function getAmountInAndBasisAtSolvedD(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees,
        uint256 solvedD
    ) public pure returns (uint128 amountIn_, CryptoSwapMath.CurveState memory basis_) {
        require(solvedD != 0, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        basis_ = PriceEma.executionBasisAtSolvedD(curve, isToken0Out, fees.priceBuy, fees.priceSell, solvedD);
        amountIn_ = _getAmountInOnBasis(curve, basis_, isToken0Out, amountOut, fees);
    }

    /// @notice {getAmountInAtSolvedD} on the basis {getAmountInAndBasisAtSolvedD} returned for the same curve and band.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param basis The execution basis of `curve` in this direction ({getAmountInAndBasisAtSolvedD}).
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountOut The amount of tokens received as output.
    /// @param fees The pair's swap-fee parameters.
    /// @return amountIn_ The amount of input tokens required for the swap.
    function getAmountInOnBasis(
        CryptoSwapMath.CurveState memory curve,
        CryptoSwapMath.CurveState memory basis,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) public pure returns (uint128 amountIn_) {
        amountIn_ = _getAmountInOnBasis(curve, basis, isToken0Out, amountOut, fees);
    }

    /// @notice A GROSS input whose whole-input skim, at {swapFeePips}'s own rate on that gross, nets at least `net` —
    /// {getAmountIn}'s covering gross-up on the pair's live fee state, the last step of
    /// {UniPoolPairSwap.quoteAmountIn}.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param net The NET IN-token budget the gross must cover after the skim.
    /// @return gross_ The gross IN-token amount (exact under a static rate, covering under the dynamic one).
    function grossForNet(IUniPoolPairCore.Storage storage s, bool isToken0Out, uint256 net)
        public
        view
        returns (uint256 gross_)
    {
        FeeParams memory fees = _feeParams(s);
        _projectRateBand(s, fees);
        CryptoSwapMath.CurveState memory curve;
        if (!_isStaticRate(fees)) curve = _curveState(s);
        gross_ = _coveringGross(curve, isToken0Out ? 1 : 0, net, fees);
    }

    /// @notice Output for an exact input against the curve and the LP+pool fee, rounded down — the pool's favour.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountIn The amount of input tokens.
    /// @param fees The pair's swap-fee parameters.
    /// @return amountOut_ The amount of output tokens received from the swap.
    function getAmountOut(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountIn,
        FeeParams memory fees
    ) public pure returns (uint128 amountOut_) {
        // input coin `i`, output coin `j` (token0 is coin 0; output token0 => i=1, j=0)
        (uint256 i, uint256 j) = isToken0Out ? (uint256(1), uint256(0)) : (uint256(0), uint256(1));

        uint24 totalSwapFeePips = _totalSwapFeePips(curve, i, amountIn, fees);
        // the LP+pool fee is taken from the input; only the net amount swaps on the curve — priced on the band
        // execution basis (the dynamic fee above stays on the REAL imbalance state)
        uint256 netAmountIn = uint256(amountIn) * (PIPS - totalSwapFeePips) / PIPS;
        CryptoSwapMath.CurveState memory basis =
            PriceEma.executionBasis(curve, isToken0Out, fees.priceBuy, fees.priceSell);
        amountOut_ = CryptoSwapMath._getDy(basis, i, j, netAmountIn).toUint128();
    }

    /// @notice MEV/spread guard: bounds the committed (post-repeg) spot against the lagged opposite-side band
    /// anchor.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (⇒ the marginal spot fell).
    function validateSpreads(IUniPoolPairCore.Storage storage s, bool isToken0Out) public view {
        uint16 tolBps = s.swapPriceToleranceBps;
        if (tolBps == type(uint16).max) return; // sentinel: guard disabled

        // failure-as-value: a drained/unpriceable post-swap curve means the swap filled entirely off the walls
        // and never moved the spot — skip, don't revert ("never terminally dead"; mirrors the drained-domain
        // skip in {UniPoolPairRepeg.tweakPrice}). A trade cannot drain the curve in one shot (output is capped by
        // the reserve), so skipping opens no manipulation window
        (bool ok, uint256 pReal) = PriceEma._trySpotWad(s, false); // post-swap marginal spot (WAD)
        if (!ok) return;
        _requireSpreadWithinTolerance(s, isToken0Out, pReal, tolBps);
    }

    /// @notice Public twin of {_committedPriceable} so sibling libraries delegatecall the solve instead of
    /// inlining the Newton iteration into their own runtime (EIP-170 budget).
    /// @return ok_ Whether `_tryGetD` on the committed reserves succeeds.
    function committedPriceable() public view returns (bool ok_) {
        ok_ = _committedPriceable(Utils._getMainStorage());
    }

    /// @notice Public twin of {_residualCommitPriceable} so sibling libraries delegatecall the hypothetical-commit
    /// solve (EIP-170 budget) — the quote-side commit gates of {UniPoolPairSwap.quoteAmountOut} and
    /// {UniPoolPairState.quoteFillTick}.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param reserveInDelta The in-side pricing-reserve growth to test.
    /// @param residualOut The out-side pricing-reserve drop to test.
    /// @return ok_ Whether a fresh `_tryGetD` on the hypothetically-committed reserves succeeds.
    function residualCommitPriceable(bool isToken0Out, uint256 reserveInDelta, uint256 residualOut)
        public
        view
        returns (bool ok_)
    {
        ok_ = _residualCommitPriceable(Utils._getMainStorage(), isToken0Out, reserveInDelta, residualOut);
    }

    /// @notice {validateSpreads}' bound on a committed spot already priced.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (⇒ the marginal spot fell).
    /// @param pReal The committed marginal spot (WAD).
    /// @param tolBps The pair's `swapPriceToleranceBps`, never the disabled sentinel.
    function _requireSpreadWithinTolerance(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 pReal,
        uint16 tolBps
    ) internal view {
        // token0-out LOWERS the spot ⇒ priceSell tracks it fresh and priceBuy lags (one-way clamp in
        // {UniPoolPairPriceEma._advanceBand}, held within a block but for an anchored leg's outward walk,
        // {UniPoolPairSwap}); only the lagged anchor is checked — the fresh one would block swaps that HEAL the
        // price back toward the band
        uint256 anchor = isToken0Out ? s.priceBuy : s.priceSell; // the lagged / opposite-side band anchor (WAD)

        uint256 diff = pReal.dist(anchor);
        // relative bound base: min(pReal, anchor)
        uint256 base = pReal.min(anchor);
        require(diff * BPS <= uint256(tolBps) * base, IUniPoolPairCore.UniPoolPairExcessiveSpread());
    }

    /// @param s The pair's main storage.
    /// @return fees_ The pair's swap-fee parameters.
    function _feeParams(IUniPoolPairCore.Storage storage s) internal view returns (FeeParams memory fees_) {
        fees_ = _staticFeeParams(s);
        _readFreeReserves(s, fees_);
    }

    /// @notice Reads both sides' free reserves into `fees`, the only {_feeParams} terms that move with the debt.
    /// @param s The pair's main storage.
    /// @param fees The fee parameters, updated in place.
    function _readFreeReserves(IUniPoolPairCore.Storage storage s, FeeParams memory fees) internal view {
        // the surcharge-off sentinel keeps the disabled path free of the per-side attribution reads
        if (fees.utilizationFeeMaxPips != 0) {
            fees.freeReserve0 = Availability._freeReserve(s.token0);
            fees.freeReserve1 = Availability._freeReserve(s.token1);
        }
    }

    /// @notice {_feeParams} on the previewed post-preamble ledger: the free reserves are read off both sides'
    /// projections ({UniPoolPairLiquidatePreview.projectPreamble}), the ledger the swap's own preamble leaves, and the
    /// band anchors are the ones that preamble's `updateState` advances to ({UniPoolPairPriceEma.previewBand}).
    /// @param s The pair's main storage.
    /// @param side0 The token0 side's projected ledger.
    /// @param side1 The token1 side's projected ledger.
    /// @return fees_ The pair's swap-fee parameters as the next swap resolves them.
    function _previewFeeParams(
        IUniPoolPairCore.Storage storage s,
        ProjectedSide memory side0,
        ProjectedSide memory side1
    ) internal view returns (FeeParams memory fees_) {
        fees_ = _staticFeeParams(s);
        (fees_.priceBuy, fees_.priceSell) = PriceEma.previewBand(s);
        if (fees_.utilizationFeeMaxPips != 0) {
            (fees_.freeReserve0,,,) = Availability.projectedPartition(true, side0);
            (fees_.freeReserve1,,,) = Availability.projectedPartition(false, side1);
        }
    }

    /// @notice Total LP+pool rate (pips): the static LP fee (`swapFeeGamma == 0`) or the Curve V2 dynamic rate, plus
    /// the OUT side's utilization surcharge over the swap's own drain ({_utilizationFeeOutPips}) and the protocol fee.
    /// @param curve The Curve V2 pricing state (raw reserves).
    /// @param i The input coin index (0 or 1).
    /// @param amountIn The GROSS input amount the rate is charged on.
    /// @param fees The pair's swap-fee parameters.
    /// @return totalSwapFeePips_ The total fee rate (pips), checked `< PIPS`.
    function _totalSwapFeePips(
        CryptoSwapMath.CurveState memory curve,
        uint256 i,
        uint256 amountIn,
        FeeParams memory fees
    ) internal pure returns (uint24 totalSwapFeePips_) {
        totalSwapFeePips_ = _checkedRate(
            _lpFeePips(curve, i, amountIn, fees) + _utilizationFeeOutPips(curve, i, amountIn, fees)
                + fees.protocolSwapFeePips
        );
    }

    /// @notice Curve V2 pricing state from storage; ramp-aware via {UniPoolPairRamp.currentAGammaAndD}.
    /// @param s The pair's main storage.
    /// @return st_ The Curve V2 pricing state.
    function _curveState(IUniPoolPairCore.Storage storage s)
        internal
        view
        returns (CryptoSwapMath.CurveState memory st_)
    {
        (uint256 ann, uint256 gamma, uint256 d) = Ramp.currentAGammaAndD(s);
        st_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: s.priceScale,
            d: d,
            precision0: s.precision0,
            precision1: s.precision1,
            reserve0: s.token0.pricingReserve,
            reserve1: s.token1.pricingReserve
        });
    }

    /// @notice The exact-out quote behind {getAmountIn} and {getAmountInAtSolvedD}, on one solve of the raw reserves.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountOut The amount of tokens received as output.
    /// @param fees The pair's swap-fee parameters.
    /// @param solvedD The invariant freshly solved from `curve`'s raw reserves; zero when they did not price.
    /// @return amountIn_ The amount of input tokens required for the swap.
    function _getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees,
        uint256 solvedD
    ) private pure returns (uint128 amountIn_) {
        require(solvedD != 0, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());

        // the basis's priceability probe is the freshness solve over again (same raw reserves): `solvedD` serves both
        CryptoSwapMath.CurveState memory basis =
            PriceEma.executionBasisAtSolvedD(curve, isToken0Out, fees.priceBuy, fees.priceSell, solvedD);
        amountIn_ = _getAmountInOnBasis(curve, basis, isToken0Out, amountOut, fees);
    }

    /// @notice {_getAmountIn} past its basis build: the curve leg on `basis`, the fee gross-up on `curve`.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param basis The execution basis of `curve` in this direction.
    /// @param isToken0Out True if token0 is the output token, false if token1 is the output token.
    /// @param amountOut The amount of tokens received as output.
    /// @param fees The pair's swap-fee parameters.
    /// @return amountIn_ The amount of input tokens required for the swap.
    function _getAmountInOnBasis(
        CryptoSwapMath.CurveState memory curve,
        CryptoSwapMath.CurveState memory basis,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) private pure returns (uint128 amountIn_) {
        // input coin `i`, output coin `j` (token0 is coin 0; output token0 => i=1, j=0)
        (uint256 i, uint256 j) = isToken0Out ? (uint256(1), uint256(0)) : (uint256(0), uint256(1));

        // net curve input for the exact output, rounded up (getDx floors); priced on the band execution basis
        // while the fee covering gross-up below stays on the REAL imbalance state
        uint256 netAmountIn = CryptoSwapMath._getDx(basis, i, j, amountOut);
        // {CryptoSwapMath._getDx} ends in `y − xi`, a difference of two POOL-scale values, so the solver's
        // relative precision lands on the answer as an ABSOLUTE error set by the reserve, not by `amountOut`:
        // measured ~1.2e-17·reserve and flat in the output size. A `+1` sized for exact arithmetic — or a margin
        // taken on the trade alone — under-quotes, and {UniPoolPairSwap.swap} rejects the result rather than shorting
        // anyone (`amountOut >= params.amountOut`). {getAmountIn} must not under-quote past rounding dust, so carry
        // both regimes: trade-relative for ordinary sizes, reserve-relative for the cancellation floor.
        uint256 inReserve = i == 0 ? basis.reserve0 : basis.reserve1;
        netAmountIn += FixedPointMathLib.max(netAmountIn / 10 ** 14, inReserve / 10 ** 16) + 1;

        amountIn_ = _coveringGross(curve, i, netAmountIn, fees).toUint128();
    }

    /// @notice The covering gross-up behind {getAmountIn}, {grossForNet} and {fillChargedGross}: the rate is a
    /// function of the gross, and the gross lies between `net` and `net` grossed up at the rate's ceiling
    /// ({_fallbackRatePips}); the Curve rate falls then rises with the trade size and the surcharge only rises, so the
    /// higher LP end rate plus the surcharge at the far end is never below the rate the charged gross resolves to.
    /// @param curve The Curve V2 pricing state (raw reserves; the rate probe's imbalance basis).
    /// @param i The input coin index (0 or 1).
    /// @param net The NET IN-token budget the gross must cover after the skim.
    /// @param fees The pair's swap-fee parameters.
    /// @return gross_ The gross IN-token amount (exact under a static rate, covering otherwise).
    function _coveringGross(CryptoSwapMath.CurveState memory curve, uint256 i, uint256 net, FeeParams memory fees)
        internal
        pure
        returns (uint256 gross_)
    {
        uint256 lpPips = _lpFeePips(curve, i, net, fees);
        uint256 surchargePips;
        if (!_isStaticRate(fees)) {
            uint256 upper = _grossUp(net, _fallbackRatePips(fees));
            lpPips = lpPips.max(_lpFeePips(curve, i, upper, fees));
            surchargePips = _utilizationFeeOutPips(curve, i, upper, fees);
            // re-read at the gross that bound implies: the charged gross lies below it, so the rate still covers
            if (surchargePips != 0) {
                surchargePips = _utilizationFeeOutPips(
                    curve, i, _grossUp(net, _checkedRate(lpPips + surchargePips + fees.protocolSwapFeePips)), fees
                );
            }
        }
        gross_ = _grossUp(net, _checkedRate(lpPips + surchargePips + fees.protocolSwapFeePips));
    }

    /// @notice Moves `fees`' band anchors to the ones the trade's own preamble advances to.
    /// @param s The pair's main storage.
    /// @param fees The fee parameters, updated in place.
    function _projectRateBand(IUniPoolPairCore.Storage storage s, FeeParams memory fees) private view {
        // the anchors reach the rate only through the surcharge's drain bound, and past a preamble the band is
        // already advanced: the projection is the stored anchors
        if (fees.utilizationFeeMaxPips != 0 && block.timestamp != s.lastUpdateTimestamp) {
            (fees.priceBuy, fees.priceSell) = PriceEma.previewBand(s);
        }
    }

    /// @param s The pair's main storage.
    /// @return fees_ The pair's swap-fee parameters with the free reserves left unread (zero).
    function _staticFeeParams(IUniPoolPairCore.Storage storage s) private view returns (FeeParams memory fees_) {
        uint24 utilizationFeeMaxPips = s.utilizationFeeMaxPips;
        fees_ = FeeParams({
            lpSwapFeePips: s.lpSwapFeePips,
            lpSwapOutFeePips: s.lpSwapOutFeePips,
            swapFeeGamma: s.swapFeeGamma,
            protocolSwapFeePips: s.protocolSwapFeePips,
            utilizationFeeMaxPips: utilizationFeeMaxPips,
            utilizationStartBps: utilizationFeeMaxPips == 0
                ? 0
                : Availability._utilizationStartBps(s.utilizationKinkBps, s.borrowLimitBps),
            freeReserve0: 0,
            freeReserve1: 0,
            priceBuy: s.priceBuy,
            priceSell: s.priceSell
        });
    }

    /// @param curve The Curve V2 pricing state (raw reserves; the dynamic rate's imbalance basis).
    /// @param i The input coin index (0 or 1).
    /// @param amountIn The GROSS input amount.
    /// @param fees The pair's swap-fee parameters.
    /// @return lpPips_ The static LP fee, or the Curve V2 dynamic rate at `amountIn` (pips).
    function _lpFeePips(CryptoSwapMath.CurveState memory curve, uint256 i, uint256 amountIn, FeeParams memory fees)
        private
        pure
        returns (uint256 lpPips_)
    {
        lpPips_ = fees.swapFeeGamma == 0
            ? fees.lpSwapFeePips
            : CryptoSwapMath._getDynamicFeePips(
                curve, i, amountIn, fees.lpSwapFeePips, fees.lpSwapOutFeePips, fees.swapFeeGamma
            );
    }

    /// @notice The OUT side's utilization surcharge over the swap's own drain: the mean of the ramp before the swap
    /// and once its drain bound ({_drainBound}) has left the free reserve. The ramp is convex in the drain, so the
    /// mean is never below the per-unit average along the path, and splitting a swap only moves the total toward it.
    /// @param curve The Curve V2 pricing state (raw reserves).
    /// @param i The input coin index (0 or 1).
    /// @param amountIn The GROSS input amount.
    /// @param fees The pair's swap-fee parameters.
    /// @return feePips_ The surcharge rate (pips), `<= fees.utilizationFeeMaxPips`.
    function _utilizationFeeOutPips(
        CryptoSwapMath.CurveState memory curve,
        uint256 i,
        uint256 amountIn,
        FeeParams memory fees
    ) private pure returns (uint256 feePips_) {
        uint256 maxPips = fees.utilizationFeeMaxPips;
        if (maxPips == 0) return 0;
        (uint256 reserve, uint256 free) =
            i == 0 ? (uint256(curve.reserve1), fees.freeReserve1) : (uint256(curve.reserve0), fees.freeReserve0);
        uint256 attributed = reserve.zeroFloorSub(free);
        uint256 startBps = fees.utilizationStartBps;
        uint256 drain = _drainBound(curve, i, amountIn, fees);
        // a drain reaching the free reserve leaves the side fully depleted (`attributed == reserve`)
        uint256 reserveAfter = drain < free ? reserve - drain : attributed;
        // round up: favour the pool
        feePips_ =
            (Availability._utilizationFeePipsAt(attributed, reserve, startBps, maxPips)
                    + Availability._utilizationFeePipsAt(attributed, reserveAfter, startBps, maxPips)
                    + 1) / 2;
    }

    /// @notice An upper bound on the OUT side's pricing reserve a swap of `amountIn` draws: the input at the consumed
    /// band anchor, which bounds the curve leg's execution basis ({UniPoolPairPriceEma.executionBasis}); wall fills
    /// pay out of maker escrow, not the reserve. A leg the basis leaves raw can beat it, pricing below the path mean.
    /// @param curve The Curve V2 pricing state (precisions).
    /// @param i The input coin index (0 or 1).
    /// @param amountIn The GROSS input amount (the fee only lowers the curve input).
    /// @param fees The pair's swap-fee parameters (band anchors).
    /// @return drain_ The raw OUT-token bound.
    function _drainBound(CryptoSwapMath.CurveState memory curve, uint256 i, uint256 amountIn, FeeParams memory fees)
        private
        pure
        returns (uint256 drain_)
    {
        // the anchors price token1 in token0 on the normalized value axis. Round up: favour the pool
        if (i == 1) {
            drain_ = (amountIn * curve.precision1).fullMulDivUp(fees.priceSell, WAD * curve.precision0);
        } else {
            if (fees.priceBuy == 0) return type(uint256).max;
            drain_ = (amountIn * curve.precision0).fullMulDivUp(WAD, fees.priceBuy * curve.precision1);
        }
    }

    /// @notice Ceiling of the rate: the LP out-fee bound plus the surcharge at full depletion and the protocol fee —
    /// the far end of {_coveringGross}'s interval.
    /// @param fees The pair's swap-fee parameters.
    /// @return ratePips_ The bounding total fee rate (pips).
    function _fallbackRatePips(FeeParams memory fees) private pure returns (uint256 ratePips_) {
        ratePips_ = uint256(fees.swapFeeGamma == 0 ? fees.lpSwapFeePips : fees.lpSwapOutFeePips)
            + fees.protocolSwapFeePips + fees.utilizationFeeMaxPips;
    }

    /// @param fees The pair's swap-fee parameters.
    /// @return static_ Whether the rate is amount-independent: no dynamic fee and no utilization surcharge.
    function _isStaticRate(FeeParams memory fees) private pure returns (bool static_) {
        static_ = fees.swapFeeGamma == 0 && fees.utilizationFeeMaxPips == 0;
    }

    /// @param ratePips A total fee rate (pips).
    /// @return checkedPips_ `ratePips`, reverted unless `< PIPS`.
    function _checkedRate(uint256 ratePips) private pure returns (uint24 checkedPips_) {
        require(ratePips < PIPS, IUniPoolPairCore.UniPoolPairFeeExceedsMax());
        checkedPips_ = ratePips.toUint24();
    }

    /// @notice Grosses a net curve input up for the LP+pool fee (the fee is taken from the input), rounding up.
    /// @param netAmountIn The net curve input the gross must cover after the fee skim.
    /// @param totalSwapFeePips The total LP+pool fee rate (pips).
    /// @return amountIn_ The gross input amount.
    function _grossUp(uint256 netAmountIn, uint256 totalSwapFeePips) private pure returns (uint256 amountIn_) {
        uint256 denominator = PIPS - totalSwapFeePips;
        amountIn_ = (netAmountIn * PIPS + denominator - 1) / denominator;
    }

    /// @notice Whether the curve is priceable on the CURRENTLY committed pricing reserves (a fresh `_tryGetD`).
    /// @param s The pair's main storage.
    /// @return ok_ Whether `_tryGetD` on the committed reserves succeeds.
    function _committedPriceable(IUniPoolPair.Storage storage s) private view returns (bool ok_) {
        uint256 value0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 value1 = (uint256(s.token1.pricingReserve) * s.precision1).fullMulDiv(s.priceScale, WAD);
        // absolute-scale pre-check ({UniPoolPairSwap._previewCoherentD}'s pattern): here `_tryGetD` REVERTS instead of
        // failing as a value, and a dust curve is precisely the unpriceable state the heal-only harvest gates on
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return false;
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        (, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, value0, value1, Ramp._solvedCheckpoint(s, ann, gamma));
    }

    /// @notice Whether committing a residual swap leaves the curve priceable — the {UniPoolPairRepeg.tweakPrice}
    /// re-solve run on the hypothetical committed reserves, so {UniPoolPairSwap.quoteAmountOut} reverts exactly where
    /// {UniPoolPairSwap.swap} does.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param reserveInDelta The in-side pricing-reserve growth (residual net-in + retained LP fee).
    /// @param residualOut The out-side pricing-reserve drop (the curve residual output).
    /// @return ok_ Whether a fresh `_tryGetD` on the committed reserves succeeds.
    function _residualCommitPriceable(
        IUniPoolPair.Storage storage s,
        bool isToken0Out,
        uint256 reserveInDelta,
        uint256 residualOut
    ) private view returns (bool ok_) {
        (TokenStorage storage tokenOut, TokenStorage storage tokenIn) =
            isToken0Out ? (s.token0, s.token1) : (s.token1, s.token0);
        uint256 reserveIn = uint256(tokenIn.pricingReserve) + reserveInDelta;
        // no underflow: the residual liquidity guard already bounds `residualOut < tokenOut.pricingReserve`
        uint256 reserveOut = uint256(tokenOut.pricingReserve) - residualOut;
        (uint256 reserve0, uint256 reserve1) = isToken0Out ? (reserveOut, reserveIn) : (reserveIn, reserveOut);
        uint256 value0 = reserve0 * s.precision0;
        uint256 value1 = (reserve1 * s.precision1).fullMulDiv(s.priceScale, WAD);
        {
            // scoped: frees the stack slot before the solve below (no via_ir)
            uint256 hi = FixedPointMathLib.max(value0, value1);
            // absolute-scale pre-check ({UniPoolPairSwap._previewCoherentD}'s pattern): here `_tryGetD` REVERTS
            // instead of failing as a value, and an out-of-scale hypothetical commit is exactly what this gate must
            // report as false
            if (hi < MIN_X || hi > MAX_X) return false;
        }
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        (, ok_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }
}
