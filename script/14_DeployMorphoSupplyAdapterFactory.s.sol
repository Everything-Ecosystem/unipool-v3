// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { UniPoolMorphoSupplyAdapterFactory } from "../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2Factory } from "../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";

/**
 * @title DeployMorphoSupplyAdapterFactory
 * @notice Deploys a new {UniPoolMorphoSupplyAdapterFactory} against an existing UniPool factory and the chain's Morpho
 * Vault V2 factory. The adapter factory is immutable — a new deployment is required for each update.
 */
contract DeployMorphoSupplyAdapterFactory is Script {
    /**
     * @notice Deploys a new {UniPoolMorphoSupplyAdapterFactory}.
     * @param factory The existing {UniPoolFactory} proxy.
     * @param vaultFactory The chain's Morpho Vault V2 factory.
     * @param minTimelock The timelock floor of every vault the adapter factory creates, in seconds.
     * @return adapterFactory_ The new adapter factory.
     */
    function run(IUniPoolFactory factory, IMorphoVaultV2Factory vaultFactory, uint256 minTimelock)
        external
        returns (IUniPoolMorphoSupplyAdapterFactory adapterFactory_)
    {
        vm.startBroadcast(msg.sender);
        adapterFactory_ = new UniPoolMorphoSupplyAdapterFactory(factory, vaultFactory, minTimelock);
        vm.stopBroadcast();
    }
}
