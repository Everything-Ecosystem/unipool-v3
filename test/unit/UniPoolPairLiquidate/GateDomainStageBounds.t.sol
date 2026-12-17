// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult, TickData } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_X_RATIO } from "../../../src/libraries/CryptoSwapConstants.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { GateDomainFrontLossHarness } from "./LiquidationPlanWalk.t.sol";

contract GateDomainStageBoundsHarness is GateDomainFrontLossHarness {
    function setTickCollateral(int24 tick, uint128 collateral) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TickData storage td = s.token0.tick[Ticks._calcTickId(tick, uint232(0))];
        s.token1.collateralBalance = s.token1.collateralBalance - td.collateral + collateral;
        td.collateral = collateral;
    }

    function setPriceLevel(uint256 price) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.priceScale = price;
        s.priceBuy = price;
        s.priceSell = price;
        s.priceOracle = price;
        s.lastPrices = price;
    }
}

contract GateDomainStageBoundsTest is Test {
    using FixedPointMathLib for uint256;

    int16 internal constant TICK_A = -2;
    int16 internal constant TICK_B = -1;
    uint128 internal constant RATIO_R0 = 900_080e15;
    uint128 internal constant RATIO_R1 = 1_000_000e18;
    uint128 internal constant RATIO_AMOUNT_A = 10e18;
    uint128 internal constant RATIO_AMOUNT_B = 790e18;
    uint128 internal constant SCALE_R0 = 1e30;
    uint128 internal constant SCALE_R1 = 99e31;
    uint128 internal constant SCALE_AMOUNT = 1e28;

    function setUp() public {
        placePinnedLibraries();
    }

    function _seeded(uint128 reserve0, uint128 reserve1, uint128 amountA, uint128 amountB)
        internal
        returns (GateDomainStageBoundsHarness harness_)
    {
        GateDomainFrontLossHarness.Due[] memory dues = new GateDomainFrontLossHarness.Due[](2);
        dues[0] = GateDomainFrontLossHarness.Due({ tick: TICK_A, amount: amountA });
        dues[1] = GateDomainFrontLossHarness.Due({ tick: TICK_B, amount: amountB });
        vm.warp(1_000_000);
        harness_ = new GateDomainStageBoundsHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness_), 3 * uint256(reserve1));
        token1.mint(address(harness_), 3 * uint256(reserve1));
        harness_.seed(IERC20(address(token0)), IERC20(address(token1)), reserve0, reserve1, RAY, 0, dues);
    }

    function _scaleSeeded(uint256 collateralB) internal returns (GateDomainStageBoundsHarness harness_) {
        harness_ = _seeded(SCALE_R0, SCALE_R1, SCALE_AMOUNT, SCALE_AMOUNT);
        harness_.setTickCollateral(TICK_B, uint128(collateralB));
    }

    function _priceScaled(uint256 price, int16 shift, uint128 reserve1)
        internal
        returns (GateDomainStageBoundsHarness harness_)
    {
        GateDomainFrontLossHarness.Due[] memory dues = new GateDomainFrontLossHarness.Due[](2);
        dues[0] = GateDomainFrontLossHarness.Due({ tick: TICK_A + shift, amount: RATIO_AMOUNT_A });
        dues[1] = GateDomainFrontLossHarness.Due({ tick: TICK_B + shift, amount: RATIO_AMOUNT_B });
        vm.warp(1_000_000);
        harness_ = new GateDomainStageBoundsHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness_), 3 * uint256(RATIO_R1));
        token1.mint(address(harness_), 6 * uint256(RATIO_R1));
        harness_.seed(IERC20(address(token0)), IERC20(address(token1)), RATIO_R0, reserve1, RAY, 0, dues);
        harness_.setPriceLevel(price);
        harness_.setTickCollateral(TICK_A + shift, uint128(uint256(RATIO_AMOUNT_A).fullMulDiv(WAD, price)));
        harness_.setTickCollateral(TICK_B + shift, uint128(uint256(RATIO_AMOUNT_B).fullMulDiv(WAD, price)));
    }

    function _assertPreviewMatches(GateDomainStageBoundsHarness harness, LiquidationResult memory preview)
        internal
        view
    {
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(preview.reserve0, reserve0, "the preview twin lands on the committed token0 reserve");
        assertEq(preview.reserve1, reserve1, "the preview twin lands on the committed token1 reserve");
    }

    function test_gate_admitsATickLeavingExactlyTheRatioFloorAndThePlanRefusesTheWalk() public {
        GateDomainStageBoundsHarness harness = _seeded(RATIO_R0, RATIO_R1, RATIO_AMOUNT_A, RATIO_AMOUNT_B);
        uint256 lo = RATIO_R0 - RATIO_AMOUNT_A - RATIO_AMOUNT_B;
        uint256 hi = RATIO_R1 + RATIO_AMOUNT_A + RATIO_AMOUNT_B;
        assertEq(lo.fullMulDiv(WAD, hi), MIN_X_RATIO, "tick B leaves the ratio exactly at the floor");
        assertTrue(harness.committedPriced(), "the entry state prices, so the gate arms");
        assertTrue(harness.projectedPriceable(RATIO_R0 - RATIO_AMOUNT_A, RATIO_R1 + RATIO_AMOUNT_A));
        assertFalse(harness.projectedPriceable(uint128(lo), uint128(hi)), "the solve refuses the floor state");
        (bool planned, bool admits) = harness.plan(Constants.PREAMBLE_LIQUIDATION_ITER, true);
        assertTrue(planned);
        assertFalse(admits, "the gate admits tick B, so the plan sees the floor state and refuses the walk");
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 0, "the refused walk commits no tick");
        assertTrue(executed.parked0);
        assertFalse(executed.parked1);
        assertEq(harness.storedLoans0(), 2);
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(reserve0, RATIO_R0);
        assertEq(reserve1, RATIO_R1);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.parked0, executed.parked0);
        _assertPreviewMatches(harness, preview);
    }

    function test_gate_parksATickLeavingOneWeiUnderTheRatioFloorAndThePrefixCommits() public {
        GateDomainStageBoundsHarness harness = _seeded(RATIO_R0, RATIO_R1 + 1, RATIO_AMOUNT_A, RATIO_AMOUNT_B);
        uint256 lo = RATIO_R0 - RATIO_AMOUNT_A - RATIO_AMOUNT_B;
        uint256 hi = RATIO_R1 + 1 + RATIO_AMOUNT_A + RATIO_AMOUNT_B;
        assertEq(lo.fullMulDiv(WAD, hi), MIN_X_RATIO - 1, "tick B leaves the ratio one wei under the floor");
        (bool planned, bool admits) = harness.plan(Constants.PREAMBLE_LIQUIDATION_ITER, true);
        assertTrue(planned);
        assertTrue(admits, "the gate stops the walk before tick B, so the plan admits the prefix");
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 1, "tick A commits");
        assertTrue(executed.parked0, "tick B parks");
        assertEq(harness.storedLoans0(), 1);
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(reserve0, RATIO_R0 - RATIO_AMOUNT_A);
        assertEq(reserve1, RATIO_R1 + 1 + RATIO_AMOUNT_A);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.parked0, executed.parked0);
        _assertPreviewMatches(harness, preview);
    }

    function test_gate_parksATickOneWeiUnderTheRatioFloorInValueAtADoubledPriceScale() public {
        GateDomainStageBoundsHarness harness = _priceScaled(2 * WAD, -70, RATIO_R1 / 2 + 1);
        uint256 lo = RATIO_R0 - RATIO_AMOUNT_A - RATIO_AMOUNT_B;
        uint256 hiRaw = RATIO_R1 / 2 + 1 + (RATIO_AMOUNT_A + RATIO_AMOUNT_B) / 2;
        assertLt(lo.fullMulDiv(WAD, 2 * hiRaw), MIN_X_RATIO, "in value tick B leaves the ratio under the floor");
        assertGt(lo.fullMulDiv(WAD, hiRaw), MIN_X_RATIO, "in raw units tick B would leave it above the floor");
        assertTrue(harness.committedPriced());
        (bool planned, bool admits) = harness.plan(Constants.PREAMBLE_LIQUIDATION_ITER, true);
        assertTrue(planned);
        assertTrue(admits, "the gate stops the walk before tick B, so the plan admits the prefix");
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 1, "tick A commits");
        assertTrue(executed.parked0, "tick B parks");
        assertEq(harness.storedLoans0(), 1);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.parked0, executed.parked0);
        _assertPreviewMatches(harness, preview);
    }

    function test_gate_admitsATickExactlyAtTheRatioFloorInValueAtAHalvedPriceScale() public {
        GateDomainStageBoundsHarness harness = _priceScaled(WAD / 2, 70, 2 * RATIO_R1);
        uint256 lo = RATIO_R0 - RATIO_AMOUNT_A - RATIO_AMOUNT_B;
        uint256 hiRaw = 2 * RATIO_R1 + 2 * (RATIO_AMOUNT_A + RATIO_AMOUNT_B);
        assertEq(lo.fullMulDiv(WAD, hiRaw / 2), MIN_X_RATIO, "in value tick B leaves the ratio exactly at the floor");
        assertLt(lo.fullMulDiv(WAD, hiRaw), MIN_X_RATIO, "in raw units tick B would leave it under the floor");
        assertTrue(harness.committedPriced());
        (bool planned, bool admits) = harness.plan(Constants.PREAMBLE_LIQUIDATION_ITER, true);
        assertTrue(planned);
        assertFalse(admits, "the gate admits tick B, so the plan sees the floor state and refuses the walk");
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 0, "the refused walk commits no tick");
        assertTrue(executed.parked0);
        assertEq(harness.storedLoans0(), 2);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.parked0, executed.parked0);
        _assertPreviewMatches(harness, preview);
    }

    function test_gate_admitsATickLiftingTheLargerBalanceExactlyToMaxX() public {
        GateDomainStageBoundsHarness harness = _scaleSeeded(MAX_X - SCALE_R1 - SCALE_AMOUNT);
        assertTrue(harness.committedPriced());
        assertTrue(harness.projectedPriceable(SCALE_R0 - 2 * SCALE_AMOUNT, uint128(MAX_X)), "the curve prices at MAX_X");
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 2, "both ticks commit");
        assertFalse(executed.parked0);
        assertEq(harness.storedLoans0(), 0);
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(reserve0, SCALE_R0 - 2 * SCALE_AMOUNT);
        assertEq(reserve1, MAX_X);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.parked0, executed.parked0);
        _assertPreviewMatches(harness, preview);
    }

    function test_gate_parksATickLiftingTheLargerBalanceOneWeiOverMaxX() public {
        GateDomainStageBoundsHarness harness = _scaleSeeded(MAX_X - SCALE_R1 - SCALE_AMOUNT + 1);
        uint256 lo = SCALE_R0 - 2 * SCALE_AMOUNT;
        assertGt(lo.fullMulDiv(WAD, MAX_X + 1), MIN_X_RATIO, "the ratio leg alone would admit tick B");
        assertFalse(harness.projectedPriceable(uint128(lo), uint128(MAX_X + 1)));
        (bool planned, bool admits) = harness.plan(Constants.PREAMBLE_LIQUIDATION_ITER, true);
        assertTrue(planned);
        assertTrue(admits, "the gate stops the walk before tick B, so the plan admits the prefix");
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 1, "tick A commits");
        assertTrue(executed.parked0, "tick B parks on the absolute bound");
        assertEq(harness.storedLoans0(), 1);
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(reserve0, SCALE_R0 - SCALE_AMOUNT);
        assertEq(reserve1, SCALE_R1 + SCALE_AMOUNT);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.parked0, executed.parked0);
        _assertPreviewMatches(harness, preview);
    }
}
