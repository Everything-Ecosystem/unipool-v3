// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { BPS } from "./UniPoolConstants.sol";

/// @title Lent-Escrow Scale of the Capacity Model
/// @notice The factor the capacity model applies to its gross borrow caps: the side cap over its reserve-only
/// bucket, so the lent escrow widens each tick and range by the share it adds to the side's capacity.
library UniPoolCapacityScale {
    using FixedPointMathLib for uint256;

    /// @notice Both gross borrow caps times `sideCap / (reserve · borrowLimitBps / BPS)`.
    /// @param ctx The borrow context; its `sideCap`, borrowed-side reserve and `borrowLimitBps` form the ratio.
    /// @param tickCap The curve's gross capacity on the tick.
    /// @param rangeCap The curve's gross capacity over the range.
    /// @return tickCap_ The scaled tick capacity; `tickCap` with no lent escrow or no reserve bucket.
    /// @return rangeCap_ The scaled range capacity; `rangeCap` with no lent escrow or no reserve bucket.
    function _scaleBorrowCaps(ICapacityModel.BorrowCapacityContext calldata ctx, uint256 tickCap, uint256 rangeCap)
        internal
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        uint256 reserveCap =
            uint256(ctx.isToken0 ? ctx.curve.reserve0 : ctx.curve.reserve1).mulDiv(ctx.borrowLimitBps, BPS);
        if (reserveCap == 0 || ctx.sideCap <= reserveCap) return (tickCap, rangeCap);
        // round down: the scaled caps never overstate
        tickCap_ = tickCap.fullMulDiv(ctx.sideCap, reserveCap);
        rangeCap_ = rangeCap.fullMulDiv(ctx.sideCap, reserveCap);
    }
}
