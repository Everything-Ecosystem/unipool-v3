// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairAnnounceParamsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        token0.mint(owner, GENESIS0);
        token1.mint(owner, GENESIS1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS0, GENESIS1, lp);
        pair = UniPoolPair(address(p));
    }

    function _announcedTopics() internal returns (bytes32[] memory topics_) {
        vm.recordLogs();
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).announceParams();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        topics_ = new bytes32[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            topics_[i] = logs[i].topics.length == 0 ? bytes32(0) : logs[i].topics[0];
        }
    }

    function _assertAnnounced(bytes32[] memory topics, bytes32 wanted, string memory name) internal pure {
        for (uint256 i; i < topics.length; ++i) {
            if (topics[i] == wanted) {
                return;
            }
        }
        revert(string.concat("announceParams omitted ", name));
    }

    function test_announceParams_announcesEverySetterEvent() public {
        bytes32[] memory topics = _announcedTopics();

        _assertAnnounced(topics, IUniPoolPairCore.CapacityModelUpdated.selector, "CapacityModelUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.FeeCollectorUpdated.selector, "FeeCollectorUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.FeesUpdated.selector, "FeesUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.ProtocolFeeThresholdsUpdated.selector, "ProtocolFeeThresholdsUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.DynamicFeeUpdated.selector, "DynamicFeeUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.MakerFeesUpdated.selector, "MakerFeesUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.UtilizationFeeUpdated.selector, "UtilizationFeeUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.LoanFeeUpdated.selector, "LoanFeeUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.InterestRatesUpdated.selector, "InterestRatesUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.LendFactorUpdated.selector, "LendFactorUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.BorrowLimitBpsUpdated.selector, "BorrowLimitBpsUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.LendBorrowBpsUpdated.selector, "LendBorrowBpsUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.LiquidationPenaltyBpsUpdated.selector, "LiquidationPenaltyBpsUpdated");
        _assertAnnounced(
            topics, IUniPoolPairCore.MaxBorrowPerTickAndRangeUpdated.selector, "MaxBorrowPerTickAndRangeUpdated"
        );
        _assertAnnounced(topics, IUniPoolPairCore.TickBufferUpdated.selector, "TickBufferUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.TickRangeSizeUpdated.selector, "TickRangeSizeUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.SwapPriceToleranceBpsUpdated.selector, "SwapPriceToleranceBpsUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.RepegParamsUpdated.selector, "RepegParamsUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.PriceDecayUpdated.selector, "PriceDecayUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.MinTokenAmountUpdated.selector, "MinTokenAmountUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.LentOrderFactorUpdated.selector, "LentOrderFactorUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.FillTicksUpdated.selector, "FillTicksUpdated");
        _assertAnnounced(topics, IUniPoolPairCore.PausedMaskUpdated.selector, "PausedMaskUpdated");
    }

    function test_announceParams_announcesTheTickGrid() public {
        vm.recordLogs();
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).announceParams();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == IUniPoolPairCore.TickGridSet.selector) {
                assertEq(logs[i].data.length, 96, "lnBase, minTick and maxTick only: no range size");
                (uint64 lnBase, int24 minTick, int24 maxTick) = abi.decode(logs[i].data, (uint64, int24, int24));
                assertEq(lnBase, OnePercentGrid.LN_BASE, "lnBase");
                assertEq(minTick, OnePercentGrid.MIN_TICK, "minTick");
                assertEq(maxTick, OnePercentGrid.MAX_TICK, "maxTick");
                seen = true;
            }
        }
        assertTrue(seen, "TickGridSet was announced");
    }

    function test_getTickGrid_readsTheGridTheFactoryCreatedThePairWith() public view {
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = IUniPoolPair(address(pair)).getTickGrid();
        assertEq(lnBase, OnePercentGrid.LN_BASE, "lnBase");
        assertEq(minTick, OnePercentGrid.MIN_TICK, "minTick");
        assertEq(maxTick, OnePercentGrid.MAX_TICK, "maxTick");
        assertEq(rangeSize, DefaultPairConfig.TICK_RANGE_SIZE, "rangeSize");
    }

    function test_announceParams_tickRangeSizeValueMatchesStorage() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setTickRangeSize(25, pairs);

        vm.recordLogs();
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).announceParams();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.TickRangeSizeUpdated.selector) {
                assertEq(abi.decode(logs[i].data, (uint16)), 25, "announced range size matches storage");
                ++seen;
            }
        }
        assertEq(seen, 1, "TickRangeSizeUpdated alone announces the range size, once");
    }
}
