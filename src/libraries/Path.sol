// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

import "./BytesLib.sol";

/**
 * @title Functions for manipulating path data for multihop swaps
 * @dev Modified from Uniswap V3 Path library: a path is an address array and the pair of a hop replaces its fee.
 * @custom:from UniswapV3
 * @custom:url https://github.com/Uniswap/v3-periphery/blob/main/contracts/libraries/Path.sol
 * @custom:editor SmarDex team
 */
library Path {
    using BytesLib for bytes;

    /// @dev The length of the bytes encoded address.
    uint256 private constant ADDR_SIZE = 20;

    /// @notice Tells whether an address path is `token (pair token)+`: an odd length of at least three.
    /// @param path The swap path, tokens and pairs interleaved.
    /// @return isWellFormed_ True when the path names at least one hop and ends on a token.
    function isWellFormed(address[] memory path) internal pure returns (bool isWellFormed_) {
        isWellFormed_ = path.length >= 3 && path.length % 2 == 1;
    }

    /// @notice Reads the hop of a path whose input token sits at `index`.
    /// @param path The swap path, tokens and pairs interleaved.
    /// @param index The index of the hop's input token.
    /// @return tokenIn_ The hop's input token.
    /// @return pair_ The pair the hop swaps on.
    /// @return tokenOut_ The hop's output token.
    function hopAt(address[] memory path, uint256 index)
        internal
        pure
        returns (address tokenIn_, address pair_, address tokenOut_)
    {
        tokenIn_ = path[index];
        unchecked {
            // SAFETY: index < path.length, bounded by the read above: the two sums cannot overflow
            pair_ = path[index + 1];
            tokenOut_ = path[index + 2];
        }
    }

    /// @notice Packs a hop as `tokenIn | pair | tokenOut`, the shape {decodeHop} reads back.
    /// @param tokenIn The hop's input token.
    /// @param pair The pair the hop swaps on.
    /// @param tokenOut The hop's output token.
    /// @return hop_ The three addresses, tightly packed.
    function encodeHop(address tokenIn, address pair, address tokenOut) internal pure returns (bytes memory hop_) {
        hop_ = abi.encodePacked(tokenIn, pair, tokenOut);
    }

    /// @notice Decodes the input token and the pair of a packed hop.
    /// @param hop The hop, packed as `tokenIn | pair | tokenOut`.
    /// @return tokenIn_ The hop's input token.
    /// @return pair_ The pair the hop swaps on.
    function decodeHop(bytes memory hop) internal pure returns (address tokenIn_, address pair_) {
        tokenIn_ = hop.toAddress(0);
        pair_ = hop.toAddress(ADDR_SIZE);
    }
}
