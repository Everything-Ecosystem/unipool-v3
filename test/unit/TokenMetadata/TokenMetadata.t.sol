// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { Test } from "forge-std/Test.sol";

import { TokenMetadata } from "../../../src/libraries/TokenMetadata.sol";

contract TypedMetadataReader {
    function symbolOf(address token) external view returns (string memory symbol_) {
        symbol_ = IERC20Metadata(token).symbol();
    }

    function decimalsOf(address token) external view returns (uint8 decimals_) {
        decimals_ = IERC20Metadata(token).decimals();
    }
}

contract ExpensiveSymbolToken {
    function symbol() external pure returns (string memory symbol_) {
        bytes32 x;
        for (uint256 i; i < 2000; ++i) {
            x = keccak256(abi.encode(x, i));
        }
        symbol_ = x == bytes32(0) ? "" : "USDC";
    }
}

contract TokenMetadataTest is Test {
    address internal token = address(0x70CE);
    TypedMetadataReader internal typed;

    function setUp() public {
        vm.etch(token, hex"00");
        typed = new TypedMetadataReader();
    }

    function _returnSymbol(bytes memory data) internal {
        vm.mockCall(token, abi.encodeCall(IERC20Metadata.symbol, ()), data);
    }

    function _symbolOfText(bytes memory text) internal returns (string memory symbol_) {
        _returnSymbol(abi.encode(text));
        symbol_ = TokenMetadata.symbolOf(token);
    }

    function _returnDecimals(bytes memory data) internal {
        vm.mockCall(token, abi.encodeCall(IERC20Metadata.decimals, ()), data);
    }

    function _printableAscii(bytes memory seed) internal pure returns (bytes memory text_) {
        uint256 length = seed.length > 1000 ? 1000 : seed.length;
        text_ = new bytes(length);
        for (uint256 i; i < length; ++i) {
            text_[i] = bytes1(uint8(0x20 + uint8(seed[i]) % 95));
        }
    }

    function test_symbolOf_readsAnAbiString() public {
        _returnSymbol(abi.encode("WETH"));
        assertEq(TokenMetadata.symbolOf(token), "WETH");
    }

    function test_symbolOf_readsABytes32SymbolUpToTheFirstZero() public {
        _returnSymbol(abi.encode(bytes32("MKR")));
        assertEq(TokenMetadata.symbolOf(token), "MKR");
    }

    function test_symbolOf_readsAReturnShorterThanAWord() public {
        _returnSymbol(bytes("ABC"));
        assertEq(TokenMetadata.symbolOf(token), "ABC");
    }

    function test_symbolOf_readsABytes32SymbolWithTrailingBytes() public {
        _returnSymbol(abi.encodePacked(bytes32("MKR"), bytes8(0xdeadbeefdeadbeef)));
        assertEq(TokenMetadata.symbolOf(token), "MKR");
    }

    function test_symbolOf_keepsMultiByteText() public {
        assertEq(_symbolOfText(bytes(unicode"USD₮0")), unicode"USD₮0");
        assertEq(_symbolOfText(bytes(unicode"café")), unicode"café");
        assertEq(_symbolOfText(bytes(unicode"🦄")), unicode"🦄");
    }

    function test_symbolOf_isEmptyForNonTextBytes() public {
        _returnSymbol(abi.encode(bytes32(hex"deadbeef")));
        assertEq(TokenMetadata.symbolOf(token), "");
    }

    function test_symbolOf_isEmptyForAMalformedStringOfBinaryBytes() public {
        _returnSymbol(abi.encode(type(uint256).max, uint256(3)));
        assertEq(TokenMetadata.symbolOf(token), "");
    }

    function test_symbolOf_isEmptyForControlCharacters() public {
        assertEq(_symbolOfText("US\nDC"), "");
        assertEq(_symbolOfText(hex"5553004443"), "");
        assertEq(_symbolOfText(hex"555344437f"), "");
        assertEq(_symbolOfText(hex"55c285"), "");
    }

    function test_symbolOf_isEmptyForMalformedUtf8() public {
        assertEq(_symbolOfText(hex"5580"), "", "lone continuation byte");
        assertEq(_symbolOfText(hex"55c3"), "", "truncated sequence");
        assertEq(_symbolOfText(hex"55e282"), "", "truncated three-byte sequence");
        assertEq(_symbolOfText(hex"c0af"), "", "overlong two-byte");
        assertEq(_symbolOfText(hex"e080af"), "", "overlong three-byte");
        assertEq(_symbolOfText(hex"f08080af"), "", "overlong four-byte");
        assertEq(_symbolOfText(hex"eda080"), "", "surrogate");
        assertEq(_symbolOfText(hex"f4908080"), "", "above U+10FFFF");
        assertEq(_symbolOfText(hex"f5808080"), "", "invalid lead");
        assertEq(_symbolOfText(hex"e228a1"), "", "bad continuation");
    }

    function test_symbolOf_isEmptyForALengthPastTheReturnData() public {
        _returnSymbol(abi.encode(uint256(0x20), uint256(1000)));
        assertEq(TokenMetadata.symbolOf(token), "");
    }

    function test_symbolOf_isEmptyForAnOffsetPastTheReturnData() public {
        _returnSymbol(abi.encode(uint256(0x40), uint256(3)));
        assertEq(TokenMetadata.symbolOf(token), "");
    }

    function test_symbolOf_isEmptyWhenTheCallReverts() public {
        vm.mockCallRevert(token, abi.encodeCall(IERC20Metadata.symbol, ()), "");
        assertEq(TokenMetadata.symbolOf(token), "");
    }

    function test_symbolOf_isEmptyWithoutCode() public view {
        assertEq(TokenMetadata.symbolOf(address(0xC0DE1E55)), "");
    }

    function test_symbolOf_readsASymbolCostingMoreThanAHundredThousandGas() public {
        ExpensiveSymbolToken expensive = new ExpensiveSymbolToken();
        uint256 before = gasleft();
        expensive.symbol();
        assertGt(before - gasleft(), 100_000, "the symbol() call costs more than 100k gas");
        assertEq(TokenMetadata.symbolOf(address(expensive)), "USDC");
    }

    function testFuzz_symbolOf_readsEveryPrintableAsciiString(bytes memory seed) public {
        bytes memory text = _printableAscii(seed);
        assertEq(_symbolOfText(text), string(text));
    }

    function testFuzz_symbolOf_isEmptyWithAControlCharacterAnywhere(bytes memory seed, uint256 at, uint8 control)
        public
    {
        bytes memory text = _printableAscii(seed);
        vm.assume(text.length != 0);
        control = control % 33 == 32 ? 0x7f : control % 32;
        text[at % text.length] = bytes1(control);
        assertEq(_symbolOfText(text), "");
    }

    function testFuzz_symbolOf_neverRevertsAndIsTheTypedReadOrEmpty(uint256 offset, uint256 length, bytes memory tail)
        public
    {
        offset = bound(offset, 0, 0x80);
        length = bound(length, 0, 0x80);
        _returnSymbol(abi.encodePacked(offset, length, tail));
        bytes memory symbol = bytes(TokenMetadata.symbolOf(token));
        for (uint256 i; i < symbol.length; ++i) {
            assertTrue(uint8(symbol[i]) >= 0x20 && uint8(symbol[i]) != 0x7f, "no control character");
        }
        try typed.symbolOf(token) returns (string memory expected) {
            assertTrue(symbol.length == 0 || keccak256(symbol) == keccak256(bytes(expected)));
        } catch { }
    }

    function test_decimalsOf_readsTheReportedDecimals() public {
        _returnDecimals(abi.encode(uint256(6)));
        assertEq(TokenMetadata.decimalsOf(token), 6);
    }

    function test_decimalsOf_readsTheFirstWordOfALongerReturn() public {
        _returnDecimals(abi.encode(uint256(6), uint256(7)));
        assertEq(TokenMetadata.decimalsOf(token), 6);
    }

    function test_decimalsOf_isZeroWhenTheCallReverts() public {
        vm.mockCallRevert(token, abi.encodeCall(IERC20Metadata.decimals, ()), "");
        assertEq(TokenMetadata.decimalsOf(token), 0);
    }

    function test_decimalsOf_isZeroForAReturnShorterThanAWord() public {
        _returnDecimals(hex"06");
        assertEq(TokenMetadata.decimalsOf(token), 0);
    }

    function test_decimalsOf_isZeroAboveUint8() public {
        _returnDecimals(abi.encode(uint256(type(uint8).max) + 1));
        assertEq(TokenMetadata.decimalsOf(token), 0);
    }

    function test_decimalsOf_isZeroWithoutCode() public view {
        assertEq(TokenMetadata.decimalsOf(address(0xC0DE1E55)), 0);
    }

    function testFuzz_decimalsOf_agreesWithTheTypedReadElseZero(uint256 word, bytes memory tail) public {
        word = bound(word, 0, 2 * uint256(type(uint8).max) + 1);
        _returnDecimals(abi.encodePacked(word, tail));
        uint8 decimals = TokenMetadata.decimalsOf(token);
        try typed.decimalsOf(token) returns (uint8 expected) {
            assertEq(decimals, expected);
        } catch {
            assertEq(decimals, 0);
        }
    }
}
