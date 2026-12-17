// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig, SwapParams, TickGrid } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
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
import { atMinTickBuffer, createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolFactoryTickTiersTest is Test {
    uint24 internal constant ONE_PERCENT = 10_000;
    uint24 internal constant HALF_PERCENT = 5000;
    uint24 internal constant TENTH_PERCENT = 1000;
    uint24 internal constant BASIS_POINT = 100;
    uint24 internal constant FINEST = 17;
    uint24 internal constant COARSEST = 1_718_281;

    uint64 internal constant LN_HALF_PERCENT = 4_987_541_511_039_074;
    uint64 internal constant LN_TENTH_PERCENT = 999_500_333_083_533;
    uint64 internal constant LN_BASIS_POINT = 99_995_000_333_308;
    uint64 internal constant LN_FINEST = 16_999_855_501_638;
    uint64 internal constant LN_COARSEST = 999_999_695_226_902_962;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0x7AD3);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;

    function setUp() public {
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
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
        token0 = new MockERC20("Mock A", "MCKA");
        token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(owner, 100_000_000e18);
        token1.mint(owner, 100_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
    }

    function test_createPairWithConfig_onTheOnePercentTierBuildsTheOnePercentGrid() public {
        IUniPoolPair pair = _create(OnePercentGrid.TIER);
        _assertPairGrid(pair, OnePercentGrid.TIER, OnePercentGrid.GRID);
        assertEq(pair.getTickBuffer(), DefaultPairConfig.TICK_BUFFER, "default tick buffer");
    }

    function test_createPairWithConfig_buildsThePairOnItsTierGrid() public {
        _assertPairGrid(_create(ONE_PERCENT), ONE_PERCENT, _grid(OnePercentGrid.LN_BASE));
        _assertPairGrid(_create(HALF_PERCENT), HALF_PERCENT, _grid(LN_HALF_PERCENT));
        _assertPairGrid(_create(TENTH_PERCENT), TENTH_PERCENT, _grid(LN_TENTH_PERCENT));
        _assertPairGrid(_create(BASIS_POINT), BASIS_POINT, _grid(LN_BASIS_POINT));
        _assertPairGrid(_create(FINEST), FINEST, _grid(LN_FINEST));
        _assertPairGrid(_create(COARSEST), COARSEST, _grid(LN_COARSEST));
    }

    function test_createPairWithConfig_revertsOnATierNoGridTakes() public {
        uint24[4] memory refused = [uint24(0), FINEST - 1, COARSEST + 1, type(uint24).max];
        for (uint256 i; i < refused.length; ++i) {
            vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
            factory.createPairWithConfig(
                address(token0),
                address(token1),
                refused[i],
                1_000_000e18,
                1_000_000e18,
                lp,
                defaultPairCreationConfig()
            );
        }
        assertEq(factory.getPairCount(address(token0), address(token1)), 0, "a refused creation must not count");
        assertEq(factory.getAllPairsLength(), 0, "a refused creation registers nothing");
    }

    function test_createPairWithConfig_takesTheRangeSizeFromTheConfig() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        uint16[3] memory sizes = [uint16(1), 25, TickMath.MAX_RANGE_SIZE];
        for (uint256 i; i < sizes.length; ++i) {
            config.borrowRisk.tickRangeSize = sizes[i];
            _assertPairGrid(
                _createWith(TENTH_PERCENT, atMinTickBuffer(factory, TENTH_PERCENT, config)),
                TENTH_PERCENT,
                TickMath._buildGrid(LN_TENTH_PERCENT, sizes[i])
            );
        }
    }

    function test_createPairWithConfig_revertsOnARangeSizeOutOfBounds() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickRangeSize = 0;
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), ONE_PERCENT, 1_000_000e18, 1_000_000e18, lp, config
        );
        config.borrowRisk.tickRangeSize = TickMath.MAX_RANGE_SIZE + 1;
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), ONE_PERCENT, 1_000_000e18, 1_000_000e18, lp, config
        );
        assertEq(factory.getPairCount(address(token0), address(token1)), 0, "a refused creation must not count");
    }

    function testFuzz_createPairWithConfig_buildsAWorkingPairOnAnyTierAndRangeSize(
        uint24 tier,
        uint16 rangeSize,
        int16 tickBuffer
    ) public {
        tier = uint24(bound(tier, FINEST, COARSEST));
        rangeSize = uint16(bound(rangeSize, 1, TickMath.MAX_RANGE_SIZE));
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickRangeSize = rangeSize;
        tickBuffer = int16(bound(tickBuffer, int256(factory.minTickBuffer(tier, config)), type(int16).max));
        config.borrowRisk.tickBuffer = tickBuffer;

        IUniPoolPair pair = _createWith(tier, config);

        _assertPairGrid(pair, tier, TickMath._buildGrid(TickMath._calcLnBase(tier), rangeSize));
        assertEq(pair.getTickBuffer(), tickBuffer, "the pair takes its config's tick buffer");
        assertGt(_swapToken0In(pair, 1000e18), 0, "the pair trades");
    }

    function test_getPairTier_isZeroForAnUnknownAddress() public view {
        assertEq(factory.getPairTier(address(0xDEAD)), 0, "unknown address");
        assertEq(factory.getPairTier(address(factory)), 0, "the factory itself");
    }

    function test_createPairWithConfig_emitsPairCreatedWithTheTier() public {
        _create(ONE_PERCENT);

        vm.recordLogs();
        IUniPoolPair pair = _create(TENTH_PERCENT);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(factory) || logs[i].topics[0] != IUniPoolFactory.PairCreated.selector) {
                continue;
            }
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(address(token0)))), "token0 topic");
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(address(token1)))), "token1 topic");
            assertEq(logs[i].data, abi.encode(address(pair), TENTH_PERCENT, uint256(1), uint256(2)), "pair data");
            ++seen;
        }
        assertEq(seen, 1, "one PairCreated");
        assertEq(
            IUniPoolFactory.PairCreated.selector,
            keccak256("PairCreated(address,address,address,uint24,uint256,uint256)"),
            "event signature"
        );
    }

    function test_createPairWithConfig_twoTiersOnTheSameCoupleCoexist() public {
        IUniPoolPair coarse = _create(ONE_PERCENT);
        IUniPoolPair fine = _create(TENTH_PERCENT);

        assertTrue(address(coarse) != address(fine), "two pairs");
        assertEq(factory.getPairCount(address(token0), address(token1)), 2, "pair count");
        assertEq(factory.getPairCount(address(token1), address(token0)), 2, "pair count, reversed");
        assertEq(factory.getPairBySalt(address(token0), address(token1), 0), address(coarse), "salt 0");
        assertEq(factory.getPairBySalt(address(token0), address(token1), 1), address(fine), "salt 1");
        address[] memory pairs = factory.getPairsOf(address(token0), address(token1));
        assertEq(pairs.length, 2, "listed pairs");
        assertEq(pairs[0], address(coarse), "first listed");
        assertEq(pairs[1], address(fine), "second listed");
        assertTrue(factory.isPair(address(coarse)), "the 1% pair is a factory pair");
        assertTrue(factory.isPair(address(fine)), "the 0.1% pair is a factory pair");
        _assertPairGrid(coarse, ONE_PERCENT, OnePercentGrid.GRID);
        _assertPairGrid(fine, TENTH_PERCENT, _grid(LN_TENTH_PERCENT));

        assertGt(_swapToken0In(coarse, 1000e18), 0, "the 1% pair trades");
        assertGt(_swapToken0In(fine, 1000e18), 0, "the 0.1% pair trades");
    }

    function test_createPairWithConfig_sameTierTwiceMintsTwoGenerations() public {
        IUniPoolPair first = _create(TENTH_PERCENT);
        IUniPoolPair second = _create(TENTH_PERCENT);

        assertTrue(address(first) != address(second), "two pairs");
        assertEq(factory.getPairCount(address(token0), address(token1)), 2, "pair count");
        assertEq(factory.getPairTier(address(first)), TENTH_PERCENT, "first tier");
        assertEq(factory.getPairTier(address(second)), TENTH_PERCENT, "second tier");
    }

    function test_createPairWithConfig_revertsOnANegativeTickBuffer() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = -1;
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidTickBuffer.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), ONE_PERCENT, 1_000_000e18, 1_000_000e18, lp, config
        );
        config.borrowRisk.tickBuffer = type(int16).min;
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidTickBuffer.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), BASIS_POINT, 1_000_000e18, 1_000_000e18, lp, config
        );
    }

    function test_createPairWithConfig_acceptsTheLargestTickBufferOnAnyTier() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = type(int16).max;
        assertEq(_createWith(ONE_PERCENT, config).getTickBuffer(), type(int16).max, "1% pair");
        assertEq(_createWith(BASIS_POINT, config).getTickBuffer(), type(int16).max, "0.01% pair");
        assertEq(_createWith(FINEST, config).getTickBuffer(), type(int16).max, "finest pair");
        config.borrowRisk.tickBuffer = 0;
        config.curve.swapPriceToleranceBps = type(uint16).max;
        assertEq(_createWith(ONE_PERCENT, config).getTickBuffer(), 0, "no buffer while the spread guard is off");
        assertLt(
            int256(TickMath.TICK_CAP) + type(int16).max, type(int24).max, "a stored tick plus any buffer fits an int24"
        );
    }

    function test_setTickBuffer_revertsOnANegativeTickBuffer() public {
        IUniPoolPair coarse = _create(ONE_PERCENT);
        IUniPoolPair fine = _create(BASIS_POINT);
        int16 fineBuffer = fine.getTickBuffer();

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidTickBuffer.selector);
        factory.setTickBuffer(-1, _list(coarse, fine));
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidTickBuffer.selector);
        factory.setTickBuffer(type(int16).min, _list(fine));
        assertEq(coarse.getTickBuffer(), DefaultPairConfig.TICK_BUFFER, "a refused batch leaves the 1% pair");
        assertEq(fine.getTickBuffer(), fineBuffer, "a refused batch leaves the 0.01% pair");
    }

    function test_setTickBuffer_setsAnyBufferTheFeeBandAdmitsOnPairsOfDifferentTiers() public {
        IUniPoolPair coarse = _create(ONE_PERCENT);
        IUniPoolPair fine = _create(BASIS_POINT);
        int16[3] memory buffers = [fine.getTickBuffer(), 5001, type(int16).max];

        for (uint256 i; i < buffers.length; ++i) {
            factory.setTickBuffer(buffers[i], _list(coarse, fine));
            assertEq(coarse.getTickBuffer(), buffers[i], "1% pair");
            assertEq(fine.getTickBuffer(), buffers[i], "0.01% pair");
        }

        factory.setSwapPriceToleranceBps(type(uint16).max, _list(coarse, fine));
        factory.setTickBuffer(0, _list(coarse, fine));
        assertEq(coarse.getTickBuffer(), 0, "1% pair, spread guard off");
        assertEq(fine.getTickBuffer(), 0, "0.01% pair, spread guard off");
    }

    function test_setTickBuffer_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setTickBuffer(1, new IUniPoolPair[](0));
    }

    function _grid(uint64 lnBase) internal pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(lnBase, DefaultPairConfig.TICK_RANGE_SIZE);
    }

    function _create(uint24 tier) internal returns (IUniPoolPair pair_) {
        (pair_,) = createOpenPair(factory, address(token0), address(token1), tier, 1_000_000e18, 1_000_000e18, lp);
    }

    function _createWith(uint24 tier, PairCreationConfig memory config) internal returns (IUniPoolPair pair_) {
        (pair_,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), tier, 1_000_000e18, 1_000_000e18, lp, config
        );
    }

    function _list(IUniPoolPair a) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = a;
    }

    function _list(IUniPoolPair a, IUniPoolPair b) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](2);
        pairs_[0] = a;
        pairs_[1] = b;
    }

    function _swapToken0In(IUniPoolPair pair, uint128 amountIn) internal returns (uint256 out_) {
        uint256 balanceBefore = token1.balanceOf(trader);
        token0.mint(trader, amountIn);
        vm.startPrank(trader);
        token0.approve(address(pair), amountIn);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        vm.stopPrank();
        out_ = token1.balanceOf(trader) - balanceBefore;
    }

    function _assertPairGrid(IUniPoolPair pair, uint24 tier, TickGrid grid) internal view {
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = pair.getTickGrid();
        assertEq(lnBase, TickMath._lnBase(grid), "pair lnBase");
        assertEq(minTick, TickMath._minTick(grid), "pair minTick");
        assertEq(maxTick, TickMath._maxTick(grid), "pair maxTick");
        assertEq(rangeSize, TickMath._rangeSize(grid), "pair rangeSize");
        assertEq(factory.getPairTier(address(pair)), tier, "pair tier");
    }
}
