// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";

/// @title UniPoolFactoryUtils
/// @notice Utility library for accessing UniPoolFactory's fixed storage slot.
library UniPoolFactoryUtils {
    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolFactory.storage.main")) - 1)) & ~bytes32(uint256(0xff))`.
    // forgefmt: disable-next-line
    bytes32 private constant FACTORY_STORAGE_MAIN = 0x3ca63e995ef85f89a7542c14b9ac6016885a95218527f91ca3d12e0038dfc900;

    /// @return s_ The pointer to the main storage structure.
    function _getMainStorage() internal pure returns (IUniPoolFactory.Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := FACTORY_STORAGE_MAIN
        }
    }
}
