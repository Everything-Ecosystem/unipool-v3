// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { FeeOnTransferToken } from "./UniPoolPairFlash.t.sol";
import { deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolSupplyTokenShortPullTest is Test {
    uint256 internal constant AMOUNT = 1000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal depositor = address(0xDE90);

    FeeOnTransferToken internal token0;
    FeeOnTransferToken internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public {
        FeeOnTransferToken a = new FeeOnTransferToken();
        FeeOnTransferToken b = new FeeOnTransferToken();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(
            factory, address(token0), address(token1), OnePercentGrid.TIER, 2_000_000e18, 1_000_000e18, lp
        );
        (address s0, address s1) = pair.getSupplyTokens();
        (supply0, supply1) = (UniPoolSupplyToken(s0), UniPoolSupplyToken(s1));

        token0.mint(depositor, 10 * AMOUNT);
        token1.mint(depositor, 10 * AMOUNT);
        vm.startPrank(depositor);
        token0.approve(address(supply0), type(uint256).max);
        token1.approve(address(supply1), type(uint256).max);
        vm.stopPrank();
    }

    function test_deposit_aPullOneWeiShortThroughTheSatelliteRevertsInsufficientPayment() public {
        _assertTheSatellitePullIsExact(true, false);
        _assertTheSatellitePullIsExact(false, false);
    }

    function test_mint_aPullOneWeiShortThroughTheSatelliteRevertsInsufficientPayment() public {
        _assertTheSatellitePullIsExact(true, true);
        _assertTheSatellitePullIsExact(false, true);
    }

    function _assertTheSatellitePullIsExact(bool isToken0, bool byShares) internal {
        FeeOnTransferToken token = isToken0 ? token0 : token1;
        UniPoolSupplyToken supply = isToken0 ? supply0 : supply1;

        token.setParams(10_000, 1);
        vm.prank(depositor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        _supply(supply, byShares);

        token.setParams(0, 0);
        uint256 pairBefore = token.balanceOf(address(pair));
        vm.prank(depositor);
        _supply(supply, byShares);
        assertGt(supply.balanceOf(depositor), 0, "the same deposit books a position once delivered in full");
        assertGt(token.balanceOf(address(pair)), pairBefore, "and the pair holds what it pulled");
    }

    function _supply(UniPoolSupplyToken supply, bool byShares) internal {
        if (byShares) supply.mint(AMOUNT, depositor);
        else supply.deposit(AMOUNT, depositor);
    }
}
