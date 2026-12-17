// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IMorphoFlashLoanCallback } from "../interfaces/IMorphoFlashLoanCallback.sol";
import { IUniPoolFlashBorrower } from "../interfaces/IUniPoolFlashBorrower.sol";
import { UniPoolLib } from "./libraries/UniPoolLib.sol";

/// @title Flash Module
/// @notice The Router's lender-facing half: the two callbacks a `UNIPOOL_FLASH` source lands on. Each one forwards
/// into {UniPoolLib}, which authenticates the call against the transient marker the command wrote, runs the
/// sub-batch and leaves the repayment approved; the bodies live in the library, off the Router's size budget.
/// @dev Neither callback carries an access modifier: the DELEGATECALL'd body preserves `msg.sender` and binds it
/// through the marker, so the source is authenticated there and nowhere else.
abstract contract FlashModule is IUniPoolFlashBorrower, IMorphoFlashLoanCallback {
    /// @inheritdoc IUniPoolFlashBorrower
    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata data) external {
        UniPoolLib.handlePairFlashCallback(token, amount, fee, data);
    }

    /// @inheritdoc IMorphoFlashLoanCallback
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        UniPoolLib.handleMorphoFlashCallback(assets, data);
    }
}
