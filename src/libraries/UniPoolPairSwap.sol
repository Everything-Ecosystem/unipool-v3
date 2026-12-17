// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../interfaces/IUniPoolSwapCallback.sol";
import { MAX_D, MAX_X, MIN_D, MIN_X } from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { MathUtils } from "./MathUtils.sol";
import { Path } from "./Path.sol";
import { PIPS, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairFees as Fees } from "./UniPoolPairFees.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "./UniPoolPairRepeg.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSweep as Sweep } from "./UniPoolPairSweep.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "./UniPoolPairSweepInverse.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Swap execution, its exact quotes (both directions) and the pair pricing-state loaders for `UniPoolPair`.
/// @notice Whole-input fee invariance: the total fee is a function of the gross `amountIn` and the PRE-swap state
/// only — resolved once, never per leg — so wall and curve legs price identically and stale-priority stays
/// incentive-sound (see {UniPoolPairSweep}'s header).
library UniPoolPairSwap {
    using SafeERC20 for IERC20;
    using FixedPointMathLib for uint256;
    using MathUtils for uint128;
    using Path for address[];
    using SafeCastLib for uint256;

    /// @notice Cached token addresses for {swap}'s transfer legs.
    /// @param tokenIn The token being sent into the pool.
    /// @param tokenOut The token being received from the pool.
    struct SwapData {
        IERC20 tokenIn;
        IERC20 tokenOut;
    }

    /// @notice Swap pricing context for a pair.
    /// @param fees The pair's swap-fee parameters.
    /// @param pair The UniPool pair contract for this token pair.
    /// @param isToken0Out True if token0 is the swap output.
    /// @param curve The Curve V2 pricing state used to price the swap.
    struct SwapInfo {
        FeeParams fees;
        IUniPoolPair pair;
        bool isToken0Out;
        CryptoSwapMath.CurveState curve;
    }

    /// @notice Exact-in swap: walls fill first at their static `B` (stale-priority), the residual routes to the curve.
    /// @param params The swap parameters.
    function swap(SwapParams calldata params) external {
        Utils._requireNotPaused(Constants.PAUSE_SWAP);
        _swap(params, Utils._getMainStorage().maxFillTicks, 0);
    }

    /// @notice {swap} capped at a caller-supplied number of order-bearing ticks, clamped to the pair's band.
    /// @param params The swap parameters.
    /// @param maxFillTicks The caller's requested tick-fill cap (clamped to `[minFillTicks, maxFillTicks]`).
    function swap(SwapParams calldata params, uint16 maxFillTicks) external {
        Utils._requireNotPaused(Constants.PAUSE_SWAP);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        _swap(params, _clampFillTicks(maxFillTicks, s.minFillTicks, s.maxFillTicks), 0);
    }

    /// @notice {swap} whose boundary search starts at the caller's `kStar`; it books exactly what {swap} books.
    /// @param params The swap parameters.
    /// @param kStar The in-path wall count the caller expects the swap to fill ({quoteSwapPlan}).
    /// @return amountOut_ The total output delivered.
    function swapWithHint(SwapParams calldata params, uint16 kStar) external returns (uint128 amountOut_) {
        Utils._requireNotPaused(Constants.PAUSE_SWAP);
        amountOut_ = _swap(params, Utils._getMainStorage().maxFillTicks, uint256(kStar) + 1);
    }

    /// @notice The `kStar` of {swapWithHint} for a swap of `amountIn` on the current state ({quoteAmountOut}'s terms).
    /// @dev Refuses exactly where {quoteAmountOut} does, with the same error: one sweep and one set of commit gates.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @return plan_ The in-path wall count the same-state swap fills.
    function quoteSwapPlan(bool isToken0Out, uint128 amountIn) external view returns (uint16 plan_) {
        plan_ = _quoteSweep(isToken0Out, amountIn, Utils._getMainStorage().maxFillTicks).plan.toUint16();
    }

    /// @param params The swap parameters.
    /// @param maxFillTicks The resolved (already clamped) per-call tick-fill cap.
    /// @param planHint The caller's `kStar + 1` (0 ⇒ unhinted).
    /// @return amountOut_ The total output delivered.
    function _swap(SwapParams calldata params, uint256 maxFillTicks, uint256 planHint)
        private
        returns (uint128 amountOut_)
    {
        require(params.amountIn > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // settle the liquidation backlog first; parked fence on the OUT side only: a write-down the walk did not
        // settle still overstates that side's `pricingReserve`, and the curve leg would sell it at the pre-write-down
        // price — the IN direction is the refill channel and stays open (checked in the callee: no
        // `LiquidationResult` local in this frame, legacy codegen)
        Liquidate.stabilizeEntryFencedOut(params.isToken0Out);

        SwapData memory data;
        {
            (TokenStorage storage tokenOut, TokenStorage storage tokenIn) =
                params.isToken0Out ? (s.token0, s.token1) : (s.token1, s.token0);
            (data.tokenOut, data.tokenIn) = (tokenOut.tokenAddress, tokenIn.tokenAddress);
        }
        require(params.to != address(0), IUniPoolPairCore.UniPoolPairInvalidTo());

        // whole-input fee invariance (load-bearing): the fee is a function of the gross amountIn + the PRE-swap
        // state only — never per leg — so a wall at B weakly dominates the curve and stale-priority stays sound;
        // do not add a per-leg fee ({UniPoolPairSweep}'s header). The sweep runs on the pre-skimmed NET
        // budget, pays makers exactly B for the net allocated to them, and is wedge-neutral
        uint24 totalSwapFeePips = Fees.swapFeePips(s, params.isToken0Out, params.amountIn);
        uint256 net = uint256(params.amountIn) * (PIPS - totalSwapFeePips) / PIPS;
        // the sweep's 6th arg is the STATIC MID LP rate `s.lpSwapFeePips` — the maker fee is a fraction of it. Using
        // the
        // mid (the FLOOR of the dynamic LP band `[lpSwapFeePips, lpSwapOutFeePips]`), NOT the offered
        // `totalSwapFeePips−protocolSwapFeePips`, keeps `Σ makerFee ≤ lpFee` by construction on EVERY path: the
        // retained `lpFee` is always earned at a rate
        // >= lpSwapFeePips, so it dominates the mid-rate maker fee (a partial fillTick re-resolves the dynamic fee
        // lower than the offer, which would otherwise over-reserve the fee and underflow the reserve)
        Sweep.SweepResult memory sw = Sweep.sweep(
            s,
            params.isToken0Out,
            net,
            params.isToken0Out ? 0 : type(uint256).max,
            maxFillTicks,
            s.lpSwapFeePips,
            planHint
        );

        amountOut_ = sw.takerOut.toUint128();
        // slippage floor on the TOTAL taker output (wall fills at each B + curve residual)
        require(amountOut_ > 0 && amountOut_ >= params.amountOut, IUniPoolPairCore.UniPoolPairInsufficientOutput());

        // apply the fee + residual to the pricing curve: accrue `protocolFee`, grow the in-side reserve by
        // `residualNet + lpFee − makerFee` (the LP fee retained, net of the makers' share), shrink the out-side by
        // the residual curve output, mirror the reserve shares, and re-solve D once. The wall legs are off-curve and
        // already settled inside the sweep, incl. the makers' fee folded into `fillClaimsOwed` or the flip cell.
        (uint128 lpFee, uint128 protocolFee) =
            _applyFeesAndResidual(s, params.isToken0Out, params.amountIn, totalSwapFeePips, sw);

        // output first so it is already usable in the callback; backed by freed maker input + the residual curve
        // output, both physically present after the sweep
        data.tokenOut.safeTransfer(params.to, amountOut_);

        uint256 balanceBefore = data.tokenIn.balanceOf(address(this));
        if (ERC165Checker.supportsInterface(msg.sender, type(IUniPoolSwapCallback).interfaceId)) {
            IUniPoolSwapCallback(msg.sender).uniPoolSwapCallback(data.tokenIn, params.amountIn, params.callBackData);
        } else {
            data.tokenIn.safeTransferFrom(msg.sender, address(this), params.amountIn);
        }
        require(
            Utils._receivedExactly(data.tokenIn, balanceBefore, params.amountIn),
            IUniPoolPairCore.UniPoolPairInsufficientInput()
        );
        _emitSwap(params, amountOut_, totalSwapFeePips, lpFee, protocolFee, sw);
        State.emitSync();
    }

    /// @notice The public {IUniPoolPairCore.Swap} emit in its own frame (keeps {swap} off stack-too-deep, legacy
    /// codegen).
    /// @param params The swap parameters (direction, amounts, recipient).
    /// @param amountOut The total output delivered (wall fills + curve residual).
    /// @param totalSwapFeePips The once-resolved whole-input fee rate.
    /// @param lpFee The LP fee retained in the in-side reserve (net of the makers' share), except on the
    /// fee-to-dust path where the credit is withheld and lands as supply shares + `reserveDust`.
    /// @param protocolFee The protocol fee accrued to the in-side pot.
    /// @param sw The sweep result (taker output + residual split + maker-fee reserved).
    function _emitSwap(
        SwapParams calldata params,
        uint128 amountOut,
        uint24 totalSwapFeePips,
        uint128 lpFee,
        uint128 protocolFee,
        Sweep.SweepResult memory sw
    ) private {
        SwapFlowData memory d;
        d.isToken0Out = params.isToken0Out;
        d.amountIn = params.amountIn;
        d.amountOut = amountOut;
        d.totalSwapFeePips = totalSwapFeePips;
        d.lpFee = lpFee;
        d.makerFee = sw.makerFeeReserved.toUint128();
        d.protocolFee = protocolFee;
        d.wallOut = sw.takerOut - sw.residualOut; // residualOut <= takerOut (the curve leg is part of the total)
        d.residualNetIn = sw.residualNetIn;
        d.residualOut = sw.residualOut;
        emit IUniPoolPairCore.Swap(msg.sender, params.to, d);
    }

    /// @notice Exact {swap} quote on the current state (bit-identical); reverts exactly where the execution would.
    /// @param isToken0Out Whether token0 is the taker OUT token (same direction convention as {swap}).
    /// @param amountIn The taker's GROSS IN-token amount (the fee is charged on this whole amount).
    /// @return amountOut_ The total predicted taker output — the exact `amountOut` a same-state {swap} delivers.
    /// @return wallOut_ The wall-leg part of `amountOut_` (Σ filled maker input; 0 on a wall-free swap).
    /// @return residualNetIn_ The NET IN-token that would move the pricing curve (0 when walls absorb all flow).
    /// @return residualOut_ The curve-leg part of `amountOut_`.
    function quoteAmountOut(bool isToken0Out, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        return _quoteAmountOut(isToken0Out, amountIn, Utils._getMainStorage().maxFillTicks);
    }

    /// @notice {quoteAmountOut} under a caller-supplied tick-fill cap (clamped to the pair's band) — parity twin of
    /// {swap(SwapParams,uint16)}: same clamp, same storage, so the quote matches the capped execution.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @param maxFillTicks The caller's requested tick-fill cap (clamped to `[minFillTicks, maxFillTicks]`).
    /// @return amountOut_ The total predicted taker output.
    /// @return wallOut_ The wall-leg part of `amountOut_`.
    /// @return residualNetIn_ The NET IN-token that would move the pricing curve.
    /// @return residualOut_ The curve-leg part of `amountOut_`.
    function quoteAmountOut(bool isToken0Out, uint128 amountIn, uint16 maxFillTicks)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        IUniPoolPair.Storage storage s = Utils._getMainStorage();
        return _quoteAmountOut(isToken0Out, amountIn, _clampFillTicks(maxFillTicks, s.minFillTicks, s.maxFillTicks));
    }

    /// @notice Exact-out {swap} quote on the current state: a gross input whose same-state {swap} delivers at least
    /// `amountOut`, walls included, and the output that input delivers; reverts exactly where the execution of that
    /// input would. The smallest such input under a static fee rate; a covering one under the dynamic fee or the
    /// utilization surcharge ({UniPoolPairFees.grossForNet}).
    /// @param isToken0Out Whether token0 is the taker OUT token (same direction convention as {swap}).
    /// @param amountOut The OUT-token amount the swap must deliver.
    /// @return amountIn_ The gross IN-token amount whose swap delivers at least `amountOut`.
    /// @return amountOutDelivered_ The exact output that input delivers (`>= amountOut`).
    function quoteAmountIn(bool isToken0Out, uint128 amountOut)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        return _quoteAmountIn(isToken0Out, amountOut, Utils._getMainStorage().maxFillTicks);
    }

    /// @notice {quoteAmountIn} under a caller-supplied tick-fill cap (clamped to the pair's band) — the exact-out
    /// twin of {swap(SwapParams,uint16)}.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountOut The OUT-token amount the swap must deliver.
    /// @param maxFillTicks The caller's requested tick-fill cap (clamped to `[minFillTicks, maxFillTicks]`).
    /// @return amountIn_ The gross IN-token amount whose capped swap delivers at least `amountOut`.
    /// @return amountOutDelivered_ The exact output that input delivers (`>= amountOut`).
    function quoteAmountIn(bool isToken0Out, uint128 amountOut, uint16 maxFillTicks)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        IUniPoolPair.Storage storage s = Utils._getMainStorage();
        return _quoteAmountIn(isToken0Out, amountOut, _clampFillTicks(maxFillTicks, s.minFillTicks, s.maxFillTicks));
    }

    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountOut The OUT-token amount the swap must deliver.
    /// @param maxFillTicks The resolved (already clamped) per-call tick-fill cap.
    /// @return amountIn_ The gross IN-token amount whose swap delivers at least `amountOut`.
    /// @return amountOutDelivered_ The exact output that input delivers.
    function _quoteAmountIn(bool isToken0Out, uint128 amountOut, uint256 maxFillTicks)
        private
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        require(amountOut > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // the smallest NET budget the sweep delivers `amountOut` on (same bound, cap and mid rate as {swap}), and
        // the closing one-wall fill above it
        (uint256 net, uint256 closingNet) = SweepInverse.quoteSweepIn(
            s, isToken0Out, amountOut, isToken0Out ? 0 : type(uint256).max, maxFillTicks, s.lpSwapFeePips
        );
        amountIn_ = _grossInput(s, isToken0Out, net);
        if (closingNet != type(uint256).max && closingNet > net) {
            // the walk prices its curve leg on the whole curve, blind to the commit gates (free reserve, fold domain,
            // priceability, spread): a refused leg falls back to the closing fill, which routes none past its wall
            amountOutDelivered_ = _tryQuoteAmountOut(isToken0Out, amountIn_, maxFillTicks);
            if (amountOutDelivered_ == 0) amountIn_ = _grossInput(s, isToken0Out, closingNet);
        }
        // the forward quote certifies the budget: its output is the swap's, and it replays its commit gates
        if (amountOutDelivered_ == 0) (amountOutDelivered_,,,) = _quoteAmountOut(isToken0Out, amountIn_, maxFillTicks);
        require(amountOutDelivered_ >= amountOut, IUniPoolPairCore.UniPoolPairInsufficientOutput());
    }

    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param net The NET budget to gross up through the whole-input fee's covering gross-up.
    /// @return gross_ The gross input; a budget past the swap's input domain is a refusal.
    function _grossInput(IUniPoolPairCore.Storage storage s, bool isToken0Out, uint256 net)
        private
        view
        returns (uint128 gross_)
    {
        require(net <= type(uint128).max, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        uint256 gross = Fees.grossForNet(s, isToken0Out, net);
        require(gross <= type(uint128).max, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        // SAFETY: bounded by the `require` above
        // forge-lint: disable-next-line(unsafe-typecast)
        gross_ = uint128(gross);
    }

    /// @notice {_quoteAmountOut} through the pair's own {IUniPoolPairViews.quoteAmountOut}, so a commit gate's
    /// refusal reads as a zero output instead of reverting.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @param maxFillTicks The resolved (already clamped) per-call tick-fill cap; the entry point's clamp keeps it.
    /// @return amountOut_ The total predicted taker output; zero when the swap of `amountIn` would revert.
    function _tryQuoteAmountOut(bool isToken0Out, uint128 amountIn, uint256 maxFillTicks)
        private
        view
        returns (uint128 amountOut_)
    {
        try IUniPoolPair(address(this)).quoteAmountOut(isToken0Out, amountIn, maxFillTicks.toUint16()) returns (
            uint128 amountOut, uint256, uint256, uint256
        ) {
            amountOut_ = amountOut;
        } catch { }
    }

    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @param maxFillTicks The resolved (already clamped) per-call tick-fill cap.
    /// @return amountOut_ The total predicted taker output.
    /// @return wallOut_ The wall-leg part of `amountOut_`.
    /// @return residualNetIn_ The NET IN-token that would move the pricing curve.
    /// @return residualOut_ The curve-leg part of `amountOut_`.
    function _quoteAmountOut(bool isToken0Out, uint128 amountIn, uint256 maxFillTicks)
        private
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        Sweep.SweepResult memory sw = _quoteSweep(isToken0Out, amountIn, maxFillTicks);
        amountOut_ = sw.takerOut.toUint128();
        wallOut_ = sw.takerOut - sw.residualOut;
        residualNetIn_ = sw.residualNetIn;
        residualOut_ = sw.residualOut;
    }

    /// @notice The same-state {swap}'s sweep, refused exactly where the execution refuses it, with the same error.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amountIn The taker's GROSS IN-token amount.
    /// @param maxFillTicks The resolved (already clamped) per-call tick-fill cap.
    /// @return sw_ The sweep's result, its plan included.
    function _quoteSweep(bool isToken0Out, uint128 amountIn, uint256 maxFillTicks)
        private
        view
        returns (Sweep.SweepResult memory sw_)
    {
        // quote contract: exact when {swap}'s preambles (updateState + liquidateUntilStable) move nothing but the
        // band, which the curve leg and the spread guard both project ({UniPoolPairPriceEma.previewBand}) — no
        // liquidatable loans, no accrual. Not modeled: a liquidation backlog ({IUniPoolQuoter.simulateAmountOut}
        // runs the preamble first; the pair's view surface refuses ahead of this sweep where the backlog's OUT-side
        // parked fence would, {UniPoolPairSwapFencePreview.previewSwapFenced}),
        // elapsed-time accrual, a repegging swap's spread verdict at the tolerance edge
        // ({UniPoolPairPriceEma.spreadWithinTolerance}), the caller's own slippage floor, and
        // {UniPoolPairRepeg.tweakPrice}'s virtual-price non-decrease check, which only a dust trade fails: one whose
        // fee, about 1 wei, sits inside the rounding noise of the re-solved `D`.
        // {_quoteAmountIn} is the exact-out twin on the same state; {UniPoolPairFees.getAmountIn} stays the
        // pure-curve upper bound (walls only improve the taker's price), short by rounding dust at most
        require(amountIn > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();

        // same pre-skimmed NET budget + inert bound as {swap}, rate resolved by the same {UniPoolPairFees.swapFeePips}
        // on the whole gross;
        // the LP portion drives the maker-fee split (parity with {swap}). `totalSwapFeePips` is scoped so it frees
        // before the guard block below (legacy codegen's stack budget)
        uint256 net;
        {
            uint24 totalSwapFeePips = Fees.swapFeePips(s, isToken0Out, amountIn);
            net = uint256(amountIn) * (PIPS - totalSwapFeePips) / PIPS;
            // the STATIC MID rate `s.lpSwapFeePips` drives the maker-fee split (parity with {swap} — see its call
            // site)
            sw_ = SweepInverse.quoteSweep(
                s, isToken0Out, net, isToken0Out ? 0 : type(uint256).max, maxFillTicks, s.lpSwapFeePips
            );
        }

        // {swap}'s zero-output gate; its >= params.amountOut leg is the caller's own slippage floor, not quoted
        require(sw_.takerOut.toUint128() > 0, IUniPoolPairCore.UniPoolPairInsufficientOutput());

        // {_applyFeesAndResidual}'s guards replicated verbatim so the quote reverts typed exactly where the execution
        // would; scoped so the temporaries don't co-live with the assigned returns (legacy codegen's stack budget)
        {
            uint128 residualOut = sw_.residualOut.toUint128();
            // the POST-FILL ledger, not the committed one: the execution reads its own guard after the mutating
            // sweep debited the filled walls' custody and booked their growth ({UniPoolPairClaim._applyFillCustody})
            require(
                residualOut == 0
                    || residualOut
                        < Claim.freeReserveAfterFills(
                            isToken0Out ? s.token0 : s.token1,
                            sw_.growthBooked,
                            sw_.custodyDebit,
                            sw_.lentPrincipalFilled
                        ),
                IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity()
            );
            // the RETAINED `lpFee` (lpFeeTotal − makers' reserved share, added AFTER the fee-net getDy pricing) is
            // part of the committed reserve move — matches {_applyFeesAndResidual}'s `reserveInDelta` exactly
            uint256 lpFee =
                uint256(amountIn) - amountIn.mulDivUnchecked(s.protocolSwapFeePips, PIPS) - net - sw_.makerFeeReserved;
            // {_commitInLeg} asserts the folded domain BEFORE {_tweakPriceGated}'s priceability gate: same order
            // here, or a state failing both quotes the wrong typed error
            _requireQuoteFoldWithinDomain(s, isToken0Out, sw_.residualNetIn, lpFee, residualOut);
            if (sw_.residualNetIn == 0 && residualOut == 0) {
                // {_tweakPriceGated}'s heal-only wall-harvest twin: the fee-grown state must stay priceable
                // whenever the pre-state was
                require(
                    lpFee == 0 || !Fees.committedPriceable() || Fees.residualCommitPriceable(isToken0Out, lpFee, 0),
                    IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable()
                );
            } else {
                _requireRoutedCommitPriceable(isToken0Out, sw_.residualNetIn, lpFee, residualOut);
            }
            // {_tweakPriceGated}'s spread guard can refuse only a priceable commit, which passes every gate above:
            // LAST here too, so a state failing several gates quotes the error the execution would raise
            _requireQuoteSpread(s, isToken0Out, sw_.residualNetIn, lpFee, residualOut);
        }
    }

    /// @notice The quote-side spread gate in its own frame (stack budget): mirrors {UniPoolPairFees.validateSpreads}
    /// on the reserves the commit would leave.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (the in-side is the opposite side).
    /// @param residualNetIn The curve leg's fee-net input.
    /// @param lpFee The retained LP fee joining the reserve credit.
    /// @param residualOut The curve leg's output.
    function _requireQuoteSpread(
        IUniPoolPair.Storage storage s,
        bool isToken0Out,
        uint256 residualNetIn,
        uint256 lpFee,
        uint128 residualOut
    ) private view {
        // the SAME withheld-credit predicate {_commitInLeg} applies (see {_requireQuoteFoldWithinDomain})
        uint256 reserveInDelta = residualNetIn != 0 || residualOut != 0 || lpFee == 0 || Fees.committedPriceable()
            ? residualNetIn + lpFee
            : 0;
        require(
            PriceEma.spreadWithinTolerance(s, isToken0Out, reserveInDelta, residualOut),
            IUniPoolPairCore.UniPoolPairExcessiveSpread()
        );
    }

    /// @notice The nonzero-residual quote gate in its own frame (stack budget): mirrors the exec's ROUTED commit.
    /// @param isToken0Out Whether token0 is the taker OUT token (the in-side is the opposite side).
    /// @param residualNetIn The curve leg's fee-net input.
    /// @param lpFee The retained LP fee joining the reserve credit.
    /// @param residualOut The curve leg's output.
    function _requireRoutedCommitPriceable(bool isToken0Out, uint256 residualNetIn, uint256 lpFee, uint128 residualOut)
        private
        view
    {
        require(
            Fees.residualCommitPriceable(isToken0Out, residualNetIn + lpFee, residualOut),
            IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity()
        );
    }

    /// @notice The quote-side fold-domain gate in its own frame (stack budget): mirrors {_commitInLeg}'s bound on
    /// the reserves the commit would leave, escrowed collateral included.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (the in-side is the opposite side).
    /// @param residualNetIn The curve leg's fee-net input.
    /// @param lpFee The retained LP fee joining the reserve credit.
    /// @param residualOut The curve leg's output.
    function _requireQuoteFoldWithinDomain(
        IUniPoolPair.Storage storage s,
        bool isToken0Out,
        uint256 residualNetIn,
        uint256 lpFee,
        uint128 residualOut
    ) private view {
        // the fee-to-dust harvest over an already-unpriceable curve withholds the credit ({_commitInLeg}), leaving
        // the fold untouched — the same predicate, not an approximation of it
        uint256 reserveInDelta = residualNetIn != 0 || residualOut != 0 || lpFee == 0 || Fees.committedPriceable()
            ? residualNetIn + lpFee
            : 0;
        Utils._requireFoldWithinDomainAfter(s, isToken0Out, reserveInDelta, residualOut);
    }

    /// @param requested The caller's requested tick-fill cap.
    /// @param minFillTicks The pair's floor (a lower request clamps up to it).
    /// @param maxFillTicks The pair's default cap and ceiling (a higher request clamps down to it).
    /// @return cap_ The resolved cap in `[minFillTicks, maxFillTicks]`.
    function _clampFillTicks(uint16 requested, uint16 minFillTicks, uint16 maxFillTicks)
        private
        pure
        returns (uint256 cap_)
    {
        if (requested < minFillTicks) return minFillTicks;
        if (requested > maxFillTicks) return maxFillTicks;
        return requested;
    }

    /**
     * @notice Apply the swap FEE + the sweep's RESIDUAL to the pricing curve. FEE MODEL: the taker pays the SAME fee as
     * a plain `getAmountOut` swap on the WHOLE `amountIn` (the whole-input fee).
     * `protocolFee = amountIn·protocolSwapFeePips/PIPS` accrues to the protocol;
     * `lpFee = amountIn − protocolFee − net − makerFeeReserved` (the leftover after the protocol fee, the sweep's
     * NET budget and the makers' reserved share) STAYS in the in-side reserve (grows D). The in-side pricing reserve
     * grows by `residualNet + lpFee` and the out-side shrinks by the residual curve output; BOTH deltas are mirrored
     * into the supply/claim ledger so the wedge holds.
     * @dev BYTE-EQUIVALENCE (zero walls). With no walls the sweep dumps the whole `net` as the residual, so
     * `residualNet == net` and `residualOut == getDy(net) == getAmountOut(amountIn)`; then
     * `reserveInDelta = net + lpFee = amountIn − protocolFee` and the fee/reserve/mirror moves are IDENTICAL to a
     * plain single-shot swap. WITH walls the fills take their flow out of the net, so
     * `residualNet = net − Σ flowUsed` and the in-reserve grows by exactly
     * `amountIn − protocolFee − Σ flowUsed − makerFeeReserved` (lpFee retained); the makers are credited
     * `Σ makerOutput <= Σ flowUsed` and the gap stays in the pair, in no ledger — the makers' fee-free
     * output is the only difference vs a pure swap. The MAKER pays nothing: the fee was skimmed off `amountIn` before
     * the net reached it, and the maker's reserved-claim output (settled inside the sweep) is unchanged in unit price
     * B. Rounds DOWN / favours the pool (the split's floor dust lands in `lpFee`, i.e. stays with the LPs). Split out
     * of {swap} so its temporaries stay off that frame (legacy codegen).
     * @param s The pair's main storage.
     * @param isToken0Out Whether token0 is the taker OUT token.
     * @param amountIn The taker's GROSS IN-token amount (the fee is charged on this whole amount).
     * @param totalSwapFeePips The total LP+pool fee rate resolved by {swap}'s {UniPoolPairFees.swapFeePips} call on the
     * pre-swap state (passed through so the split below is byte-identical to the skim that sized the sweep's net
     * budget).
     * @param sw The sweep result (residual net-in / out + the makers' reserved fee share).
     * @return lpFee_ The LP fee retained in the in-side reserve (net of `sw.makerFeeReserved`).
     * @return protocolFee_ The protocol fee accrued to the in-side pot.
     */
    function _applyFeesAndResidual(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint128 amountIn,
        uint24 totalSwapFeePips,
        Sweep.SweepResult memory sw
    ) private returns (uint128 lpFee_, uint128 protocolFee_) {
        (TokenStorage storage tokenOut, TokenStorage storage tokenIn) =
            isToken0Out ? (s.token0, s.token1) : (s.token1, s.token0);

        uint128 residualOut = sw.residualOut.toUint128();
        // only the residual draws the reserve (wall fills settle from the makers' own escrowed input); keep >= 1
        // wei in it. CLAMPED (capacity fold): totalBorrowed > pricingReserve is legitimate — a raw sub would
        // panic-underflow into a pair-wide DoS; a fully-attributed reserve reverts TYPED (the two-bucket
        // attribution gate, {UniPoolPairAvailability._freeReserve})
        // ZERO-RESIDUAL ESCAPE: a fully wall-absorbed swap has no AMM leg — wall deliveries are gated
        // by escrow availability inside the sweep; blocking residualOut == 0 would DoS the stale-wall harvest,
        // the one flow that stays live at full spill
        require(
            residualOut == 0 || residualOut < Availability._freeReserve(tokenOut),
            IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity()
        );

        // fee split on the WHOLE amountIn (mirrors getAmountOut): protocol fee floored, NET floored (== the sweep
        // budget passed by {swap}, recomputed from the SAME `totalSwapFeePips` {swap} resolved), and the total LP
        // fee is the exact leftover `amountIn − protocolFee − net` (absorbs the split's floor dust, favouring
        // the pool).
        protocolFee_ = amountIn.mulDivUnchecked(s.protocolSwapFeePips, PIPS);
        uint256 net = uint256(amountIn) * (PIPS - totalSwapFeePips) / PIPS;
        // the RETAINED LP fee: the total leftover `amountIn − protocolFee − net` MINUS the makers' share the sweep
        // set aside. `makerFeeReserved < amountIn − protocolFee − net` by construction (each per-fill fee is
        // a share of the mid-rate LP fee `lpSwapFeePipsResolved·makerOutput/PIPS`, and
        // `Σ makerOutput <= net < amountIn`),
        // so the checked subtraction never underflows and the reserve grows by `residualNet + (lpFeeTotal −
        // makerFee)`
        lpFee_ = (uint256(amountIn) - protocolFee_ - net - sw.makerFeeReserved).toUint128();

        // cast safe: residualNetIn + lpFee <= amountIn − protocolFee <= amountIn, a uint128
        uint128 reserveInDelta = (sw.residualNetIn + lpFee_).toUint128();

        // heal-only wall-harvest fee gate: on a ZERO-RESIDUAL (pure wall) swap the retained lpFee is the only
        // curve move and {_tweakPriceGated} deliberately waives its priceable requirement (the unpriceable-terminal
        // harvest must stay live) — snapshot priceability BEFORE the commit so a fee that would tip a PRICEABLE
        // curve out of the solve domain reverts typed instead of freezing the pool
        bool preOk = sw.residualNetIn == 0 && residualOut == 0 && lpFee_ != 0 && Fees.committedPriceable();

        // the fee pot moves only by a nonzero fee. Both share mirrors are tagged: the in side moves on every factory
        // pair (the LP-fee floor keeps the retained LP fee nonzero) and the out side on every curve leg; checking the
        // out side exactly costs every swap more than the repeat it saves on a swap with no curve leg
        uint256 tags = State.SYNC_SHARES0 | State.SYNC_SHARES1;
        if (protocolFee_ != 0) {
            State._creditProtocolFee(tokenIn, protocolFee_);
            tags |= State.SYNC_FEE;
        }
        State._tagSync(tags);
        _commitInLeg(s, isToken0Out, tokenIn, tokenOut, sw, reserveInDelta, residualOut, preOk);
    }

    /// @notice Commits both curve legs with senior-first routing, then checkpoints and runs the spread guard (own
    /// frame — keeps {_applyFeesAndResidual} off stack-too-deep, legacy codegen).
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param tokenIn The swap's input token side.
    /// @param tokenOut The swap's output token side.
    /// @param sw The sweep result (residual split + fee reservations).
    /// @param reserveInDelta The in-side reserve credit before routing (`residualNetIn + lpFee`).
    /// @param residualOut The OUT-token the curve leg delivered.
    /// @param preOk Whether the pre-commit curve was priceable ({_tweakPriceGated}'s heal-only fee gate).
    function _commitInLeg(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        TokenStorage storage tokenIn,
        TokenStorage storage tokenOut,
        Sweep.SweepResult memory sw,
        uint128 reserveInDelta,
        uint128 residualOut,
        bool preOk
    ) private {
        tokenOut.pricingReserve = tokenOut.pricingReserve.rawSub(residualOut);
        // fee-to-dust: on a fee-bearing ZERO-RESIDUAL harvest over an ALREADY-unpriceable curve (`!preOk` — the
        // case the heal-only gate lets through; `reserveInDelta` is exactly the retained lpFee there) the credit
        // is withheld: nothing re-solves the curve to catch it. The fee lands OFF-CURVE: {_mirrorSwapShares}
        // below still credits it as shares + dust at the current index, so the LP earns every wei while the
        // ratio cannot move.
        if (sw.residualNetIn != 0 || residualOut != 0 || reserveInDelta == 0 || preOk) {
            tokenIn.pricingReserve = tokenIn.pricingReserve + reserveInDelta;
        }
        // standing fold-domain bound on the swap-grown reserve ({UniPoolPairUtils._collateralFoldWithinDomain})
        require(
            Utils._collateralFoldWithinDomain(s, s.priceScale), IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );
        // mirror BOTH deltas so the wedge holds; the wall legs are wedge-neutral (settled off-curve in the sweep)
        _mirrorSwapShares(tokenIn, tokenOut, reserveInDelta, residualOut);
        // re-solve the invariant on the new reserves, advance the oracle, and conditionally repeg `price_scale`.
        // DRAINED-DOMAIN SKIP inside: on the write-off terminal (out side at exactly 0) the zero-residual
        // wall harvest completes with the checkpoint untouched — see {UniPoolPairRepeg.tweakPrice}.
        _tweakPriceGated(s, isToken0Out, sw, residualOut, preOk);
    }

    /// @notice Runs the post-commit repeg and spread guard and requires a PRICEABLE state for any nonzero-residual
    /// leg. The residual is priced fee-net (getDy on `net`), but the commit grows the in-reserve by `net + lpFee` —
    /// the retained LP fee lands AFTER pricing, so a boundary getDy can commit reserves the fresh {_tryGetD} rejects,
    /// where {UniPoolPairRepeg.tweakPriceGuarded} skips both the checkpoint (stale D) and the guard (unpriceable spot),
    /// silently bypassing the spread guard. The zero-residual wall harvest is held to the HEAL-ONLY bar instead: it may
    /// proceed on an already-unpriceable curve (the unpriceable-terminal harvest, checkpoint intentionally stale) but
    /// its retained fee may not tip a priceable curve out of the domain.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (the spread guard's lagged anchor).
    /// @param sw The sweep result (its `residualNetIn`).
    /// @param residualOut The OUT-token the curve leg delivered.
    /// @param preOk Whether the pre-commit curve was priceable (only computed for the fee-bearing zero-residual leg).
    function _tweakPriceGated(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        Sweep.SweepResult memory sw,
        uint128 residualOut,
        bool preOk
    ) private {
        // MEV/spread guard (`swapPriceToleranceBps`) inside: bounds the committed, post-repeg spot vs the
        // lagged band anchor. It refuses only a priceable commit, which both requires below admit
        bool priceable = Repeg.tweakPriceGuarded(s, isToken0Out);
        if (sw.residualNetIn == 0 && residualOut == 0) {
            require(!preOk || priceable, IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable());
        } else {
            require(priceable, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        }
        // `priceable` is exactly "the curve groups moved": the skip returns before its first write, and the only
        // commit that survives it (a zero-residual harvest over an unpriceable curve) withheld its reserve credit
        if (priceable) State._tagSync(State.SYNC_RESERVE | State.SYNC_ORACLE);
        // same-direction walk: the next leg this way prices on from where this anchored leg stopped
        if (sw.walkEnd != 0) _advanceAnchorToWalkEnd(s, isToken0Out, sw.walkEnd);
    }

    /// @notice Moves the consumed band anchor out to where the swap's anchored curve leg stopped.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (the leg consumed `priceSell`, else `priceBuy`).
    /// @param walkEnd The spot where the leg stopped (WAD, {UniPoolPairPriceEma._walkEndSpot}).
    function _advanceAnchorToWalkEnd(IUniPoolPairCore.Storage storage s, bool isToken0Out, uint256 walkEnd) private {
        uint256 anchor = isToken0Out ? s.priceSell : s.priceBuy;
        // the committed spot, read only on a walk: the post-swap solve sits in the transaction's spot cache, and a
        // walking leg has a nonzero residual, which {_tweakPriceGated} admits only on a priceable commit
        (uint256 spot,) = PriceEma.spotWadAndD(s, false);
        uint256 walked = PriceEma._walkedAnchor(anchor, walkEnd, spot, isToken0Out);
        if (walked == anchor) return;
        if (isToken0Out) s.priceSell = walked;
        else s.priceBuy = walked;
        State._tagSync(State.SYNC_ACCRUAL);
    }

    /// @notice Mirrors swap reserve deltas into shares so the wedge
    /// (shares·L/RAY + dust >= pricingReserve) holds.
    /// @param tokenIn The swap's input token side (its pricing reserve grew by `deltaIn`).
    /// @param tokenOut The swap's output token side (its pricing reserve shrank by `deltaOut`).
    /// @param deltaIn The net underlying that entered `tokenIn`'s pricing reserve (post-fee; the LP fee, not the
    /// protocol fee skimmed to `protocolFeesAccumulated`).
    /// @param deltaOut The underlying that left `tokenOut`'s pricing reserve (the swap output).
    function _mirrorSwapShares(
        TokenStorage storage tokenIn,
        TokenStorage storage tokenOut,
        uint128 deltaIn,
        uint128 deltaOut
    ) internal {
        // in-side: the reserve's value rises by exactly the input, re-split into shares (DOWN) and a banked
        // remainder, so the just-paid input is fully owned and never credited past it
        State._creditReserveInflow(tokenIn, deltaIn, 0);
        // out-side: the value drops by exactly the output, the burn ceiled net of the banked remainder — a floored
        // burn would keep claim value the departed output no longer backs, and at L > RAY repeated small outputs
        // would compound that phantom into a burn-blocking wedge
        State._debitReserveOutflow(tokenOut, deltaOut);
    }

    /// @notice Chained {UniPoolPairFees.getAmountOut} along `path`; `[0]` is the input amount, the last element the
    /// final output.
    /// @param factory The address of the pair factory.
    /// @param amountIn The amount of input tokens for the first swap.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
    /// @return amountsOut_ The amount of each token on the route: `[0]` the input, then the output of each hop.
    function _getAmountsOut(address factory, uint128 amountIn, address[] memory path)
        internal
        view
        returns (uint128[] memory amountsOut_)
    {
        require(path.isWellFormed(), IUniPoolPairCore.UniPoolPairInvalidPath());

        uint256 hops = path.length / 2;
        amountsOut_ = new uint128[](hops + 1);
        amountsOut_[0] = amountIn;

        for (uint256 i = 0; i < hops; ++i) {
            SwapInfo memory swapInfo = _getHopSwapInfo(factory, path, 2 * i);

            amountsOut_[i + 1] = Fees.getAmountOut(swapInfo.curve, swapInfo.isToken0Out, amountsOut_[i], swapInfo.fees);
        }
    }

    /// @notice Chained {UniPoolPairFees.getAmountIn} along `path`; the last element is the desired output, `[0]` the
    /// required input.
    /// @param factory The address of the pair factory.
    /// @param amountOut The desired amount of output tokens from the final swap.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
    /// @return amountsIn_ The amount of each token on the route: the last the output, `[0]` the required input.
    function _getAmountsIn(address factory, uint128 amountOut, address[] memory path)
        internal
        view
        returns (uint128[] memory amountsIn_)
    {
        require(path.isWellFormed(), IUniPoolPairCore.UniPoolPairInvalidPath());

        uint256 hops = path.length / 2;
        amountsIn_ = new uint128[](hops + 1);
        amountsIn_[hops] = amountOut;

        for (uint256 i = hops; i > 0; --i) {
            SwapInfo memory swapInfo = _getHopSwapInfo(factory, path, 2 * (i - 1));

            amountsIn_[i - 1] = Fees.getAmountIn(swapInfo.curve, swapInfo.isToken0Out, amountsIn_[i], swapInfo.fees);
        }
    }

    /// @notice Loads the fees + Curve V2 pricing state of a factory pair via the pair's view surface.
    /// @param factory The factory address.
    /// @param pair The pair to swap on.
    /// @param tokenIn The input token for the swap, one of the pair's two tokens.
    /// @return swapInfo_ Struct containing swap information.
    function getSwapInfo(address factory, address pair, address tokenIn)
        public
        view
        returns (SwapInfo memory swapInfo_)
    {
        (swapInfo_.isToken0Out,) = _swapDirection(factory, pair, tokenIn);
        _loadSwapInfo(swapInfo_, IUniPoolPair(pair));
    }

    /// @notice The direction of a swap of `tokenIn` on `pair`, a factory pair that must hold `tokenIn`.
    /// @param factory The factory address.
    /// @param pair The pair to swap on.
    /// @param tokenIn The input token for the swap.
    /// @return isToken0Out_ Whether token0 is the swap output.
    /// @return tokenOut_ The output token: the pair's other token.
    function _swapDirection(address factory, address pair, address tokenIn)
        internal
        view
        returns (bool isToken0Out_, address tokenOut_)
    {
        require(IUniPoolFactory(factory).isPair(pair), IUniPoolPairCore.UniPoolPairPairNotFound());
        // read from the pair: the creator orders a pair's tokens, so address order says nothing about token0
        (IERC20 token0, IERC20 token1) = IUniPoolPair(pair).getTokens();
        isToken0Out_ = address(token1) == tokenIn;
        require(isToken0Out_ || address(token0) == tokenIn, IUniPoolPairCore.UniPoolPairInvalidPath());
        tokenOut_ = address(isToken0Out_ ? token0 : token1);
    }

    /// @notice {getSwapInfo} for one hop of `path`; reverts unless the hop's output token is its pair's other token.
    /// @param factory The factory address.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`.
    /// @param hop The index of the hop's input token in `path`.
    /// @return swapInfo_ Struct containing swap information.
    function _getHopSwapInfo(address factory, address[] memory path, uint256 hop)
        private
        view
        returns (SwapInfo memory swapInfo_)
    {
        (address tokenIn, address pair, address tokenOut) = path.hopAt(hop);
        address pairTokenOut;
        (swapInfo_.isToken0Out, pairTokenOut) = _swapDirection(factory, pair, tokenIn);
        require(pairTokenOut == tokenOut, IUniPoolPairCore.UniPoolPairInvalidPath());
        _loadSwapInfo(swapInfo_, IUniPoolPair(pair));
    }

    /// @notice Fills `swapInfo` with the pair's fees + Curve V2 pricing state; its direction is the caller's.
    /// @param swapInfo The swap information to fill.
    /// @param pair The UniPool pair contract.
    function _loadSwapInfo(SwapInfo memory swapInfo, IUniPoolPair pair) private view {
        swapInfo.pair = pair;

        (uint128 reserve0, uint128 reserve1, FeeParams memory fees) = pair.getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 precision0, uint256 precision1) =
            pair.getCurveParams();

        swapInfo.fees = fees;
        swapInfo.curve = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
        swapInfo.curve.d = _previewCoherentD(pair, swapInfo.curve);
    }

    /// @notice `D` for the previewed reserves: {getCurveParams}'s cached invariant is solved for the STORAGE
    /// reserves, while {getReservesAndFees} previews the pending-liquidation commit — pricing the preview against
    /// the stale `D` is off-curve, so re-solve exactly as the commit's {UniPoolPairRepeg.refreshCheckpoint} will.
    /// @param pair The UniPool pair contract.
    /// @param curve The Curve V2 pricing state (previewed reserves, cached `d`).
    /// @return d_ The invariant solved for `curve`'s reserves (the cached `d` when they match storage or the
    /// re-solve is out of the priceable domain — the commit keeps its stale checkpoint there too).
    function _previewCoherentD(IUniPoolPair pair, CryptoSwapMath.CurveState memory curve)
        private
        view
        returns (uint256 d_)
    {
        d_ = curve.d;
        (uint256 stored0, uint256 stored1) = pair.getReserves();
        if (curve.reserve0 == stored0 && curve.reserve1 == stored1) return d_;
        uint256 value0 = uint256(curve.reserve0) * curve.precision0;
        uint256 value1 = (uint256(curve.reserve1) * curve.precision1).fullMulDiv(curve.priceScale, WAD);
        // absolute-scale pre-check ({UniPoolPairRepeg.refreshCheckpoint}'s pattern): out of it `_tryGetD`
        // REVERTS instead of failing as a value
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return d_;
        (uint256 dSolved, bool ok) = CryptoSwapMath._tryGetD(curve.ann, curve.gamma, value0, value1);
        if (ok && dSolved >= MIN_D && dSolved <= MAX_D) d_ = dSolved;
    }

    /// @notice {getSwapInfo} from raw storage reserves (no external call, no virtual-liquidation preview effects).
    /// @param isToken0Out Whether the output token is token0.
    /// @return swapInfo_ Swap information from storage reserves; `pair` is left unset (the caller is the pair).
    function _getSwapInfoFromStorage(bool isToken0Out) internal view returns (SwapInfo memory swapInfo_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        swapInfo_.fees = Fees._feeParams(s);
        swapInfo_.isToken0Out = isToken0Out;
        swapInfo_.curve = Fees._curveState(s);
    }

    /// @notice Re-solves the Curve V2 invariant `D` for the current stored reserves (after a proportional mint).
    /// @param s The pair's main storage.
    /// @return d_ The new invariant `D`.
    function _recomputeD(IUniPoolPairCore.Storage storage s) internal view returns (uint256 d_) {
        uint256 value0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 value1 = (uint256(s.token1.pricingReserve) * s.precision1).fullMulDiv(s.priceScale, WAD);
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        d_ = CryptoSwapMath._getD(ann, gamma, value0, value1);
    }
}
