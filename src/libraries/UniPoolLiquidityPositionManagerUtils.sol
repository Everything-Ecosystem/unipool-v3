// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolLiquidityPositionManager } from "../interfaces/IUniPoolLiquidityPositionManager.sol";

/// @title Liquidity position manager storage accessor
/// @notice The fixed-slot accessor of the manager's ERC-7201 state ({IUniPoolLiquidityPositionManager.Storage}).
library UniPoolLiquidityPositionManagerUtils {
    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolLiquidityPositionManager.storage.main")) - 1)) & ~0xff`.
    bytes32 private constant STORAGE_MAIN = 0x45c7c840e395c6aec84e58a35c10b63297c5efb81048c026a90b1ab9048e3d00;

    /// @notice Returns the manager's main storage at its fixed ERC-7201 slot.
    /// @return s_ The storage pointer.
    function _getMainStorage() internal pure returns (IUniPoolLiquidityPositionManager.Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := STORAGE_MAIN
        }
    }
}
