// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

/// @title Math Utils Extension
/// @notice Extends solady's `FixedPointMathLib` and `SafeCastLib` for `uint128` operands.
library MathUtils {
    using SafeCastLib for uint256;

    /// @notice `floor(x * y / d)` with full precision; reverts if the result overflows uint256 or `d` is zero.
    /// @param x The first operand of the multiplication.
    /// @param y The second operand of the multiplication.
    /// @param d The divisor.
    /// @return z_ The result `floor(x * y / d)`.
    function fullMulDiv(uint128 x, uint256 y, uint256 d) internal pure returns (uint256 z_) {
        z_ = FixedPointMathLib.fullMulDiv(x, y, d);
    }

    /// @notice `floor(x * y / d)`; reverts if the result overflows uint128 or `d` is zero.
    /// @param x The first operand of the multiplication.
    /// @param y The second operand of the multiplication.
    /// @param d The divisor.
    /// @return z_ The result `floor(x * y / d)`.
    function mulDivChecked(uint128 x, uint128 y, uint256 d) internal pure returns (uint128 z_) {
        z_ = FixedPointMathLib.mulDiv(x, y, d).toUint128();
    }

    /// @notice `floor(x * y / d)`; reverts if `d` is zero, undefined behavior if the result overflows uint128.
    /// @param x The first operand of the multiplication.
    /// @param y The second operand of the multiplication.
    /// @param d The divisor.
    /// @return z_ The result `floor(x * y / d)`.
    function mulDivUnchecked(uint128 x, uint128 y, uint256 d) internal pure returns (uint128 z_) {
        z_ = uint128(FixedPointMathLib.mulDiv(x, y, d));
    }

    /// @notice `x - y` without underflow check.
    /// @param x The first operand.
    /// @param y The second operand.
    /// @return z_ The subtraction of `x` and `y`.
    function rawSub(uint128 x, uint128 y) internal pure returns (uint128 z_) {
        unchecked {
            // SAFETY: the caller assumes safety
            z_ = x - y;
        }
    }
}
