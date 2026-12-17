// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, stdError } from "forge-std/Test.sol";

import { BytesLib, BytesLibToAddressOutOfBounds } from "../../../src/libraries/BytesLib.sol";

contract BytesLibHarness {
    function toAddress(bytes memory data, uint256 start) external pure returns (address address_) {
        address_ = BytesLib.toAddress(data, start);
    }
}

contract BytesLibToAddressTest is Test {
    address internal constant FIRST = 0x1111111111111111111111111111111111111111;
    address internal constant SECOND = 0x2222222222222222222222222222222222222222;
    address internal constant THIRD = 0x3333333333333333333333333333333333333333;

    uint256 internal constant LARGEST_START_WHOSE_END_FITS = type(uint256).max - 20;

    BytesLibHarness internal harness;

    function setUp() public {
        harness = new BytesLibHarness();
    }

    function _hop() internal pure returns (bytes memory hop_) {
        hop_ = abi.encodePacked(FIRST, SECOND, THIRD);
    }

    function _bytesAt(bytes memory data, uint256 start) internal pure returns (address address_) {
        uint160 value;
        for (uint256 i; i < 20; ++i) {
            value = (value << 8) | uint8(data[start + i]);
        }
        address_ = address(value);
    }

    function test_toAddress_readsTheTwentyBytesAtEachAddressBoundary() public view {
        assertEq(harness.toAddress(_hop(), 0), FIRST);
        assertEq(harness.toAddress(_hop(), 20), SECOND);
        assertEq(harness.toAddress(_hop(), 40), THIRD);
    }

    function test_toAddress_readsTheTwentyBytesAtAStartBetweenTwoAddresses() public view {
        assertEq(harness.toAddress(_hop(), 7), _bytesAt(_hop(), 7));
        assertEq(harness.toAddress(_hop(), 7), 0x1111111111111111111111111122222222222222);
    }

    function test_toAddress_theLastStartThatFitsReadsWhereOneFurtherRevertsOutOfBounds() public {
        assertEq(harness.toAddress(_hop(), 40), THIRD);

        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.toAddress(_hop(), 41);
    }

    function test_toAddress_onAnEmptyOrANineteenByteArrayRevertsOutOfBounds() public {
        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.toAddress("", 0);

        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.toAddress(new bytes(19), 0);

        assertEq(harness.toAddress(new bytes(20), 0), address(0));
    }

    function test_toAddress_theLargestStartWhoseEndFitsRevertsOutOfBounds() public {
        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.toAddress(_hop(), LARGEST_START_WHOSE_END_FITS);
    }

    function test_toAddress_aStartWhoseEndOverflowsPanicsBeforeTheOverflowGuard() public {
        vm.expectRevert(stdError.arithmeticError);
        harness.toAddress(_hop(), LARGEST_START_WHOSE_END_FITS + 1);

        vm.expectRevert(stdError.arithmeticError);
        harness.toAddress(_hop(), type(uint256).max - 5);

        vm.expectRevert(stdError.arithmeticError);
        harness.toAddress(_hop(), type(uint256).max);
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_toAddress_readsInsideRevertsOutOfBoundsPastTheEndAndPanicsOnAnOverflowingEnd(
        bytes memory data,
        uint256 start,
        uint8 regime
    ) public {
        regime = uint8(bound(regime, data.length >= 20 ? 0 : 1, 2));
        if (regime == 0) {
            start = bound(start, 0, data.length - 20);
            assertEq(harness.toAddress(data, start), _bytesAt(data, start), "the twenty bytes at the start");
            return;
        }
        if (regime == 1) {
            start = bound(start, data.length >= 20 ? data.length - 19 : 0, LARGEST_START_WHOSE_END_FITS);
            vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        } else {
            start = bound(start, LARGEST_START_WHOSE_END_FITS + 1, type(uint256).max);
            vm.expectRevert(stdError.arithmeticError);
        }
        harness.toAddress(data, start);
    }
}
