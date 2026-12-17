// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { IMorpho } from "../../src/interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { deployArtifact, deployERC1967Proxy } from "./DeployArtifact.sol";

function deployUniPoolRouter(IUniPoolFactory factory, IAllowanceTransfer permit2, IWETH9 weth9)
    returns (UniPoolRouter router_)
{
    router_ = UniPoolRouter(
        payable(deployArtifact(
                "src/UniPoolRouter/UniPoolRouter.sol:UniPoolRouter", abi.encode(factory, permit2, weth9)
            ))
    );
}

function deployRouterProxy(address implementation, address owner, address enso, address morpho, address nordstern)
    returns (address router_)
{
    router_ = address(
        deployERC1967Proxy(
            implementation, abi.encodeCall(IUniPoolRouter.initialize, (owner, enso, IMorpho(morpho), nordstern))
        )
    );
}

function deployRouterProxyWithKyber(
    address implementation,
    address owner,
    address enso,
    address morpho,
    address nordstern,
    address kyber
) returns (address router_) {
    router_ = address(
        deployERC1967Proxy(
            implementation,
            abi.encodeCall(IUniPoolRouter.initializeWithKyber, (owner, enso, IMorpho(morpho), nordstern, kyber))
        )
    );
}

function deployRouter(
    address owner,
    address factory,
    address permit2,
    address weth,
    address enso,
    address morpho,
    address nordstern
) returns (UniPoolRouter router_) {
    router_ = UniPoolRouter(
        payable(deployRouterProxy(
                address(deployUniPoolRouter(IUniPoolFactory(factory), IAllowanceTransfer(permit2), IWETH9(weth))),
                owner,
                enso,
                morpho,
                nordstern
            ))
    );
}
