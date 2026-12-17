// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { artifactCreationCode, deployArtifact } from "./DeployArtifact.sol";

function deployUniPoolMorphoSupplyAdapterFactory(
    IUniPoolFactory unipoolFactory,
    IMorphoVaultV2Factory vaultFactory,
    uint256 minTimelock
) returns (UniPoolMorphoSupplyAdapterFactory factory_) {
    factory_ = UniPoolMorphoSupplyAdapterFactory(
        deployArtifact(
            "src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol:UniPoolMorphoSupplyAdapterFactory",
            abi.encode(unipoolFactory, vaultFactory, minTimelock)
        )
    );
}

function uniPoolMorphoSupplyAdapterCreationCode() returns (bytes memory code_) {
    code_ = artifactCreationCode("src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol:UniPoolMorphoSupplyAdapter");
}

function deployUniPoolMorphoSupplyAdapter(IMorphoVaultV2 parentVault, IUniPoolFactory unipoolFactory)
    returns (UniPoolMorphoSupplyAdapter adapter_)
{
    adapter_ = UniPoolMorphoSupplyAdapter(
        deployArtifact(
            "src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol:UniPoolMorphoSupplyAdapter",
            abi.encode(parentVault, unipoolFactory)
        )
    );
}
