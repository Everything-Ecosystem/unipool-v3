// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { ArtifactAbi } from "../utils/ArtifactAbi.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { deployUniPoolPair, deployUniPoolPairViews } from "../utils/DeployArtifact.sol";
import { GenericCalldata } from "./UniPoolPairBatchSettledPreambleAbi.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairViewsSatelliteTest is UniPoolPairFillFixture {
    uint256 internal constant PROFILES = 4;
    uint256 internal constant CALL_GAS = 30_000_000;

    address internal stranger = address(0x57A6);

    IUniPoolPair internal views;
    IUniPoolPairViews internal satellite;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        satellite = IUniPoolPairViews(address(deployUniPoolPairViews()));
    }

    function _artifactOf(bytes memory creationCode) internal view returns (string memory json_) {
        string memory path = vm.getArtifactPathByCode(creationCode);
        json_ = vm.readFile(path);
        assertTrue(BuildArtifact.sameCode(vm.parseJsonString(json_, ".bytecode.object"), creationCode), path);
    }

    function _viewSignatures() internal view returns (string[] memory signatures_) {
        signatures_ = BuildArtifact.signatures(type(UniPoolPairViews).creationCode, address(satellite).code);
    }

    function _doorSignatures() internal returns (string[] memory signatures_) {
        signatures_ = BuildArtifact.signatures(
            type(UniPoolPair).creationCode, address(new UniPoolPair(address(satellite))).code
        );
    }

    function _selectorsOf(string[] memory signatures) internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](signatures.length);
        for (uint256 i; i < signatures.length; ++i) {
            selectors_[i] = bytes4(keccak256(bytes(signatures[i])));
        }
    }

    function _interfaceIdOf(string[] memory signatures) internal pure returns (bytes4 id_) {
        bytes4[] memory selectors = _selectorsOf(signatures);
        for (uint256 i; i < selectors.length; ++i) {
            id_ ^= selectors[i];
        }
    }

    function _same(string memory a, string memory b) internal pure returns (bool same_) {
        same_ = keccak256(bytes(a)) == keccak256(bytes(b));
    }

    function _populate() internal {
        _openToken1Loan(borrower, 5000e18, 6);
        _swapToken0Out(20_000e18);
        _crashToken0In(30_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function test_viewsSatellite_everyFunctionIsViewOrPure() public view {
        string memory json = _artifactOf(type(UniPoolPairViews).creationCode);
        (string[] memory names, string[] memory mutabilities) = ArtifactAbi.functions(json);
        uint256 pureFunctions;
        for (uint256 i; i < names.length; ++i) {
            bool isPure = _same(mutabilities[i], "pure");
            assertTrue(isPure || _same(mutabilities[i], "view"), names[i]);
            if (isPure) ++pureFunctions;
        }
        assertEq(names.length, vm.parseJsonKeys(json, ".methodIdentifiers").length, "every method was read");
        assertEq(pureFunctions, 3, "the two typehashes and supportsInterface are the functions that read no storage");

        string memory metadata = ArtifactAbi.metadata(json);
        assertTrue(ArtifactAbi.has(metadata, '"stateMutability":"view"'), "the metadata spells a mutability this way");
        assertFalse(ArtifactAbi.has(metadata, '"stateMutability":"nonpayable"'), "an entry that can write");
        assertFalse(ArtifactAbi.has(metadata, '"stateMutability":"payable"'), "an entry that takes ether");
        assertFalse(ArtifactAbi.has(metadata, '"type":"fallback"'), "a fallback");
        assertFalse(ArtifactAbi.has(metadata, '"type":"receive"'), "a receive");
    }

    function test_viewsSatellite_servesExactlyTheViewsInterface() public view {
        assertEq(
            bytes32(_interfaceIdOf(_viewSignatures())),
            bytes32(type(IUniPoolPairViews).interfaceId ^ type(IERC165).interfaceId),
            "a satellite function outside the interface, or an interface function it lacks"
        );
    }

    function test_pair_servesExactlyTheCoreInterface() public {
        assertEq(
            bytes32(_interfaceIdOf(_doorSignatures())),
            bytes32(type(IUniPoolPairCore).interfaceId ^ type(IERC5267).interfaceId),
            "a pair function outside the interface, or an interface function it lacks"
        );
    }

    function test_viewsSatellite_noSelectorIsAlsoADoorOfThePair() public {
        string[] memory viewSignatures = _viewSignatures();
        string[] memory doorSignatures = _doorSignatures();
        bytes4[] memory viewSelectors = _selectorsOf(viewSignatures);
        bytes4[] memory doorSelectors = _selectorsOf(doorSignatures);
        string memory shadowed;
        for (uint256 i; i < viewSelectors.length; ++i) {
            for (uint256 j; j < doorSelectors.length; ++j) {
                if (viewSelectors[i] != doorSelectors[j]) continue;
                shadowed = string.concat(shadowed, viewSignatures[i], " = ", doorSignatures[j], " ");
            }
        }
        assertEq(shadowed, "", "a view the pair's own dispatcher answers before the fallback");
        assertGt(viewSelectors.length, 90, "the satellite's whole surface was read");
        assertGt(doorSelectors.length, 60, "the pair's whole surface was read");
    }

    function test_viewsSatellite_everySelectorCalledThroughThePairWritesNothing() public {
        _populate();
        string[] memory signatures = _viewSignatures();
        uint256 balance0 = token0.balanceOf(address(pair));
        uint256 balance1 = token1.balanceOf(address(pair));

        vm.recordLogs();
        vm.startStateDiffRecording();
        uint256 answered;
        for (uint256 i; i < signatures.length; ++i) {
            for (uint256 profile; profile < PROFILES; ++profile) {
                bytes memory data = GenericCalldata.encode(signatures[i], profile, address(pair), stranger);
                vm.prank(stranger);
                (bool ok,) = address(pair).call{ gas: CALL_GAS }(data);
                if (ok) ++answered;
            }
        }
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        uint256 writes;
        uint256 reads;
        for (uint256 i; i < accesses.length; ++i) {
            assertEq(accesses[i].value, 0, "a view moved ether");
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                if (accesses[i].storageAccesses[j].isWrite) ++writes;
                else ++reads;
            }
        }
        assertEq(writes, 0, "a call through the fallback wrote storage");
        assertGt(reads, signatures.length, "the calls ran against the pair's storage");
        assertGt(answered, signatures.length, "the calls reached the satellite's functions");
        assertEq(vm.getRecordedLogs().length, 0, "a call through the fallback logged");
        assertEq(token0.balanceOf(address(pair)), balance0, "token0 moved");
        assertEq(token1.balanceOf(address(pair)), balance1, "token1 moved");
    }

    function test_viewsSatellite_aDirectCallReadsItsOwnEmptyStorage() public {
        _populate();

        (uint256 reserve0, uint256 reserve1) = satellite.getReserves();
        (IERC20 direct0, IERC20 direct1) = satellite.getTokens();
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = satellite.getTickGrid();
        (address supplyToken0, address supplyToken1) = satellite.getSupplyTokens();
        assertEq(reserve0, 0, "reserve0");
        assertEq(reserve1, 0, "reserve1");
        assertEq(address(direct0), address(0), "token0");
        assertEq(address(direct1), address(0), "token1");
        assertEq(lnBase, 0, "lnBase");
        assertEq(minTick, 0, "minTick");
        assertEq(maxTick, 0, "maxTick");
        assertEq(rangeSize, 0, "rangeSize");
        assertEq(supplyToken0, address(0), "supplyToken0");
        assertEq(supplyToken1, address(0), "supplyToken1");
        assertEq(address(satellite.getFactory()), address(0), "factory");
        assertEq(address(satellite.getCapacityModel()), address(0), "capacity model");
        assertEq(satellite.getFeeCollector(), address(0), "fee collector");
        assertEq(satellite.getLPToken(), address(0), "LP token");
        assertEq(satellite.getPausedMask(), 0, "paused mask");
        assertEq(satellite.getLastUpdateTimestamp(), 0, "last update");
        assertEq(satellite.getInterestMultiplier0(), 0, "multiplier0");
        assertEq(satellite.getInterestMultiplier1(), 0, "multiplier1");
        assertEq(satellite.getTotalBorrowed1(), 0, "borrowed1");
        assertEq(LoanId.unwrap(satellite.getNextLoanId()), 0, "next loan id");
        assertEq(satellite.getNextOrderId(), 0, "next order id");
        assertEq(satellite.getLPSupply(), 0, "LP supply");

        (reserve0, reserve1) = views.getReserves();
        (lnBase,,, rangeSize) = views.getTickGrid();
        assertGt(reserve0, 0, "the pair's reserve0 through the fallback");
        assertGt(reserve1, 0, "the pair's reserve1 through the fallback");
        assertGt(lnBase, 0, "the pair's grid through the fallback");
        assertGt(rangeSize, 0, "the pair's range size through the fallback");
        assertEq(address(views.getFactory()), address(factory), "the pair's factory through the fallback");
        assertGt(views.getTotalBorrowed1(), 0, "the pair's debt through the fallback");
    }

    function test_viewsSatellite_thePureFunctionsAnswerADirectCallAsThePairDoes() public view {
        assertEq(satellite.DELEGATION_TYPEHASH(), views.DELEGATION_TYPEHASH(), "delegation typehash");
        assertEq(satellite.ACTION_TYPEHASH(), views.ACTION_TYPEHASH(), "action typehash");
        assertEq(views.ACTION_TYPEHASH(), keccak256("Action(uint8 kind,bytes data)"), "the action type");
        assertTrue(satellite.DELEGATION_TYPEHASH() != bytes32(0), "the delegation type");

        bytes4[5] memory ids = [
            type(IERC165).interfaceId,
            type(IERC5267).interfaceId,
            type(IUniPoolPairCore).interfaceId,
            type(IUniPoolPairViews).interfaceId,
            bytes4(0xffffffff)
        ];
        for (uint256 i; i < ids.length; ++i) {
            assertEq(satellite.supportsInterface(ids[i]), views.supportsInterface(ids[i]), "the same answer");
            assertEq(views.supportsInterface(ids[i]), i < 4, "the four interfaces of a pair and no other");
        }
    }

    function test_fallback_anUnknownSelectorRevertsWithNoDataOnThePairAndOnTheSatellite() public {
        bytes memory unknown = abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1));
        vm.record();

        (bool ok, bytes memory ret) = address(pair).call(unknown);
        assertFalse(ok, "the pair answered a selector nobody serves");
        assertEq(ret.length, 0, "the satellite's own refusal comes back");

        (ok, ret) = address(satellite).call(unknown);
        assertFalse(ok, "the satellite answered a selector it does not serve");
        assertEq(ret.length, 0, "the satellite reverts with no data");

        (ok, ret) = address(pair).call(hex"70a082");
        assertFalse(ok, "the pair answered three bytes of calldata");
        assertEq(ret.length, 0, "calldata shorter than a selector reverts with no data");

        (, bytes32[] memory writes) = vm.accesses(address(pair));
        assertEq(writes.length, 0, "a refused call wrote storage");
    }

    function test_viewsSatellite_aDoorOfThePairCalledOnTheSatelliteReverts() public {
        (bool ok, bytes memory ret) = address(satellite).call(abi.encodeCall(IUniPoolPairCore.updateState, ()));
        assertFalse(ok, "the satellite ran updateState");
        assertEq(ret.length, 0, "updateState");

        (ok, ret) = address(satellite).call(abi.encodeCall(IUniPoolPairCore.setPaused, (1, true)));
        assertFalse(ok, "the satellite ran setPaused");
        assertEq(ret.length, 0, "setPaused");

        (ok, ret) = address(satellite).call(abi.encodeCall(IUniPoolPairCore.DOMAIN_SEPARATOR, ()));
        assertFalse(ok, "the satellite answered the pair's signing domain");
        assertEq(ret.length, 0, "DOMAIN_SEPARATOR");
    }

    function test_fallback_emptyCalldataAndEtherRevert() public {
        vm.deal(address(this), 1 ether);

        (bool ok, bytes memory ret) = address(pair).call("");
        assertFalse(ok, "the pair accepted a call with no calldata");
        assertEq(ret.length, 0, "no calldata");

        (ok,) = address(pair).call{ value: 1 }("");
        assertFalse(ok, "the pair accepted plain ether");

        (ok,) = address(pair).call{ value: 1 }(abi.encodeCall(IUniPoolPairViews.getReserves, ()));
        assertFalse(ok, "the pair accepted ether sent with a view");

        (ok,) = address(pair).call{ value: 1 }(abi.encodeCall(IUniPoolPairCore.updateState, ()));
        assertFalse(ok, "the pair accepted ether sent with a door");

        (ok,) = address(satellite).call{ value: 1 }("");
        assertFalse(ok, "the satellite accepted plain ether");

        assertEq(address(pair).balance, 0, "the pair holds ether");
        assertEq(address(satellite).balance, 0, "the satellite holds ether");
        assertEq(address(this).balance, 1 ether, "the sender lost ether");
    }

    function test_constructor_revertsOnAZeroViewsSatellite() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        deployUniPoolPair(address(0));
    }

    function test_pair_noEntryOfItsAbiIsPayable() public view {
        string memory metadata = ArtifactAbi.metadata(_artifactOf(type(UniPoolPair).creationCode));
        assertTrue(ArtifactAbi.has(metadata, '"stateMutability":"nonpayable"'), "the pair's doors were read");
        assertTrue(ArtifactAbi.has(metadata, '"type":"fallback"'), "the pair's fallback was read");
        assertFalse(ArtifactAbi.has(metadata, '"stateMutability":"payable"'), "a payable entry");
        assertFalse(ArtifactAbi.has(metadata, '"type":"receive"'), "a receive");
    }
}
