// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult, TickData, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../../src/libraries/UniPoolPairLiquidate.sol";
import {
    UniPoolPairLiquidatePreview as LiquidatePreview
} from "../../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract PreviewStabilizationHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant INITIAL_RESERVE = 1_000_000e18;
    uint128 internal constant LEFT_AFTER_FIRST = 1000e18;
    uint128 internal constant HIGH_AMOUNT = 5e15;
    uint128 internal constant LOW_AMOUNT = INITIAL_RESERVE - LEFT_AFTER_FIRST;
    uint128 internal constant LOW_COLLATERAL = INITIAL_RESERVE;
    uint128 internal constant HIGH_COLLATERAL = 1e18;
    int16 internal constant LOW_TICK = -1;
    int16 internal constant HIGH_TICK = -2;

    function seedTwoPassBacklog(IERC20 token0, IERC20 token1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.tokenAddress = token0;
        s.token1.tokenAddress = token1;
        s.futureAnn = ANN;
        s.futureGamma = GAMMA;
        s.initialAnn = ANN;
        s.initialGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = uint64(block.timestamp);
        s.priceScale = WAD;
        s.precision0 = 1;
        s.tickGrid = OnePercentGrid.GRID;
        s.precision1 = 1;
        s.priceBuy = WAD;
        s.priceSell = WAD;
        s.priceOracle = WAD;
        s.lastPrices = WAD;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        s.maTime = 866;
        s.priceDecay = 120;
        s.lastUpdateTimestamp = uint64(block.timestamp);
        s.token0.pricingReserve = INITIAL_RESERVE;
        s.token1.pricingReserve = INITIAL_RESERVE;
        s.token0.interestMultiplier = uint184(RAY);
        s.token1.interestMultiplier = uint184(RAY);
        s.token0.supplyIndex = RAY;
        s.token1.supplyIndex = RAY;
        s.token1.frontedYield = int128(LEFT_AFTER_FIRST / 10);
        s.token0.reserveShares = INITIAL_RESERVE;
        s.token1.reserveShares = INITIAL_RESERVE;
        s.token0.totalSupplyShares = uint160(INITIAL_RESERVE + HIGH_COLLATERAL);
        s.token1.totalSupplyShares = uint160(INITIAL_RESERVE);
        s.token0.lentCollatTotal = HIGH_COLLATERAL;
        s.token0.lowestTick = type(int24).max;
        s.token1.lowestTick = HIGH_TICK;
        s.token0.collateralBalance = LOW_COLLATERAL + HIGH_COLLATERAL;
        s.invariantD = CryptoSwapMath._getD(ANN, GAMMA, INITIAL_RESERVE, INITIAL_RESERVE);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        s.token1.totalBorrowed = LOW_AMOUNT + HIGH_AMOUNT;
        s.token1.scaledBorrow = uint256(LOW_AMOUNT) + uint256(HIGH_AMOUNT);
        Utils._getMainStorage().lpSupply = 2 * uint256(INITIAL_RESERVE);
        TickData storage low = s.token1.tick[Ticks._calcTickId(LOW_TICK, uint232(0))];
        low.loans = 1;
        low.scaledDebt = uint192(LOW_AMOUNT);
        low.amount = LOW_AMOUNT;
        low.collateral = LOW_COLLATERAL;
        TickData storage high = s.token1.tick[Ticks._calcTickId(HIGH_TICK, uint232(0))];
        high.loans = 1;
        high.scaledDebt = uint192(HIGH_AMOUNT);
        high.amount = HIGH_AMOUNT;
        high.collateral = HIGH_COLLATERAL;
        high.lentCollateral = HIGH_COLLATERAL;
        high.collateralShares = HIGH_COLLATERAL;
        s.token1.tickBitmap.set(Utils._calcBitmapIndex(LOW_TICK));
        s.token1.tickBitmap.set(Utils._calcBitmapIndex(HIGH_TICK));
    }

    function previewStable() external view returns (LiquidationResult memory result_) {
        (result_,,) = LiquidatePreview._previewLiquidation(type(uint256).max);
    }

    function previewReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        (LiquidationResult memory result,,) = LiquidatePreview._previewLiquidation(type(uint256).max);
        reserve0_ = result.reserve0;
        reserve1_ = result.reserve1;
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        reserve0_ = s.token0.pricingReserve;
        reserve1_ = s.token1.pricingReserve;
    }

    function storedToken1Loans() external view returns (uint256 loans_) {
        TokenStorage storage token1 = Utils._getMainStorage().token1;
        loans_ = token1.tick[Ticks._calcTickId(LOW_TICK, token1.tickVersion[LOW_TICK])].loans
            + token1.tick[Ticks._calcTickId(HIGH_TICK, token1.tickVersion[HIGH_TICK])].loans;
    }
}

contract PreviewStabilizationParityTest is Test {
    PreviewStabilizationHarness harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        harness = _newSeededHarness();
        harness.executeStable();
        vm.warp(vm.getBlockTimestamp() + 4 hours);
    }

    function _newSeededHarness() internal returns (PreviewStabilizationHarness seeded_) {
        seeded_ = new PreviewStabilizationHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(seeded_), 3_000_000e18);
        token1.mint(address(seeded_), 3_000_000e18);
        seeded_.seedTwoPassBacklog(IERC20(address(token0)), IERC20(address(token1)));
    }

    function test_previewReserves_matchesTwoPassStabilization() public {
        (uint128 previewR0, uint128 previewR1) = harness.previewReserves();

        LiquidationResult memory executed = harness.executeStable();
        (uint128 committedR0, uint128 committedR1) = harness.committedReserves();

        assertEq(executed.parked1, harness.storedToken1Loans() != 0, "a surviving backlog is a parked backlog");
        assertEq(uint256(previewR1), uint256(committedR1), "previewed reserve1 matches stabilized reserve1");
        assertEq(uint256(previewR0), uint256(committedR0), "previewed reserve0 matches stabilized reserve0");
    }

    function test_previewLiquidation_countsBothPasses() public {
        LiquidationResult memory preview = harness.previewStable();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(preview.liquidatedTicks1, executed.liquidatedTicks1, "preview walks the same ticks as execution");
        assertEq(preview.totalPositions1, executed.totalPositions1, "preview counts the same positions as execution");
        assertEq(preview.totalAmount1, executed.totalAmount1, "preview writes off the same principal as execution");
        assertEq(preview.totalCollateral0, executed.totalCollateral0, "preview seizes the same collateral as execution");
    }

    function test_previewLiquidation_writesOffTheSameFront() public {
        PreviewStabilizationHarness seeded = _newSeededHarness();
        LiquidationResult memory preview = seeded.previewStable();

        LiquidationResult memory executed = seeded.executeStable();

        assertGt(executed.frontLoss1, 0, "the settle writes part of the front off");
        assertEq(preview.frontLoss1, executed.frontLoss1, "preview writes off the same front as execution");
    }

    function test_liquidateUntilStable_aggregatesLentCollateralAcrossTicks() public {
        PreviewStabilizationHarness seeded = _newSeededHarness();
        LiquidationResult memory preview = seeded.previewStable();
        LiquidationResult memory executed = seeded.executeStable();

        assertEq(executed.liquidatedTicks1, 2, "the stabilization settles both ticks");
        assertGt(preview.totalLentCollateral0, 0, "the deeper tick seizes lent collateral");
        assertEq(executed.totalLentCollateral0, preview.totalLentCollateral0, "lent collateral is aggregated");
        assertEq(executed.collateralShares0, preview.collateralShares0, "collateral shares are aggregated");
    }
}
