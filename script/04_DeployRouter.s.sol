// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolRouter } from "../src/UniPoolRouter/UniPoolRouter.sol";
import { IMorpho } from "../src/interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../src/interfaces/IUniPoolRouter.sol";

/**
 * @title DeployRouter
 * @notice Deploys a new {UniPoolRouter} proxy against an existing factory, or against none on a chain without
 * UniPool: its pool commands then revert until an implementation built against the factory is switched in. Later
 * versions are upgrades of this proxy ({DeployRouterImpl} then `upgradeToAndCall`), not redeployments.
 */
contract DeployRouter is Script {
    /// @notice Permit2 is deployed at the same address on all supported chains.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    Utils internal utils = new Utils();

    /**
     * @notice Deploys a new {UniPoolRouter} proxy.
     * @param owner The owner of the router (upgrades and venue setters).
     * @param weth The WETH contract on the target chain.
     * @param factory The existing {UniPoolFactory} proxy, or zero on a chain without one.
     * @param enso The Enso v2 router used for external swaps.
     * @param morpho The Morpho Blue contract; zero leaves it unwired for {IUniPoolRouter.setMorpho}.
     * @param nordstern The Nordstern Guard; zero leaves it unwired for {IUniPoolRouter.setNordstern}.
     * @param kyber The KyberSwap MetaAggregationRouterV2, wired by the proxy's initializer.
     * @return router_ The new router proxy.
     */
    function run(
        address owner,
        address weth,
        IUniPoolFactory factory,
        address enso,
        address morpho,
        address nordstern,
        address kyber
    ) external returns (IUniPoolRouter router_) {
        utils.cleanAndBuildContracts("script/04_DeployRouter.s.sol");
        // simulation-only deployment: forces the script to link the artifact (deploying its external
        // libraries in this run) so the Upgrades library can resolve its bytecode
        new UniPoolRouter(factory, IAllowanceTransfer(PERMIT2), IWETH9(weth));

        Options memory opts;
        // the router delegates to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";
        opts.constructorData = abi.encode(factory, PERMIT2, weth);

        vm.startBroadcast(msg.sender);
        router_ = IUniPoolRouter(
            payable(Upgrades.deployUUPSProxy(
                    "UniPoolRouter.sol",
                    abi.encodeCall(
                        IUniPoolRouter.initializeWithKyber, (owner, enso, IMorpho(morpho), nordstern, kyber)
                    ),
                    opts
                ))
        );
        vm.stopBroadcast();
    }
}
