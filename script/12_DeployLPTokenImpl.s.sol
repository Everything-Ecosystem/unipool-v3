// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

/**
 * @title DeployLPTokenImpl
 * @notice Deploys a new {UniPoolLPToken} implementation. The beacon switch is executed separately by the
 * owner (e.g. the Safe) via `upgradeTo` with the address returned here, upgrading every pair's LP token at once.
 */
contract DeployLPTokenImpl is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolLPToken} implementation.
     * @param referenceBuildInfoDir Build info of the deployed sources to compare the storage layout
     * against; empty skips the comparison.
     * @param referenceContract The reference contract, as `<referenceBuildInfoDir name>:UniPoolLPToken`.
     * @return lpTokenImpl_ The new LP-token implementation, for `beacon.upgradeTo`.
     */
    function run(string calldata referenceBuildInfoDir, string calldata referenceContract)
        external
        returns (address lpTokenImpl_)
    {
        utils.cleanAndBuildContracts("script/12_DeployLPTokenImpl.s.sol");

        Options memory opts;

        vm.startBroadcast(msg.sender);
        if (bytes(referenceBuildInfoDir).length == 0) {
            lpTokenImpl_ = Upgrades.deployImplementation("UniPoolLPToken.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            lpTokenImpl_ = Upgrades.prepareUpgrade("UniPoolLPToken.sol", opts);
        }
        vm.stopBroadcast();
    }
}
