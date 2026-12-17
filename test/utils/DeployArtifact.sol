// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { ERC1967Proxy } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Proxy.sol";
import { BeaconProxy } from "@openzeppelin-contracts-5/proxy/beacon/BeaconProxy.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolLPToken } from "../../src/UniPoolLPToken.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { UniPoolCapacityModelCurve } from "../../src/models/UniPoolCapacityModelCurve.sol";
import { isPinnedBuild, pinnedArtifacts, pinnedCreationCode, placePinnedLibraries } from "./PinnedLibraries.sol";

Vm constant ARTIFACT_VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

/// @notice Deploys a contract from the artifact the build wrote for it, with `create` from the caller: the deployer,
/// its nonce and the address are those of `new`, and the creation code stays out of the caller's own bytecode.
/// @param artifact The artifact, as `<source path>:<contract>`. A build of the caller's file alone writes it only
/// when that file's imports reach the artifact's source.
/// @param args The ABI-encoded constructor arguments.
/// @return deployed_ The deployed contract.
function deployArtifact(string memory artifact, bytes memory args) returns (address deployed_) {
    bytes memory code = abi.encodePacked(artifactCreationCode(artifact), args);
    assembly ("memory-safe") {
        deployed_ := create(0, add(code, 0x20), mload(code))
        // a constructor's revert data, bubbled as `new` bubbles it
        if iszero(deployed_) {
            let data := mload(0x40)
            returndatacopy(data, 0, returndatasize())
            revert(data, returndatasize())
        }
    }
}

/// @notice The creation code `deployArtifact` deploys, which is also the one a deployed contract embeds for a contract
/// it creates itself: a test that predicts such an address hashes this, where `type(C).creationCode` is the running
/// test's own copy. Forge hands it out by name from the running test's build. Under the pinned build
/// (test/utils/PinnedLibraries.sol) that would be the legacy twin of a contract of src/, dependencies/ or
/// test/harness/: there it is the via-IR one of that build, and the libraries are placed first.
/// @param artifact The artifact, as `<source path>:<contract>`.
/// @return code_ The creation code, without constructor arguments.
function artifactCreationCode(string memory artifact) returns (bytes memory code_) {
    if (
        !isPinnedBuild()
            || (ARTIFACT_VM.indexOf(artifact, "src/") != 0
                && ARTIFACT_VM.indexOf(artifact, "dependencies/") != 0
                && ARTIFACT_VM.indexOf(artifact, "test/harness/") != 0)
    ) return ARTIFACT_VM.getCode(artifact);
    placePinnedLibraries();
    code_ = pinnedCreationCode(pinnedArtifacts(), artifact);
}

function deployUniPoolFactory() returns (UniPoolFactory factory_) {
    factory_ = UniPoolFactory(deployArtifact("src/UniPoolFactory.sol:UniPoolFactory", ""));
}

function deployUniPoolPairViews() returns (UniPoolPairViews views_) {
    views_ = UniPoolPairViews(deployArtifact("src/UniPoolPairViews.sol:UniPoolPairViews", ""));
}

function deployUniPoolPair(address views) returns (UniPoolPair pair_) {
    pair_ = UniPoolPair(deployArtifact("src/UniPoolPair.sol:UniPoolPair", abi.encode(views)));
}

function deployUniPoolLPToken() returns (UniPoolLPToken token_) {
    token_ = UniPoolLPToken(deployArtifact("src/UniPoolLPToken.sol:UniPoolLPToken", ""));
}

function deployUniPoolSupplyToken() returns (UniPoolSupplyToken token_) {
    token_ = UniPoolSupplyToken(deployArtifact("src/UniPoolSupplyToken.sol:UniPoolSupplyToken", ""));
}

function deployUniPoolCapacityModelCurve() returns (UniPoolCapacityModelCurve model_) {
    model_ = UniPoolCapacityModelCurve(
        deployArtifact("src/models/UniPoolCapacityModelCurve.sol:UniPoolCapacityModelCurve", "")
    );
}

function deployUpgradeableBeacon(address implementation, address owner) returns (UpgradeableBeacon beacon_) {
    beacon_ = UpgradeableBeacon(
        deployArtifact(
            "dependencies/@openzeppelin-contracts-5.4.0/proxy/beacon/UpgradeableBeacon.sol:UpgradeableBeacon",
            abi.encode(implementation, owner)
        )
    );
}

function deployBeaconProxy(address beacon, bytes memory data) returns (BeaconProxy proxy_) {
    proxy_ = BeaconProxy(
        payable(deployArtifact(
                "dependencies/@openzeppelin-contracts-5.4.0/proxy/beacon/BeaconProxy.sol:BeaconProxy",
                abi.encode(beacon, data)
            ))
    );
}

function beaconProxyCreationCode() returns (bytes memory code_) {
    code_ = artifactCreationCode("dependencies/@openzeppelin-contracts-5.4.0/proxy/beacon/BeaconProxy.sol:BeaconProxy");
}

function deployERC1967Proxy(address implementation, bytes memory data) returns (ERC1967Proxy proxy_) {
    proxy_ = ERC1967Proxy(
        payable(deployArtifact(
                "dependencies/@openzeppelin-contracts-5.4.0/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy",
                abi.encode(implementation, data)
            ))
    );
}
