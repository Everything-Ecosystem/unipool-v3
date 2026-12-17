// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    UniPoolPairRepegGateHarness,
    deployUniPoolPairRepegGateHarness
} from "../harness/UniPoolPairRepegGateHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

contract UniPoolPairRepegProfitGateTest is Test {
    uint128 internal constant POST_LOSS_RESERVE = 1e18;
    uint128 internal constant SWAP_AMOUNT_IN = 1e15;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0x7A4E2);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairRepegGateHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairRepegGateHarness impl = deployUniPoolPairRepegGateHarness();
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);

        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairRepegGateHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    function _forceLowVirtualPrice() internal returns (uint256 virtualPrice_) {
        bool ok;
        (ok, virtualPrice_) = pair.forcePostLossCheckpoint(POST_LOSS_RESERVE);
        assertTrue(ok);
        assertLt(virtualPrice_, pair.allowedExtraProfitView());
    }

    function _swapTaker(uint128 amountIn, bool isToken0Out) internal returns (uint256 out_) {
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        MockERC20 tokenOut = isToken0Out ? token0 : token1;
        tokenIn.mint(taker, amountIn);
        uint256 balBefore = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out_ = tokenOut.balanceOf(taker) - balBefore;
    }

    function test_swap_liveWhenVirtualPriceBelowProfitBuffer() public {
        _forceLowVirtualPrice();
        vm.warp(vm.getBlockTimestamp() + 1);

        (uint128 quotedOut,,, uint256 residualOut) = IUniPoolPair(address(pair)).quoteAmountOut(true, SWAP_AMOUNT_IN);
        assertGt(quotedOut, 0);
        assertGt(residualOut, 0);

        uint256 out = _swapTaker(SWAP_AMOUNT_IN, true);
        assertGt(out, 0);
    }

    function test_swap_bothDirectionsCheckpointBelowProfitBuffer() public {
        _forceLowVirtualPrice();
        vm.warp(vm.getBlockTimestamp() + 1);

        assertGt(_swapTaker(SWAP_AMOUNT_IN, true), 0);
        assertGt(_swapTaker(SWAP_AMOUNT_IN, false), 0);

        uint256 virtualPriceAfter = pair.virtualPriceView();
        assertGt(virtualPriceAfter, 0);
        assertLt(virtualPriceAfter, pair.allowedExtraProfitView());
    }
}
