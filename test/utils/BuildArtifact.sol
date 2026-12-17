// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

/// @notice The ABI of a src contract as THIS build compiled it, whatever the profile's `out` directory: the artifact is
/// found by the creation code itself, then checked against it, so an artifact left over from another build fails
/// loudly instead of handing a test an old ABI.
library BuildArtifact {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @param creationCode `type(C).creationCode`, as this build compiled it.
    /// @param deployedCode A deployed instance's code, which must dispatch every listed selector.
    /// @return signatures_ The artifact's method signatures.
    function signatures(bytes memory creationCode, bytes memory deployedCode)
        internal
        view
        returns (string[] memory signatures_)
    {
        string memory path = VM.getArtifactPathByCode(creationCode);
        string memory json = VM.readFile(path);
        if (!sameCode(VM.parseJsonString(json, ".bytecode.object"), creationCode)) {
            revert(string.concat(path, ": not the artifact of the build under test"));
        }
        signatures_ = VM.parseJsonKeys(json, ".methodIdentifiers");
        if (signatures_.length == 0) revert(string.concat(path, ": lists no method"));
        for (uint256 i; i < signatures_.length; ++i) {
            if (!dispatches(deployedCode, bytes4(keccak256(bytes(signatures_[i]))))) {
                revert(string.concat(path, ": ", signatures_[i], " is not dispatched by the deployed code"));
            }
        }
    }

    /// @notice Whether an artifact's creation code is `code`, the libraries' link references aside (each a 40
    /// character placeholder in the artifact where `code` holds the linked address).
    /// @param object The artifact's `bytecode.object`.
    /// @param code The creation code under test.
    /// @return same_ Whether they match.
    function sameCode(string memory object, bytes memory code) internal pure returns (bool same_) {
        bytes memory text = bytes(object);
        uint256 start = text.length >= 2 && text[0] == "0" && text[1] == "x" ? 2 : 0;
        if (text.length - start != 2 * code.length) return false;
        for (uint256 i; i < code.length; ++i) {
            uint256 at = start + 2 * i;
            if (text[at] == "_") {
                i += 19;
                continue;
            }
            if ((_nibble(text[at]) << 4) | _nibble(text[at + 1]) != uint8(code[i])) return false;
        }
        same_ = true;
    }

    /// @notice Whether `code` pushes `selector` (with the fewest bytes the compiler would, a leading zero byte
    /// dropped), the dispatcher's comparison constant.
    /// @param code The deployed code.
    /// @param selector The function selector.
    /// @return found_ Whether the constant is in the code.
    function dispatches(bytes memory code, bytes4 selector) internal pure returns (bool found_) {
        uint32 value = uint32(selector);
        uint256 n = 4;
        while (n > 1 && value >> (8 * (n - 1)) == 0) {
            --n;
        }
        uint8 push = uint8(0x5f + n);
        for (uint256 i; i + n < code.length; ++i) {
            if (uint8(code[i]) != push) continue;
            bool same = true;
            for (uint256 j; j < n && same; ++j) {
                same = uint8(code[i + 1 + j]) == uint8(value >> (8 * (n - 1 - j)));
            }
            if (same) return true;
        }
    }

    function _nibble(bytes1 c) private pure returns (uint8 nibble_) {
        uint8 b = uint8(c);
        if (b >= 0x30 && b <= 0x39) return b - 0x30;
        if (b >= 0x61 && b <= 0x66) return b - 0x57;
        require(b >= 0x41 && b <= 0x46, "a hex digit");
        nibble_ = b - 0x37;
    }
}
