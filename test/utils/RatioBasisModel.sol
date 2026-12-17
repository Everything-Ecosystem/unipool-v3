// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

/// @notice The RETIRED ratio-basis member read, `qty · rf / entryFactor` floored. Production reads a member on its
/// registered norm ({UniPoolPairLimitOrderExit._restingAt}); only the tests that model the ratio design still use this.
library RatioBasisModel {
    function _objectResting(uint256 qty, uint256 entryFactor, uint256 remainingFactor)
        internal
        pure
        returns (uint256 resting_)
    {
        resting_ = FixedPointMathLib.fullMulDiv(qty, remainingFactor, entryFactor);
    }
}
