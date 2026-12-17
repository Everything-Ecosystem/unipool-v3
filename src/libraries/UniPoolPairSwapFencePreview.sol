// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../UniPoolTypes.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "./UniPoolPairLiquidatePreview.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";

/// @title The swap's parked fence, read on the walk its preamble would run, as its own linked runtime
/// @notice Hosts the fence's view twin for the swap quotes, off the walk plan every state-changing preamble calls.
library UniPoolPairSwapFencePreview {
    /// @notice Whether the next swap taking a side out reverts on its preamble's parked fence, on the walk it runs.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @return fenced_ Whether {UniPoolPairLiquidate.stabilizeEntryFencedOut} refuses that swap.
    function previewSwapFenced(bool isToken0Out) external view returns (bool fenced_) {
        (LiquidationResult memory result, State.UpdatedState memory state, Liquidate.PreviewPass memory pass) =
            LiquidatePreview._previewLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER);
        fenced_ = Liquidate._computeFencedOut(isToken0Out, state, result, pass);
    }
}
