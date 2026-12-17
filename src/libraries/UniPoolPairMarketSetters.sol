// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { WAD } from "./UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "./UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairSetters as Setters } from "./UniPoolPairSetters.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Market-parameter setters of the pair
/// @notice The swap and curve, order and pause groups of the factory-driven setters, in the canonical setter order.
/// Split out of {UniPoolPairSetters} so that library fits EIP-170 at the configured optimizer run count; the pair
/// reaches both libraries the same way and the factory's call sequence is unchanged.
library UniPoolPairMarketSetters {
    using SafeCastLib for uint256;

    /// @notice Sets the swap price tolerance.
    /// @param swapPriceToleranceBps Tolerance in basis points for price spread validation.
    function setSwapPriceToleranceBps(uint16 swapPriceToleranceBps) external {
        Utils._getMainStorage().swapPriceToleranceBps = swapPriceToleranceBps;
        emit IUniPoolPairCore.SwapPriceToleranceBpsUpdated(swapPriceToleranceBps);
    }

    /// @notice Sets the Curve V2 repeg parameters (profit margin, `price_scale` step, oracle EMA window).
    /// @param allowedExtraProfit The new xcp-profit margin kept before a repeg may spend profit (WAD fraction).
    /// @param adjustmentStep The new minimum `price_scale` move fraction per repeg (WAD fraction).
    /// @param maTime The new price-oracle EMA time window in seconds (`MIN_MA_TIME..MAX_MA_TIME`).
    function setRepegParams(uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) external {
        // creation-time bounds mirrored: the fractions are sub-WAD; `maTime` is the EMA alpha denominator (a zero
        // would brick repeg) and the cap keeps the oracle from being frozen into a de-facto constant
        require(
            allowedExtraProfit < WAD && adjustmentStep < WAD && maTime >= FactoryConstants.MIN_MA_TIME
                && maTime <= FactoryConstants.MAX_MA_TIME,
            IUniPoolPairCore.UniPoolPairInvalidRepegParams()
        );
        // no accrual preamble: the pending oracle-EMA window (anchored at `priceTimestamp`) settles in the
        // repeg path, not `updateState` — the new `maTime` re-prices at most that one bounded window
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.allowedExtraProfit = allowedExtraProfit;
        s.adjustmentStep = adjustmentStep;
        s.maTime = uint256(maTime).toUint48();
        emit IUniPoolPairCore.RepegParamsUpdated(allowedExtraProfit, adjustmentStep, maTime);
    }

    /// @notice Sets the lending price-band decay window; settles the pending band advance first.
    /// @param priceDecay The new decay window in seconds (`1..MAX_PRICE_DECAY`).
    function setPriceDecay(uint64 priceDecay) external {
        // creation-time bounds mirrored: the window is never a divisor ({UniPoolPairPriceEma._calcDecayedPrice}
        // returns the spot before it ever divides), so a zero silently deletes the band's protective lag rather
        // than bricking anything; the cap keeps the anchors from decaying so slowly they pin stale lending prices
        require(
            priceDecay != 0 && priceDecay <= FactoryConstants.MAX_PRICE_DECAY,
            IUniPoolPairCore.UniPoolPairInvalidPriceDecay()
        );
        // settle the pending band-advance window at the OLD decay first: `_advanceBand` decays the whole elapsed
        // window at whatever value is stored when it runs
        State.updateState();
        Utils._getMainStorage().priceDecay = priceDecay;
        emit IUniPoolPairCore.PriceDecayUpdated(priceDecay);
        State.emitSync();
    }

    /// @notice Sets one token side's minimum limit-order input, in that token's raw native units.
    /// @param isToken0 Whether to set the token0-grid floor (true) or the token1-grid floor (false).
    /// @param minTokenAmount The new floor in raw native units; must clear BOTH the value and the raw floor.
    function setMinTokenAmount(bool isToken0, uint128 minTokenAmount) external {
        // no accrual preamble: the floor carries no accrual-bearing state, though fills and partial exits read it live
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Setters._requireMinTokenAmountFloors(minTokenAmount, isToken0 ? s.precision0 : s.precision1);
        if (isToken0) {
            s.minTokenAmount0 = minTokenAmount;
        } else {
            s.minTokenAmount1 = minTokenAmount;
        }
        emit IUniPoolPairCore.MinTokenAmountUpdated(isToken0, minTokenAmount);
    }

    /// @notice Sets the LENT limit-order capacity factor scaling the borrow tick-shape ratios into the order gate.
    /// @param lentOrderFactorBps The new factor in basis points (0 blocks LENT placement; `BPS` = order == borrow).
    function setLentOrderFactor(uint32 lentOrderFactorBps) external {
        require(
            lentOrderFactorBps <= FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS,
            IUniPoolPairCore.UniPoolPairInvalidLentOrderFactor()
        );
        // no accrual preamble: the factor gates FUTURE lent placements only, no accrual-bearing state
        Utils._getMainStorage().lentOrderFactorBps = lentOrderFactorBps;
        emit IUniPoolPairCore.LentOrderFactorUpdated(lentOrderFactorBps);
    }

    /// @notice Sets the pair's sweep tick-fill cap band.
    /// @param minFillTicks The floor a caller-passed cap clamps up to (may be 0 to permit a pure-curve swap).
    /// @param maxFillTicks The default cap and upper clamp (`1..HARD_MAX_FILL_TICKS`).
    function setFillTicks(uint16 minFillTicks, uint16 maxFillTicks) external {
        // max == 0 would strand every maker (no wall fills by default); min > max is inconsistent; the ceiling
        // bounds the tick COUNT, not the swap's gas (per-tick cost varies with book stride) — it is not a
        // block-gas guarantee
        require(
            maxFillTicks != 0 && minFillTicks <= maxFillTicks && maxFillTicks <= Constants.HARD_MAX_FILL_TICKS,
            IUniPoolPairCore.UniPoolPairInvalidFillTicks()
        );
        // no accrual preamble: the cap gates FUTURE swaps only, no accrual-bearing state
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.minFillTicks = minFillTicks;
        s.maxFillTicks = maxFillTicks;
        emit IUniPoolPairCore.FillTicksUpdated(minFillTicks, maxFillTicks);
    }

    /// @notice Pauses or unpauses the entry points in `flags` (see {IUniPoolPairCore.setPaused}).
    /// @param flags The entry points to update.
    /// @param paused True to pause them, false to unpause them.
    function setPaused(uint64 flags, bool paused) external {
        // no accrual preamble: the pause must stay settable on a pair whose `updateState` reverts
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint64 mask = paused ? s.pausedMask | flags : s.pausedMask & ~flags;
        require(
            mask & Constants.PAUSE_LIQUIDATION_GROUP == 0 || mask == Constants.PAUSE_ALL,
            IUniPoolPairCore.UniPoolPairInvalidPauseMask()
        );
        s.pausedMask = mask;
        emit IUniPoolPairCore.PausedMaskUpdated(mask);
    }
}
