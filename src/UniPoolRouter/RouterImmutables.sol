// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../interfaces/IUniPoolRouter.sol";

/// @title Router immutables
/// @notice Permit2 and WETH9 never change; the factory goes once from none to one, never from one to another.
abstract contract RouterImmutables {
    /// @notice The UniPool factory every pair a command names is checked against; zero runs no pool command.
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    IUniPoolFactory internal immutable FACTORY;

    /// @notice The Permit2 contract behind the `PERMIT2_*` commands and the `Permit2` payment type.
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    IAllowanceTransfer internal immutable PERMIT2;

    /// @notice The WETH9 of `WRAP_ETH` / `UNWRAP_ETH`, and the only sender `receive` admits.
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    IWETH9 internal immutable WETH9;

    /// @param factory The UniPool factory, or zero on a chain without one.
    /// @param permit2 The Permit2 contract.
    /// @param weth9 The WETH9 contract.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IUniPoolFactory factory, IAllowanceTransfer permit2, IWETH9 weth9) {
        require(address(permit2) != address(0) && address(weth9) != address(0), IUniPoolRouter.RouterZeroAddress());
        FACTORY = factory;
        PERMIT2 = permit2;
        WETH9 = weth9;
    }
}
