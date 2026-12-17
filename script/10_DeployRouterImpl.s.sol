// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolRouter } from "../src/UniPoolRouter/UniPoolRouter.sol";
import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../src/interfaces/IUniPoolRouter.sol";

/**
 * @title DeployRouterImpl
 * @notice Deploys a new {UniPoolRouter} implementation, built against the Permit2 and WETH9 the live proxy reports
 * and against its factory, so the switch keeps them; a proxy that runs without a factory is given the one named
 * here. The proxy switch is executed separately by the owner (e.g. the Safe) via `upgradeToAndCall` with the
 * address returned here.
 */
contract DeployRouterImpl is Script {
    /// @notice Thrown when the implementation would re-point a router at a factory other than the one it runs.
    /// @param live The factory the live router runs.
    /// @param factory The factory the implementation was to be built against.
    error RouterFactoryRepointed(address live, address factory);

    /// @notice Thrown when a non-zero factory has no code, or does not answer as a UniPool factory.
    /// @param factory The factory the implementation was to be built against.
    error RouterFactoryNotAFactory(address factory);

    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolRouter} implementation.
     * @param router The live router proxy whose Permit2 and WETH9 the implementation is built against.
     * @param factory The factory the implementation is built against: the live router's own, or a UniPool factory.
     * @param referenceBuildInfoDir Build info of the deployed sources to compare the storage layout
     * against; empty skips the comparison.
     * @param referenceContract The reference contract, as `<referenceBuildInfoDir name>:UniPoolRouter`.
     * @return routerImpl_ The new router implementation, for `upgradeToAndCall`.
     */
    function run(
        IUniPoolRouter router,
        IUniPoolFactory factory,
        string calldata referenceBuildInfoDir,
        string calldata referenceContract
    ) external returns (address routerImpl_) {
        IUniPoolFactory live = router.getFactory();
        require(address(live) == address(0) || live == factory, RouterFactoryRepointed(address(live), address(factory)));
        if (address(factory) != address(0)) {
            require(address(factory).code.length > 0, RouterFactoryNotAFactory(address(factory)));
            try factory.getAllPairsLength() returns (uint256) { }
            catch {
                revert RouterFactoryNotAFactory(address(factory));
            }
        }
        utils.cleanAndBuildContracts("script/10_DeployRouterImpl.s.sol");
        IAllowanceTransfer permit2 = router.getPermit2();
        IWETH9 weth9 = router.getWeth9();
        // simulation-only deployment: forces the script to link the artifact (deploying its external
        // libraries in this run) so the Upgrades library can resolve its bytecode
        new UniPoolRouter(factory, permit2, weth9);

        Options memory opts;
        // the router delegates to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";
        opts.constructorData = abi.encode(factory, permit2, weth9);

        vm.startBroadcast(msg.sender);
        if (bytes(referenceBuildInfoDir).length == 0) {
            routerImpl_ = Upgrades.deployImplementation("UniPoolRouter.sol", opts);
        } else {
            opts.referenceBuildInfoDir = referenceBuildInfoDir;
            opts.referenceContract = referenceContract;
            routerImpl_ = Upgrades.prepareUpgrade("UniPoolRouter.sol", opts);
        }
        vm.stopBroadcast();
    }
}
