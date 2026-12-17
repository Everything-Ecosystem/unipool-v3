// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { Test } from "forge-std/Test.sol";

import { TokenMetadata } from "../../../src/libraries/TokenMetadata.sol";

contract TokenMetadataBoundariesTest is Test {
    uint256 internal constant READ_LIMIT = 1000;

    address internal token = address(0x70CE);

    function setUp() public {
        vm.etch(token, hex"00");
    }

    function _symbolOfText(bytes memory text) internal returns (string memory symbol_) {
        vm.mockCall(token, abi.encodeCall(IERC20Metadata.symbol, ()), abi.encode(text));
        symbol_ = TokenMetadata.symbolOf(token);
    }

    function _assertKept(bytes memory text, string memory what) internal {
        assertEq(bytes(_symbolOfText(text)), text, what);
        assertEq(bytes(_symbolOfText(abi.encodePacked("A", text, "Z"))), abi.encodePacked("A", text, "Z"), what);
    }

    function _assertRefused(bytes memory text, string memory what) internal {
        assertEq(_symbolOfText(text), "", what);
    }

    function _letters(uint256 length) internal pure returns (bytes memory text_) {
        text_ = new bytes(length);
        for (uint256 i; i < length; ++i) {
            text_[i] = bytes1(uint8(0x41 + i % 26));
        }
    }

    function _head(bytes memory text, uint256 length) internal pure returns (bytes memory head_) {
        head_ = new bytes(length);
        for (uint256 i; i < length; ++i) {
            head_[i] = text[i];
        }
    }

    function test_symbolOf_keepsTheFirstAndLastAsciiCharacter() public {
        _assertKept(hex"20", "space, the first printable");
        _assertKept(hex"7e", "tilde, the last printable");
        _assertRefused(hex"1f", "unit separator, the last C0 control");
        _assertRefused(hex"7f", "delete");
    }

    function test_symbolOf_keepsTheFirstAndLastTwoByteCodePoint() public {
        _assertKept(hex"c2a0", "U+00A0, the first past the C1 controls");
        _assertKept(hex"dfbf", "U+07FF, the last two-byte code point");
        _assertRefused(hex"c29f", "U+009F, the last C1 control");
        _assertRefused(hex"c1bf", "an overlong U+007F");
        _assertRefused(hex"dfc0", "a second byte past the continuation range");
    }

    function test_symbolOf_keepsTheFirstAndLastThreeByteCodePointOfEachRange() public {
        _assertKept(hex"e0a080", "U+0800, the first three-byte code point");
        _assertKept(hex"ed9fbf", "U+D7FF, the last before the surrogates");
        _assertKept(hex"ee8080", "U+E000, the first after the surrogates");
        _assertKept(hex"efbfbf", "U+FFFF, the last three-byte code point");
        _assertRefused(hex"e09fbf", "an overlong U+07FF");
        _assertRefused(hex"eda080", "U+D800, the first surrogate");
        _assertRefused(hex"edbfbf", "U+DFFF, the last surrogate");
    }

    function test_symbolOf_keepsTheFirstAndLastFourByteCodePoint() public {
        _assertKept(hex"f0908080", "U+10000, the first four-byte code point");
        _assertKept(hex"f48fbfbf", "U+10FFFF, the last code point");
        _assertRefused(hex"f08fbfbf", "an overlong U+FFFF");
        _assertRefused(hex"f4908080", "U+110000, one past the last code point");
        _assertRefused(hex"f5808080", "a lead byte no sequence starts with");
    }

    function test_symbolOf_keepsASymbolAsLongAsTheReadLimit() public {
        bytes memory text = _letters(READ_LIMIT);
        assertEq(bytes(_symbolOfText(text)), text, "a thousand bytes read whole");

        bytes memory ending = abi.encodePacked(_letters(READ_LIMIT - 2), hex"c2a0");
        assertEq(bytes(_symbolOfText(ending)), ending, "a two-byte code point ending on the limit");
    }

    function test_symbolOf_cutsASymbolPastTheReadLimitAtTheLimit() public {
        bytes memory text = _letters(READ_LIMIT + 1);
        bytes memory read = bytes(_symbolOfText(text));
        assertEq(read.length, READ_LIMIT, "cut at a thousand bytes");
        assertEq(read, _head(text, READ_LIMIT), "its first thousand bytes");
    }

    function test_symbolOf_isEmptyWhenTheReadLimitCutsACodePointInTwo() public {
        bytes memory text = abi.encodePacked(_letters(READ_LIMIT - 1), hex"c2a0");
        assertEq(text.length, READ_LIMIT + 1, "one byte past the limit");
        _assertRefused(text, "the cut leaves a lone lead byte");
    }

    function test_decimalsOf_readsTheWholeUint8Range() public {
        vm.mockCall(token, abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(uint256(255)));
        assertEq(TokenMetadata.decimalsOf(token), 255, "the largest uint8");

        vm.mockCall(token, abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(uint256(0)));
        assertEq(TokenMetadata.decimalsOf(token), 0, "zero");

        vm.mockCall(token, abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(uint256(256)));
        assertEq(TokenMetadata.decimalsOf(token), 0, "one past uint8 reads as unreadable");
    }
}
