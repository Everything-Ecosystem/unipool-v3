// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MAX_D, MAX_X, MIN_D, MIN_X } from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { BPS, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairFees as Fees } from "./UniPoolPairFees.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "./UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title The Curve V2 repeg engine for `UniPoolPair` — port of Curve's `tweak_price`.
/// @notice After a price-moving action: advances the price-oracle EMA, records the spot, accrues LP profit, and
/// conditionally re-centers `price_scale` toward the oracle — a repeg commits only when accumulated profit covers
/// it, except through the factory's {forceRepeg}.
/// @dev Runs on swaps, fills and {donate}: proportional mint/burn don't move the price; their LP-profit growth is
/// captured lazily by the next swap. This is the AMM's own oracle, distinct from the lending price band.
library UniPoolPairRepeg {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;

    /// @notice The outputs of the preamble {tweakPrice} and {forceRepeg} share.
    /// @param priceable False when the reserves left the curve's domain; every other field is then undefined.
    /// @param ann Pre-scaled amplification `A·4·A_MULTIPLIER` (ramp-aware).
    /// @param gamma Gamma (WAD, ramp-aware).
    /// @param x0 The value-unit balance of coin0.
    /// @param x1 The value-unit balance of coin1 at `priceScale`.
    /// @param priceScale The committed price scale (WAD).
    /// @param priceOracle The internal oracle advanced to `block.timestamp` (WAD), the target the step moves toward.
    /// @param supply The LP total supply the virtual prices are valued at.
    /// @param dGiven The invariant solved at the committed reserves.
    /// @param liveSpotWad The value-unit spot `get_p` solved at the committed reserves (WAD, before the price scale).
    /// @param virtualPrice The accrued LP virtual price (WAD).
    /// @param xcpProfit The accrued cumulative LP profit (WAD).
    struct RepegPreamble {
        bool priceable;
        uint256 ann;
        uint256 gamma;
        uint256 x0;
        uint256 x1;
        uint256 priceScale;
        uint256 priceOracle;
        uint256 supply;
        uint256 dGiven;
        uint256 liveSpotWad;
        uint256 virtualPrice;
        uint256 xcpProfit;
    }

    /// @notice The profit checkpoint a door's preamble leaves before its repeg: the stored one, or the one a
    /// liquidation commit re-bases ({refreshCheckpoint}).
    /// @param virtualPrice The LP virtual price the next accrual is measured against (WAD).
    /// @param xcpProfit The cumulative LP profit the next accrual scales (WAD).
    /// @param rampDebtOpen Whether the ramp re-baseline debt is still open.
    struct ProfitBaseline {
        uint256 virtualPrice;
        uint256 xcpProfit;
        bool rampDebtOpen;
    }

    /// @notice A solved repeg step.
    /// @param pNew The candidate price scale (WAD).
    /// @param x1 The value-unit balance of coin1 at `pNew`.
    /// @param newD The invariant re-solved at `pNew`.
    /// @param newVirtualPrice The LP virtual price at `pNew` (WAD).
    /// @param ok False when no step exists (centered, below the floor, or rejected by the solver).
    struct RepegCandidate {
        uint256 pNew;
        uint256 x1;
        uint256 newD;
        uint256 newVirtualPrice;
        bool ok;
    }

    /// @notice Where a trial donation lies against the one window of amounts {donate} commits.
    /// @param TooLittle Below the window: a profit gate refuses it, or the spot stops short of the spread guard.
    /// @param Commits {donate} commits it.
    /// @param TooMuch Above the window: it leaves the fold or solve domain at either scale, or the spot overshoots.
    enum DonationTrial {
        TooLittle,
        Commits,
        TooMuch
    }

    /// @notice Advances the oracle and spot, accrues LP profit, and conditionally repegs `price_scale` (post-swap).
    /// @param s The pair's main storage.
    /// @return priceable_ False when the post-op reserves are outside the curve's priceable domain (the drained-domain
    /// skip fired, checkpoint untouched); a nonzero-residual caller must reject that state rather than commit it.
    function tweakPrice(IUniPoolPairCore.Storage storage s) public returns (bool priceable_) {
        (priceable_,,) = _tweakPrice(s);
    }

    /// @notice {tweakPrice}, then {UniPoolPairFees.validateSpreads}' guard on the spot it committed (swap, fill).
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (⇒ the marginal spot fell).
    /// @return priceable_ As {tweakPrice}; the guard skips when false.
    function tweakPriceGuarded(IUniPoolPairCore.Storage storage s, bool isToken0Out) public returns (bool priceable_) {
        uint256 liveSpotWad;
        uint256 priceScale;
        (priceable_, liveSpotWad, priceScale) = _tweakPrice(s);
        _validateSpreads(s, isToken0Out, liveSpotWad, priceScale);
    }

    /// @notice Commits {tweakPrice}'s step past its profit gate and block limit, at LPs' expense; frozen when parked.
    /// @return committed_ Whether a candidate existed and committed.
    function forceRepeg() public returns (bool committed_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        RepegPreamble memory p = _runPreamble(s);
        if (!p.priceable) return false;
        State._tagSync(State.SYNC_RESERVE | State.SYNC_ORACLE);
        RepegCandidate memory c;
        // freeze on a parked walk exactly as {tweakPrice}: the preamble already booked `xcpProfit` and settled the
        // ramp debt, so the pre-repeg checkpoint must book with them
        if (!Utils._parked(true) && !Utils._parked(false)) c = _solveRepegCandidate(s, p);
        if (!c.ok) {
            Ramp._checkpointD(s, p.dGiven, p.ann, p.gamma);
            s.virtualPrice = p.virtualPrice;
            return false;
        }
        // floored at 0: a candidate can also raise the virtual price (an idle pool whose oracle drifted while
        // xcpProfit already covers the move) — that path costs LPs nothing
        uint256 valueLost =
            p.virtualPrice > c.newVirtualPrice ? (p.virtualPrice - c.newVirtualPrice) * p.supply / WAD : 0;
        uint256 priceScaleOld = s.priceScale;
        _commitRepeg(s, p, c);
        emit IUniPoolPairCore.RepegForced(
            priceScaleOld, c.pNew, s.priceOracle, c.newD, c.newVirtualPrice, p.xcpProfit, valueLost
        );
        committed_ = true;
    }

    /// @notice Pulls the donation into the reserve, then runs {tweakPrice}; reverts unless `priceScale` moved.
    /// @param amount0 The token0 amount pulled from the caller.
    /// @param amount1 The token1 amount pulled from the caller.
    /// @return committed_ Always true: a donation that does not move `priceScale` reverts instead.
    function donate(uint128 amount0, uint128 amount1) public returns (bool committed_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        require(amount0 != 0 || amount1 != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        require(!Utils._parked(true) && !Utils._parked(false), IUniPoolPairCore.UniPoolPairLiquidationParked());
        uint256 priceScaleBefore = s.priceScale;
        if (amount0 != 0) _pullDonation(s.token0, amount0);
        if (amount1 != 0) _pullDonation(s.token1, amount1);
        require(
            Utils._collateralFoldWithinDomain(s, s.priceScale), IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );
        bool priceable = tweakPrice(s);
        committed_ = priceable && s.priceScale != priceScaleBefore;
        require(committed_, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient());
        // {UniPoolPairSwap.swap}'s spread guard on the committed, post-repeg spot: a token0 donation raises it as a
        // token0-in swap does, a token1 donation lowers it, and the band's live-spot backstop prices off it
        if (amount0 != 0) Fees.validateSpreads(s, false);
        if (amount1 != 0) Fees.validateSpreads(s, true);
        State._tagSync(
            State.SYNC_RESERVE | State.SYNC_ORACLE | (amount0 != 0 ? State.SYNC_SHARES0 : 0)
                | (amount1 != 0 ? State.SYNC_SHARES1 : 0)
        );
        emit IUniPoolPairCore.RepegDonated(msg.sender, amount0, amount1, priceScaleBefore, s.priceScale);
    }

    /// @notice Gate-free `D`/profit-checkpoint re-baseline for the one discrete reserve move: the liquidation
    /// commit.
    /// @param s The pair's main storage.
    /// @param supply The LP total supply to value the virtual price at (the commit leaves it unchanged).
    /// @return ok_ False when the reserves are outside the curve's priceable domain (checkpoint values kept, flagged
    /// unsolved).
    function refreshCheckpoint(IUniPoolPairCore.Storage storage s, uint256 supply) public returns (bool ok_) {
        // no non-decrease gate: a liquidation commit may legitimately DECREASE the virtual price without a
        // matching proportional supply move (an un-re-baselined virtualPrice would revert the next swap
        // {IUniPoolPairCore.UniPoolPairVirtualPriceDecreased}). NEVER touches priceScale — recentering the peg stays
        // the next real trade's profit-gated job
        uint256 dGiven;
        {
            // scoped: frees the solve's stack slots before the checkpoint emit below (no via_ir)
            (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
            uint256 value0 = uint256(s.token0.pricingReserve) * s.precision0;
            uint256 value1 = (uint256(s.token1.pricingReserve) * s.precision1).fullMulDiv(s.priceScale, WAD);
            PriceEma.Priceability status;
            uint256 liveSpotWad;
            // the committed state's solve is written to the transaction's spot cache: the next settle pass and the
            // entry's own committed-spot reads price this same state and are served from it
            (status, dGiven, liveSpotWad) = PriceEma._solveValuesCached(ann, gamma, value0, value1);
            if (status != PriceEma.Priceability.Priced || dGiven < MIN_D || dGiven > MAX_D) {
                // unpriceable domain ⇒ the checkpoint keeps its values, flagged as no longer the reserves' solve,
                // which the liquidation caller treats as its drained-terminal skip — the absolute-scale band
                // included, where `_tryGetD` would REVERT inside a committed liquidation (its `ann`/`gamma`
                // `CryptoSwapInvalidInput` and `CryptoSwapConvergence` stay untrapped). The explicit `D` band is
                // belt-and-braces: `_tryGetD` already returns `(d_, false)` for a `D` outside `_getP`'s domain, so
                // `Priced` alone covers the spot re-anchor below
                Ramp._markCheckpointUnsolved(s);
                return false;
            }
            Ramp._checkpointD(s, dGiven, ann, gamma);
            // integrate-before-write: `lastPrices` is the EMA's zero-order hold — absorb the elapsed
            // window at the OLD held price (stamping `priceTimestamp`) BEFORE rewriting the hold, mirroring
            // {tweakPrice}'s ordering; otherwise the next swap attributes the whole window to the new spot
            _updateOracle(s, s.priceScale);
            // spot re-anchor: a liquidation seizure shifts the true spot, and `lastPrices` would
            // otherwise hold the dead pre-liquidation price; computed exactly as {tweakPrice} does, same unit
            s.lastPrices = liveSpotWad.fullMulDiv(s.priceScale, WAD);
        }
        uint256 oldVirtualPrice = s.virtualPrice;
        // virtualPrice == 0 only before the first mint, where the caller cannot run — kept defensive
        if (oldVirtualPrice == 0) {
            return true;
        }
        // `supply` is the live LP supply (the sole caller, the liquidation commit, leaves it unchanged);
        // +1 mirrors {_accrueProfit}'s off-by-one underestimate guard (negligible at 1e18 scale)
        uint256 newVirtualPrice = WAD * CryptoSwapMath._getXcp(dGiven, s.priceScale) / supply + 1;
        // {_accrueProfit}'s exact xcpProfit transition, applied to the move
        s.xcpProfit = s.xcpProfit.fullMulDiv(newVirtualPrice, oldVirtualPrice);
        s.virtualPrice = newVirtualPrice;
        // this IS a virtual-price checkpoint at the current (ann, gamma), so it settles the ramp re-baseline debt
        // the same way {tweakPrice} does — otherwise the next swap would carry a free pass it no longer needs
        Ramp._dischargeRampDebt(s);
        emit IUniPoolPairCore.CurveCheckpointRefreshed(dGiven, newVirtualPrice, s.xcpProfit, s.lastPrices);
        ok_ = true;
    }

    /// @notice Replays {donate}'s and {forceRepeg}'s pipeline at `block.timestamp`, read-only.
    /// @return repegAvailable_ Whether a candidate step exists and no side is parked ({forceRepeg} would commit it).
    /// @return priceScaleCandidate_ The scale a repeg would commit to right now (0 if unavailable).
    /// @return virtualPriceCandidate_ The virtual price at the candidate scale (0 if unavailable).
    /// @return profitGatePassed_ Whether the block's step is open and the candidate clears the profit gate undonated.
    /// @return valueLostIfForced_ The LP value {forceRepeg} would burn right now (0 if unavailable or profitable).
    /// @return donationRequired0_ The minimal token0-only donation {donate} commits; `type(uint128).max` if none found.
    /// @return donationRequired1_ The minimal token1-only donation {donate} commits; `type(uint128).max` if none found.
    function previewRepeg()
        public
        view
        returns (
            bool repegAvailable_,
            uint256 priceScaleCandidate_,
            uint256 virtualPriceCandidate_,
            bool profitGatePassed_,
            uint256 valueLostIfForced_,
            uint256 donationRequired0_,
            uint256 donationRequired1_
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // both doors settle the pending liquidations before their repeg: price the ledger that preamble leaves
        LiquidationResult memory settled = LiquidatePreview.previewPreamble();
        uint256 reserve0 = settled.reserve0;
        uint256 reserve1 = settled.reserve1;
        ProfitBaseline memory base = _previewBaseline(s, settled);

        (RepegCandidate memory c, RepegPreamble memory p, bool outerGatePassed) =
            _previewCandidateAt(s, reserve0, reserve1, base);
        // no step, a parked side, or a step that leaves the curve's domain at these reserves: {forceRepeg} commits
        // nothing, and the sentinel, not 0, answers "no donation found" (0 would misread as "already funded"); a
        // lighter-token donation can still bring that last step back into the domain and commit it; no search runs
        if (!c.ok || settled.parked0 || settled.parked1 || Utils._parked(true) || Utils._parked(false)) {
            return (false, 0, 0, false, 0, type(uint128).max, type(uint128).max);
        }

        repegAvailable_ = true;
        priceScaleCandidate_ = c.pNew;
        virtualPriceCandidate_ = c.newVirtualPrice;
        // {forceRepeg}'s exact formula, on the same replayed preamble
        valueLostIfForced_ =
            p.virtualPrice > c.newVirtualPrice ? (p.virtualPrice - c.newVirtualPrice) * p.supply / WAD : 0;
        // the block already stepped ({tweakPrice}'s gate): {donate} refuses every amount, {forceRepeg} still commits
        if (s.lastStepTimestamp >= block.timestamp) {
            return (
                repegAvailable_,
                priceScaleCandidate_,
                virtualPriceCandidate_,
                false,
                valueLostIfForced_,
                type(uint128).max,
                type(uint128).max
            );
        }
        profitGatePassed_ =
            outerGatePassed && c.newVirtualPrice > WAD && _profitGatePassed(c.newVirtualPrice, p.xcpProfit);
        bool admitted0;
        bool admitted1;
        if (profitGatePassed_) (admitted0, admitted1) = _undonatedSpreadGuard(s, p, c);
        donationRequired0_ = admitted0 ? 0 : _bisectDonation(s, reserve0, reserve1, true, base);
        donationRequired1_ = admitted1 ? 0 : _bisectDonation(s, reserve0, reserve1, false, base);
    }

    /// @notice Lowers the profit checkpoint onto the virtual price a mint or burn leaves, when that one is below it.
    /// @param s The pair's main storage.
    /// @param d The invariant `D` the mint or burn checkpointed.
    /// @param supply The LP total supply the mint or burn leaves.
    function _capVirtualPrice(IUniPoolPairCore.Storage storage s, uint256 d, uint256 supply) internal {
        uint256 oldVirtualPrice = s.virtualPrice;
        // invariant: {_accrueProfitFrom}'s formula, so the next accrual at this `D` and supply recomputes this value
        uint256 virtualPrice = WAD * CryptoSwapMath._getXcp(d, s.priceScale) / supply + 1;
        if (virtualPrice >= oldVirtualPrice) return;
        // round up: re-basing the profit with the virtual price never loosens the repeg profit gate
        s.xcpProfit = s.xcpProfit.fullMulDivUp(virtualPrice, oldVirtualPrice);
        s.virtualPrice = virtualPrice;
        State._tagSync(State.SYNC_ORACLE);
    }

    /// @param side The donated side's storage.
    /// @param amount The amount pulled from `msg.sender`.
    function _pullDonation(TokenStorage storage side, uint256 amount) private {
        IERC20 token = side.tokenAddress;
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        require(Utils._receivedExactly(token, before, amount), IUniPoolPairCore.UniPoolPairInsufficientPayment());
        side.pricingReserve = side.pricingReserve + amount.toUint128();
        State._creditReserveInflow(side, amount, 0);
    }

    /// @param s The pair's main storage.
    /// @return priceable_ As {tweakPrice}.
    /// @return liveSpotWad_ The committed state's value-unit spot `get_p` (WAD, before the price scale); 0 if unpriced.
    /// @return priceScale_ The committed price scale (WAD); 0 if unpriced.
    function _tweakPrice(IUniPoolPairCore.Storage storage s)
        private
        returns (bool priceable_, uint256 liveSpotWad_, uint256 priceScale_)
    {
        RepegPreamble memory p = _runPreamble(s);
        if (!p.priceable) return (false, 0, 0);
        priceable_ = true;
        // repeg gate (Curve tweak_price): (virtual_price − allowed_extra_profit)² > xcp_profit — half the growth
        // stays reserved for LPs; otherwise persist the pre-repeg invariant and virtual price. Saturating: a
        // {refreshCheckpoint} loss re-baseline may leave the virtual price BELOW the buffer (Curve's monotone
        // virtual price never can) — zero margin means no repeg attempt, never an underflow revert
        uint256 margin = p.virtualPrice.zeroFloorSub(s.allowedExtraProfit);
        // one step per block, keyed on the last committed step, not on the oracle clock: the oracle holds for the rest
        // of the block, so a second step would chase the same target and price a split trade's later pieces on a scale
        // one swap never sees, while a call that commits no step (a refused gate, a liquidation's refresh) spends none;
        // freeze repeg on a parked walk ({UniPoolPairUtils._parked}): `pricingReserve` still carries the pending
        // write-down, so `virtualPrice` overstates the profit the gate would spend
        if (
            s.lastStepTimestamp < block.timestamp && !Utils._parked(true) && !Utils._parked(false)
                && _profitGatePassed(margin, p.xcpProfit)
        ) {
            bool committed;
            (committed, liveSpotWad_, priceScale_) = _tryRepeg(s, p);
            if (committed) return (true, liveSpotWad_, priceScale_);
        }
        Ramp._checkpointD(s, p.dGiven, p.ann, p.gamma);
        s.virtualPrice = p.virtualPrice;
        (liveSpotWad_, priceScale_) = (p.liveSpotWad, p.priceScale);
    }

    /// @param s The pair's main storage.
    /// @return p_ The preamble outputs; `p_.priceable` false skips the whole pipeline.
    function _runPreamble(IUniPoolPairCore.Storage storage s) private returns (RepegPreamble memory p_) {
        p_.priceScale = s.priceScale;
        (p_.ann, p_.gamma) = Ramp._currentAGamma(s);
        // value-unit balances (Curve `xp`) for the post-swap reserves
        p_.x0 = uint256(s.token0.pricingReserve) * s.precision0;
        p_.x1 = (uint256(s.token1.pricingReserve) * s.precision1).fullMulDiv(p_.priceScale, WAD);
        PriceEma.Priceability status;
        // the post-swap solve is written to the transaction's spot cache: a later call's committed-spot read in this
        // transaction prices this same state and is served from it. A committed repeg below moves the scale, so the
        // key, and records its own solve of the committed balances in its place ({_commitRepeg})
        (status, p_.dGiven, p_.liveSpotWad) = PriceEma._solveValuesCached(p_.ann, p_.gamma, p_.x0, p_.x1);
        if (status != PriceEma.Priceability.Priced) {
            // drained-domain skip (terminal revival): outside the priceable domain there is no invariant
            // to re-solve and no price signal — keep the whole cached checkpoint so the residualOut == 0
            // stale-wall harvest ({UniPoolPairSwap._applyFeesAndResidual}) completes instead of reverting after
            // the fill settled. A nonzero-residual caller must NOT commit this state: the retained LP fee is
            // added to the in-reserve AFTER the fee-net getDy pricing, so a boundary trade can commit reserves
            // out of domain here; the caller reads this `false` and reverts rather than strand a stale
            // checkpoint. Covers the absolute-scale band too, where `_tryGetD` would REVERT, not fail as a value
            return p_;
        }

        p_.priceOracle = _updateOracle(s, p_.priceScale);

        // spot price, coin0 per coin1 (WAD), at the scale this trade priced under. A repeg committing below does
        // NOT re-anchor it (twocrypto-ng parity): the EMA must ingest the traded price, not a spot the repeg
        // itself moved. {refreshCheckpoint} re-anchors because a liquidation moves reserves; a repeg moves none
        s.lastPrices = p_.liveSpotWad.fullMulDiv(p_.priceScale, WAD);

        p_.supply = Utils._lpSupply(s);
        // the ramp re-baseline debt (Curve V2's three-state `future_A_gamma_time`, collapsed: the latch and the
        // consume both live here). Nonzero == a ramp start that no pass at or after its end (moved to the stop, if one
        // ran) has settled yet, even one that moved no parameter, so the non-decrease gate stays open for this pass
        uint256 rampDebt = s.futureAGammaTime;
        (p_.virtualPrice, p_.xcpProfit) = _accrueProfit(s, p_.dGiven, p_.supply, rampDebt != 0);
        s.xcpProfit = p_.xcpProfit;
        // BOTH exits below re-baseline `s.virtualPrice` at the resting (ann, gamma), so the debt is settled here
        // and the gate re-arms from the next call on
        Ramp._dischargeRampDebt(s);
        p_.priceable = true;
    }

    /// @notice EMA-advances the internal price oracle toward `lastPrices` over the elapsed time (once per block).
    /// @param s The pair's main storage.
    /// @param priceScale The committed price scale (WAD) — caps the spot the EMA ingests at twice it.
    /// @return oracle_ The oracle after the advance (WAD).
    function _updateOracle(IUniPoolPairCore.Storage storage s, uint256 priceScale) private returns (uint256 oracle_) {
        uint256 lastTs = s.priceTimestamp;
        if (lastTs >= block.timestamp) return s.priceOracle;
        oracle_ = _emaOracle(s, priceScale, lastTs);
        s.priceOracle = oracle_;
        s.priceTimestamp = block.timestamp.toUint40();
    }

    /// @notice The internal oracle as {_updateOracle} would leave it at `block.timestamp`.
    /// @param s The pair's main storage.
    /// @param priceScale The committed price scale (WAD) — caps the spot the EMA ingests at twice it.
    /// @return oracle_ The advanced oracle (WAD); the stored one when this block already advanced it.
    function _oracleNow(IUniPoolPairCore.Storage storage s, uint256 priceScale) private view returns (uint256 oracle_) {
        uint256 lastTs = s.priceTimestamp;
        oracle_ = lastTs >= block.timestamp ? s.priceOracle : _emaOracle(s, priceScale, lastTs);
    }

    /// @param s The pair's main storage.
    /// @param priceScale The committed price scale (WAD) — caps the spot the EMA ingests at twice it.
    /// @param lastTs The oracle's last update timestamp, strictly before `block.timestamp`.
    /// @return oracle_ The oracle EMA-advanced from `lastTs` to `block.timestamp` (WAD).
    function _emaOracle(IUniPoolPairCore.Storage storage s, uint256 priceScale, uint256 lastTs)
        private
        view
        returns (uint256 oracle_)
    {
        // alpha = e^(-dt / maTime); the spot fed in is capped at 2x the scale (anti-manipulation)
        // SAFETY: dt is chain-clock bounded and maTime non-zero (enforced at initialize), so dt * WAD / maTime
        // stays ~40 orders of magnitude below int256.max — the cast can never truncate (Curve tweak_price port,
        // no SafeCastLib)
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 alpha = uint256(FixedPointMathLib.expWad(-int256((block.timestamp - lastTs) * WAD / s.maTime)));
        // capped from above only: {UniPoolPairConstants.MIN_PRICE_SCALE} keeps every accepted spot >= 1 wei
        uint256 cap = 2 * priceScale;
        uint256 lastP = s.lastPrices > cap ? cap : s.lastPrices;
        oracle_ = (lastP * (WAD - alpha) + s.priceOracle * alpha) / WAD;
    }

    /// @notice Recomputes the LP virtual price + cumulative profit; reverts on a decrease with no ramp debt open.
    /// @param s The pair's main storage.
    /// @param dGiven The invariant `D` re-solved for the current reserves (WAD value unit).
    /// @param supply The LP total supply the virtual price is valued at.
    /// @param rampDebtOpen Whether a ramp left the ramp re-baseline debt open.
    /// @return virtualPrice_ The recomputed LP virtual price (WAD).
    /// @return xcpProfit_ The updated cumulative LP profit (WAD).
    function _accrueProfit(IUniPoolPairCore.Storage storage s, uint256 dGiven, uint256 supply, bool rampDebtOpen)
        private
        view
        returns (uint256 virtualPrice_, uint256 xcpProfit_)
    {
        (virtualPrice_, xcpProfit_) = _accrueProfitFrom(
            ProfitBaseline({ virtualPrice: s.virtualPrice, xcpProfit: s.xcpProfit, rampDebtOpen: rampDebtOpen }),
            s.priceScale,
            dGiven,
            supply
        );
    }

    /// @notice {_accrueProfit} against a given profit checkpoint.
    /// @param base The checkpoint the accrual is measured against.
    /// @param priceScale The price scale the virtual price is valued at (WAD).
    /// @param dGiven The invariant `D` re-solved for the reserves (WAD value unit).
    /// @param supply The LP total supply the virtual price is valued at.
    /// @return virtualPrice_ The recomputed LP virtual price (WAD).
    /// @return xcpProfit_ The updated cumulative LP profit (WAD).
    function _accrueProfitFrom(ProfitBaseline memory base, uint256 priceScale, uint256 dGiven, uint256 supply)
        private
        pure
        returns (uint256 virtualPrice_, uint256 xcpProfit_)
    {
        uint256 oldVirtualPrice = base.virtualPrice;
        if (oldVirtualPrice == 0) return (WAD, WAD);
        bool rampDebtOpen = base.rampDebtOpen;
        // +1 guards against an off-by-one underestimate (negligible at 1e18 scale)
        virtualPrice_ = WAD * CryptoSwapMath._getXcp(dGiven, priceScale) / supply + 1;
        xcpProfit_ = base.xcpProfit.fullMulDiv(virtualPrice_, oldVirtualPrice);
        // non-decrease gate (>= tolerates a rounding-equal dust swap) EXCEPT while a ramp re-baseline is owed: a
        // curve-shape move drops the invariant's implied value without a real LP loss. The debt covers the whole
        // ramp AND the first pass after it completes, which is the pass that books the resting (ann, gamma) —
        // gating on the clock alone (Curve -ng) leaves the checkpoint stranded under the pre-ramp shape forever
        require(virtualPrice_ >= oldVirtualPrice || rampDebtOpen, IUniPoolPairCore.UniPoolPairVirtualPriceDecreased());
    }

    /// @notice The Curve profit gate `value² > xcpProfit·WAD`, evaluated on the exact 512-bit products.
    /// @param value The virtual-price-derived term being squared (WAD).
    /// @param xcpProfit The cumulative LP profit the gate must clear (WAD).
    /// @return passed_ Whether the square strictly exceeds the scaled profit.
    function _profitGatePassed(uint256 value, uint256 xcpProfit) private pure returns (bool passed_) {
        // the virtual price is `reserves per LP token` — nothing bounds it (supply floors at the genesis lock,
        // reserves cap at MAX_D), so a uint256 square panics on states the curve can still price. The 512-bit
        // form is total and boundary-identical to `value * value > xcpProfit * WAD` wherever that fit
        (uint256 squareHi, uint256 squareLo) = _fullMul(value, value);
        (uint256 boundHi, uint256 boundLo) = _fullMul(xcpProfit, WAD);
        passed_ = squareHi == boundHi ? squareLo > boundLo : squareHi > boundHi;
    }

    /// @notice The exact 512-bit product of two `uint256`s.
    /// @param x The first factor.
    /// @param y The second factor.
    /// @return hi_ The high 256 bits of `x·y`.
    /// @return lo_ The low 256 bits of `x·y`.
    function _fullMul(uint256 x, uint256 y) private pure returns (uint256 hi_, uint256 lo_) {
        unchecked {
            // the 512-bit multiply of Uniswap V3 `FullMath`: `2^256 ≡ 1 (mod 2^256−1)`, so the mulmod residue
            // minus the low limb recovers the high limb, with a borrow when it wrapped
            // SAFETY: every operation is deliberately modular — `x * y` IS the low limb
            uint256 mm = mulmod(x, y, type(uint256).max);
            lo_ = x * y;
            hi_ = mm - lo_ - (mm < lo_ ? 1 : 0);
        }
    }

    /// @notice Steps `price_scale` toward the oracle and commits only if LP value stays whole.
    /// @param s The pair's main storage.
    /// @param p The preamble outputs {_runPreamble} computed this call.
    /// @return committed_ Whether the repeg committed (`D`, virtual price, and price scale updated).
    /// @return liveSpotWad_ The committed state's value-unit spot `get_p` (WAD, before the price scale); 0 if not.
    /// @return priceScale_ The committed price scale (WAD); 0 if not committed.
    function _tryRepeg(IUniPoolPairCore.Storage storage s, RepegPreamble memory p)
        private
        returns (bool committed_, uint256 liveSpotWad_, uint256 priceScale_)
    {
        RepegCandidate memory c = _solveRepegCandidate(s, p);
        if (!c.ok) return (false, 0, 0);
        // profit guard: commit only above break-even AND with the reserved LP profit intact
        if (c.newVirtualPrice > WAD && _profitGatePassed(c.newVirtualPrice, p.xcpProfit)) {
            uint256 priceScaleOld = s.priceScale;
            liveSpotWad_ = _commitRepeg(s, p, c);
            _emitRepegCommitted(s, priceScaleOld, c.pNew, c.newD, c.newVirtualPrice, p.xcpProfit);
            committed_ = true;
            priceScale_ = c.pNew;
        }
    }

    /// @notice The bounded step toward the oracle {_tryRepeg} and {forceRepeg} share, gate-free.
    /// @param s The pair's main storage.
    /// @param p The preamble outputs {_runPreamble} computed this call.
    /// @return c_ The solved candidate; `c_.ok` false means no step is available.
    function _solveRepegCandidate(IUniPoolPairCore.Storage storage s, RepegPreamble memory p)
        private
        view
        returns (RepegCandidate memory c_)
    {
        // fold check reads the COMMITTED reserves ({_collateralFoldWithinDomain}'s own contract): p.x0/p.x1
        // always match them here, unlike {_previewCandidateAt}'s hypothetical trial
        c_ = _solveCandidateFrom(s, p, s.token0.pricingReserve, s.token1.pricingReserve);
    }

    /// @notice The bounded step's target scale, shared by {_solveRepegCandidate} and {_previewCandidateAt}.
    /// @param s The pair's main storage.
    /// @param p The committed `priceScale` and the advanced `priceOracle` the step reads.
    /// @return pNew_ The candidate scale; 0 means no step is available (already centered or below the floor).
    function _candidatePNew(IUniPoolPairCore.Storage storage s, RepegPreamble memory p)
        private
        view
        returns (uint256 pNew_)
    {
        uint256 priceScale = p.priceScale;
        uint256 priceOracle = p.priceOracle;
        // norm = |oracle/scale − 1| (WAD)
        uint256 norm = priceOracle * WAD / priceScale;
        norm = norm > WAD ? norm - WAD : WAD - norm;
        uint256 adjustmentStep = FixedPointMathLib.max(s.adjustmentStep, norm / 5);
        if (norm <= adjustmentStep) return 0;
        // capped at half the spread tolerance: a step moves the spot by at most its own fraction
        adjustmentStep = FixedPointMathLib.min(adjustmentStep, _maxStep(s.swapPriceToleranceBps));
        // move price_scale a fraction (adjustmentStep/norm) toward the oracle
        pNew_ = (priceScale * (norm - adjustmentStep) + adjustmentStep * priceOracle) / norm;
        // below {UniPoolPairConstants.MIN_PRICE_SCALE} an accepted curve can floor its spot to zero, and a zero
        // candidate would divide a fold check by zero: skip the optional step
        if (pNew_ < Constants.MIN_PRICE_SCALE) return 0;
        // a step that floors back onto the scale (a zero or tiny `s.adjustmentStep` near the peg) moves nothing:
        // returned as a candidate it would commit, emit and preview a repeg that left `priceScale` unchanged
        if (pNew_ == priceScale) return 0;
    }

    /// @param swapPriceToleranceBps The pair's spread tolerance in bps; `type(uint16).max` disables the guard.
    /// @return maxStep_ The largest repeg step (WAD fraction), half the tolerance; unbounded with the guard disabled.
    function _maxStep(uint16 swapPriceToleranceBps) private pure returns (uint256 maxStep_) {
        if (swapPriceToleranceBps == type(uint16).max) return type(uint256).max;
        maxStep_ = uint256(swapPriceToleranceBps) * (WAD / BPS) / 2;
    }

    /// @notice The profit checkpoint the doors' liquidation preamble leaves: re-based exactly as {refreshCheckpoint}
    /// re-bases it when the settle commits ticks on a priceable state, the stored one otherwise.
    /// @param s The pair's main storage.
    /// @param settled The projected preamble settle ({UniPoolPairLiquidatePreview.previewPreamble}).
    /// @return base_ The checkpoint the doors' repeg accrues against.
    function _previewBaseline(IUniPoolPairCore.Storage storage s, LiquidationResult memory settled)
        private
        view
        returns (ProfitBaseline memory base_)
    {
        base_ = ProfitBaseline({
            virtualPrice: s.virtualPrice, xcpProfit: s.xcpProfit, rampDebtOpen: s.futureAGammaTime != 0
        });
        if (settled.liquidatedTicks0 + settled.liquidatedTicks1 == 0 || base_.virtualPrice == 0) return base_;
        uint256 priceScale = s.priceScale;
        uint256 x0 = uint256(settled.reserve0) * s.precision0;
        uint256 x1 = (uint256(settled.reserve1) * s.precision1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(x0, x1);
        if (hi < MIN_X || hi > MAX_X) return base_;
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
        if (!ok || d < MIN_D || d > MAX_D) return base_;
        uint256 virtualPrice = WAD * CryptoSwapMath._getXcp(d, priceScale) / Utils._lpSupply(s) + 1;
        base_.xcpProfit = base_.xcpProfit.fullMulDiv(virtualPrice, base_.virtualPrice);
        base_.virtualPrice = virtualPrice;
        uint256 rampDebt = s.futureAGammaTime;
        base_.rampDebtOpen = rampDebt != 0 && block.timestamp < rampDebt;
    }

    /// @notice {donate}'s spread guard ({UniPoolPairFees.validateSpreads}) on the committed, post-repeg spot a funded
    /// single-sided trial leaves.
    /// @param s The pair's main storage.
    /// @param p The trial's replayed preamble.
    /// @param c The trial's solved candidate (`ok`).
    /// @param donateToken0 Whether the trial donates token0 (false donates token1).
    /// @param anchor The band anchor the guard checks the donated side against (WAD).
    /// @return pastNearEdge_ False while the guard refuses a spot a larger amount would still move into the window.
    /// @return admitted_ Whether the guard admits the spot.
    function _previewSpreadGuard(
        IUniPoolPairCore.Storage storage s,
        RepegPreamble memory p,
        RepegCandidate memory c,
        bool donateToken0,
        uint256 anchor
    ) private view returns (bool pastNearEdge_, bool admitted_) {
        uint256 tolBps = s.swapPriceToleranceBps;
        if (tolBps == type(uint16).max) return (true, true);
        // the committed state's spot is served from the solve {_commitRepeg} caches: these balances at `c.newD`
        uint256 getP = CryptoSwapMath._getP(p.ann, p.gamma, p.x0, c.x1, c.newD);
        // {UniPoolPairFees.validateSpreads} skips an unpriceable committed curve
        if (getP == 0) return (true, true);
        uint256 spot = PriceEma._spotFromGetP(getP, c.pNew, false);
        admitted_ = spot.dist(anchor) * BPS <= tolBps * spot.min(anchor);
        // the step does not depend on the amount, and a token0 donation only raises the committed spot (a token1 one
        // only lowers it): a larger amount cures a refusal below the anchor (above it, for token1), never one past it
        pastNearEdge_ = admitted_ || (donateToken0 ? spot > anchor : spot < anchor);
    }

    /// @notice {UniPoolPairFees.validateSpreads} on the spot {_tweakPrice} committed, without re-solving the state.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (⇒ the marginal spot fell).
    /// @param liveSpotWad The committed state's value-unit spot `get_p` (WAD, before the price scale); 0 if unpriced.
    /// @param priceScale The committed price scale (WAD).
    function _validateSpreads(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 liveSpotWad,
        uint256 priceScale
    ) private view {
        uint16 tolBps = s.swapPriceToleranceBps;
        // a zero `get_p` is both {_tweakPrice}'s unpriceable return and a priced state
        // {UniPoolPairPriceEma._trySpotWad} demotes: {UniPoolPairFees.validateSpreads} skips either
        if (tolBps == type(uint16).max || liveSpotWad == 0) return;
        Fees._requireSpreadWithinTolerance(
            s, isToken0Out, PriceEma._spotFromGetP(liveSpotWad, priceScale, false), tolBps
        );
    }

    /// @notice {_previewSpreadGuard} on the undonated candidate, each side against its donation's anchor.
    /// @param s The pair's main storage.
    /// @param p The replayed preamble.
    /// @param c The undonated candidate (`ok`).
    /// @return admitted0_ Whether the guard admits the candidate's spot for a token0 donation.
    /// @return admitted1_ Whether the guard admits the candidate's spot for a token1 donation.
    function _undonatedSpreadGuard(IUniPoolPairCore.Storage storage s, RepegPreamble memory p, RepegCandidate memory c)
        private
        view
        returns (bool admitted0_, bool admitted1_)
    {
        (uint256 priceBuy, uint256 priceSell) = PriceEma.previewBand(s);
        (, admitted0_) = _previewSpreadGuard(s, p, c, true, priceSell);
        (, admitted1_) = _previewSpreadGuard(s, p, c, false, priceBuy);
    }

    /// @notice {_runPreamble} and {_solveRepegCandidate} replayed read-only at the given reserves, for {previewRepeg}.
    /// @param s The pair's main storage.
    /// @param reserve0 The hypothetical token0 pricing reserve.
    /// @param reserve1 The hypothetical token1 pricing reserve.
    /// @param base The profit checkpoint the doors' preamble leaves.
    /// @return c_ The solved candidate; `c_.ok` false means no step is available at these reserves.
    /// @return p_ The replayed preamble; `p_.priceable` false when these reserves leave the curve's domain.
    /// @return outerGatePassed_ Whether the at-rest virtual price clears {tweakPrice}'s outer gate at this trial.
    function _previewCandidateAt(
        IUniPoolPairCore.Storage storage s,
        uint256 reserve0,
        uint256 reserve1,
        ProfitBaseline memory base
    ) private view returns (RepegCandidate memory c_, RepegPreamble memory p_, bool outerGatePassed_) {
        p_.priceScale = s.priceScale;
        p_.x0 = reserve0 * s.precision0;
        p_.x1 = (reserve1 * s.precision1).fullMulDiv(p_.priceScale, WAD);
        {
            uint256 hi = FixedPointMathLib.max(p_.x0, p_.x1);
            if (hi < MIN_X || hi > MAX_X) return (c_, p_, false);
        }
        (p_.ann, p_.gamma) = Ramp._currentAGamma(s);
        bool okD;
        (p_.dGiven, okD) = CryptoSwapMath._tryGetD(p_.ann, p_.gamma, p_.x0, p_.x1);
        if (!okD) return (c_, p_, false);
        p_.priceOracle = _oracleNow(s, p_.priceScale);
        p_.supply = Utils._lpSupply(s);
        outerGatePassed_ = _accrueAndCheckOuterGate(s, p_, base);
        p_.priceable = true;
        c_ = _solveCandidateFrom(s, p_, reserve0, reserve1);
    }

    /// @notice {_accrueProfitFrom} at the replayed `dGiven`, then {tweakPrice}'s outer gate on the result.
    /// @param s The pair's main storage.
    /// @param p The replayed preamble; its `virtualPrice` and `xcpProfit` are filled in.
    /// @param base The profit checkpoint the doors' preamble leaves.
    /// @return outerGatePassed_ Whether the at-rest virtual price clears the outer gate.
    function _accrueAndCheckOuterGate(
        IUniPoolPairCore.Storage storage s,
        RepegPreamble memory p,
        ProfitBaseline memory base
    ) private view returns (bool outerGatePassed_) {
        (p.virtualPrice, p.xcpProfit) = _accrueProfitFrom(base, p.priceScale, p.dGiven, p.supply);
        outerGatePassed_ = _profitGatePassed(p.virtualPrice.zeroFloorSub(s.allowedExtraProfit), p.xcpProfit);
    }

    /// @notice The candidate solve {_solveRepegCandidate} and {_previewCandidateAt} share, on the given reserves.
    /// @param s The pair's main storage.
    /// @param p The `ann`/`gamma`/`x0`/`priceScale`/`supply` inputs the candidate solve reads.
    /// @param reserve0 The token0 pricing reserve the fold-domain check reads.
    /// @param reserve1 The token1 pricing reserve the fold-domain check and the candidate balance read.
    /// @return c_ The solved candidate; `c_.ok` false means no step is available.
    function _solveCandidateFrom(
        IUniPoolPairCore.Storage storage s,
        RepegPreamble memory p,
        uint256 reserve0,
        uint256 reserve1
    ) private view returns (RepegCandidate memory c_) {
        uint256 pNew = _candidatePNew(s, p);
        // a scale step re-values token1's folded balances — a step that would push them out of the priceable
        // domain is skipped (the repeg is optional; a committed scale must keep the collateral fold priceable)
        if (pNew == 0 || !Utils._collateralFoldWithinDomainAt(s, pNew, reserve0, reserve1)) return c_;
        // coin1's value-unit balance at the candidate scale, built from the RAW reserve exactly as the committed state
        // reads it ({UniPoolPairPriceEma._valueBalances}): rescaling the current `x1` floors twice, which leaves the
        // booked `D` off the invariant of the reserves it checkpoints and off the spot cache's key. Failure-as-value:
        // a candidate the solver's geometry rejects skips the optional step instead of reverting the caller's
        // swap/fill. The solver's reverting absolute-scale band cannot fire: the accepted current-state solve
        // floors both balances far above MIN_X and the fold check above caps the candidate below MAX_X
        uint256 x1Candidate = (reserve1 * s.precision1).fullMulDiv(pNew, WAD);
        (uint256 newD, bool okD) = CryptoSwapMath._tryGetD(p.ann, p.gamma, p.x0, x1Candidate);
        if (!okD) return c_;
        c_.pNew = pNew;
        c_.x1 = x1Candidate;
        c_.newD = newD;
        c_.newVirtualPrice = WAD * CryptoSwapMath._getXcp(newD, pNew) / p.supply;
        c_.ok = true;
    }

    /// @notice The minimal one-sided donation {donate} commits: doubles while too little, bisects once bracketed.
    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve the preamble leaves.
    /// @param reserve1 The token1 pricing reserve the preamble leaves.
    /// @param donateToken0 Whether the search donates token0 (false donates token1).
    /// @param base The profit checkpoint the doors' preamble leaves.
    /// @return amount_ The minimal donation {donate} commits; `type(uint128).max` if no `uint128` amount commits.
    function _bisectDonation(
        IUniPoolPairCore.Storage storage s,
        uint256 reserve0,
        uint256 reserve1,
        bool donateToken0,
        ProfitBaseline memory base
    ) private view returns (uint256 amount_) {
        uint256 anchor;
        {
            (uint256 priceBuy, uint256 priceSell) = PriceEma.previewBand(s);
            // a token0 donation raises the spot as a token0-in swap does, against the lagged lower anchor
            anchor = donateToken0 ? priceSell : priceBuy;
        }
        // `lo` is 0 or too little; `hi` commits once `found`, else is too much or past {donate}'s `uint128` amount
        uint256 lo;
        uint256 hi = uint256(type(uint128).max) + 1;
        bool found;
        uint256 trial = FixedPointMathLib.max(donateToken0 ? reserve0 : reserve1, 1);
        // at most 129 doublings from 1 to the uint128 cap while `hi` is open, then each trial halves `hi - lo <= 2^128`
        for (uint256 i; i < 257 && hi - lo > 1; ++i) {
            DonationTrial verdict = _classifyDonation(s, reserve0, reserve1, trial, donateToken0, base, anchor);
            if (verdict == DonationTrial.Commits) (hi, found) = (trial, true);
            // the committing amounts are one window: below a committing trial, a refused one is too little
            else if (found || verdict == DonationTrial.TooLittle) lo = trial;
            else hi = trial;
            trial = hi > type(uint128).max ? FixedPointMathLib.min(2 * trial, type(uint128).max) : lo + (hi - lo) / 2;
        }
        amount_ = found ? hi : type(uint128).max;
    }

    /// @param s The pair's main storage.
    /// @param reserve0 The token0 pricing reserve the preamble leaves.
    /// @param reserve1 The token1 pricing reserve the preamble leaves.
    /// @param amount The trial donation.
    /// @param donateToken0 Whether the trial donates token0 (false donates token1).
    /// @param base The profit checkpoint the doors' preamble leaves.
    /// @param anchor The band anchor {donate}'s spread guard checks the donated side against (WAD).
    /// @return verdict_ Where `amount` lies against the window of amounts {donate} commits.
    function _classifyDonation(
        IUniPoolPairCore.Storage storage s,
        uint256 reserve0,
        uint256 reserve1,
        uint256 amount,
        bool donateToken0,
        ProfitBaseline memory base,
        uint256 anchor
    ) private view returns (DonationTrial verdict_) {
        if (donateToken0) reserve0 += amount;
        else reserve1 += amount;
        // {donate}'s own fold check, at the committed scale, before the repeg moves it
        if (!Utils._collateralFoldWithinDomainAt(s, s.priceScale, reserve0, reserve1)) return DonationTrial.TooMuch;
        (RepegCandidate memory c, RepegPreamble memory p, bool outerGatePassed) =
            _previewCandidateAt(s, reserve0, reserve1, base);
        // the undonated reserves solve at both scales, and every domain bound only tightens as the amount grows
        if (!c.ok) return DonationTrial.TooMuch;
        if (!(outerGatePassed && c.newVirtualPrice > WAD && _profitGatePassed(c.newVirtualPrice, p.xcpProfit))) {
            return DonationTrial.TooLittle;
        }
        (bool pastNearEdge, bool admitted) = _previewSpreadGuard(s, p, c, donateToken0, anchor);
        if (admitted) return DonationTrial.Commits;
        verdict_ = pastNearEdge ? DonationTrial.TooMuch : DonationTrial.TooLittle;
    }

    /// @notice Writes a solved candidate to storage: `D`, virtual price, price scale and the step's date.
    /// @param s The pair's main storage.
    /// @param p The preamble outputs the candidate was solved from.
    /// @param c The solved candidate to commit.
    /// @return liveSpotWad_ The committed state's value-unit spot `get_p` (WAD, before the price scale).
    function _commitRepeg(IUniPoolPairCore.Storage storage s, RepegPreamble memory p, RepegCandidate memory c)
        private
        returns (uint256 liveSpotWad_)
    {
        Ramp._checkpointD(s, c.newD, p.ann, p.gamma);
        s.virtualPrice = c.newVirtualPrice;
        s.priceScale = c.pNew;
        // the block's one step ({tweakPrice}'s gate), stamped by every commit, {forceRepeg}'s included
        s.lastStepTimestamp = block.timestamp.toUint40();
        // the committed state's own cold solve: the spread guard prices exactly these balances ({tweakPriceGuarded}
        // from the return, {donate} one call later from the cache) instead of re-solving at the new scale
        liveSpotWad_ = PriceEma._cacheSolvedValues(p.ann, p.gamma, p.x0, c.x1, c.newD);
    }

    /// @notice The {IUniPoolPairCore.RepegCommitted} emit in its own frame (keeps {_tryRepeg} off stack-too-deep, no
    /// via-IR).
    /// @param s The pair's main storage.
    /// @param priceScaleOld The price scale before the repeg.
    /// @param priceScaleNew The committed price scale.
    /// @param newD The re-solved invariant at the new scale.
    /// @param newVirtualPrice The LP virtual price at the new scale.
    /// @param xcpProfit_ The cumulative LP profit after the repeg.
    function _emitRepegCommitted(
        IUniPoolPairCore.Storage storage s,
        uint256 priceScaleOld,
        uint256 priceScaleNew,
        uint256 newD,
        uint256 newVirtualPrice,
        uint256 xcpProfit_
    ) private {
        emit IUniPoolPairCore.RepegCommitted(
            priceScaleOld, priceScaleNew, s.priceOracle, newD, newVirtualPrice, xcpProfit_
        );
    }
}
