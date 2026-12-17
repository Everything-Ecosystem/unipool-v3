// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolQuoter } from "../src/UniPoolQuoter.sol";
import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolQuoter } from "../src/interfaces/IUniPoolQuoter.sol";

/**
 * @title DeployQuoter
 * @notice Deploys a new {UniPoolQuoter} proxy against an existing factory. Later versions are upgrades of this
 * proxy ({DeployQuoterImpl} then `upgradeToAndCall`), not redeployments.
 */
contract DeployQuoter is Script {
    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolQuoter} proxy.
     * @param owner The owner of the quoter (upgrades).
     * @param factory The existing {UniPoolFactory} proxy.
     * @return quoter_ The new quoter proxy.
     */
    function run(address owner, IUniPoolFactory factory) external returns (IUniPoolQuoter quoter_) {
        utils.cleanAndBuildContracts("script/05_DeployQuoter.s.sol");
        // simulation-only deployment: forces the script to link the artifact (deploying its external
        // libraries in this run) so the Upgrades library can resolve its bytecode
        new UniPoolQuoter();

        Options memory opts;
        // the quoter delegates to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";

        vm.startBroadcast(msg.sender);
        quoter_ = IUniPoolQuoter(
            Upgrades.deployUUPSProxy(
                "UniPoolQuoter.sol", abi.encodeCall(IUniPoolQuoter.initialize, (owner, factory)), opts
            )
        );
        vm.stopBroadcast();
    }
}
