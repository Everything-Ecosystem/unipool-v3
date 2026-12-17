// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolQuoter } from "../interfaces/IUniPoolQuoter.sol";

/// @title Quoter storage accessor
/// @notice The fixed-slot accessor of the quoter's ERC-7201 state ({IUniPoolQuoter.Storage}).
library UniPoolQuoterUtils {
    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolQuoter.storage.main")) - 1)) & ~bytes32(uint256(0xff))`.
    bytes32 private constant STORAGE_MAIN = 0x2209b37d8ddbf51af10a3687896bbeb30ea6fe5e4d36f7f08b77376634245000;

    /// @notice Returns the quoter's main storage at its fixed ERC-7201 slot.
    /// @return s_ The storage pointer.
    function _getMainStorage() internal pure returns (IUniPoolQuoter.Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := STORAGE_MAIN
        }
    }
}
