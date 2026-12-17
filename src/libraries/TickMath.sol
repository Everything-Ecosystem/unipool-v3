// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../UniPoolTypes.sol";

/// @title Tick Math Library
/// @notice Converts between prices and ticks on a pair's tick grid ({TickGrid}): each tick raises the price by the
/// grid's base `e^lnBase`. Ticks are used instead of liquidation prices to limit the number of possible buckets where
/// a position can land, and allows for batched liquidations.
/// @dev Prices are 18-decimal fixed point: `price = e^(tick·lnBase)`, `tick = ln(price)/lnBase`. Callers must scale
/// prices for accumulated interests before converting. The grid is a value: the library never reads storage.
library TickMath {
    /// @notice The rounding direction for price to tick conversion.
    /// @param Up Round up towards positive infinity.
    /// @param Down Round down towards negative infinity.
    enum Rounding {
        Up,
        Down
    }

    /// @dev The provided tick is out of bounds.
    error TickMathInvalidTick();

    /// @dev The provided price is out of bounds.
    error TickMathInvalidPrice();

    /// @dev The grid's `lnBase` or range size is out of bounds.
    error TickMathInvalidGrid();

    /// @dev The divisor for price values.
    uint256 internal constant PRICE_DIVISOR = FixedPointMathLib.WAD;

    /// @dev The highest price of every grid, set by the limits of the libraries used for math and testing.
    uint256 internal constant MAX_PRICE =
        57_815_022_151_131_386_756_303_782_211_187_007_940_748_075_867_886_491_464_141_064_982_387_492_939_866;

    /// @dev The exponent `expWad` maps to `MAX_PRICE`: `13_598 · 9_950_330_853_168_083`, tick 13_598 of the 1% grid.
    int256 internal constant LN_MAX_PRICE = 135_304_598_941_379_592_634;

    /// @dev The highest tick a grid may hold: plus an int16 buffer it stays below `int24.max`, plus one in the bitmap.
    int24 internal constant TICK_CAP = 8_355_839;

    /// @dev The largest `lnBase` (WAD, a base of `e`): the lowest price `PRICE_DIVISOR / lnBase` stays >= 1 wei.
    uint64 internal constant MAX_LN_BASE = 1e18;

    /// @dev The largest range size: a range spans at most two bitmap words.
    uint16 internal constant MAX_RANGE_SIZE = 255;

    /// @dev One, on the 36 decimals {_calcLnBase} sums its series on.
    uint256 private constant LN_ONE = 1e36;

    /// @notice A tick tier's `ln(base)`: `ln(1 + tier · 1e-6)`, rounded to the nearest WAD unit.
    /// @param tier The tick tier: the grid step in hundredths of a basis point.
    /// @return lnBase_ The `ln(base)` (WAD) of the tier's grid, unchecked against the grid's bounds.
    function _calcLnBase(uint24 tier) internal pure returns (uint64 lnBase_) {
        // ln(1 + y) = 2·atanh(z) with z = y / (2 + y), and atanh(z) = z + z³/3 + z⁵/5 + …
        uint256 y = uint256(tier) * 1e30;
        uint256 z = y * LN_ONE / (2 * LN_ONE + y);
        uint256 zSquared = z * z / LN_ONE;
        uint256 term = z;
        uint256 sum = z;
        for (uint256 k = 1;; k++) {
            term = term * zSquared / LN_ONE;
            if (term == 0) break;
            sum += term / (2 * k + 1);
        }
        // round half up, from 36 decimals to WAD
        // SAFETY: at most `ln(1 + type(uint24).max · 1e-6)`, under 2.88e18, which fits a uint64
        // forge-lint: disable-next-line(unsafe-typecast)
        lnBase_ = uint64((2 * sum + 5e17) / 1e18);
    }

    /// @notice The grid of base `e^lnBase`, its domain derived from it and validated.
    /// @param lnBase The grid's `ln(base)` (WAD), in `(0, MAX_LN_BASE]` with a highest tick within `TICK_CAP`.
    /// @param rangeSize The grid's range size, in ticks: `1..MAX_RANGE_SIZE`.
    /// @return grid_ The packed grid.
    function _buildGrid(uint64 lnBase, uint16 rangeSize) internal pure returns (TickGrid grid_) {
        require(
            lnBase != 0 && lnBase <= MAX_LN_BASE && rangeSize != 0 && rangeSize <= MAX_RANGE_SIZE, TickMathInvalidGrid()
        );
        int256 ln = int256(uint256(lnBase));
        int256 maxTick = LN_MAX_PRICE / ln;
        uint256 minPrice = PRICE_DIVISOR / lnBase;
        // a non-positive numerator truncates toward zero: the ceiling
        // SAFETY: `minPrice <= PRICE_DIVISOR` fits an int256
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 minTick = FixedPointMathLib.lnWad(int256(minPrice)) / ln;
        require(maxTick <= TICK_CAP && minTick > -TICK_CAP, TickMathInvalidGrid());
        // lnWad imprecision can put the estimate one tick off either way: settle on the lowest tick priced at or above
        // `minPrice`
        if (_expAt(minTick, ln) < minPrice) {
            ++minTick;
        } else if (_expAt(minTick - 1, ln) >= minPrice) {
            --minTick;
        }
        // a bottom step flooring below one wei would price two ticks alike: start where the prices strictly ascend
        while (_expAt(minTick + 1, ln) <= _expAt(minTick, ln)) {
            ++minTick;
        }
        // SAFETY: both bounds checked within `TICK_CAP`, which fits an int24
        // forge-lint: disable-next-item(unsafe-typecast)
        grid_ = TickGrid.wrap(
            uint128(rangeSize) << 112 | uint128(uint24(int24(maxTick))) << 88 | uint128(uint24(int24(minTick))) << 64
                | uint128(lnBase)
        );
    }

    /// @param grid The grid.
    /// @param rangeSize The new range size, in ticks: `1..MAX_RANGE_SIZE`.
    /// @return grid_ The grid on the new range size, its `lnBase`, `minTick` and `maxTick` unchanged.
    function _withRangeSize(TickGrid grid, uint16 rangeSize) internal pure returns (TickGrid grid_) {
        require(rangeSize != 0 && rangeSize <= MAX_RANGE_SIZE, TickMathInvalidGrid());
        grid_ = TickGrid.wrap(uint128(rangeSize) << 112 | TickGrid.unwrap(grid) & type(uint112).max);
    }

    /// @param grid The grid.
    /// @return lnBase_ The grid's `ln(base)` (WAD).
    function _lnBase(TickGrid grid) internal pure returns (uint64 lnBase_) {
        assembly ("memory-safe") {
            // bits 0-63
            lnBase_ := and(grid, 0xffffffffffffffff)
        }
    }

    /// @param grid The grid.
    /// @return minTick_ The grid's lowest tick.
    function _minTick(TickGrid grid) internal pure returns (int24 minTick_) {
        assembly ("memory-safe") {
            // bits 64-87, sign-extended from 24 bits
            minTick_ := signextend(2, shr(64, grid))
        }
    }

    /// @param grid The grid.
    /// @return maxTick_ The grid's highest tick.
    function _maxTick(TickGrid grid) internal pure returns (int24 maxTick_) {
        assembly ("memory-safe") {
            // bits 88-111, sign-extended from 24 bits
            maxTick_ := signextend(2, shr(88, grid))
        }
    }

    /// @param grid The grid.
    /// @return rangeSize_ The grid's range size, in ticks.
    function _rangeSize(TickGrid grid) internal pure returns (uint16 rangeSize_) {
        assembly ("memory-safe") {
            // bits 112-127
            rangeSize_ := shr(112, grid)
        }
    }

    /// @param grid The grid.
    /// @return minPrice_ The grid's lowest price, where one tick is about one wei.
    function _minPrice(TickGrid grid) internal pure returns (uint256 minPrice_) {
        assembly ("memory-safe") {
            // PRICE_DIVISOR / lnBase (bits 0-63); a built grid's lnBase is never zero
            minPrice_ := div(1000000000000000000, and(grid, 0xffffffffffffffff))
        }
    }

    /// @param tick The tick.
    /// @param grid The grid.
    /// @return storable_ Whether `tick` lies in `[minTick, maxTick)`, where positions rest.
    function _storable(int24 tick, TickGrid grid) internal pure returns (bool storable_) {
        assembly ("memory-safe") {
            // minTick (bits 64-87) <= tick < maxTick (bits 88-111), both sign-extended
            storable_ := and(iszero(slt(tick, signextend(2, shr(64, grid)))), slt(tick, signextend(2, shr(88, grid))))
        }
    }

    /// @notice Price at a tick: `e^(tick · lnBase)`.
    /// @param tick The tick.
    /// @param grid The grid.
    /// @return price_ The corresponding price.
    function _calcPriceAtTick(int24 tick, TickGrid grid) internal pure returns (uint256 price_) {
        bool outside;
        int256 lnBase;
        assembly ("memory-safe") {
            // outside [minTick (bits 64-87), maxTick (bits 88-111)], both sign-extended; lnBase is bits 0-63
            outside := or(sgt(tick, signextend(2, shr(88, grid))), slt(tick, signextend(2, shr(64, grid))))
            lnBase := and(grid, 0xffffffffffffffff)
        }
        if (outside) {
            revert TickMathInvalidTick();
        }
        price_ = uint256(FixedPointMathLib.expWad(tick * lnBase));
    }

    /// @notice Tick for a price, rounded per `dir`: `ln(price)/lnBase`, clamped to the grid's lowest and highest ticks.
    /// @param price The price.
    /// @param dir The rounding direction.
    /// @param grid The grid.
    /// @return tick_ The corresponding tick.
    function _calcTickAtPrice(uint256 price, Rounding dir, TickGrid grid) internal pure returns (int24 tick_) {
        int256 lnBase;
        int24 minTick;
        int24 maxTick;
        uint256 minPrice;
        assembly ("memory-safe") {
            // lnBase (bits 0-63), minTick (bits 64-87) and maxTick (bits 88-111), the ticks sign-extended; the
            // lowest price is PRICE_DIVISOR / lnBase, a built grid's lnBase never zero
            lnBase := and(grid, 0xffffffffffffffff)
            minTick := signextend(2, shr(64, grid))
            maxTick := signextend(2, shr(88, grid))
            minPrice := div(1000000000000000000, lnBase)
        }
        if (price < minPrice || price > MAX_PRICE) {
            revert TickMathInvalidPrice();
        }

        // SAFETY: the MAX_PRICE can safely be cast to an int256
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 ln = FixedPointMathLib.lnWad(int256(price));

        // compute initial floor tick estimate (largest tick where _calcPriceAtTick(tick) <= price)
        if (ln >= 0) {
            // truncating toward zero, which on this positive branch rounds DOWN — the floor the estimate wants
            int256 estimate = ln / lnBase;
            // SAFETY: clamped to the grid's highest tick, which fits an int24
            // forge-lint: disable-next-line(unsafe-typecast)
            tick_ = estimate > maxTick ? maxTick : int24(estimate);
        } else {
            // we round up the positive number then invert it -> round towards negative infinity
            // SAFETY: we know `ln` is negative so `-ln` is positive and can be cast safely
            // SAFETY: lnBase is always positive
            // forge-lint: disable-next-line(unsafe-typecast)
            int256 estimate = -int256(FixedPointMathLib.divUp(uint256(-ln), uint256(lnBase)));
            // SAFETY: clamped to the grid's lowest tick, which fits an int24
            // forge-lint: disable-next-line(unsafe-typecast)
            tick_ = estimate < minTick ? minTick : int24(estimate);
        }

        // lnWad imprecision can put the estimate one tick off either way: convert the neighbouring ticks back to
        // prices and adjust so the returned tick respects the rounding direction. Every probe stays inside
        // `[minTick, maxTick]`: the estimate is clamped, `tick_ - 1` runs only above `minTick` and `tick_ + 1` only
        // below `maxTick`
        uint256 priceAtTick = _expAt(tick_, lnBase);
        if (priceAtTick > price) {
            if (tick_ > minTick) {
                tick_ -= 1;
                if (dir == Rounding.Down) return tick_;
                priceAtTick = _expAt(tick_, lnBase);
                if (priceAtTick < price) tick_ += 1;
            }
            return tick_;
        }

        // the highest tick is never stepped past: a price at or above its price saturates there
        if (tick_ == maxTick) return tick_;
        uint256 nextPrice = _expAt(tick_ + 1, lnBase);
        if (nextPrice <= price) {
            tick_ += 1;
            if (tick_ == maxTick) return tick_;
            priceAtTick = nextPrice;
        }

        if (dir == Rounding.Up && priceAtTick < price) {
            tick_ += 1;
        }
    }

    /// @param tick The tick.
    /// @param lnBase The grid's `ln(base)` (WAD).
    /// @return price_ `e^(tick · lnBase)`, unchecked against the grid's bounds.
    function _expAt(int256 tick, int256 lnBase) private pure returns (uint256 price_) {
        price_ = uint256(FixedPointMathLib.expWad(tick * lnBase));
    }
}
