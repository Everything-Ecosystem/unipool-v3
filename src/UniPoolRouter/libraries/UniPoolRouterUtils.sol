// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IUniPoolRouter } from "../../interfaces/IUniPoolRouter.sol";

/// @title Router storage accessor
/// @notice The fixed-slot accessor of the Router's ERC-7201 state ({IUniPoolRouter.Storage}), shared by the Router
/// and its modules so every one of them reads the same four wired venues.
library UniPoolRouterUtils {
    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolRouter.storage.main")) - 1)) & ~bytes32(uint256(0xff))`.
    bytes32 private constant STORAGE_MAIN = 0x12a500ffb6a88b173ec6c9ce21b7299b21cbc3eadb0686cbc78e19c245d17400;

    /// @notice Returns the Router's main storage at its fixed ERC-7201 slot.
    /// @return s_ The storage pointer.
    function _getMainStorage() internal pure returns (IUniPoolRouter.Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := STORAGE_MAIN
        }
    }
}
