// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

/**
 * @title DeploySupplyTokenImpl
 * @notice Deploys a new {UniPoolSupplyToken} implementation. The beacon switch is executed separately by the
 * owner (e.g. the Safe) via `upgradeTo` with the address returned here, upgrading every supply satellite of
 * every pair at once.
 */
contract DeploySupplyTokenImpl is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolSupplyToken} implementation.
     * @param referenceBuildInfoDir Build info of the deployed sources to compare the storage layout
     * against; empty skips the comparison.
     * @param referenceContract The reference contract, as `<referenceBuildInfoDir name>:UniPoolSupplyToken`.
     * @return supplyTokenImpl_ The new supply-token implementation, for `beacon.upgradeTo`.
     */
    function run(string calldata referenceBuildInfoDir, string calldata referenceContract)
        external
        returns (address supplyTokenImpl_)
    {
        utils.cleanAndBuildContracts("script/09_DeploySupplyTokenImpl.s.sol");

        Options memory opts;

        vm.startBroadcast(msg.sender);
        if (bytes(referenceBuildInfoDir).length == 0) {
            supplyTokenImpl_ = Upgrades.deployImplementation("UniPoolSupplyToken.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            supplyTokenImpl_ = Upgrades.prepareUpgrade("UniPoolSupplyToken.sol", opts);
        }
        vm.stopBroadcast();
    }
}
