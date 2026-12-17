// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "./UniPoolPairOutOfRatioTerminal.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairDrainHarness;

contract UniPoolPairDrainedHarvestSyncTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairDrainHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairDrainHarness impl = deployUniPoolPairDrainHarness();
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
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        pair = UniPoolPairDrainHarness(address(p));
    }

    function _restToken1WallThenDrainToken1() internal returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 5;
        token1.mint(maker, 100e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick_, 100e18, false, address(0));
        vm.stopPrank();
        pair.drainPricingReserve(false);
        token0.mint(taker, 10e18);
        vm.prank(taker);
        token0.approve(address(pair), type(uint256).max);
    }

    function _emitted(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) return true;
        }
    }

    function _assertLedgerGroupsOnly(Vm.Log[] memory logs, uint256 reserve0, uint256 reserve1) internal view {
        (uint256 reserve0After, uint256 reserve1After) = IUniPoolPair(address(pair)).getReserves();
        assertEq(reserve0After, reserve0, "in-side reserve credit withheld");
        assertEq(reserve1After, reserve1, "drained out side untouched");
        assertFalse(_emitted(logs, IUniPoolPairCore.ReserveSync.selector), "no ReserveSync for unmoved reserves");
        assertFalse(_emitted(logs, IUniPoolPairCore.OracleSync.selector), "no OracleSync for an unwritten checkpoint");
        assertTrue(_emitted(logs, IUniPoolPairCore.FeeSync.selector), "protocol fee pot published");
        assertTrue(_emitted(logs, IUniPoolPairCore.SharesSync.selector), "off-curve LP fee credit published");
    }

    function test_swap_wallHarvestOnDrainedCurve_publishesNoCurveGroups() public {
        _restToken1WallThenDrainToken1();
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        uint256 takerBalance1 = token1.balanceOf(taker);

        vm.recordLogs();
        vm.prank(taker);
        pair.swap(SwapParams({ amountIn: 10e18, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertGt(token1.balanceOf(taker) - takerBalance1, 0, "the wall filled");
        _assertLedgerGroupsOnly(logs, reserve0, reserve1);
    }

    function test_fillTick_onDrainedCurve_publishesNoCurveGroups() public {
        int24 tick = _restToken1WallThenDrainToken1();
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        uint256 takerBalance1 = token1.balanceOf(taker);

        vm.recordLogs();
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: 10e18, amountOut: 0, to: taker }));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertGt(token1.balanceOf(taker) - takerBalance1, 0, "the wall filled");
        _assertLedgerGroupsOnly(logs, reserve0, reserve1);
    }
}
