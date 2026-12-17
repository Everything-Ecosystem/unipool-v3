// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult, TickData, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../../src/libraries/UniPoolPairLiquidate.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { LiquidationPlanWalkHarness } from "./LiquidationPlanWalk.t.sol";

contract OutOfRatioOrientationHarness is LiquidationPlanWalkHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    function addLoan(bool isToken0, int24 tick, uint128 amount, uint128 collateral) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        TokenStorage storage other = isToken0 ? s.token1 : s.token0;
        TickData storage td = token.tick[Ticks._calcTickId(tick, uint232(0))];
        td.loans += 1;
        td.scaledDebt += uint192(amount);
        td.amount += amount;
        td.collateral += collateral;
        token.tickBitmap.set(Utils._calcBitmapIndex(tick));
        if (tick < token.lowestTick) token.lowestTick = tick;
        token.totalBorrowed += amount;
        token.scaledBorrow += amount;
        other.collateralBalance += collateral;
    }

    function setValueScale(uint64 precision0, uint64 precision1, uint256 priceScale) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.precision0, s.precision1, s.priceScale) = (precision0, precision1, priceScale);
    }

    function setRamp(uint64 ann, uint64 initialGamma, uint64 futureGamma, uint64 start, uint64 end) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.initialAnn, s.futureAnn) = (ann, ann);
        (s.initialGamma, s.futureGamma) = (initialGamma, futureGamma);
        (s.initialAGammaTime, s.futureAGammaTime) = (start, end);
    }

    function restamp() external {
        Utils._getMainStorage().lastUpdateTimestamp = uint64(block.timestamp);
    }

    function executeExternal(uint256 maxIter) external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateExternal(maxIter);
    }

    function loansAt(bool isToken0, int24 tick) external view returns (uint256 loans_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        loans_ = token.tick[Ticks._calcTickId(tick, token.tickVersion[tick])].loans;
    }

    function totalBorrowed() external view returns (uint128 borrowed0_, uint128 borrowed1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (borrowed0_, borrowed1_) = (s.token0.totalBorrowed, s.token1.totalBorrowed);
    }

    function status() external view returns (PriceEma.Priceability status_) {
        status_ = PriceEma.committedStatus(Utils._getMainStorage());
    }
}

contract OutOfRatioOrientationSkipTest is Test {
    uint128 internal constant DEEP = 1_000_000e18;
    uint128 internal constant DRAINED = 1e15;
    int24 internal constant PRICED_DUE_TICK = -1;
    int24 internal constant FAR_TICK = 3000;
    uint128 internal constant SKIP_LOAN = 1000e18;
    uint128 internal constant SWEEP_LOAN = 5e14;
    uint128 internal constant SWEEP_COLLATERAL = 6e14;
    uint64 internal constant USDC_PRECISION = 1e12;
    uint256 internal constant BTC_PRICE_SCALE = 100_000 * WAD;
    uint64 internal constant STABLE_ANN = 400_000_000;
    uint64 internal constant GAMMA_START = 1e17;
    uint64 internal constant GAMMA_PAST_THE_SHARE = 2e17;
    uint64 internal constant GAMMA_UNDER_THE_SHARE = 15e16;
    uint128 internal constant RAMP_SHORT_SIDE = 49_000e18;
    uint128 internal constant RAMP_LOAN = 1000e18;
    uint128 internal constant RAMP_COLLATERAL = 2000e18;

    function setUp() public {
        placePinnedLibraries();
    }

    function _seeded(uint128 reserve0, uint128 reserve1) internal returns (OutOfRatioOrientationHarness harness_) {
        vm.warp(1_000_000);
        harness_ = new OutOfRatioOrientationHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness_), 3 * uint256(DEEP));
        token1.mint(address(harness_), 3 * uint256(DEEP));
        harness_.seed(IERC20(address(token0)), IERC20(address(token1)), reserve0, reserve1, 0, 0);
    }

    function _sweepAndSkip(
        uint128 reserve0,
        uint128 reserve1,
        bool sweep0,
        uint128 sweepLoan,
        uint128 sweepCollateral,
        uint128 skipLoan
    ) internal returns (OutOfRatioOrientationHarness harness_) {
        harness_ = _seeded(reserve0, reserve1);
        harness_.addLoan(sweep0, FAR_TICK, sweepLoan, sweepCollateral);
        harness_.addLoan(!sweep0, PRICED_DUE_TICK, skipLoan, skipLoan);
    }

    function _assertSweptAndSkipped(
        OutOfRatioOrientationHarness harness,
        bool sweep0,
        uint128 sweepLoan,
        uint128 sweepCollateral,
        uint128 skipLoan
    ) internal {
        assertEq(uint8(harness.status()), uint8(PriceEma.Priceability.OutOfRatio), "the entry state is drained");
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        (uint256 swept, uint256 skipped) = sweep0
            ? (executed.liquidatedTicks0, executed.liquidatedTicks1)
            : (executed.liquidatedTicks1, executed.liquidatedTicks0);
        assertEq(swept, 1, "the drained borrow side is swept past any price");
        assertEq(skipped, 0, "the other borrow side is skipped");
        assertFalse(executed.parked0, "token0 is left unparked");
        assertFalse(executed.parked1, "token1 is left unparked");
        assertEq(harness.loansAt(sweep0, FAR_TICK), 0);
        assertEq(harness.loansAt(!sweep0, PRICED_DUE_TICK), 1, "the skipped loan survives");
        (uint128 borrowed0, uint128 borrowed1) = harness.totalBorrowed();
        assertEq(sweep0 ? borrowed0 : borrowed1, 0);
        assertEq(sweep0 ? borrowed1 : borrowed0, skipLoan, "the skipped side's debt is untouched");
        (uint128 after0, uint128 after1) = harness.committedReserves();
        assertEq(after0, sweep0 ? reserve0 - sweepLoan : reserve0 + sweepCollateral);
        assertEq(after1, sweep0 ? reserve1 + sweepCollateral : reserve1 - sweepLoan);
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0, "the preview walks token0 as the commit");
        assertEq(preview.liquidatedTicks1, executed.liquidatedTicks1, "the preview walks token1 as the commit");
        assertEq(preview.parked0, executed.parked0);
        assertEq(preview.parked1, executed.parked1);
        assertEq(preview.reserve0, after0);
        assertEq(preview.reserve1, after1);
    }

    function _assertKeeperSkip(
        OutOfRatioOrientationHarness harness,
        bool sweep0,
        uint128 sweepLoan,
        uint128 sweepCollateral
    ) internal {
        LiquidationResult memory keeper = harness.executeExternal(type(uint256).max);

        assertEq(sweep0 ? keeper.liquidatedTicks0 : keeper.liquidatedTicks1, 1);
        assertEq(sweep0 ? keeper.liquidatedTicks1 : keeper.liquidatedTicks0, 0);
        assertFalse(keeper.parked0, "the commit re-check finds no token0 tick due");
        assertFalse(keeper.parked1, "the commit re-check finds no token1 tick due");
        assertEq(harness.loansAt(!sweep0, PRICED_DUE_TICK), 1);
        assertEq(sweep0 ? keeper.totalAmount0 : keeper.totalAmount1, sweepLoan);
        assertEq(sweep0 ? keeper.totalCollateral1 : keeper.totalCollateral0, sweepCollateral);
    }

    function test_liquidateUntilStable_outOfRatioSweepsToken1AndSkipsToken0WhenToken1IsDrained() public {
        OutOfRatioOrientationHarness harness =
            _sweepAndSkip(DEEP, DRAINED, false, SWEEP_LOAN, SWEEP_COLLATERAL, SKIP_LOAN);

        _assertSweptAndSkipped(harness, false, SWEEP_LOAN, SWEEP_COLLATERAL, SKIP_LOAN);
    }

    function test_liquidateUntilStable_outOfRatioSweepsToken0AndSkipsToken1WhenToken0IsDrained() public {
        OutOfRatioOrientationHarness harness =
            _sweepAndSkip(DRAINED, DEEP, true, SWEEP_LOAN, SWEEP_COLLATERAL, SKIP_LOAN);

        _assertSweptAndSkipped(harness, true, SWEEP_LOAN, SWEEP_COLLATERAL, SKIP_LOAN);
    }

    function test_liquidateExternal_outOfRatioCommitRecheckLeavesTheSkippedSideUnparked() public {
        _assertKeeperSkip(
            _sweepAndSkip(DEEP, DRAINED, false, SWEEP_LOAN, SWEEP_COLLATERAL, SKIP_LOAN),
            false,
            SWEEP_LOAN,
            SWEEP_COLLATERAL
        );
        _assertKeeperSkip(
            _sweepAndSkip(DRAINED, DEEP, true, SWEEP_LOAN, SWEEP_COLLATERAL, SKIP_LOAN),
            true,
            SWEEP_LOAN,
            SWEEP_COLLATERAL
        );
    }

    function test_liquidateUntilStable_outOfRatioScalesToken0ByItsPrecisionBeforeOrienting() public {
        OutOfRatioOrientationHarness harness = _sweepAndSkip(1e12, 1e12, false, 5e11, 7e6, 1e9);
        harness.setValueScale(USDC_PRECISION, 1, BTC_PRICE_SCALE);

        _assertSweptAndSkipped(harness, false, 5e11, 7e6, 1e9);
    }

    function test_liquidateUntilStable_outOfRatioScalesToken1ByThePriceScaleBeforeOrienting() public {
        OutOfRatioOrientationHarness harness = _sweepAndSkip(5e6, 1e18, true, 2e6, 1e14, 1e16);
        harness.setValueScale(USDC_PRECISION, 1, BTC_PRICE_SCALE);

        _assertSweptAndSkipped(harness, true, 2e6, 1e14, 1e16);
    }

    function test_liquidateUntilStable_aGammaRampPastTheShortSideShareSweepsItsHealthyLoan() public {
        OutOfRatioOrientationHarness harness = _seeded(DEEP, RAMP_SHORT_SIDE);
        harness.addLoan(false, FAR_TICK, RAMP_LOAN, RAMP_COLLATERAL);
        harness.addLoan(true, FAR_TICK, RAMP_LOAN, RAMP_LOAN);
        harness.setRamp(
            STABLE_ANN, GAMMA_START, GAMMA_PAST_THE_SHARE, uint64(block.timestamp), uint64(block.timestamp + 1 days)
        );
        assertEq(uint8(harness.status()), uint8(PriceEma.Priceability.Priced), "the ramp starts on a priced pool");
        LiquidationResult memory before = harness.previewPreamble();
        assertEq(before.liquidatedTicks0 + before.liquidatedTicks1, 0, "no loan is due at the ramp's start");
        assertFalse(before.parked0 || before.parked1);

        vm.warp(block.timestamp + 1 days);
        harness.restamp();
        assertEq(
            uint8(harness.status()), uint8(PriceEma.Priceability.OutOfRatio), "the raised floor reads the pool drained"
        );
        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks1, 1, "the short side's loan is swept though no price reached it");
        assertEq(executed.liquidatedTicks0, 0);
        assertFalse(executed.parked0);
        assertFalse(executed.parked1);
        assertEq(executed.totalCollateral0, RAMP_COLLATERAL, "the whole collateral is seized");
        assertEq(harness.loansAt(false, FAR_TICK), 0);
        assertEq(harness.loansAt(true, FAR_TICK), 1);
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(reserve0, DEEP + RAMP_COLLATERAL);
        assertEq(reserve1, RAMP_SHORT_SIDE - RAMP_LOAN);
    }

    function test_liquidateUntilStable_aGammaRampStoppingUnderTheShortSideShareLeavesTheLoan() public {
        OutOfRatioOrientationHarness harness = _seeded(DEEP, RAMP_SHORT_SIDE);
        harness.addLoan(false, FAR_TICK, RAMP_LOAN, RAMP_COLLATERAL);
        harness.setRamp(
            STABLE_ANN, GAMMA_START, GAMMA_UNDER_THE_SHARE, uint64(block.timestamp), uint64(block.timestamp + 1 days)
        );

        vm.warp(block.timestamp + 1 days);
        harness.restamp();
        assertEq(uint8(harness.status()), uint8(PriceEma.Priceability.Priced));
        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks1, 0);
        assertFalse(executed.parked1);
        assertEq(harness.loansAt(false, FAR_TICK), 1);
        (uint128 reserve0, uint128 reserve1) = harness.committedReserves();
        assertEq(reserve0, DEEP);
        assertEq(reserve1, RAMP_SHORT_SIDE);
    }
}
