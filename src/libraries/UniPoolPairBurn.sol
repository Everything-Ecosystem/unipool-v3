// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolLPToken } from "../interfaces/IUniPoolLPToken.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { PIPS } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairPayments as Payments } from "./UniPoolPairPayments.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "./UniPoolPairRepeg.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Functions for burning liquidity tokens
library UniPoolPairBurn {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;

    /// @dev The {IUniPoolPairCore.Burn} emit fields threaded as ONE memory pointer (keeps {burn} off stack-too-deep,
    /// legacy codegen).
    /// @param actor The LP debited and the event's actor: the caller, or a delegation's signer.
    /// @param feeExempt Whether this was the last-LP burn (no burn fee).
    /// @param fronted0 The token0 interest leg booked onto the net-interest ledger
    /// ({UniPoolPairClaim._bookInterestLeg}).
    /// @param fronted1 The token1 interest leg booked the same way.
    struct BurnEmit {
        address actor;
        bool feeExempt;
        uint128 fronted0;
        uint128 fronted1;
    }

    /**
     * @notice Removes liquidity from the pool, burning `lpAmount` of the actor's LP — the caller's, or a delegation's
     * signer's — on the LP token.
     * @param lpAmount Amount of the actor's LP tokens to burn.
     * @param to Address receiving the withdrawn tokens (`address(0)` = the actor).
     * @return amount0_ Amount of token0 returned.
     * @return amount1_ Amount of token1 returned.
     */
    function burn(uint256 lpAmount, address to) external returns (uint128 amount0_, uint128 amount1_) {
        Utils._requireNotPaused(Constants.PAUSE_BURN);
        // a loan booked earlier in this transaction passed caps sized on the curve this burn would shrink, and
        // flash-funded liquidity can leave only here: refusing it reverts the flash, whatever lent it
        require(!Utils._debtBooked(), IUniPoolPairCore.UniPoolPairBurnAfterDebt());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        BurnEmit memory be;
        be.actor = Utils._actor();
        if (to == address(0)) to = be.actor;
        uint256 totalSupply = Utils._lpSupply(s);
        // the LP debit runs after the payout math, so the burn ratio <= 1 that {_applyBurnToSide} needs is bound here
        require(lpAmount <= totalSupply, IUniPoolPairCore.UniPoolPairInvalidAmount());
        (, LiquidationResult memory res) = Liquidate.stabilizeEntryWithState();
        // exit gate: no exit while the committed curve is OutOfRatio — never bare unpriceability, since a
        // dust-scale curve stays exit-live (burn is its own healer there)
        require(
            PriceEma.committedStatus(s) != PriceEma.Priceability.OutOfRatio, IUniPoolPairCore.UniPoolPairImpairedBurn()
        );
        // parked fence: while due ticks sit unsettled the basis below overstates by their pending write-down;
        // keyed to THIS transaction's settle at its committed threshold — band-capped, so a same-block push can
        // only lower it
        require(!res.parked0 && !res.parked1, IUniPoolPairCore.UniPoolPairLiquidationParked());

        uint256 numerator;
        uint256 denominator;
        {
            // if the total supply is 0, then the fullMulDiv will revert with a custom error
            if (lpAmount < totalSupply.saturatingSub(s.lockedLiquidity)) {
                numerator = lpAmount * (PIPS - s.burnFeePips);
                denominator = totalSupply * PIPS;
            } else {
                numerator = lpAmount;
                denominator = totalSupply;
                be.feeExempt = true;
            }
            amount0_ = _claimAmount(s, true, numerator, denominator, res.reserve0);
            amount1_ = _claimAmount(s, false, numerator, denominator, res.reserve1);
            // a zero payout is refused as a rounded-away dust burn EXCEPT on a side with nothing to pay at all
            // ({_claimBasisEmpty}), whose zero is arithmetic rather than rounding. Only a dust-scale survivor gets
            // here: with one the curve can scale, the write-off's dead terminal reads OutOfRatio and the exit gate
            // above refuses it first
            require(
                (amount0_ > 0 || _claimBasisEmpty(s.token0, res.reserve0))
                    && (amount1_ > 0 || _claimBasisEmpty(s.token1, res.reserve1)) && (amount0_ > 0 || amount1_ > 0),
                IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity()
            );
        }
        uint256 postBurnD;
        {
            // `s.invariantD` can be stale mid-ramp: reconcile D against the pre-burn reserves, before
            // `_applyBurnToSide` shrinks them out of the safe solve domain
            (,, uint256 preBurnD) = Ramp.currentAGammaAndD(s);

            uint256 principal0 = _applyBurnToSide(s.token0, res.reserve0, numerator, denominator);
            uint256 principal1 = _applyBurnToSide(s.token1, res.reserve1, numerator, denominator);
            // utilization stays <= 100% on every side the burn pays out of, an interest-only payout included: the
            // shrunk reserve shrinks the lend budget, and the side cap counts the lent total only up to it; a side
            // it pays nothing never blocks
            require(
                (amount0_ == 0 || Availability._withinSideCap(s.token0))
                    && (amount1_ == 0 || Availability._withinSideCap(s.token1)),
                IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax()
            );
            // a burn is voluntary, so it may never commit an unpriceable curve that harms whoever stays
            postBurnD = _requirePostBurnPriceable(s, be.feeExempt);
            // round UP: the whole payout burns its shares in ONE outflow fold, the over-burn re-banked as dust for
            // the LPs who stay (a depleting burn carries the reserve remnant)
            State._debitReserveOutflow(s.token0, amount0_);
            State._debitReserveOutflow(s.token1, amount1_);

            // the checkpoint is the solve of the reserves the burn leaves: each reserve keeps its rounding dust, so
            // a `D` scaled from the last checkpoint (homogeneous degree 1) falls behind them burn after burn, until
            // {CryptoSwapMath._getP} underflows on the lag. Only reserves the curve cannot price keep the scaling,
            // flagged: a near-full burn can drop them below the curve's MIN_X domain, where no solve exists
            if (postBurnD != 0) {
                Ramp._checkpointD(s, postBurnD);
            } else {
                Ramp._checkpointScaledD(s, preBurnD.fullMulDiv(denominator - numerator, denominator));
            }

            // ordering: after the reserve/share shrink so the advance is bounded by what the burn leaves; before
            // the transfer so the base sees the pre-payout balance
            be.fronted0 = _frontBurnInterest(s.token0, principal0, amount0_);
            be.fronted1 = _frontBurnInterest(s.token1, principal1, amount1_);
        }
        if (postBurnD != 0) Repeg._capVirtualPrice(s, postBurnD, totalSupply - lpAmount);
        State._tagSync(State.SYNC_RESERVE | State.SYNC_SHARES0 | State.SYNC_SHARES1);
        emit IUniPoolPairCore.Burn(be.actor, to, lpAmount, amount0_, amount1_, be.fronted0, be.fronted1, be.feeExempt);
        // ordering: the LP burn runs after the preamble read the pre-burn supply and BEFORE any token leaves, so a
        // payout hook reads reserves and an LP supply that agree; it debits the actor, never the pair, so LP minted or
        // sent to the pair is locked
        unchecked {
            // SAFETY: `lpAmount <= totalSupply` (required above), and no step since moves the supply
            s.lpSupply -= lpAmount;
        }
        IUniPoolLPToken(s.lpToken).burn(be.actor, lpAmount);

        // skip the dead side's zero-value transfer (mirrors {UniPoolPairPayments._distributeProtocolFees}): a
        // token that rejects zero-value transfers would otherwise re-fence a dust-scale terminal's exit
        if (amount0_ > 0) {
            s.token0.tokenAddress.safeTransfer(to, amount0_);
        }
        if (amount1_ > 0) {
            s.token1.tokenAddress.safeTransfer(to, amount1_);
        }
        Payments._distributeProtocolFees(true);
        // the closing heartbeats follow every transfer, so the snapshots and the log order see the post-op state
        State.emitSync();
    }

    /// @notice Post-shrink fence: reverts when the burn leaves the committed curve unpriceable where that harms
    /// whoever stays. The shrink is proportional only in real arithmetic: each reserve keeps its sub-unit dust
    /// (worth up to `precision` value units, so a low-decimals side dwarfs the other at dust scale) and the integer
    /// solve is homogeneous only to a few wei, so EITHER terminal can come out of it and both are classified here.
    /// @dev While loans are open neither terminal may be committed: `OutOfBounds` prices nothing, and `OutOfRatio`
    /// sweeps every tick of whichever side the dust left smaller
    /// ({UniPoolPairLiquidate._outOfRatioOrientationTick}), healthy loans included. Loan-free, `OutOfBounds` stays
    /// exit-live (burn is its own healer there) while `OutOfRatio` would close the exit of the LPs who stayed
    /// ({burn}'s own entry gate), so only the last LP may commit it: nobody stays behind to be fenced in.
    /// @param s The pair's main storage, reserves already shrunk by {_applyBurnToSide}.
    /// @param lastLpExit Whether this is the fee-exempt last-LP burn.
    /// @return postBurnD_ The invariant `D` cold-solved from the post-burn reserves; zero when they do not price.
    function _requirePostBurnPriceable(IUniPoolPairCore.Storage storage s, bool lastLpExit)
        private
        view
        returns (uint256 postBurnD_)
    {
        bool loanFree = !State._hasLoans(s.token0) && !State._hasLoans(s.token1);
        // a cold solve, never the pre-burn checkpoint verified in its place: {burn} checkpoints this `D`. The
        // loan-free last-LP exit refuses no outcome and solves all the same, for that checkpoint
        PriceEma.CurveSolve memory solve = PriceEma.projectedSolve(s, s.token0.pricingReserve, s.token1.pricingReserve);
        require(
            solve.status == PriceEma.Priceability.Priced
                || (loanFree && (lastLpExit || solve.status == PriceEma.Priceability.OutOfBounds)),
            IUniPoolPairCore.UniPoolPairBurnUnpriceable()
        );
        postBurnD_ = solve.d;
    }

    /// @notice Removes the principal leg from the side's pricing reserve; the interest leg is settled off-curve.
    /// @param token Storage pointer to the token side being updated.
    /// @param pricingReserve The side's post-liquidation pricing reserve (the pre-burn curve balance).
    /// @param numerator The fee-bearing burn numerator.
    /// @param denominator The burn denominator.
    /// @return principal_ The underlying removed from the pricing reserve (the share-ledger debit basis).
    function _applyBurnToSide(
        TokenStorage storage token,
        uint128 pricingReserve,
        uint256 numerator,
        uint256 denominator
    ) private returns (uint256 principal_) {
        // round down: the reserve keeps the dust; ratio <= 1, so the uint128 cast cannot truncate
        principal_ = uint256(pricingReserve).fullMulDiv(numerator, denominator);
        unchecked {
            // SAFETY: principal <= pricingReserve ({burn} bounds lpAmount by the LP supply, so ratio <= 1)
            // casting to 'uint128' is safe because `principal_ <= pricingReserve`, which is uint128-born
            // forge-lint: disable-next-line(unsafe-typecast)
            token.pricingReserve = pricingReserve - uint128(principal_);
        }
    }

    /// @notice Values one side's payout: the principal leg off the pricing reserve plus the full accrued interest.
    /// @param s The pair's main storage.
    /// @param isToken0 Whether the side being valued is token0.
    /// @param numerator The fee-bearing burn numerator (`lp · (PIPS − burnFeePips)`, or `lp` for the last LP).
    /// @param denominator The burn denominator (`totalSupply · PIPS`, or `totalSupply` for the last LP).
    /// @param pricingReserve The side's post-liquidation pricing reserve (the principal basis).
    /// @return payout_ The principal leg plus the full interest leg (the LP's grown value) for this side.
    function _claimAmount(
        IUniPoolPairCore.Storage storage s,
        bool isToken0,
        uint256 numerator,
        uint256 denominator,
        uint128 pricingReserve
    ) private view returns (uint128 payout_) {
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        (, uint256 principal, uint256 interest) =
            SupplyIndex._decomposeClaim(numerator, token.reserveShares, token.supplyIndex, pricingReserve, denominator);
        payout_ = (principal + interest).toUint128();
    }

    /// @notice Whether the side values EVERY LP amount at zero: the curve reserve and the junior share slice are both
    /// exactly zero, so {_claimAmount}'s principal and interest legs are zero by arithmetic rather than by rounding.
    /// This is the terminal the junior write-off commits once a loss consumes the whole claim
    /// ({UniPoolPairLiquidate._juniorLoss}: `reserveShares`, `reserveDust` and `pricingReserve` all reach 0); a
    /// `pricingReserve == 0` side mid-cascade still carries surviving-interest backing in its shares and stays
    /// dust-burn-refused. A burn reaches the exemption only on a dust-scale curve (the surviving side under `MIN_X`,
    /// `OutOfBounds`): with a survivor the curve can scale, the terminal reads `OutOfRatio` and {burn}'s exit gate
    /// refuses it first (`UniPoolPairImpairedBurn`).
    /// @param token Storage pointer to the token side being tested.
    /// @param pricingReserve The side's post-liquidation pricing reserve.
    /// @return empty_ Whether the side's claim basis is empty.
    function _claimBasisEmpty(TokenStorage storage token, uint128 pricingReserve) private view returns (bool empty_) {
        empty_ = pricingReserve == 0 && token.reserveShares == 0;
    }

    /// @notice Books the side's interest leg — reverting when the post-shrink reserve can't deliver it — and the LP
    /// keeps its shares on revert.
    /// @param token Storage pointer to the token side (post-shrink).
    /// @param principal The principal leg removed from the side's pricing reserve ({_applyBurnToSide}).
    /// @param payout The side's payout actually leaving; its interest slice is the booked leg.
    /// @return fronted_ The interest leg booked onto the net-interest ledger (0 when there is no interest leg).
    function _frontBurnInterest(TokenStorage storage token, uint256 principal, uint128 payout)
        private
        returns (uint128 fronted_)
    {
        uint256 interest = uint256(payout).zeroFloorSub(principal);
        if (interest == 0) {
            return 0;
        }
        // the principal cash leaves with this LP and cannot back the advance: net it out of the base
        fronted_ = Claim._admitFrontOrRevert(
            token, interest, Claim._escrowExitPayoutBase(token).zeroFloorSub(principal), interest, FrontReason.BURN
        );
    }
}
