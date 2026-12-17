// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

/// @notice The functions an artifact's ABI lists, with their state mutability, read from the compiler metadata the
/// artifact embeds: a small document, where the artifact itself is too large to parse once per entry. A library's
/// ABI lists its view and pure functions only: its state-changing entries are in `methodIdentifiers` alone.
library ArtifactAbi {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @param json The artifact's JSON.
    /// @return metadata_ The embedded compiler metadata, minified JSON whose `output.abi` is the ABI.
    function metadata(string memory json) internal pure returns (string memory metadata_) {
        metadata_ = VM.parseJsonString(json, ".rawMetadata");
    }

    /// @param json The artifact's JSON.
    /// @return names_ The ABI's function names, in ABI order.
    /// @return mutabilities_ Each function's `stateMutability`.
    function functions(string memory json)
        internal
        view
        returns (string[] memory names_, string[] memory mutabilities_)
    {
        string memory meta = metadata(json);
        uint256 entries;
        while (VM.keyExistsJson(meta, _key(entries, "type"))) {
            ++entries;
        }
        names_ = new string[](entries);
        mutabilities_ = new string[](entries);
        uint256 count;
        for (uint256 i; i < entries; ++i) {
            if (!_is(VM.parseJsonString(meta, _key(i, "type")), "function")) continue;
            names_[count] = VM.parseJsonString(meta, _key(i, "name"));
            mutabilities_[count++] = VM.parseJsonString(meta, _key(i, "stateMutability"));
        }
        // shortens both arrays to the functions found: the words past the new length stay allocated and unused
        assembly ("memory-safe") {
            mstore(names_, count)
            mstore(mutabilities_, count)
        }
    }

    /// @param json The artifact's JSON.
    /// @param mutability A `stateMutability` value.
    /// @return names_ The names of the ABI's functions of that mutability, in ABI order.
    function functionsWith(string memory json, string memory mutability)
        internal
        view
        returns (string[] memory names_)
    {
        (string[] memory names, string[] memory mutabilities) = functions(json);
        names_ = new string[](names.length);
        uint256 count;
        for (uint256 i; i < names.length; ++i) {
            if (_is(mutabilities[i], mutability)) names_[count++] = names[i];
        }
        // shortens the array to the matches, as in {functions}
        assembly ("memory-safe") {
            mstore(names_, count)
        }
    }

    /// @param text The text searched.
    /// @param needle The text looked for, at least one byte.
    /// @return found_ Whether `needle` occurs in `text`.
    function has(string memory text, string memory needle) internal pure returns (bool found_) {
        bytes memory t = bytes(text);
        bytes memory n = bytes(needle);
        for (uint256 i; i + n.length <= t.length && !found_; ++i) {
            if (t[i] != n[0]) continue;
            found_ = true;
            for (uint256 j = 1; j < n.length && found_; ++j) {
                found_ = t[i + j] == n[j];
            }
        }
    }

    function _key(uint256 index, string memory field) private pure returns (string memory key_) {
        key_ = string.concat(".output.abi[", VM.toString(index), "].", field);
    }

    function _is(string memory a, string memory b) private pure returns (bool is_) {
        is_ = keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
