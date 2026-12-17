// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

/// @dev Thrown when address conversion start index calculation would overflow.
error BytesLibToAddressOverflow();

/// @dev Thrown when address conversion would read beyond array bounds.
error BytesLibToAddressOutOfBounds();

/**
 * @title Solidity Bytes Arrays Utils
 * @author Gonçalo Sá <goncalo.sa@consensys.net>
 * @custom:url https://github.com/GNSPS/solidity-bytes-utils/blob/master/contracts/BytesLib.sol
 *
 * @dev Bytes tightly packed arrays utility library for ethereum contracts written in Solidity.
 * The library lets you concatenate, slice and type cast bytes arrays both in memory and storage.
 * Updated for Solidity 0.8.x compatibility. Removed unused `slice` and `toUint24` functions from original Uniswap
 * version.
 */
library BytesLib {
    /// @notice Converts 20 bytes starting at `start` into an address.
    /// @param inputBytes The bytes array containing the address.
    /// @param start The index where the address starts in the array.
    /// @return tempAddress_ The extracted address.
    function toAddress(bytes memory inputBytes, uint256 start) internal pure returns (address tempAddress_) {
        require(start + 20 >= start, BytesLibToAddressOverflow());
        require(inputBytes.length >= start + 20, BytesLibToAddressOutOfBounds());
        assembly ("memory-safe") {
            tempAddress_ := div(mload(add(add(inputBytes, 0x20), start)), 0x1000000000000000000000000)
        }
    }
}
