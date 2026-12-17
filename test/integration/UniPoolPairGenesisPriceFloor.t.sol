// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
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
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

contract UniPoolPairGenesisPriceFloorTest is Test {
    uint128 internal constant GEN1 = 1e36;
    uint128 internal constant FLOOR0 = 20_000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0x7A4E2);

    UniPoolFactory internal factory;

    function setUp() public {
        vm.warp(1_700_000_000);
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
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
    }

    function _tokens(uint128 amount0, uint128 amount1) internal returns (MockERC20 token0_, MockERC20 token1_) {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0_, token1_) = address(a) < address(b) ? (a, b) : (b, a);
        token0_.mint(owner, amount0);
        token1_.mint(owner, amount1);
        token0_.approve(address(factory), type(uint256).max);
        token1_.approve(address(factory), type(uint256).max);
    }

    function _priceScale(IUniPoolPair pair) internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = IUniPoolPairViews(address(pair)).getCurveParams();
    }

    function test_createPairWithConfig_revertsWhenPegBelowPriceFloor() public {
        uint128[4] memory pegs = [uint128(1), 99, 100, 19_999];
        for (uint256 i; i < pegs.length; ++i) {
            (MockERC20 t0, MockERC20 t1) = _tokens(pegs[i] * 1e18, GEN1);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
            factory.createPairWithConfig(
                address(t0), address(t1), 10_000, pegs[i] * 1e18, GEN1, lp, defaultPairCreationConfig()
            );
        }
    }

    function test_createPairWithConfig_acceptsPegAtPriceFloor() public {
        (MockERC20 t0, MockERC20 t1) = _tokens(FLOOR0, GEN1);
        (IUniPoolPair pair,) = createOpenPair(factory, address(t0), address(t1), 10_000, FLOOR0, GEN1, lp);
        assertEq(_priceScale(pair), Constants.MIN_PRICE_SCALE, "peg sits on the floor");
    }

    function test_floorPeggedPair_scaleNeverStepsBelowFloor() public {
        (MockERC20 t0, MockERC20 t1) = _tokens(FLOOR0, GEN1);
        (IUniPoolPair p,) = createOpenPair(factory, address(t0), address(t1), 10_000, FLOOR0, GEN1, lp);
        UniPoolPair pair = UniPoolPair(address(p));
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);

        t1.mint(taker, 40 * 1e34);
        vm.prank(taker);
        t1.approve(address(pair), type(uint256).max);
        for (uint256 i = 0; i < 40; ++i) {
            vm.prank(taker);
            pair.swap(SwapParams({ amountIn: 1e34, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
            vm.warp(vm.getBlockTimestamp() + 1);
            assertEq(_priceScale(p), Constants.MIN_PRICE_SCALE, "scale pinned on the floor");
        }
    }
}
