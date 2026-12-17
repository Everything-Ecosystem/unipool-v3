// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PINNED_BUILD_KEEPS_NO_LINK_REFERENCE, isPinnedBuild } from "../utils/PinnedLibraries.sol";
import { GenericCalldata } from "./UniPoolPairBatchSettledPreambleAbi.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract ForeignPairShell {
    function run(address target, bytes calldata data) external returns (bool ok_, bytes memory ret_) {
        (ok_, ret_) = target.delegatecall(data);
    }
}

contract UniPoolLibraryForeignShellSweepTest is UniPoolPairFillFixture {
    uint256 internal constant CALL_GAS = 5_000_000;
    bytes32 internal constant PAIR_MAIN_SLOT = 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00;
    address internal constant NEW_COLLECTOR = address(0xC011EC7F);

    struct Library {
        string name;
        string artifact;
        address at;
    }

    struct Sweep {
        uint256 calls;
        uint256 ran;
        uint256 shellWrites;
        uint256 foreignWrites;
        uint256 foreignLogs;
    }

    Library[] internal _libs;
    ForeignPairShell internal shell;

    function setUp() public override {
        if (isPinnedBuild()) vm.skip(true, PINNED_BUILD_KEEPS_NO_LINK_REFERENCE);
        super.setUp();
        shell = new ForeignPairShell();
        _collect(type(UniPoolPair).creationCode);
        _collect(type(UniPoolPairViews).creationCode);
        _collect(type(UniPoolFactory).creationCode);
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _libraryAt(string memory name) internal view returns (address at_) {
        uint256 i = _indexOf(name);
        assertTrue(i != type(uint256).max, name);
        at_ = _libs[i].at;
    }

    function _tally(Vm.AccountAccess[] memory accesses, Vm.Log[] memory logs, Sweep memory t) internal view {
        for (uint256 i; i < accesses.length; ++i) {
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                Vm.StorageAccess memory access = accesses[i].storageAccesses[j];
                if (!access.isWrite) continue;
                if (access.account == address(shell)) ++t.shellWrites;
                else ++t.foreignWrites;
            }
        }
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(shell)) ++t.foreignLogs;
        }
    }

    function _runEverywhere(Sweep memory t) internal {
        for (uint256 i; i < _libs.length; ++i) {
            uint256 mark;
            assembly ("memory-safe") {
                mark := mload(0x40)
            }
            string[] memory signatures = vm.parseJsonKeys(vm.readFile(_libs[i].artifact), ".methodIdentifiers");
            for (uint256 k; k < signatures.length; ++k) {
                _runOnce(_libs[i].at, GenericCalldata.encode(signatures[k], 0, address(shell), address(shell)), t);
                if (_plainAbi(signatures[k])) {
                    _runOnce(_libs[i].at, GenericCalldata.encode(signatures[k], 1, address(shell), address(shell)), t);
                }
            }
            assembly {
                mstore(0x40, mark)
            }
        }
    }

    function _runOnce(address lib, bytes memory data, Sweep memory t) internal {
        (bool ok, bytes memory ret) =
            address(shell).call{ gas: CALL_GAS }(abi.encodeCall(ForeignPairShell.run, (lib, data)));
        ++t.calls;
        if (ok && ret.length >= 64 && abi.decode(ret, (bool))) ++t.ran;
    }

    function test_delegatecall_everyEntryOfEveryLinkedLibraryFromAForeignShell_writesTheShellAlone() public {
        assertGe(_libs.length, 36, "the libraries the pair, its views and the factory link, transitively");
        bytes32 pairState = keccak256(abi.encode(_v().getFeeCollector(), _v().getPausedMask(), _v().getLPSupply()));

        Sweep memory t;
        vm.recordLogs();
        vm.startStateDiffRecording();
        _runEverywhere(t);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        _tally(accesses, vm.getRecordedLogs(), t);

        assertGe(t.calls, 300, "every entry was delegatecalled, the plain-ABI ones under a second argument profile");
        assertGt(t.ran, 0, "the library call guard lets a foreign delegatecall run");
        assertGt(t.shellWrites, 0, "what ran wrote the shell's own storage");
        assertEq(t.foreignWrites, 0, "a foreign delegatecall wrote storage outside the shell");
        assertEq(t.foreignLogs, 0, "a foreign delegatecall logged from outside the shell");
        assertEq(
            keccak256(abi.encode(_v().getFeeCollector(), _v().getPausedMask(), _v().getLPSupply())),
            pairState,
            "the live pair is untouched"
        );
    }

    function test_delegatecall_thePairSetterFromAForeignShell_setsTheShellsCollectorAndNotThePairs() public {
        address setters = _libraryAt("UniPoolPairSetters");
        address before = _v().getFeeCollector();

        vm.recordLogs();
        vm.startStateDiffRecording();
        (bool ok,) = shell.run(setters, abi.encodeWithSignature("setFeeCollector(address)", NEW_COLLECTOR));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(ok, "the setter carries no gate of its own: the gate is the pair's onlyFactory");
        Sweep memory t;
        _tally(accesses, logs, t);
        assertGt(t.shellWrites, 0, "the setter wrote the shell's storage");
        assertEq(t.foreignWrites, 0, "the setter wrote nothing else");
        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].emitter, address(shell), "the event is the shell's");
        assertEq(logs[0].topics[0], IUniPoolPairCore.FeeCollectorUpdated.selector, "the collector event");
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(NEW_COLLECTOR))), "naming the shell's new collector");
        assertEq(_v().getFeeCollector(), before, "the live pair keeps its collector");
        assertEq(vm.load(setters, PAIR_MAIN_SLOT), bytes32(0), "the library's own storage stays empty");
    }

    function test_delegatecall_theFactorySetterFromAForeignShell_isRefusedByThePairItNames() public {
        address factorySetters = _libraryAt("UniPoolFactorySetters");
        address pairBefore = _v().getFeeCollector();
        address factoryBefore = factory.getFeeCollector();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _v();

        (bool ok, bytes memory ret) = shell.run(
            factorySetters, abi.encodeWithSignature("setFeeCollector(address,IUniPoolPair[])", NEW_COLLECTOR, pairs)
        );

        assertFalse(ok, "the pair refuses a shell that is not its factory");
        assertEq(ret, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairUnauthorized.selector), "by its onlyFactory");
        assertEq(_v().getFeeCollector(), pairBefore, "the live pair keeps its collector");
        assertEq(factory.getFeeCollector(), factoryBefore, "the live factory keeps its default");
    }

    function _plainAbi(string memory signature) internal pure returns (bool plain_) {
        bytes memory s = bytes(signature);
        uint256 open;
        while (s[open] != "(") {
            ++open;
        }
        plain_ = true;
        for (uint256 i = open; i < s.length && plain_; ++i) {
            plain_ = !(s[i] >= "A" && s[i] <= "Z") && s[i] != " ";
        }
    }

    function _collect(bytes memory creationCode) internal {
        string memory path = vm.getArtifactPathByCode(creationCode);
        _walk(path, creationCode, ".bytecode.linkReferences");
    }

    function _walk(string memory path, bytes memory code, string memory refsKey) internal {
        string memory json = vm.readFile(path);
        string memory outDir = _parent(_parent(path));
        string[] memory sources = vm.parseJsonKeys(json, refsKey);
        for (uint256 i; i < sources.length; ++i) {
            string memory sourceKey = string.concat(refsKey, "['", sources[i], "']");
            string[] memory names = vm.parseJsonKeys(json, sourceKey);
            for (uint256 j; j < names.length; ++j) {
                if (_indexOf(names[j]) != type(uint256).max) continue;
                uint256 start = vm.parseJsonUint(json, string.concat(sourceKey, ".", names[j], "[0].start"));
                address at = _addressAt(code, start);
                string memory artifact = string.concat(outDir, "/", _base(sources[i]), "/", names[j], ".json");
                _libs.push(Library({ name: names[j], artifact: artifact, at: at }));
                _walk(artifact, at.code, ".deployedBytecode.linkReferences");
            }
        }
    }

    function _indexOf(string memory name) internal view returns (uint256) {
        for (uint256 i; i < _libs.length; ++i) {
            if (keccak256(bytes(_libs[i].name)) == keccak256(bytes(name))) return i;
        }
        return type(uint256).max;
    }

    function _addressAt(bytes memory code, uint256 start) internal pure returns (address at_) {
        uint160 v;
        for (uint256 i; i < 20; ++i) {
            v = (v << 8) | uint160(uint8(code[start + i]));
        }
        at_ = address(v);
    }

    function _parent(string memory path) internal pure returns (string memory) {
        bytes memory b = bytes(path);
        uint256 n = b.length;
        while (n > 0 && b[n - 1] != "/") --n;
        bytes memory out = new bytes(n - 1);
        for (uint256 i; i < n - 1; ++i) {
            out[i] = b[i];
        }
        return string(out);
    }

    function _base(string memory path) internal pure returns (string memory) {
        bytes memory b = bytes(path);
        uint256 n = b.length;
        while (n > 0 && b[n - 1] != "/") --n;
        bytes memory out = new bytes(b.length - n);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[n + i];
        }
        return string(out);
    }
}
