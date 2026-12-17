// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolQuoter } from "../src/UniPoolQuoter.sol";

/**
 * @title DeployQuoterImpl
 * @notice Deploys a new {UniPoolQuoter} implementation. The proxy switch is executed separately by the owner
 * (e.g. the Safe) via `upgradeToAndCall` with the address returned here.
 */
contract DeployQuoterImpl is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolQuoter} implementation.
     * @param referenceBuildInfoDir Build info of the deployed sources to compare the storage layout
     * against; empty skips the comparison.
     * @param referenceContract The reference contract, as `<referenceBuildInfoDir name>:UniPoolQuoter`.
     * @return quoterImpl_ The new quoter implementation, for `upgradeToAndCall`.
     */
    function run(string calldata referenceBuildInfoDir, string calldata referenceContract)
        external
        returns (address quoterImpl_)
    {
        utils.cleanAndBuildContracts("script/11_DeployQuoterImpl.s.sol");
        // simulation-only deployment: forces the script to link the artifact (deploying its external
        // libraries in this run) so the Upgrades library can resolve its bytecode
        new UniPoolQuoter();

        Options memory opts;
        // the quoter delegates to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";

        vm.startBroadcast(msg.sender);
        if (bytes(referenceBuildInfoDir).length == 0) {
            quoterImpl_ = Upgrades.deployImplementation("UniPoolQuoter.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            quoterImpl_ = Upgrades.prepareUpgrade("UniPoolQuoter.sol", opts);
        }
        vm.stopBroadcast();
    }
}
