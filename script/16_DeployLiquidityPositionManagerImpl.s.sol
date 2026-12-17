// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

/**
 * @title DeployLiquidityPositionManagerImpl
 * @notice Deploys a {UniPoolLiquidityPositionManager} implementation; the owner then calls `upgradeToAndCall`.
 */
contract DeployLiquidityPositionManagerImpl is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolLiquidityPositionManager} implementation.
     * @param referenceBuildInfoDir The deployed sources' build info to check the storage layout against; empty skips.
     * @param referenceContract The reference contract, as `<build info dir name>:UniPoolLiquidityPositionManager`.
     * @return managerImpl_ The new manager implementation, for `upgradeToAndCall`.
     */
    function run(string calldata referenceBuildInfoDir, string calldata referenceContract)
        external
        returns (address managerImpl_)
    {
        utils.cleanAndBuildContracts("script/16_DeployLiquidityPositionManagerImpl.s.sol");

        Options memory opts;

        vm.startBroadcast(msg.sender);
        if (bytes(referenceBuildInfoDir).length == 0) {
            managerImpl_ = Upgrades.deployImplementation("UniPoolLiquidityPositionManager.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            managerImpl_ = Upgrades.prepareUpgrade("UniPoolLiquidityPositionManager.sol", opts);
        }
        vm.stopBroadcast();
    }
}
