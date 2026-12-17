// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title The admin skim of a side's ownerless rounding surplus for `UniPoolPair`.
library UniPoolPairSurplus {
    using SafeERC20 for IERC20;

    /// @notice Sends a side's ownerless surplus to `to`.
    /// @param isToken0 Whether to skim the token0 side.
    /// @param to The recipient of the surplus.
    /// @param maxAmount The most this call may send.
    /// @return skimmed_ The amount sent.
    function skimSurplus(bool isToken0, address to, uint256 maxAmount) external returns (uint256 skimmed_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        require(to != address(0) && to != address(this), IUniPoolPairCore.UniPoolPairInvalidTo());
        // a flash callback is not `nonReentrant`-fenced: its principal is out of the balance this skim values
        require(
            Utils._flashOutstanding(address(s.token0.tokenAddress)) == 0
                && Utils._flashOutstanding(address(s.token1.tokenAddress)) == 0,
            IUniPoolPairCore.UniPoolPairSurplusDuringFlash()
        );
        // ordering: accrue and settle first, fenced, so the receivable and the junior claim are both current
        Liquidate.stabilizeEntryFenced(true);
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        (, uint256 skimmable) = Claim.roundingSurplus(side);
        skimmed_ = FixedPointMathLib.min(skimmable, maxAmount);
        if (skimmed_ != 0) {
            emit IUniPoolPairCore.SurplusSkimmed(isToken0, to, skimmed_);
            side.tokenAddress.safeTransfer(to, skimmed_);
        }
        State.emitSync();
    }
}
