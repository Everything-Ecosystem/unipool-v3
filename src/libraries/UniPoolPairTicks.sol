// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { TickMath } from "./TickMath.sol";
import { RAY } from "./UniPoolConstants.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Ticks and Price Helpers for `UniPoolPair`
/// @notice Tick ↔ interest-adjusted liquidation price conversion and tick-grid geometry, on the pair's grid.
/// @dev The vault-yield accumulator `Y` is pinned to RAY throughout — collateral yield is paid as cash at exit,
/// never credited geometrically here (it would be double-paid and make the liquidation clock manipulable).
library UniPoolPairTicks {
    using FixedPointMathLib for uint256;

    /// @notice Converts a tick into the corresponding liquidation price, taking accrued interest into account.
    /// @dev Price is quoted value1/value0 for token0 loans, value0/value1 for token1 loans (`value = reserve ·
    /// 10^(18 − decimals)`: the normalized axis, decimals-free).
    /// @param tick The tick number.
    /// @param interestMultiplier The interest multiplier on the loan side.
    /// @param yieldAccumulator Ignored — pinned to RAY (see library header); retained for ABI compatibility.
    /// @param roundUp Whether to round up the multiplier adjustment result.
    /// @return price_ The liquidation price corresponding to the tick, on the pair's grid.
    function calcPriceAtTickExternal(int24 tick, uint256 interestMultiplier, uint256 yieldAccumulator, bool roundUp)
        external
        view
        returns (uint256 price_)
    {
        price_ = _calcPriceAtTick(tick, interestMultiplier, yieldAccumulator, roundUp, Utils._getMainStorage().tickGrid);
    }

    /// @notice Converts an interest-adjusted liquidation price into the corresponding tick number.
    /// @dev Price is quoted value1/value0 for token0 loans, value0/value1 for token1 loans (`value = reserve ·
    /// 10^(18 − decimals)`: the normalized axis, decimals-free).
    /// @param price The liquidation price.
    /// @param interestMultiplier The interest multiplier on the loan side.
    /// @param yieldAccumulator Ignored — pinned to RAY (see library header); retained for ABI compatibility.
    /// @param roundUp Whether to round up the conversion result.
    /// @return tick_ The tick on the pair's grid; saturates to `maxTick` / `minTick − 1` outside its price domain.
    function calcTickAtPriceExternal(uint256 price, uint256 interestMultiplier, uint256 yieldAccumulator, bool roundUp)
        external
        view
        returns (int24 tick_)
    {
        tick_ = _calcTickAtPrice(price, interestMultiplier, yieldAccumulator, roundUp, Utils._getMainStorage().tickGrid);
    }

    /// @notice Tick → liquidation price: the TickMath price divided by the loan-side interest multiplier.
    /// @param tick The tick number.
    /// @param interestMultiplier The interest multiplier on the side of the loan.
    /// @param yieldAccumulator Ignored, retained for signature compatibility (the tick price pins `Y` to RAY).
    /// @param roundUp Whether to round up the multiplier adjustment result.
    /// @param grid The pair's tick grid.
    /// @return price_ The liquidation price corresponding to the tick.
    function _calcPriceAtTick(
        int24 tick,
        uint256 interestMultiplier,
        uint256 yieldAccumulator,
        bool roundUp,
        TickGrid grid
    ) internal pure returns (uint256 price_) {
        yieldAccumulator; // silence unused-parameter (pinned per library header; kept for ABI/signature compatibility)
        price_ = TickMath._calcPriceAtTick(tick, grid);
        // the collateral token is in the numerator, so the liquidation price sits above spot and decreases as
        // interest is paid (÷M). `Y` pinned to RAY — collateral yield is paid as cash at exit, never credited
        // here (double-pay; the clock would be manipulable by pumping collateral-side utilization)
        if (roundUp) {
            price_ = price_.fullMulDivUp(RAY, interestMultiplier);
        } else {
            price_ = price_.fullMulDiv(RAY, interestMultiplier);
        }
        // below the grid's lowest price multiple ticks would resolve to the same price
        require(price_ >= TickMath._minPrice(grid), IUniPoolPairCore.UniPoolPairPriceTooSmall());
    }

    /// @notice Price → tick, inverse of {_calcPriceAtTick}; saturates outside the grid's price domain.
    /// @dev Inverse to within one tick above 10× the grid's lowest price; at the lowest price a wei is a tick.
    /// @param price The liquidation price.
    /// @param interestMultiplier The interest multiplier on the side of the loan (must be ≥ RAY, which
    /// {UniPoolPairState._calcInterestMultiplier} guarantees).
    /// @param yieldAccumulator Ignored, retained for signature compatibility (pinned to `RAY` in lockstep with
    /// {_calcPriceAtTick}).
    /// @param roundUp Whether to round up the conversion result.
    /// @param grid The pair's tick grid.
    /// @return tick_ The tick; saturates to the grid's `maxTick` above its price domain and `minTick - 1` below it.
    function _calcTickAtPrice(
        uint256 price,
        uint256 interestMultiplier,
        uint256 yieldAccumulator,
        bool roundUp,
        TickGrid grid
    ) internal pure returns (int24 tick_) {
        yieldAccumulator; // silence unused-parameter (pinned per library header; kept for ABI/signature compatibility)
        // SATURATING SENTINELS: reverting out-of-domain bricked the liquidation threshold and every
        // liquidation/borrow preamble — spamming permissionless accrual could push price·M/RAY out of the tick
        // domain and brick liquidate+repay. Above MAX_PRICE, `maxTick` means "everything liquidatable, no new
        // borrow" (every stored tick, borrow and order alike, is < `maxTick` per {_calcTickRangeBounds}) and keeps
        // {UniPoolPairAvailability.getAvailableBorrow}'s unchecked `+ 1` int24-safe ({TickMath.TICK_CAP}); below the
        // grid's lowest price, `minTick − 1` sits strictly below every storable tick: nothing liquidatable.
        // the high check compares in threshold space — `price·M/RAY > MAX_PRICE ⟺ price > MAX_PRICE·RAY/M` — so
        // the product never materializes and cannot overflow (M ≥ RAY, {UniPoolPairState._calcInterestMultiplier})
        if (price > TickMath.MAX_PRICE.fullMulDiv(RAY, interestMultiplier)) {
            return TickMath._maxTick(grid);
        }
        // the liquidation price decreased as interest accrued (÷M at read), so scale back up (×M) before conversion
        // the `Y` denominator is pinned to RAY, the inverse of {_calcPriceAtTick}'s pin, keeping the tick↔price
        // round-trip inverse (a mismatched pin would desynchronize the liquidation clock)
        uint256 unadjustedPrice;
        TickMath.Rounding rounding;
        if (roundUp) {
            unadjustedPrice = price.fullMulDivUp(interestMultiplier, RAY);
            rounding = TickMath.Rounding.Up;
        } else {
            unadjustedPrice = price.fullMulDiv(interestMultiplier, RAY);
            rounding = TickMath.Rounding.Down;
        }
        if (unadjustedPrice < TickMath._minPrice(grid)) {
            return TickMath._minTick(grid) - 1;
        }
        tick_ = TickMath._calcTickAtPrice(unadjustedPrice, rounding, grid);
    }

    /// @notice Bounds of the tick range containing `tick`: `lower_` inclusive, `upper_` exclusive.
    /// @dev The ONE domain of stored ticks, the grid's `[minTick, maxTick)`, shared by borrow liquidation ticks and
    /// order ticks alike ({UniPoolPairLimitOrder.placeOrder} enforces the same bounds up front): the ceiling tick is
    /// storable nowhere, so no `[lower_, upper_)` band ever has to contain it, the range depth always telescopes
    /// between two prices `TickMath` can produce, and {_calcTickAtPrice}'s saturating `maxTick` sentinel sits
    /// strictly above every stored tick. A fill prices its tick on `TickMath`'s closed `[minTick, maxTick]`
    /// ({UniPoolPairSweep.fillAtTick}): it accepts the ceiling, which holds no wall.
    /// @param tick The tick number.
    /// @param grid The pair's tick grid.
    /// @return lower_ The lower bound of the range, inclusive.
    /// @return upper_ The upper bound of range, exclusive.
    function _calcTickRangeBounds(int24 tick, TickGrid grid) internal pure returns (int24 lower_, int24 upper_) {
        int24 size = int24(uint24(TickMath._rangeSize(grid)));
        int24 bound = tick - tick % size; // rounded to size, towards zero
        if (tick >= 0) {
            int24 maxTick = TickMath._maxTick(grid);
            require(tick < maxTick, IUniPoolPairCore.UniPoolPairInvalidTick());
            lower_ = bound;
            upper_ = bound + size;
            if (upper_ > maxTick) {
                upper_ = maxTick;
            }
        } else {
            int24 minTick = TickMath._minTick(grid);
            require(tick >= minTick, IUniPoolPairCore.UniPoolPairInvalidTick());
            if (tick % size == 0) {
                lower_ = bound;
                upper_ = bound + size;
            } else {
                lower_ = bound - size;
                upper_ = bound;
            }
            if (lower_ < minTick) {
                lower_ = minTick;
            }
        }
    }

    /// @notice Concatenates a tick number (top bits) and its version into a `TickId`.
    /// @param tickNumber The number of the tick.
    /// @param tickVersion The version of the tick.
    /// @return tickId_ The tick ID, result of concatenating the number and version.
    function _calcTickId(int24 tickNumber, uint232 tickVersion) internal pure returns (TickId tickId_) {
        assembly ("memory-safe") {
            // the tick's 24-bit two's complement in the top 24 bits, version in the low 232 bits
            tickId_ := or(shl(232, tickNumber), tickVersion)
        }
    }
}
