// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, stdError } from "forge-std/Test.sol";

import { BytesLibToAddressOutOfBounds } from "../../../src/libraries/BytesLib.sol";
import { Path } from "../../../src/libraries/Path.sol";

contract PathHarness {
    function isWellFormed(address[] memory path) external pure returns (bool) {
        return Path.isWellFormed(path);
    }

    function hopAt(address[] memory path, uint256 index) external pure returns (address, address, address) {
        return Path.hopAt(path, index);
    }

    function encodeHop(address tokenIn, address pair, address tokenOut) external pure returns (bytes memory) {
        return Path.encodeHop(tokenIn, pair, tokenOut);
    }

    function decodeHop(bytes memory hop) external pure returns (address, address) {
        return Path.decodeHop(hop);
    }
}

contract PathTest is Test {
    address internal constant TOKEN_A = address(0xA1);
    address internal constant PAIR_AB = address(0xAB);
    address internal constant TOKEN_B = address(0xB2);
    address internal constant PAIR_BC = address(0xBC);
    address internal constant TOKEN_C = address(0xC3);
    address internal constant PAIR_CD = address(0xCD);
    address internal constant TOKEN_D = address(0xD4);

    PathHarness internal harness;

    function setUp() public {
        harness = new PathHarness();
    }

    function test_isWellFormed_acceptsOddLengthsFromThree() public view {
        assertTrue(harness.isWellFormed(_oneHop()));
        assertTrue(harness.isWellFormed(_twoHops()));
        assertTrue(harness.isWellFormed(_threeHops()));
    }

    function test_isWellFormed_rejectsShortAndEvenLengths() public view {
        assertFalse(harness.isWellFormed(new address[](0)));
        assertFalse(harness.isWellFormed(new address[](1)));
        assertFalse(harness.isWellFormed(new address[](2)));
        assertFalse(harness.isWellFormed(new address[](4)));
        assertFalse(harness.isWellFormed(new address[](6)));
    }

    function testFuzz_isWellFormed_isOddAndAtLeastThree(uint8 length) public view {
        assertEq(harness.isWellFormed(new address[](length)), length >= 3 && length % 2 == 1);
    }

    function test_hopAt_readsTheTokensAndThePairOfEachHop() public view {
        (address tokenIn, address pair, address tokenOut) = harness.hopAt(_threeHops(), 0);
        assertEq(tokenIn, TOKEN_A);
        assertEq(pair, PAIR_AB);
        assertEq(tokenOut, TOKEN_B);

        (tokenIn, pair, tokenOut) = harness.hopAt(_threeHops(), 2);
        assertEq(tokenIn, TOKEN_B);
        assertEq(pair, PAIR_BC);
        assertEq(tokenOut, TOKEN_C);

        (tokenIn, pair, tokenOut) = harness.hopAt(_threeHops(), 4);
        assertEq(tokenIn, TOKEN_C);
        assertEq(pair, PAIR_CD);
        assertEq(tokenOut, TOKEN_D);
    }

    function test_hopAt_revertsPastTheLastHop() public {
        vm.expectRevert(stdError.indexOOBError);
        harness.hopAt(_oneHop(), 1);

        vm.expectRevert(stdError.indexOOBError);
        harness.hopAt(_oneHop(), 2);

        vm.expectRevert(stdError.indexOOBError);
        harness.hopAt(_oneHop(), 3);

        vm.expectRevert(stdError.indexOOBError);
        harness.hopAt(_twoHops(), 4);

        vm.expectRevert(stdError.indexOOBError);
        harness.hopAt(new address[](0), 0);

        vm.expectRevert(stdError.indexOOBError);
        harness.hopAt(_oneHop(), type(uint256).max);
    }

    function test_encodeHop_packsTwentyBytesPerAddress() public view {
        bytes memory hop = harness.encodeHop(TOKEN_A, PAIR_AB, TOKEN_B);
        assertEq(hop.length, 60);
        assertEq(hop, abi.encodePacked(TOKEN_A, PAIR_AB, TOKEN_B));
    }

    function test_decodeHop_readsTheInputTokenAndThePair() public view {
        (address tokenIn, address pair) = harness.decodeHop(harness.encodeHop(TOKEN_A, PAIR_AB, TOKEN_B));
        assertEq(tokenIn, TOKEN_A);
        assertEq(pair, PAIR_AB);

        (tokenIn, pair) = harness.decodeHop(abi.encodePacked(TOKEN_C, PAIR_CD, TOKEN_D, PAIR_BC, TOKEN_B));
        assertEq(tokenIn, TOKEN_C);
        assertEq(pair, PAIR_CD);
    }

    function test_decodeHop_revertsBelowTwoAddresses() public {
        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.decodeHop(abi.encodePacked(TOKEN_A, bytes19(0)));

        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.decodeHop(abi.encodePacked(TOKEN_A));

        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.decodeHop(abi.encodePacked(bytes19(0)));

        vm.expectRevert(BytesLibToAddressOutOfBounds.selector);
        harness.decodeHop("");
    }

    function testFuzz_decodeHop_readsBackWhatEncodeHopPacked(address tokenIn, address pair, address tokenOut)
        public
        view
    {
        (address decodedTokenIn, address decodedPair) = harness.decodeHop(harness.encodeHop(tokenIn, pair, tokenOut));
        assertEq(decodedTokenIn, tokenIn);
        assertEq(decodedPair, pair);
    }

    function testFuzz_hopAt_walksEveryHopOfAPath(uint8 hops, uint160 seed) public view {
        hops = uint8(bound(hops, 1, 12));
        address[] memory path = new address[](2 * uint256(hops) + 1);
        for (uint256 i; i < path.length; ++i) {
            path[i] = address(uint160(uint256(keccak256(abi.encode(seed, i)))));
        }
        assertTrue(harness.isWellFormed(path));

        for (uint256 index; index + 2 < path.length; index += 2) {
            (address tokenIn, address pair, address tokenOut) = harness.hopAt(path, index);
            assertEq(tokenIn, path[index]);
            assertEq(pair, path[index + 1]);
            assertEq(tokenOut, path[index + 2]);
            (address packedTokenIn, address packedPair) = harness.decodeHop(harness.encodeHop(tokenIn, pair, tokenOut));
            assertEq(packedTokenIn, path[index]);
            assertEq(packedPair, path[index + 1]);
        }
    }

    function _oneHop() internal pure returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (TOKEN_A, PAIR_AB, TOKEN_B);
    }

    function _twoHops() internal pure returns (address[] memory path_) {
        path_ = new address[](5);
        (path_[0], path_[1], path_[2], path_[3], path_[4]) = (TOKEN_A, PAIR_AB, TOKEN_B, PAIR_BC, TOKEN_C);
    }

    function _threeHops() internal pure returns (address[] memory path_) {
        path_ = new address[](7);
        (path_[0], path_[1], path_[2], path_[3]) = (TOKEN_A, PAIR_AB, TOKEN_B, PAIR_BC);
        (path_[4], path_[5], path_[6]) = (TOKEN_C, PAIR_CD, TOKEN_D);
    }
}
