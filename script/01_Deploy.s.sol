// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { Options, Upgrades } from "openzeppelin-foundry-upgrades-0.4/Upgrades.sol";

import { Utils } from "./utils/Utils.s.sol";

import { UniPoolFactory } from "../src/UniPoolFactory.sol";
import { UniPoolLPToken } from "../src/UniPoolLPToken.sol";
import { UniPoolPair } from "../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../src/UniPoolPairViews.sol";
import { UniPoolQuoter } from "../src/UniPoolQuoter.sol";
import { UniPoolRouter } from "../src/UniPoolRouter/UniPoolRouter.sol";
import { UniPoolSupplyToken } from "../src/UniPoolSupplyToken.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorpho } from "../src/interfaces/IMorpho.sol";
import { IMorphoVaultV2Factory } from "../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import { IUniPoolQuoter } from "../src/interfaces/IUniPoolQuoter.sol";
import { IUniPoolRouter } from "../src/interfaces/IUniPoolRouter.sol";
import { UniPoolCapacityModelCurve } from "../src/models/UniPoolCapacityModelCurve.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

/**
 * @title Deploy
 * @notice Deploys the full protocol: the {UniPoolPair}, {UniPoolSupplyToken} and {UniPoolLPToken}
 * implementations each behind an upgradeable beacon, the {UniPoolFactory}, the {UniPoolRouter}, the
 * {UniPoolQuoter} and the {UniPoolLiquidityPositionManager} each behind a UUPS proxy, and, given a Morpho Vault V2
 * factory, the {UniPoolMorphoSupplyAdapterFactory} bound to the new factory. The pair implementation is given the
 * {UniPoolPairViews} satellite the run deploys first, and the factory the {UniPoolCapacityModelCurve} it creates
 * pairs with. On a chain whose router runs without a factory, that router is kept and no other is deployed.
 */
contract Deploy is Script {
    /// @notice Permit2 is deployed at the same address on all supported chains.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    Utils internal utils = new Utils();

    /**
     * @notice The deploy inputs, one struct: with legacy codegen, eleven parameters beside eight return values would
     * leave
     * the entry point no stack room.
     * @param owner The owner of the beacons, the router, the quoter and the position manager; the factory's default
     * admin and role holder.
     * @param feeCollector The recipient of protocol fees.
     * @param correctionDelay The chain's correction delay in seconds, the factory's
     * ({IUniPoolFactory.setCorrectionDelay}).
     * @param weth The WETH contract on the target chain.
     * @param enso The Enso v2 router used for external swaps.
     * @param morpho The Morpho Blue contract; zero leaves it unwired for {IUniPoolRouter.setMorpho}.
     * @param nordstern The Nordstern Guard; zero leaves it unwired for {IUniPoolRouter.setNordstern}.
     * @param kyber The KyberSwap MetaAggregationRouterV2, wired by the new router's initializer.
     * @param vaultFactory The chain's Morpho Vault V2 factory; zero deploys no adapter factory.
     * @param minTimelock The timelock floor of every vault the adapter factory creates, in seconds.
     * @param router The router the chain runs without a factory, kept as is; zero deploys one against the new factory.
     */
    struct Inputs {
        address owner;
        address feeCollector;
        uint64 correctionDelay;
        address weth;
        address enso;
        address morpho;
        address nordstern;
        address kyber;
        IMorphoVaultV2Factory vaultFactory;
        uint256 minTimelock;
        IUniPoolRouter router;
    }

    /**
     * @notice Deploys the protocol.
     * @dev The broadcaster does not need any special role: `owner` receives the beacons, the router, the quoter and
     * the position manager, and becomes the factory's default admin holding every factory role, to be handed to
     * their holders afterwards. The adapter factory has no owner, and binds the new factory for good: a later
     * protocol deploys its own.
     * @param inputs The deploy inputs.
     * @return beacon_ The pair beacon.
     * @return factory_ The factory proxy.
     * @return router_ The router proxy: `inputs.router` when given, else a new one.
     * @return quoter_ The quoter proxy.
     * @return supplyTokenBeacon_ The supply-token beacon (the pairs' ERC-20 supply satellites).
     * @return lpTokenBeacon_ The LP-token beacon (the pairs' LP tokens).
     * @return manager_ The liquidity position manager proxy.
     * @return adapterFactory_ The Morpho supply adapter factory, zero when `inputs.vaultFactory` is zero.
     */
    function run(Inputs calldata inputs)
        external
        returns (
            address beacon_,
            IUniPoolFactory factory_,
            IUniPoolRouter router_,
            IUniPoolQuoter quoter_,
            address supplyTokenBeacon_,
            address lpTokenBeacon_,
            IUniPoolLiquidityPositionManager manager_,
            IUniPoolMorphoSupplyAdapterFactory adapterFactory_
        )
    {
        utils.cleanAndBuildContracts("script/01_Deploy.s.sol");
        // simulation-only deployments: force the script to link the artifacts (deploying their external
        // libraries in this run) so the Upgrades library can resolve their bytecode. The router instance is built
        // against the factory instance, which nothing reads: the proxy is not deployed yet, and `forge script`
        // reverts on `address(this)`
        new UniPoolPair(address(new UniPoolPairViews()));
        new UniPoolRouter(new UniPoolFactory(), IAllowanceTransfer(PERMIT2), IWETH9(inputs.weth));
        new UniPoolQuoter();

        vm.startBroadcast(msg.sender);
        // the protocol deploys in a function of its own: with legacy codegen, this frame's return values leave
        // little stack room for locals
        (beacon_, factory_, router_, quoter_, supplyTokenBeacon_, lpTokenBeacon_, manager_) = _deployProtocol(inputs);
        if (address(inputs.vaultFactory) != address(0)) {
            adapterFactory_ = new UniPoolMorphoSupplyAdapterFactory(factory_, inputs.vaultFactory, inputs.minTimelock);
        }
        vm.stopBroadcast();
    }

    /**
     * @notice Deploys the beacons and the proxies, inside the caller's broadcast.
     * @param inputs The deploy inputs; the adapter factory's are not read here.
     * @return beacon_ The pair beacon.
     * @return factory_ The factory proxy.
     * @return router_ The router proxy: `inputs.router` when given, else a new one.
     * @return quoter_ The quoter proxy.
     * @return supplyTokenBeacon_ The supply-token beacon.
     * @return lpTokenBeacon_ The LP-token beacon.
     * @return manager_ The liquidity position manager proxy.
     */
    function _deployProtocol(Inputs calldata inputs)
        internal
        returns (
            address beacon_,
            IUniPoolFactory factory_,
            IUniPoolRouter router_,
            IUniPoolQuoter quoter_,
            address supplyTokenBeacon_,
            address lpTokenBeacon_,
            IUniPoolLiquidityPositionManager manager_
        )
    {
        Options memory opts;
        // the pair and the factory delegate to deployed libraries, which the Upgrades validator rejects by default
        opts.unsafeAllow = "external-library-linking";
        beacon_ = _deployPairBeacon(inputs.owner);
        supplyTokenBeacon_ = Upgrades.deployBeacon("UniPoolSupplyToken.sol", inputs.owner, opts);
        lpTokenBeacon_ = Upgrades.deployBeacon("UniPoolLPToken.sol", inputs.owner, opts);

        factory_ = _deployFactory(inputs, beacon_, supplyTokenBeacon_, lpTokenBeacon_);
        router_ = address(inputs.router) == address(0) ? _deployRouter(inputs, factory_) : inputs.router;
        quoter_ = IUniPoolQuoter(
            Upgrades.deployUUPSProxy(
                "UniPoolQuoter.sol", abi.encodeCall(IUniPoolQuoter.initialize, (inputs.owner, factory_)), opts
            )
        );
        manager_ = IUniPoolLiquidityPositionManager(
            Upgrades.deployUUPSProxy(
                "UniPoolLiquidityPositionManager.sol",
                abi.encodeCall(
                    IUniPoolLiquidityPositionManager.initialize, (inputs.owner, factory_, IAllowanceTransfer(PERMIT2))
                ),
                opts
            )
        );
    }

    /**
     * @notice Deploys the factory behind its proxy, initialized with the run's beacons, a new capacity model and
     * `inputs.correctionDelay`: with legacy codegen, its seven arguments need a frame of their own.
     * @param inputs The deploy inputs.
     * @param beacon The pair beacon.
     * @param supplyTokenBeacon The supply-token beacon.
     * @param lpTokenBeacon The LP-token beacon.
     * @return factory_ The factory proxy.
     */
    function _deployFactory(Inputs calldata inputs, address beacon, address supplyTokenBeacon, address lpTokenBeacon)
        internal
        returns (IUniPoolFactory factory_)
    {
        Options memory opts;
        opts.unsafeAllow = "external-library-linking";
        factory_ = IUniPoolFactory(
            Upgrades.deployUUPSProxy(
                "UniPoolFactory.sol",
                abi.encodeCall(
                    IUniPoolFactory.initialize,
                    (
                        inputs.owner,
                        beacon,
                        inputs.feeCollector,
                        supplyTokenBeacon,
                        lpTokenBeacon,
                        address(new UniPoolCapacityModelCurve()),
                        inputs.correctionDelay
                    )
                ),
                opts
            )
        );
    }

    /**
     * @notice Deploys the router behind its proxy, its implementation built against the run's factory, Permit2
     * and `inputs.weth`: with legacy codegen, its arguments read off the struct need a frame of their own.
     * @param inputs The deploy inputs.
     * @param factory The factory proxy of the same run.
     * @return router_ The router proxy.
     */
    function _deployRouter(Inputs calldata inputs, IUniPoolFactory factory) internal returns (IUniPoolRouter router_) {
        Options memory opts;
        opts.unsafeAllow = "external-library-linking";
        opts.constructorData = abi.encode(factory, PERMIT2, inputs.weth);
        router_ = IUniPoolRouter(
            payable(Upgrades.deployUUPSProxy(
                    "UniPoolRouter.sol",
                    abi.encodeCall(
                        IUniPoolRouter.initializeWithKyber,
                        (inputs.owner, inputs.enso, IMorpho(inputs.morpho), inputs.nordstern, inputs.kyber)
                    ),
                    opts
                ))
        );
    }

    /**
     * @notice Deploys the {UniPoolPairViews} satellite, then the pair implementation given it, behind its beacon.
     * @param owner The owner of the beacon.
     * @return beacon_ The pair beacon.
     */
    function _deployPairBeacon(address owner) internal returns (address beacon_) {
        Options memory opts;
        opts.unsafeAllow = "external-library-linking";
        opts.constructorData = abi.encode(address(new UniPoolPairViews()));
        beacon_ = Upgrades.deployBeacon("UniPoolPair.sol", owner, opts);
    }
}
