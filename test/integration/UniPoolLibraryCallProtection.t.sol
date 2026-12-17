// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { ArtifactAbi } from "../utils/ArtifactAbi.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { PINNED_BUILD_KEEPS_NO_LINK_REFERENCE, isPinnedBuild } from "../utils/PinnedLibraries.sol";
import { GenericCalldata } from "./UniPoolPairBatchSettledPreambleAbi.t.sol";

contract UniPoolLibraryCallProtectionTest is Test {
    string internal constant PAIR_ARTIFACT = "UniPoolPair.sol/UniPoolPair.json";
    uint256 internal constant CALL_GAS = 5_000_000;

    string internal outDir;
    string[] internal libraries;
    mapping(bytes32 nameHash => bool) internal listed;
    string internal unprotected;
    uint256 internal refused;
    uint256 internal called;

    function setUp() public {
        string memory pairPath = vm.getArtifactPathByCode(type(UniPoolPair).creationCode);
        string memory pairJson = vm.readFile(pairPath);
        assertTrue(
            BuildArtifact.sameCode(vm.parseJsonString(pairJson, ".bytecode.object"), type(UniPoolPair).creationCode),
            pairPath
        );
        bytes memory path = bytes(pairPath);
        bytes memory dir = new bytes(path.length - bytes(PAIR_ARTIFACT).length);
        for (uint256 i; i < dir.length; ++i) {
            dir[i] = path[i];
        }
        outDir = string(dir);

        _list(pairJson);
        _list(vm.readFile(vm.getArtifactPathByCode(type(UniPoolPairViews).creationCode)));
        _list(vm.readFile(vm.getArtifactPathByCode(type(UniPoolFactory).creationCode)));
        for (uint256 i; i < libraries.length; ++i) {
            _list(vm.readFile(_artifactOf(libraries[i])));
        }
    }

    function _artifactOf(string memory name) internal view returns (string memory path_) {
        path_ = string.concat(outDir, name, ".sol/", name, ".json");
    }

    function _list(string memory json) internal {
        string[] memory sources = vm.parseJsonKeys(json, ".bytecode.linkReferences");
        for (uint256 i; i < sources.length; ++i) {
            string memory name = _libraryOf(sources[i]);
            bytes32 nameHash = keccak256(bytes(name));
            if (listed[nameHash]) continue;
            listed[nameHash] = true;
            libraries.push(name);
        }
    }

    function _libraryOf(string memory source) internal pure returns (string memory name_) {
        bytes memory path = bytes(source);
        uint256 start;
        for (uint256 i; i < path.length; ++i) {
            if (path[i] == "/") start = i + 1;
        }
        bytes memory name = new bytes(path.length - start - 4);
        for (uint256 i; i < name.length; ++i) {
            name[i] = path[start + i];
        }
        name_ = string(name);
    }

    function _nameOf(string memory signature) internal pure returns (bytes32 nameHash_) {
        bytes memory s = bytes(signature);
        uint256 open;
        while (s[open] != "(") {
            ++open;
        }
        bytes memory name = new bytes(open);
        for (uint256 i; i < open; ++i) {
            name[i] = s[i];
        }
        nameHash_ = keccak256(name);
    }

    function _takesStorage(string memory signature) internal pure returns (bool takes_) {
        bytes memory s = bytes(signature);
        bytes memory word = bytes(" storage");
        for (uint256 i; i + word.length <= s.length && !takes_; ++i) {
            takes_ = true;
            for (uint256 j; j < word.length && takes_; ++j) {
                takes_ = s[i + j] == word[j];
            }
        }
    }

    function _callEveryFunctionOf(string memory name) internal {
        address deployed = deployCode(string.concat(name, ".sol:", name));
        string memory json = vm.readFile(_artifactOf(name));
        string[] memory signatures = vm.parseJsonKeys(json, ".methodIdentifiers");
        (string[] memory readers,) = ArtifactAbi.functions(json);
        for (uint256 i; i < signatures.length; ++i) {
            bytes32 nameHash = _nameOf(signatures[i]);
            bool reads;
            for (uint256 j; j < readers.length && !reads; ++j) {
                reads = keccak256(bytes(readers[j])) == nameHash;
            }
            (bool ok, bytes memory ret) =
                deployed.call{ gas: CALL_GAS }(GenericCalldata.encode(signatures[i], 0, deployed, address(this)));
            ++called;
            if (reads || _takesStorage(signatures[i])) continue;
            ++refused;
            if (ok || ret.length != 0) unprotected = string.concat(unprotected, name, ".", signatures[i], " ");
        }
    }

    function test_directCall_everyStateChangingEntryOfEveryLinkedLibraryRevertsAndNoCallWritesAnything() public {
        if (isPinnedBuild()) vm.skip(true, PINNED_BUILD_KEEPS_NO_LINK_REFERENCE);
        assertGe(libraries.length, 30, "the libraries the pair, its views and the factory link, and theirs");

        vm.recordLogs();
        vm.startStateDiffRecording();
        for (uint256 i; i < libraries.length; ++i) {
            uint256 mark;
            assembly ("memory-safe") {
                mark := mload(0x40)
            }
            _callEveryFunctionOf(libraries[i]);
            assembly {
                mstore(0x40, mark)
            }
        }
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        assertEq(unprotected, "", "a state-changing library entry a direct call can run");
        assertGe(refused, 80, "the state-changing entries were called");
        assertGt(called, refused, "the view entries were called too");
        uint256 writes;
        for (uint256 i; i < accesses.length; ++i) {
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                if (accesses[i].storageAccesses[j].isWrite) ++writes;
            }
        }
        assertEq(writes, 0, "a direct call wrote storage");
        assertEq(vm.getRecordedLogs().length, 0, "a direct call logged");
    }

    function test_directCall_theSetterLibrariesRefuseTheEntriesThePairGatesBehindItsFactory() public {
        address setters = deployCode("UniPoolPairSetters.sol:UniPoolPairSetters");
        address marketSetters = deployCode("UniPoolPairMarketSetters.sol:UniPoolPairMarketSetters");
        bytes[6] memory calls = [
            abi.encodeWithSignature("setFeeCollector(address)", address(this)),
            abi.encodeWithSignature("setBorrowLimitBps(uint16)", uint16(1)),
            abi.encodeWithSignature("setTickBuffer(int16)", int16(1)),
            abi.encodeWithSignature("announceParams()"),
            abi.encodeWithSignature("setPaused(uint64,bool)", uint64(1), true),
            abi.encodeWithSignature("setPriceDecay(uint64)", uint64(1))
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = (i < 4 ? setters : marketSetters).call(calls[i]);
            assertFalse(ok, "a setter ran on its library's own storage");
            assertEq(ret.length, 0, "the library's call protection reverts with no data");
        }
    }
}
