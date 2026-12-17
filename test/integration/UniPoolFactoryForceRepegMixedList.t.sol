// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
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
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { RepegDoorsHarness, deployRepegDoorsHarness } from "./UniPoolPairRepegDoors.t.sol";

contract UniPoolFactoryForceRepegMixedListTest is Test {
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    RepegDoorsHarness internal first;
    RepegDoorsHarness internal second;
    RepegDoorsHarness internal third;

    function setUp() public {
        vm.warp(1_700_000_000);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployRepegDoorsHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        first = _create();
        second = _create();
        third = _create();
    }

    function _create() internal returns (RepegDoorsHarness created_) {
        token0.mint(owner, GENESIS0);
        token1.mint(owner, GENESIS1);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS0, GENESIS1, lp);
        created_ = RepegDoorsHarness(address(p));
    }

    function _list(RepegDoorsHarness a, RepegDoorsHarness b, RepegDoorsHarness c)
        internal
        pure
        returns (IUniPoolPair[] memory pairs_)
    {
        pairs_ = new IUniPoolPair[](3);
        pairs_[0] = IUniPoolPair(address(a));
        pairs_[1] = IUniPoolPair(address(b));
        pairs_[2] = IUniPoolPair(address(c));
    }

    function _forcedBy(Vm.Log[] memory logs, RepegDoorsHarness target) internal pure returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(target) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.RepegForced.selector) ++count_;
        }
    }

    function _assertOnlyTheStarvedPairRecenters(
        RepegDoorsHarness starved,
        RepegDoorsHarness centeredA,
        RepegDoorsHarness centeredB,
        IUniPoolPair[] memory pairs,
        uint256 starvedAt
    ) internal {
        starved.seedStarvedRepeg(8000, 100);
        uint256 scaleStarved = starved.priceScaleView();
        uint256 scaleA = centeredA.priceScaleView();
        uint256 scaleB = centeredB.priceScaleView();

        vm.recordLogs();
        bool[] memory committed = factory.forceRepeg(pairs);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(committed.length, 3, "one flag per listed pair");
        for (uint256 i; i < 3; ++i) {
            assertEq(committed[i], i == starvedAt, "the flag sits at the pair's own index");
        }
        assertLt(starved.priceScaleView(), scaleStarved, "the starved pair recenters toward its oracle");
        assertEq(centeredA.priceScaleView(), scaleA, "a centered pair keeps its scale");
        assertEq(centeredB.priceScaleView(), scaleB, "the other centered pair keeps its scale");
        assertEq(_forcedBy(logs, starved), 1, "the starved pair announces its forced repeg");
        assertEq(_forcedBy(logs, centeredA), 0, "a centered pair announces none");
        assertEq(_forcedBy(logs, centeredB), 0, "the other centered pair announces none");
    }

    function test_factoryForceRepeg_reportsTheStarvedPairInTheMiddleOfAMixedList() public {
        _assertOnlyTheStarvedPairRecenters(second, first, third, _list(first, second, third), 1);
    }

    function test_factoryForceRepeg_reportsTheStarvedPairAtTheHeadOfAMixedList() public {
        _assertOnlyTheStarvedPairRecenters(second, first, third, _list(second, first, third), 0);
    }

    function test_factoryForceRepeg_reportsTheStarvedPairAtTheTailOfAMixedList() public {
        _assertOnlyTheStarvedPairRecenters(second, first, third, _list(first, third, second), 2);
    }

    function test_factoryForceRepeg_reportsEveryPairOfAListOfCenteredPairsAsUncommitted() public {
        bool[] memory committed = factory.forceRepeg(_list(first, second, third));
        assertEq(committed.length, 3, "one flag per listed pair");
        assertFalse(committed[0] || committed[1] || committed[2], "no centered pair commits");
    }

    function test_factoryForceRepeg_reportsTwoStarvedPairsAroundACenteredOne() public {
        first.seedStarvedRepeg(8000, 100);
        third.seedStarvedRepeg(8000, 100);
        uint256 scaleSecond = second.priceScaleView();

        bool[] memory committed = factory.forceRepeg(_list(first, second, third));

        assertTrue(committed[0], "the first starved pair");
        assertFalse(committed[1], "the centered pair between them");
        assertTrue(committed[2], "the second starved pair");
        assertEq(second.priceScaleView(), scaleSecond, "the centered pair keeps its scale");
    }
}
