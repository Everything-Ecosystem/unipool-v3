// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Utils } from "./utils/Utils.s.sol";

import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "../src/interfaces/IUniPoolLiquidityPositionManager.sol";

/**
 * @title DeployLiquidityPositionManager
 * @notice Deploys a {UniPoolLiquidityPositionManager} proxy on an existing factory; later versions upgrade it.
 */
contract DeployLiquidityPositionManager is Script {
    /// @notice Permit2 is deployed at the same address on all supported chains.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolLiquidityPositionManager} proxy.
     * @param owner The owner of the manager (upgrades).
     * @param factory The existing {UniPoolFactory} proxy.
     * @return manager_ The new manager proxy.
     */
    function run(address owner, IUniPoolFactory factory) external returns (IUniPoolLiquidityPositionManager manager_) {
        utils.cleanAndBuildContracts("script/15_DeployLiquidityPositionManager.s.sol");

        Options memory opts;

        vm.startBroadcast(msg.sender);
        manager_ = IUniPoolLiquidityPositionManager(
            Upgrades.deployUUPSProxy(
                "UniPoolLiquidityPositionManager.sol",
                abi.encodeCall(
                    IUniPoolLiquidityPositionManager.initialize, (owner, factory, IAllowanceTransfer(PERMIT2))
                ),
                opts
            )
        );
        vm.stopBroadcast();
    }
}
