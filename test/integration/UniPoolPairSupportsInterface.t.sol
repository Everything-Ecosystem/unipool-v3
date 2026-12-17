// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC20Permit } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Permit.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairSupportsInterfaceTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    IERC165 internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        UniPoolFactory factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (MockERC20 token0, MockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = IERC165(address(p));
    }

    function test_supportsInterface_returnsFalseForAnUnsupportedId() public view {
        assertFalse(pair.supportsInterface(0xffffffff), "0xffffffff is never supported");
        assertFalse(pair.supportsInterface(type(IERC165).interfaceId ^ 0x00000001), "unknown id");
    }

    function test_supportsInterface_reportsTheImplementedStandards() public view {
        assertTrue(pair.supportsInterface(type(IERC165).interfaceId), "IERC165");
        assertFalse(pair.supportsInterface(type(IERC20).interfaceId), "IERC20 lives on the LP token");
        assertFalse(pair.supportsInterface(type(IERC20Metadata).interfaceId), "IERC20Metadata lives on the LP token");
        assertFalse(pair.supportsInterface(type(IERC20Permit).interfaceId), "IERC20Permit lives on the LP token");
        assertTrue(pair.supportsInterface(type(IERC5267).interfaceId), "IERC5267");
        assertTrue(pair.supportsInterface(type(IUniPoolPairCore).interfaceId), "IUniPoolPairCore");
        assertTrue(pair.supportsInterface(type(IUniPoolPairViews).interfaceId), "IUniPoolPairViews");
    }
}
