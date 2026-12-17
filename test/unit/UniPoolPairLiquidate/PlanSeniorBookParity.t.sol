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

contract PlanSeniorBookHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant RESERVE = 1_000_000e18;
    uint128 internal constant LOAN0 = 100_000e18;
    uint128 internal constant LENT_COLLATERAL1 = 120_000e18;
    uint128 internal constant LOAN1 = 600_000e18;
    uint128 internal constant COLLATERAL0 = 700_000e18;
    int16 internal constant DUE_TICK = -1;

    function seed(IERC20 token0, IERC20 token1) external {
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
        s.invariantD = CryptoSwapMath._getD(ANN, GAMMA, RESERVE, RESERVE);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        Utils._getMainStorage().lpSupply = 2 * uint256(RESERVE);
        _seedSide(s.token0, RAY, LOAN0);
        _seedSide(s.token1, 2 * RAY, LOAN1);
        TickData storage lent = s.token0.tick[Ticks._calcTickId(DUE_TICK, uint232(0))];
        lent.collateral = LENT_COLLATERAL1;
        lent.lentCollateral = LENT_COLLATERAL1;
        lent.collateralShares = LENT_COLLATERAL1;
        s.token1.collateralBalance = LENT_COLLATERAL1;
        s.token1.lentCollatTotal = LENT_COLLATERAL1;
        s.token1.totalSupplyShares = uint160(RESERVE + LENT_COLLATERAL1);
        s.token1.tick[Ticks._calcTickId(DUE_TICK, uint232(0))].collateral = COLLATERAL0;
        s.token0.collateralBalance = COLLATERAL0;
    }

    function _seedSide(TokenStorage storage token, uint256 multiplier, uint128 loan) private {
        token.pricingReserve = RESERVE;
        token.interestMultiplier = uint184(multiplier);
        token.supplyIndex = RAY;
        token.reserveShares = RESERVE;
        token.totalSupplyShares = uint160(RESERVE);
        token.lowestTick = DUE_TICK;
        token.totalBorrowed = loan;
        token.scaledBorrow = loan;
        TickData storage td = token.tick[Ticks._calcTickId(DUE_TICK, uint232(0))];
        td.loans = 1;
        td.scaledDebt = uint192(loan);
        td.amount = loan;
        token.tickBitmap.set(Utils._calcBitmapIndex(DUE_TICK));
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function previewPreamble() external view returns (LiquidationResult memory result_) {
        result_ = LiquidatePreview.previewPreamble();
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserve0_, reserve1_) = (s.token0.pricingReserve, s.token1.pricingReserve);
    }

    function committedShares1() external view returns (uint256 reserveShares_, uint256 totalSupplyShares_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserveShares_, totalSupplyShares_) = (s.token1.reserveShares, s.token1.totalSupplyShares);
    }
}

contract PlanSeniorBookParityTest is Test {
    PlanSeniorBookHarness harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        harness = new PlanSeniorBookHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness), 3_000_000e18);
        token1.mint(address(harness), 3_000_000e18);
        harness.seed(IERC20(address(token0)), IERC20(address(token1)));
    }

    function test_liquidateUntilStable_secondPassAdmitsTheTickTheSeizureUnfenced() public {
        LiquidationResult memory executed = harness.executeStable();

        (uint256 reserveShares1, uint256 totalSupplyShares1) = harness.committedShares1();
        assertEq(executed.liquidatedTicks0, 1);
        assertEq(executed.liquidatedTicks1, 1);
        assertFalse(executed.parked1);
        assertEq(totalSupplyShares1, reserveShares1);
    }

    function test_previewPreamble_seniorBookFollowsThePassProjection() public {
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();
        (uint128 committedR0, uint128 committedR1) = harness.committedReserves();

        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.liquidatedTicks1, executed.liquidatedTicks1);
        assertEq(preview.parked1, executed.parked1);
        assertEq(uint256(preview.reserve0), uint256(committedR0));
        assertEq(uint256(preview.reserve1), uint256(committedR1));
    }
}
