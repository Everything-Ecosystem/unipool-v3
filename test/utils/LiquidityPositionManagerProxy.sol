// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { deployArtifact, deployERC1967Proxy } from "./DeployArtifact.sol";

function deployUniPoolLiquidityPositionManager() returns (UniPoolLiquidityPositionManager manager_) {
    manager_ = UniPoolLiquidityPositionManager(
        deployArtifact("src/UniPoolLiquidityPositionManager.sol:UniPoolLiquidityPositionManager", "")
    );
}

function deployLiquidityPositionManager(address owner, address factory, address permit2)
    returns (UniPoolLiquidityPositionManager manager_)
{
    manager_ = UniPoolLiquidityPositionManager(
        address(
            deployERC1967Proxy(
                address(deployUniPoolLiquidityPositionManager()),
                abi.encodeCall(
                    IUniPoolLiquidityPositionManager.initialize,
                    (owner, IUniPoolFactory(factory), IAllowanceTransfer(permit2))
                )
            )
        )
    );
}
