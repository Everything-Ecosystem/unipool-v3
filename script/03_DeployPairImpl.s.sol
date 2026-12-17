// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolPair } from "../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../src/UniPoolPairViews.sol";

/**
 * @title DeployPairImpl
 * @notice Deploys a new {UniPoolPair} implementation and the {UniPoolPairViews} satellite it serves its views
 * from. The beacon switch is executed separately by the owner (e.g. the Safe) via `upgradeTo` with the address
 * returned here, upgrading every pair at once.
 */
contract DeployPairImpl is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolPair} implementation.
     * @param referenceBuildInfoDir Build info of the deployed sources to compare the storage layout
     * against; empty skips the comparison.
     * @param referenceContract The reference contract, as `<referenceBuildInfoDir name>:UniPoolPair`.
     * @return pairImpl_ The new pair implementation, for `beacon.upgradeTo`.
     */
    function run(string calldata referenceBuildInfoDir, string calldata referenceContract)
        external
        returns (address pairImpl_)
    {
        utils.cleanAndBuildContracts("script/03_DeployPairImpl.s.sol");
        // simulation-only deployment: forces the script to link the artifact (deploying its external
        // libraries in this run) so the Upgrades library can resolve its bytecode
        new UniPoolPair(address(new UniPoolPairViews()));

        Options memory opts;
        // the pair delegates to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";

        vm.startBroadcast(msg.sender);
        opts.constructorData = abi.encode(address(new UniPoolPairViews()));
        if (bytes(referenceBuildInfoDir).length == 0) {
            pairImpl_ = Upgrades.deployImplementation("UniPoolPair.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            pairImpl_ = Upgrades.prepareUpgrade("UniPoolPair.sol", opts);
        }
        vm.stopBroadcast();
    }
}
