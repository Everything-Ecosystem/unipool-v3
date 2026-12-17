// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { MetadataReaderLib } from "solady-0.1/utils/MetadataReaderLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

/// @title Token metadata probes
/// @notice Reads a token's `symbol()` and `decimals()` without trusting the answer and without guessing one: a symbol
/// that is not printable text reads as empty and decimals that cannot be read as 0; the pair refuses both. Used at
/// initialization to scale the pair's raw amounts and to name its LP token and supply satellites.
library TokenMetadata {
    /// @notice The token's `symbol()` as an ABI string, else the bytes up to the first zero; empty when the call
    /// fails or the result is not printable text.
    /// @param token The token.
    /// @return symbol_ The symbol, as a string.
    function symbolOf(address token) internal view returns (string memory symbol_) {
        // all the gas, as a typed call forwards it: a stipend would read an expensive but valid symbol as empty
        symbol_ = MetadataReaderLib.readSymbol(token, MetadataReaderLib.STRING_LIMIT_DEFAULT, gasleft());
        if (!_isPrintable(bytes(symbol_))) symbol_ = "";
    }

    /// @notice The token's `decimals()`, 0 when it has none or reports one above `uint8`.
    /// @param token The token.
    /// @return decimals_ The decimals the pair scales raw amounts by and the supply satellite displays balances with.
    function decimalsOf(address token) internal view returns (uint8 decimals_) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeCall(IERC20Metadata.decimals, ()));
        // the first word, as a typed `decimals()` call decodes it, so a token readable that way scales the same
        if (!ok || data.length < 32) return 0;
        uint256 reported = abi.decode(data, (uint256));
        return reported <= type(uint8).max ? SafeCastLib.toUint8(reported) : 0;
    }

    /// @param text The bytes to check.
    /// @return printable_ Whether `text` is well-formed UTF-8 holding no control character.
    function _isPrintable(bytes memory text) private pure returns (bool printable_) {
        uint256 length = text.length;
        uint256 i;
        while (i < length) {
            uint8 lead = uint8(text[i]);
            if (lead < 0x80) {
                if (lead < 0x20 || lead == 0x7f) return false;
                ++i;
                continue;
            }
            // RFC 3629 well-formed sequences: the second byte's range rules out overlong forms, surrogates and code
            // points above U+10FFFF; after a 0xC2 lead it also rules out the C1 controls
            uint256 tail;
            uint8 lo = 0x80;
            uint8 hi = 0xbf;
            if (lead >= 0xc2 && lead <= 0xdf) {
                tail = 1;
                if (lead == 0xc2) lo = 0xa0;
            } else if (lead >= 0xe0 && lead <= 0xef) {
                tail = 2;
                if (lead == 0xe0) lo = 0xa0;
                else if (lead == 0xed) hi = 0x9f;
            } else if (lead >= 0xf0 && lead <= 0xf4) {
                tail = 3;
                if (lead == 0xf0) lo = 0x90;
                else if (lead == 0xf4) hi = 0x8f;
            } else {
                return false;
            }
            if (length - i <= tail) return false;
            uint8 second = uint8(text[i + 1]);
            if (second < lo || second > hi) return false;
            for (uint256 j = 2; j <= tail; ++j) {
                if ((uint8(text[i + j]) & 0xc0) != 0x80) return false;
            }
            i += tail + 1;
        }
        printable_ = true;
    }
}
