// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Locker } from "@uniswap-universal-router-2/contracts/libraries/Locker.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/**
 * @title UniPool Router Handler
 * @notice The deployed router plus a test-only hook to pre-set the transient execution lock (for reentrancy
 * coverage of `isNotLocked`).
 */
contract UniPoolRouterHandler is UniPoolRouter {
    constructor(IUniPoolFactory factory, IAllowanceTransfer permit2, IWETH9 weth9)
        UniPoolRouter(factory, permit2, weth9)
    { }

    /// @notice Sets the locker to the caller's address.
    function setLocker() external {
        Locker.set(msg.sender);
    }
}

function deployUniPoolRouterHandler(IUniPoolFactory factory, IAllowanceTransfer permit2, IWETH9 weth9)
    returns (UniPoolRouterHandler handler_)
{
    handler_ = UniPoolRouterHandler(
        payable(deployArtifact(
                "test/harness/UniPoolRouterHandler.t.sol:UniPoolRouterHandler", abi.encode(factory, permit2, weth9)
            ))
    );
}
