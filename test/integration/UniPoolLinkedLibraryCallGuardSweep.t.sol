// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { PINNED_BUILD_KEEPS_NO_LINK_REFERENCE, isPinnedBuild } from "../utils/PinnedLibraries.sol";

contract UniPoolLinkedLibraryCallGuardSweepTest is Test {
    uint256 internal constant CALL_GAS = 30_000_000;
    uint256 internal constant ARGS_BYTES = 32 * 64;
    address internal constant COPY_BASE = address(0xC0DE0000);

    struct Library {
        string name;
        string artifact;
        address at;
    }

    struct Tally {
        uint256 libraries;
        uint256 guarded;
        uint256 shownByTheCopy;
        uint256 open;
    }

    Library[] internal _libs;
    uint256 internal _copies;

    function setUp() public {
        if (isPinnedBuild()) vm.skip(true, PINNED_BUILD_KEEPS_NO_LINK_REFERENCE);
    }

    function test_directCall_everyLibraryThePairLinksRefusesEachStateChangingFunction() public {
        _collect(type(UniPoolPair).creationCode);
        _collect(type(UniPoolPairViews).creationCode);
        Tally memory t = _sweep();
        assertEq(t.libraries, 36, "the pair and its views link 36 libraries, transitively");
        assertEq(t.guarded, 94, "94 state-changing library functions refuse a direct call");
        assertEq(t.shownByTheCopy, 94, "each refusal is the guard's: the same code at another address passes it");
        assertEq(t.open, 109, "the 109 view functions answer a direct call as a delegatecall would");
    }

    function test_directCall_everyLibraryTheFactoryAndRouterLinkRefusesEachStateChangingFunction() public {
        _collect(type(UniPoolFactory).creationCode);
        _collect(type(UniPoolRouter).creationCode);
        Tally memory t = _sweep();
        assertEq(t.libraries, 5, "the factory and the router link five libraries");
        assertEq(t.guarded, 39, "39 state-changing library functions refuse a direct call");
        assertEq(
            t.shownByTheCopy,
            37,
            "the guard's refusal is told apart for all but swapFromInputs and handleMorphoFlashCallback, whose empty bytes fail to decode"
        );
        assertEq(t.open, 1, "their one view function answers a direct call");
    }

    function test_linkedLibraries_ofThePairAreTheThirtySixDeployedSeams() public {
        _collect(type(UniPoolPair).creationCode);
        _collect(type(UniPoolPairViews).creationCode);
        string[36] memory expected = [
            "CryptoSwapMath",
            "UniPoolPairAvailability",
            "UniPoolPairBorrow",
            "UniPoolPairBorrowSingle",
            "UniPoolPairBurn",
            "UniPoolPairClaim",
            "UniPoolPairEffectiveState",
            "UniPoolPairFees",
            "UniPoolPairFlash",
            "UniPoolPairFlip",
            "UniPoolPairGetters",
            "UniPoolPairIntents",
            "UniPoolPairLend",
            "UniPoolPairLimitOrder",
            "UniPoolPairLimitOrderExit",
            "UniPoolPairLiquidate",
            "UniPoolPairLiquidateCommit",
            "UniPoolPairLiquidatePreview",
            "UniPoolPairMarketSetters",
            "UniPoolPairMint",
            "UniPoolPairMoveLoan",
            "UniPoolPairPriceEma",
            "UniPoolPairRamp",
            "UniPoolPairRepay",
            "UniPoolPairRepeg",
            "UniPoolPairSetters",
            "UniPoolPairState",
            "UniPoolPairSupply",
            "UniPoolPairSurplus",
            "UniPoolPairSwap",
            "UniPoolPairSwapFencePreview",
            "UniPoolPairSweep",
            "UniPoolPairSweepInverse",
            "UniPoolPairSweepPlan",
            "UniPoolPairTicks",
            "UniPoolPairTransferLoan"
        ];
        assertEq(_libs.length, expected.length, "no library is linked beyond the listed seams");
        for (uint256 i; i < expected.length; ++i) {
            assertTrue(_indexOf(expected[i]) != type(uint256).max, expected[i]);
            assertGt(_libs[_indexOf(expected[i])].at.code.length, 0, expected[i]);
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

    function _sweep() internal returns (Tally memory t_) {
        t_.libraries = _libs.length;
        for (uint256 i; i < _libs.length; ++i) {
            Library memory lib = _libs[i];
            string memory json = vm.readFile(lib.artifact);
            string[] memory views = _abiFunctionNames(json);
            string[] memory signatures = vm.parseJsonKeys(json, ".methodIdentifiers");
            for (uint256 k; k < signatures.length; ++k) {
                bytes memory data = abi.encodePacked(bytes4(keccak256(bytes(signatures[k]))), new bytes(ARGS_BYTES));
                string memory label = string.concat(lib.name, ".", signatures[k]);
                address copy = _freshCopy(lib.at);
                if (_isView(lib.name, _nameOf(signatures[k]), views)) {
                    _assertAnswersLikeADelegatecall(lib.at, copy, data, label);
                    ++t_.open;
                } else {
                    if (_assertGuarded(lib.at, copy, data, label)) ++t_.shownByTheCopy;
                    ++t_.guarded;
                }
            }
        }
    }

    function _freshCopy(address lib) internal returns (address copy_) {
        copy_ = address(uint160(COPY_BASE) + uint160(++_copies));
        vm.etch(copy_, lib.code);
    }

    function _assertGuarded(address lib, address copy, bytes memory data, string memory label)
        internal
        returns (bool shown_)
    {
        (bool ok, bytes memory ret) = lib.call{ gas: CALL_GAS }(data);
        assertFalse(ok, string.concat(label, ": a direct call is refused"));
        assertEq(ret.length, 0, string.concat(label, ": by the library call guard"));
        (bool okCopy, bytes memory retCopy) = copy.call{ gas: CALL_GAS }(data);
        shown_ = okCopy || retCopy.length > 0;
    }

    function _assertAnswersLikeADelegatecall(address lib, address copy, bytes memory data, string memory label)
        internal
    {
        (bool ok, bytes memory ret) = lib.call{ gas: CALL_GAS }(data);
        (bool okCopy, bytes memory retCopy) = copy.call{ gas: CALL_GAS }(data);
        assertEq(ok, okCopy, string.concat(label, ": no guard on a view"));
        assertEq(ret, retCopy, string.concat(label, ": no guard on a view"));
    }

    function _isView(string memory lib, string memory name, string[] memory abiNames) internal pure returns (bool) {
        for (uint256 i; i < abiNames.length; ++i) {
            if (_eq(abiNames[i], name)) return true;
        }
        string[27] memory storageViews = [
            "UniPoolPairClaim.orderEscrowPayoutBase",
            "UniPoolPairClaim.sweepBudgets",
            "UniPoolPairClaim.roundingSurplus",
            "UniPoolPairClaim.freeReserveAfterFills",
            "UniPoolPairClaim.frontableCeiling",
            "UniPoolPairClaim.lentExitPaysCash",
            "UniPoolPairFees.swapFeePips",
            "UniPoolPairFees.fillFeeSnapshot",
            "UniPoolPairFees.grossForNet",
            "UniPoolPairFees.validateSpreads",
            "UniPoolPairPriceEma.previewBand",
            "UniPoolPairPriceEma.lendingTicks",
            "UniPoolPairPriceEma.spotWad",
            "UniPoolPairPriceEma.spotWadAndD",
            "UniPoolPairPriceEma.spotWadAt",
            "UniPoolPairPriceEma.spotWadAndDAt",
            "UniPoolPairPriceEma.previewSpotPriceWad",
            "UniPoolPairPriceEma.previewInvariantD",
            "UniPoolPairPriceEma.projectedSolve",
            "UniPoolPairPriceEma.spreadWithinTolerance",
            "UniPoolPairPriceEma.committedStatus",
            "UniPoolPairRamp.currentAGammaAndD",
            "UniPoolPairSweepInverse.quoteSweep",
            "UniPoolPairSweepInverse.quoteSweepIn",
            "UniPoolPairSweepInverse.quoteFillAtTick",
            "UniPoolPairSweepPlan.planSplit",
            "UniPoolPairSweepPlan.planInverse"
        ];
        string memory qualified = string.concat(lib, ".", name);
        for (uint256 i; i < storageViews.length; ++i) {
            if (_eq(storageViews[i], qualified)) return true;
        }
        return false;
    }

    function _abiFunctionNames(string memory json) internal view returns (string[] memory names_) {
        uint256 entries = _abiLength(json);
        string[] memory found = new string[](entries);
        uint256 n;
        for (uint256 i; i < entries; ++i) {
            string memory name = _functionNameAt(json, i);
            if (bytes(name).length != 0) found[n++] = name;
        }
        names_ = new string[](n);
        for (uint256 i; i < n; ++i) {
            names_[i] = found[i];
        }
    }

    function _abiLength(string memory json) internal view returns (uint256 entries_) {
        while (vm.keyExistsJson(json, _abiEntry(entries_))) ++entries_;
    }

    function _functionNameAt(string memory json, uint256 i) internal pure returns (string memory name_) {
        string memory entry = _abiEntry(i);
        if (_eq(vm.parseJsonString(json, string.concat(entry, ".type")), "function")) {
            name_ = vm.parseJsonString(json, string.concat(entry, ".name"));
        }
    }

    function _abiEntry(uint256 i) internal pure returns (string memory entry_) {
        entry_ = string.concat(".abi[", vm.toString(i), "]");
    }

    function _indexOf(string memory name) internal view returns (uint256) {
        for (uint256 i; i < _libs.length; ++i) {
            if (_eq(_libs[i].name, name)) return i;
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

    function _nameOf(string memory signature) internal pure returns (string memory) {
        bytes memory b = bytes(signature);
        uint256 n;
        while (b[n] != "(") ++n;
        bytes memory out = new bytes(n);
        for (uint256 i; i < n; ++i) {
            out[i] = b[i];
        }
        return string(out);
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

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
