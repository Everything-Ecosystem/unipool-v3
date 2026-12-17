// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { BPS } from "./UniPoolConstants.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Post-placement lend/unlend of a loan's collateral into the per-token binary lend-factor.
/// @notice `lendCollateral` admits the already-custodied collateral into the shared lend budget — the ONLY
/// site that converts loan collateral into supply shares ({UniPoolPairBorrow._createLoan} mints none);
/// `unlendCollateral` replays {UniPoolPairRepay.repay}'s collateral release without closing the loan — the same
/// proven mint/burn round-trip, so conservation and the solvency wedge are preserved by construction.
library UniPoolPairLend {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /// @notice Data threaded through a collateral lend/unlend after the common validation.
    /// @param loan The loan being toggled.
    /// @param yieldAccumulator The collateral side's current supply index.
    /// @param collateral The loan's current collateral amount.
    /// @param lent The lent principal: the shares' price an opt-in books, `collateral − wedge` at an opt-out.
    /// @param index The loan's entry in its batch detail.
    struct Context {
        LoanInfo loan;
        uint256 yieldAccumulator;
        uint128 collateral;
        uint128 lent;
        uint256 index;
    }

    /// @notice Opts a loan's collateral into the shared lend budget as yield-earning shares.
    /// @param loanId The loan whose collateral to lend.
    /// @param batch The loan's batch detail, updated in place.
    /// @return batch_ The batch's detail after the opt-in.
    function lendCollateral(LoanId loanId, bytes memory batch) external returns (bytes memory batch_) {
        Utils._requireNotPaused(Constants.PAUSE_LEND_COLLATERAL);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint256 yieldAccumulator0, uint256 yieldAccumulator1) = _stabilize(false);
        _lend(s, loanId, batch, yieldAccumulator0, yieldAccumulator1);
        batch_ = batch;
    }

    /// @notice Opts a loan's collateral out of lending, crystallizing its earned yield into the collateral.
    /// @param loanId The loan whose collateral to unlend.
    /// @param batch The loan's batch detail, updated in place.
    /// @return batch_ The batch's detail after the opt-out.
    function unlendCollateral(LoanId loanId, bytes memory batch) external returns (bytes memory batch_) {
        Utils._requireNotPaused(Constants.PAUSE_UNLEND_COLLATERAL);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint256 yieldAccumulator0, uint256 yieldAccumulator1) = _stabilize(true);
        _unlend(s, loanId, batch, yieldAccumulator0, yieldAccumulator1);
        batch_ = batch;
    }

    /// @notice Toggles each loan in order as a delegated batch's action, its preamble skipped if settled.
    /// @param loanIds The loans to toggle, in order.
    /// @param wantLent The REQUIRED current `isLent` state: true unlends every loan, false lends it.
    /// @param settled Whether a same-block re-run of the entry preamble would change nothing (skips it).
    /// @param batches The loans' batch details, each once; a loan none holds open reads as absent.
    /// @return batches_ The same details after the toggles.
    function togglesInBatch(LoanId[] memory loanIds, bool wantLent, bool settled, bytes[] memory batches)
        external
        returns (bytes[] memory batches_)
    {
        _toggleAll(loanIds, batches, wantLent, settled);
        batches_ = batches;
    }

    /// @notice {togglesInBatch} for one loan, handed only the detail that holds it.
    /// @param loanId The loan to toggle.
    /// @param wantLent The REQUIRED current `isLent` state: true unlends the loan, false lends it.
    /// @param settled Whether a same-block re-run of the entry preamble would change nothing (skips it).
    /// @param batch The loan's batch detail, empty when the caller holds none for it (an absent loan).
    /// @return batch_ The detail after the toggle.
    function toggleInBatch(LoanId loanId, bool wantLent, bool settled, bytes memory batch)
        external
        returns (bytes memory batch_)
    {
        LoanId[] memory loanIds = new LoanId[](1);
        loanIds[0] = loanId;
        bytes[] memory batches = new bytes[](1);
        batches[0] = batch;
        _toggleAll(loanIds, batches, wantLent, settled);
        batch_ = batch;
    }

    /// @notice Runs each toggle as its single door would, its pause bit included; the preamble re-runs before a later
    /// loan only while the last one left a side parked or a multiplier reset pending.
    /// @param loanIds The loans to toggle, in order.
    /// @param batches The loans' batch details, each updated in place.
    /// @param wantLent The REQUIRED current `isLent` state: true unlends every loan, false lends it.
    /// @param settled Whether the entry preamble is already settled on entry.
    function _toggleAll(LoanId[] memory loanIds, bytes[] memory batches, bool wantLent, bool settled) private {
        require(loanIds.length != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint64 flag = wantLent ? Constants.PAUSE_UNLEND_COLLATERAL : Constants.PAUSE_LEND_COLLATERAL;
        uint256 yieldAccumulator0;
        uint256 yieldAccumulator1;
        if (settled) {
            // no walk writes the multipliers or the supply indices, so the stored ones are the ones the preamble priced
            State.UpdatedState memory state = State._storedState(s);
            (yieldAccumulator0, yieldAccumulator1) = (state.yieldAccumulator0, state.yieldAccumulator1);
        }
        for (uint256 i; i < loanIds.length; ++i) {
            Utils._requireNotPaused(flag);
            // a toggle writes nothing the preamble reads (reserves, band, multipliers, borrowed totals, the loan
            // bitmap), so after a preamble that left no work behind a same-block re-run is idle and returns the same
            // indices: every loan runs on the state its single door would see
            if (!settled) {
                (yieldAccumulator0, yieldAccumulator1) = _stabilize(wantLent);
                settled = State._preambleSettled(s);
            }
            uint256 found = LoanBatch._find(batches, loanIds[i]);
            bytes memory batch = found < batches.length ? batches[found] : new bytes(0);
            if (wantLent) _unlend(s, loanIds[i], batch, yieldAccumulator0, yieldAccumulator1);
            else _lend(s, loanIds[i], batch, yieldAccumulator0, yieldAccumulator1);
        }
    }

    /// @notice The opt-in's body on a stabilized state.
    /// @param s The pair's main storage.
    /// @param loanId The loan whose collateral to lend.
    /// @param batch The loan's batch detail, updated in place.
    /// @param yieldAccumulator0 The token0 loans' yield accumulator the entry preamble left.
    /// @param yieldAccumulator1 The token1 loans' yield accumulator the entry preamble left.
    function _lend(
        IUniPoolPairCore.Storage storage s,
        LoanId loanId,
        bytes memory batch,
        uint256 yieldAccumulator0,
        uint256 yieldAccumulator1
    ) private {
        (Context memory c, TokenStorage storage token, TokenStorage storage collateralSide) =
            _resolve(s, loanId, batch, false, yieldAccumulator0, yieldAccumulator1);

        // round DOWN the shares and UP the principal they cost, both against the borrower: the opt-in buys the
        // shares at their price ({UniPoolPairSupply.lendShares}'s rule), so the borrower's claim never tops the
        // custody and the sub-unit difference stays with the pool. The remainder `collateral − lent` is never
        // converted: it stays the borrower's non-lent custody (the wedge), paid back at every exit and seized as
        // non-lent at liquidation
        uint128 shares = SupplyIndex._toShares(c.collateral, c.yieldAccumulator).toUint128();
        // every live lent loan owns at least one share: the partial repay's principal-following divides by it —
        // checked before the budget, so a sub-share custody reports its own error, not a full budget
        require(shares > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        // SAFETY: ceil(floor(c·RAY/L)·L/RAY) <= c, and c is uint128-born
        // forge-lint: disable-next-line(unsafe-typecast)
        c.lent = uint128(SupplyIndex._priceOfShares(shares, c.yieldAccumulator));
        {
            // first-come-first-served admission against the ONE shared per-token budget (order escrow + collateral
            // + supply), occupied by the booked principal; an EXPLICIT lend is ALL-OR-NOTHING and REVERTS on a full
            // budget — as does every other lend intent in the pair
            uint256 lendBudget = uint256(collateralSide.lendFactorBps).fullMulDiv(collateralSide.pricingReserve, BPS);
            require(
                uint256(collateralSide.lentOrderTotal) + collateralSide.lentCollatTotal + collateralSide.supplyBalance
                        + c.lent <= lendBudget,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted()
            );
        }
        uint256 wedge = c.collateral - c.lent;
        collateralSide.totalSupplyShares += shares;
        State._tagSharesSync(!c.loan.isToken0);
        collateralSide.lentCollatTotal += c.lent;
        TickId tickId = Ticks._calcTickId(c.loan.tick, c.loan.tickVersion);
        TickData storage tickData = token.tick[tickId];
        // per-tick lockstep with `lentCollateral`: liquidation re-homes these owned shares to `reserveShares` so the
        // loan's forfeited grown value returns to the LP reserve that fronted its yield.
        tickData.lentCollateral += c.lent;
        tickData.collateralShares += shares;
        c.loan.isLent = true;
        c.loan.collateralShares = shares;
        c.loan.collateralWedge = wedge;
        LoanBatch._set(batch, c.index, c.loan);
        LoanBatch._store(s, batch);

        emit IUniPoolPairCore.CollateralLendToggled(
            loanId,
            c.loan.isToken0,
            true,
            c.collateral,
            shares,
            0,
            0,
            collateralSide.lentCollatTotal,
            collateralSide.collateralBalance,
            wedge
        );
        State._emitTickDataUpdated(tickData, tickId, c.loan.isToken0);
        State.emitSync();
    }

    /// @notice The opt-out's body on a stabilized state.
    /// @param s The pair's main storage.
    /// @param loanId The loan whose collateral to unlend.
    /// @param batch The loan's batch detail, updated in place.
    /// @param yieldAccumulator0 The token0 loans' yield accumulator the entry preamble left.
    /// @param yieldAccumulator1 The token1 loans' yield accumulator the entry preamble left.
    function _unlend(
        IUniPoolPairCore.Storage storage s,
        LoanId loanId,
        bytes memory batch,
        uint256 yieldAccumulator0,
        uint256 yieldAccumulator1
    ) private {
        (Context memory c, TokenStorage storage token, TokenStorage storage collateralSide) =
            _resolve(s, loanId, batch, true, yieldAccumulator0, yieldAccumulator1);
        // a loan of the collateral token booked earlier in this transaction was sized on capacity this collateral
        // adds: refused before any write, so the error names the retry rather than a front or capacity verdict
        require(!Utils._lentExitAfterDebt(!c.loan.isToken0), IUniPoolPairCore.UniPoolPairLentExitAfterDebt());

        // round DOWN: the shares' image floors against the borrower and the wedge rides along unconverted, so a cycle
        // at a constant index returns the custody less the opt-in's sub-unit rounding (kept by the pool, never a
        // gain) and a grown one adds the shares' growth. The value is rewritten into uint128 ledgers: refuse past
        // that domain with the fold bound's error
        // SAFETY: the checked subtraction leaves at most `collateral`, a uint128
        // forge-lint: disable-next-line(unsafe-typecast)
        c.lent = uint128(c.collateral - c.loan.collateralWedge);
        uint128 yield;
        uint128 grownValue;
        {
            uint256 grown = SupplyIndex._toUnderlying(c.loan.collateralShares, c.yieldAccumulator);
            require(
                grown + c.loan.collateralWedge <= type(uint128).max,
                IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
            );
            // only growth past the principal the shares cost is fronted; none while the image is still under it
            // forge-lint: disable-next-line(unsafe-typecast)
            yield = uint128(grown.zeroFloorSub(c.lent));
            // forge-lint: disable-next-line(unsafe-typecast)
            grownValue = uint128(grown + c.loan.collateralWedge);
        }

        // release the principal + burn the owned shares (mirrors {UniPoolPairRepay.repay}), then re-admit the GROWN
        // value only if physically deliverable NOW ({UniPoolPairClaim._escrowExitPayoutBase}, read post-debit — the
        // same gate a repay's collateral return uses): principal not spilled AND yield realized as cash, else
        // revert with the loan untouched — block-and-retry on inflow
        State._burnSupplyShares(collateralSide, c.loan.collateralShares);
        State._tagSharesSync(!c.loan.isToken0);
        collateralSide.lentCollatTotal = uint256(collateralSide.lentCollatTotal).zeroFloorSub(c.lent).toUint128();
        collateralSide.collateralBalance = uint128(uint256(collateralSide.collateralBalance).zeroFloorSub(c.collateral));
        uint256 fronted = Claim._admitFrontOrRevert(
            collateralSide,
            grownValue,
            Claim._escrowExitPayoutBase(collateralSide),
            yield,
            FrontReason.UNLEND_COLLATERAL
        );
        // two-bucket capacity gate, post-debit AND post-front: the unlent principal leaves the lent bucket
        // while the side's debt stays — block-and-retry until repayments restore the headroom
        Claim._requireLentExitCapacity(collateralSide);
        collateralSide.collateralBalance += grownValue;
        // fold-domain bound (mirrors the borrow-time bound in {UniPoolPairBorrow}): a later liquidation folds this
        // collateral into `pricingReserve` — the folded balances must stay within the curve's scale or that fold
        // overflows its add or parks every later walk on a scale inflow cannot heal
        require(
            Utils._collateralFoldWithinDomain(s, s.priceScale), IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );

        TickId tickId = Ticks._calcTickId(c.loan.tick, c.loan.tickVersion);
        TickData storage tickData = token.tick[tickId];
        // per-tick lockstep: the whole lent principal leaves `lentCollateral`; the custody becomes the grown value.
        // the loan's OWNED collateral shares leave the per-tick aggregate too, mirroring the pool-wide
        // `totalSupplyShares` burn above — the crystallized yield is now raw custody, not a share claim.
        tickData.lentCollateral -= c.lent;
        tickData.collateralShares -= c.loan.collateralShares;
        tickData.collateral = tickData.collateral - c.collateral + grownValue;

        c.loan.collateral = grownValue;
        c.loan.collateralShares = 0;
        c.loan.isLent = false;
        c.loan.collateralWedge = 0;
        LoanBatch._set(batch, c.index, c.loan);
        LoanBatch._store(s, batch);

        emit IUniPoolPairCore.CollateralLendToggled(
            loanId,
            c.loan.isToken0,
            false,
            grownValue,
            0,
            yield,
            // SAFETY: {UniPoolPairClaim._admitFrontOrRevert} already returns `uint128`, so this is a round-trip
            // of a value that was never wider (`frontedYield` itself is int128, written with an unchecked cast).
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128(fronted),
            collateralSide.lentCollatTotal,
            collateralSide.collateralBalance,
            0
        );
        State._emitTickDataUpdated(tickData, tickId, c.loan.isToken0);
        State.emitSync();
    }

    /// @notice Accrues and settles pending liquidations: the entry preamble every toggle runs on.
    /// @param wantLent The REQUIRED current `isLent` state (true for unlend, false for lend).
    /// @return yieldAccumulator0_ The token0 loans' yield accumulator (token1's supply index).
    /// @return yieldAccumulator1_ The token1 loans' yield accumulator (token0's supply index).
    function _stabilize(bool wantLent) private returns (uint256 yieldAccumulator0_, uint256 yieldAccumulator1_) {
        (State.UpdatedState memory state, LiquidationResult memory liqRes) = Liquidate.stabilizeEntryWithState();
        // parked fence, ADMISSION ONLY (`wantLent == false`, the opt-in): the lend budget is a GROSS
        // `pricingReserve` function, overstated by the pending write-down. The opt-out is an exit — never fenced
        require(wantLent || (!liqRes.parked0 && !liqRes.parked1), IUniPoolPairCore.UniPoolPairLiquidationParked());
        (yieldAccumulator0_, yieldAccumulator1_) = (state.yieldAccumulator0, state.yieldAccumulator1);
    }

    /// @notice Authorises the actor and gathers the collateral-side context.
    /// @param s The pair's main storage.
    /// @param loanId The loan whose collateral lend flag is being toggled.
    /// @param batch The loan's batch detail.
    /// @param wantLent The REQUIRED current `isLent` state (true for unlend, false for lend).
    /// @param yieldAccumulator0 The token0 loans' yield accumulator the entry preamble left.
    /// @param yieldAccumulator1 The token1 loans' yield accumulator the entry preamble left.
    /// @return c_ The gathered context: loan copy, collateral side's supply index, and collateral amount.
    /// @return token_ Storage pointer to the loan's borrowed token side.
    /// @return collateralSide_ Storage pointer to the loan's collateral token side.
    function _resolve(
        IUniPoolPairCore.Storage storage s,
        LoanId loanId,
        bytes memory batch,
        bool wantLent,
        uint256 yieldAccumulator0,
        uint256 yieldAccumulator1
    ) private view returns (Context memory c_, TokenStorage storage token_, TokenStorage storage collateralSide_) {
        (c_.loan, c_.index) = LoanBatch._load(s, batch, loanId);
        // an absent record (never opened, or repaid in full and deleted) has no owner, so the owner check below would
        // report it as someone else's loan; name the condition first, as {UniPoolPairRepay.repay} does
        require(c_.loan.owner != address(0), IUniPoolPairCore.UniPoolPairLoanNotFound());
        require(c_.loan.owner == Utils._actor(), IUniPoolPairCore.UniPoolPairNotLoanOwner());

        token_ = c_.loan.isToken0 ? s.token0 : s.token1;
        // liveness BEFORE the no-op gate: liquidation never clears a dead loan's frozen `isLent`
        require(token_.tickVersion[c_.loan.tick] == c_.loan.tickVersion, IUniPoolPairCore.UniPoolPairLoanLiquidated());
        // wantLent = the REQUIRED current state (true for unlend, false for lend); a no-op toggle reverts
        require(c_.loan.isLent == wantLent, IUniPoolPairCore.UniPoolPairCollateralLendUnchanged());

        collateralSide_ = c_.loan.isToken0 ? s.token1 : s.token0;
        c_.yieldAccumulator = c_.loan.isToken0 ? yieldAccumulator0 : yieldAccumulator1;
        c_.collateral = c_.loan.collateral;
    }
}
