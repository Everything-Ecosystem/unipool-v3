// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolFactory } from "../src/UniPoolFactory.sol";

/**
 * @title DeployFactoryImpl
 * @notice Deploys a new {UniPoolFactory} implementation. The proxy switch is executed separately by the
 * owner (e.g. the Safe) via `upgradeToAndCall` with the address returned here.
 */
contract DeployFactoryImpl is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolFactory} implementation.
     * @param referenceBuildInfoDir Build info of the deployed sources to compare the storage layout
     * against; empty skips the comparison.
     * @param referenceContract The reference contract, as `<referenceBuildInfoDir name>:UniPoolFactory`.
     * @return factoryImpl_ The new factory implementation, for `factory.upgradeToAndCall`.
     */
    function run(string calldata referenceBuildInfoDir, string calldata referenceContract)
        external
        returns (address factoryImpl_)
    {
        utils.cleanAndBuildContracts("script/02_DeployFactoryImpl.s.sol");
        // simulation-only deployment: forces the script to link the artifact (deploying its external
        // libraries in this run) so the Upgrades library can resolve its bytecode
        new UniPoolFactory();

        Options memory opts;
        // the factory delegates to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";

        vm.startBroadcast(msg.sender);
        if (bytes(referenceBuildInfoDir).length == 0) {
            factoryImpl_ = Upgrades.deployImplementation("UniPoolFactory.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            factoryImpl_ = Upgrades.prepareUpgrade("UniPoolFactory.sol", opts);
        }
        vm.stopBroadcast();
    }
}
