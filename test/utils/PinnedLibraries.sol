// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

Vm constant PINNED_VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

string constant PINNED_PROFILE = "pinned";

string constant PINNED_ARTIFACTS = "out-pinned/artifacts.json";

address constant PINNED_LIBRARIES_PLACED = address(uint160(uint256(keccak256("unipool-v3 pinned libraries placed"))));

address constant PINNED_LIBRARY_DEPLOYER = address(uint160(uint256(keccak256("unipool-v3 pinned library deployer"))));

string constant PINNED_BUILD_KEEPS_NO_LINK_REFERENCE =
    "the pinned build links every library as it compiles: its artifacts keep no link reference to walk";

/// @notice The code at PINNED_LIBRARY_DEPLOYER while the libraries are placed. A library it creates is a creation in
/// the test's traces, which is what forge names a contract from, at an address its own nonce alone decides.
contract PinnedLibraryDeployer {
    /// @param code The creation code.
    /// @return library_ The created contract.
    function deploy(bytes memory code) external returns (address library_) {
        assembly ("memory-safe") {
            library_ := create(0, add(code, 0x20), mload(code))
        }
    }
}

/// @return pinned_ Whether the running build is `[profile.pinned]` (foundry.toml): the tests compiled with legacy
/// codegen beside the via-IR contracts they deploy, every externally linked library at a fixed address.
function isPinnedBuild() view returns (bool pinned_) {
    pinned_ = keccak256(bytes(PINNED_VM.envOr("FOUNDRY_PROFILE", string("")))) == keccak256(bytes(PINNED_PROFILE));
}

/// @return artifacts_ The index written from forge's record of the pinned build: for every contract
/// compiled via-IR, by `<source path>:<contract>`, its via-IR artifact `file` and a `witness` of the day it was
/// indexed. No rule gives the file: a contract compiled with both codegens has two, and forge names each after
/// what it compiled before.
function pinnedArtifacts() view returns (string memory artifacts_) {
    artifacts_ = PINNED_VM.readFile(PINNED_ARTIFACTS);
}

/// @notice The via-IR creation code of a contract of the pinned build. A later build may write that artifact under
/// another name and leave the indexed file behind, with the former bytecode. So the code forge hands out by name,
/// always the build's current one (to a legacy test, the contract's legacy twin), is first held against the witness:
/// the last 53 bytes of a creation code are the hash of the contract's compiler metadata, which changes with any
/// source the contract compiles from and with the compiler's settings.
/// @param artifacts The index, from `pinnedArtifacts`.
/// @param artifact The artifact, as `<source path>:<contract>`.
/// @return code_ The creation code, without constructor arguments.
function pinnedCreationCode(string memory artifacts, string memory artifact) view returns (bytes memory code_) {
    string memory entry = string.concat(".files['", artifact, "']");
    bytes memory witness = PINNED_VM.parseJsonBytes(artifacts, string.concat(entry, ".witness"));
    bytes memory current = PINNED_VM.getCode(artifact);
    bytes32 ending;
    uint256 length = witness.length;
    if (current.length >= length) {
        assembly ("memory-safe") {
            ending := keccak256(add(add(current, 0x20), sub(mload(current), length)), length)
        }
    }
    require(
        ending == keccak256(witness),
        string.concat(artifact, "  was compiled since the pinned build was indexed: index it again")
    );
    code_ = PINNED_VM.getCode(PINNED_VM.parseJsonString(artifacts, string.concat(entry, ".file")));
}

/// @notice Under the pinned build, creates every library of `[profile.pinned]` at the address that build linked it
/// at, once a test contract; nothing otherwise. Forge deploys no library a build pins, so a test that calls a linked
/// library before it loads any artifact calls this first. Each creation is a call: one made under a pending prank
/// or expectation takes it. The test contract's nonce is put back as it stood: a test run in isolation has each of
/// its calls made as a transaction, forge then counts one on it for each call that creates, and the addresses the
/// test deploys at would differ from those it gets under the other profiles.
function placePinnedLibraries() {
    if (!isPinnedBuild() || PINNED_LIBRARIES_PLACED.code.length != 0) return;
    address test;
    assembly ("memory-safe") {
        test := address()
    }
    uint64 nonce = PINNED_VM.getNonce(test);
    string memory artifacts = pinnedArtifacts();
    string[] memory libraries =
        PINNED_VM.parseTomlStringArray(PINNED_VM.readFile("foundry.toml"), ".profile.pinned.libraries");
    PINNED_VM.etch(PINNED_LIBRARY_DEPLOYER, type(PinnedLibraryDeployer).runtimeCode);
    PINNED_VM.setNonce(PINNED_LIBRARY_DEPLOYER, 1);
    for (uint256 i; i < libraries.length; ++i) {
        string[] memory parts = PINNED_VM.split(libraries[i], ":");
        address placed = PinnedLibraryDeployer(PINNED_LIBRARY_DEPLOYER)
            .deploy(pinnedCreationCode(artifacts, string.concat(parts[0], ":", parts[1])));
        require(
            placed == PINNED_VM.parseAddress(parts[2]),
            string.concat("[profile.pinned] must link ", parts[0], ":", parts[1], " at ", PINNED_VM.toString(placed))
        );
    }
    PINNED_VM.setNonceUnsafe(test, nonce);
    PINNED_VM.etch(PINNED_LIBRARIES_PLACED, hex"00");
}
