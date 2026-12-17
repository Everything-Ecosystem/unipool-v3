// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult, TickData, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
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

contract PreviewParkFlagHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant RESERVE = 1_000_000e18;

    mapping(bool => int24[]) internal seededTicks;

    function seedCurve(IERC20 token0, IERC20 token1) external {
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
        _seedSide(s.token0);
        _seedSide(s.token1);
    }

    function _seedSide(TokenStorage storage token) private {
        token.pricingReserve = RESERVE;
        token.interestMultiplier = uint184(RAY);
        token.supplyIndex = RAY;
        token.reserveShares = RESERVE;
        token.totalSupplyShares = uint160(RESERVE);
        token.lowestTick = type(int24).max;
    }

    function setMultiplier(bool isToken0, uint256 multiplier) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).interestMultiplier = uint184(multiplier);
    }

    function addTick(bool isToken0, int16 tick, uint128 loan, uint128 collateral, uint128 lentCollateral) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage borrowed = isToken0 ? s.token0 : s.token1;
        TokenStorage storage collateralSide = isToken0 ? s.token1 : s.token0;
        _seed(isToken0, tick);
        borrowed.totalBorrowed += loan;
        borrowed.scaledBorrow += loan;
        if (tick < borrowed.lowestTick) borrowed.lowestTick = tick;
        TickData storage td = borrowed.tick[Ticks._calcTickId(tick, uint232(0))];
        td.loans = 1;
        td.scaledDebt = uint192(loan);
        td.amount = loan;
        td.collateral = collateral;
        td.lentCollateral = lentCollateral;
        td.collateralShares = lentCollateral;
        borrowed.tickBitmap.set(Utils._calcBitmapIndex(tick));
        collateralSide.collateralBalance += collateral;
        collateralSide.lentCollatTotal += lentCollateral;
        collateralSide.totalSupplyShares += uint160(lentCollateral);
    }

    function setLowestTick(bool isToken0, int16 tick) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).lowestTick = tick;
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function executeStableTwice()
        external
        returns (bool firstParked0_, bool firstParked1_, bool secondParked0_, bool secondParked1_)
    {
        Liquidate.liquidateUntilStable(State.updateState());
        (firstParked0_, firstParked1_) = (Utils._parked(true), Utils._parked(false));
        Liquidate.liquidateUntilStable(State.updateState());
        (secondParked0_, secondParked1_) = (Utils._parked(true), Utils._parked(false));
    }

    function previewPreamble() external view returns (LiquidationResult memory result_) {
        result_ = LiquidatePreview.previewPreamble();
    }

    function executeSinglePass(uint256 maxIter) external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateExternal(maxIter);
    }

    function previewSinglePass(uint256 maxIter) external view returns (LiquidationResult memory result_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        State.UpdatedState memory state = State._previewUpdateState();
        (Liquidate.EntryTicks memory entry,) = Liquidate._entryTicks(s, state, result_);
        Liquidate._computeSinglePass(maxIter, state, result_, entry);
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserve0_, reserve1_) = (s.token0.pricingReserve, s.token1.pricingReserve);
    }

    function storedLoans() external view returns (uint256 loans0_, uint256 loans1_) {
        (loans0_, loans1_) = (_liveLoans(true), _liveLoans(false));
    }

    function _seed(bool isToken0, int24 tick) private {
        int24[] storage ticks = seededTicks[isToken0];
        for (uint256 i; i < ticks.length; ++i) {
            if (ticks[i] == tick) return;
        }
        ticks.push(tick);
    }

    function _liveLoans(bool isToken0) private view returns (uint256 loans_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        int24[] storage ticks = seededTicks[isToken0];
        for (uint256 i; i < ticks.length; ++i) {
            loans_ += token.tick[Ticks._calcTickId(ticks[i], token.tickVersion[ticks[i]])].loans;
        }
    }
}

contract PreviewParkFlagParityTest is Test {
    uint128 internal constant RESERVE = 1_000_000e18;

    uint128 internal constant DUST_LOAN = 1000e18;

    uint128 internal constant REBASED_LOAN = 600_000e18;

    uint128 internal constant REBASED_COLLATERAL = 700_000e18;

    uint128 internal constant OVERSIZED_LOAN = 1_500_000e18;

    uint128 internal constant LENT_COLLATERAL = 120_000e18;

    PreviewParkFlagHarness internal harness;

    uint128 internal constant DOMAIN_CROSSING_LOAN = 999_600e18;

    uint128 internal constant SECOND_PASS_DOMAIN_CROSSING_LOAN = 1_119_600e18;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        harness = new PreviewParkFlagHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness), 5 * uint256(RESERVE));
        token1.mint(address(harness), 5 * uint256(RESERVE));
        harness.seedCurve(IERC20(address(token0)), IERC20(address(token1)));
    }

    function _assertMirrors(LiquidationResult memory preview, LiquidationResult memory executed) internal view {
        (uint128 r0, uint128 r1) = harness.committedReserves();
        assertEq(uint256(preview.reserve0), uint256(r0));
        assertEq(uint256(preview.reserve1), uint256(r1));
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0);
        assertEq(preview.liquidatedTicks1, executed.liquidatedTicks1);
        assertEq(preview.parked0, executed.parked0);
        assertEq(preview.parked1, executed.parked1);
        (executed.debtBefore0, executed.debtBefore1) = (0, 0);
        assertEq(abi.encode(preview), abi.encode(executed));
    }

    function _seedDustLadder(bool isToken0, uint256 ticks) internal {
        for (uint256 i = ticks; i > 0; --i) {
            harness.addTick(isToken0, -int16(uint16(i)), DUST_LOAN, DUST_LOAN, 0);
        }
    }

    function _seedAboveLadder(bool isToken0, uint256 ticks) internal {
        for (uint256 i = ticks; i > 0; --i) {
            harness.addTick(isToken0, int16(uint16(40 + i)), DUST_LOAN, DUST_LOAN, 0);
        }
    }

    function _seedSeniorBookLadder(uint256 ticks0) internal {
        harness.setMultiplier(false, 2 * RAY);
        for (uint256 i = ticks0; i > 1; --i) {
            harness.addTick(true, -int16(uint16(i)), DUST_LOAN, 0, 0);
        }
        harness.addTick(true, -1, DUST_LOAN, LENT_COLLATERAL, LENT_COLLATERAL);
    }

    function test_previewPreamble_gateRefusalAtTheFirstTickParksTheSide() public {
        harness.addTick(false, -1, OVERSIZED_LOAN, OVERSIZED_LOAN, 0);
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks1, 0);
        assertFalse(executed.parked0);
        assertTrue(executed.parked1);
    }

    function test_previewPreamble_gateRefusalAfterAnAdmittedPrefixParksTheSide() public {
        harness.addTick(false, -2, DUST_LOAN, DUST_LOAN, 0);
        harness.addTick(false, -1, OVERSIZED_LOAN, OVERSIZED_LOAN, 0);
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks1, 1);
        assertFalse(executed.parked0);
        assertTrue(executed.parked1);
    }

    function test_previewPreamble_aTickALaterPassAdmitsIsNotParked() public {
        _seedSeniorBookLadder(1);
        harness.addTick(false, -1, REBASED_LOAN, REBASED_COLLATERAL, 0);
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0, 1);
        assertEq(executed.liquidatedTicks1, 1);
        assertFalse(executed.parked0);
        assertFalse(executed.parked1);
    }

    function test_previewPreamble_secondPassBudgetStopParksOnlyTheSideWithADueTickInHand() public {
        _seedSeniorBookLadder(63);
        harness.addTick(false, -2, REBASED_LOAN, REBASED_COLLATERAL, 0);
        harness.addTick(false, -1, DUST_LOAN, DUST_LOAN, 0);
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0, 63);
        assertEq(executed.liquidatedTicks1, 1);
        (, uint256 loans1) = harness.storedLoans();
        assertEq(loans1, 1);
        assertFalse(executed.parked0);
        assertTrue(executed.parked1);
    }

    function test_previewPreamble_secondPassSpendingTheBudgetWithNothingDueIsNotParked() public {
        _seedSeniorBookLadder(63);
        harness.addTick(false, -1, REBASED_LOAN, REBASED_COLLATERAL, 0);
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0 + executed.liquidatedTicks1, 64);
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans0 + loans1, 0);
        assertFalse(executed.parked0);
        assertFalse(executed.parked1);
    }

    function test_previewPreamble_firstPassSpendingTheBudgetParksBothSides() public {
        _seedDustLadder(true, 64);
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0, 64);
        (uint256 loans0,) = harness.storedLoans();
        assertEq(loans0, 0);
        assertTrue(executed.parked0);
        assertTrue(executed.parked1);
    }

    function test_previewSinglePass_budgetStopWithADueTickInHandParksTheSide() public {
        _seedDustLadder(true, 5);
        LiquidationResult memory preview = harness.previewSinglePass(2);

        LiquidationResult memory executed = harness.executeSinglePass(2);

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0, 2);
        assertTrue(executed.parked0);
        assertFalse(executed.parked1);
    }

    function test_previewSinglePass_zeroBudgetSettlesOneTickAndParksTheRest() public {
        _seedDustLadder(true, 3);
        LiquidationResult memory preview = harness.previewSinglePass(0);

        LiquidationResult memory executed = harness.executeSinglePass(0);

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0, 1);
        assertTrue(executed.parked0);
    }

    function test_previewSinglePass_budgetSpentOnTheLastDueTickIsNotParked() public {
        _seedDustLadder(true, 3);
        LiquidationResult memory preview = harness.previewSinglePass(3);

        LiquidationResult memory executed = harness.executeSinglePass(3);

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0, 3);
        assertFalse(executed.parked0);
    }

    function testFuzz_previewPreamble_mirrorsTheDoor(
        uint8 ticks0,
        uint8 ticks1,
        uint8 specialLoan,
        bool specialFirst,
        bool seniorBook
    ) public {
        uint256 n0 = bound(ticks0, 0, 70);
        uint256 n1 = bound(ticks1, 0, 70);
        uint256 special = bound(specialLoan, 0, 2);
        if (seniorBook && n0 != 0) {
            _seedSeniorBookLadder(n0);
        } else {
            _seedDustLadder(true, n0);
        }
        for (uint256 i = n1; i > 0; --i) {
            bool isSpecial = special != 0 && i == (specialFirst ? n1 : 1);
            if (!isSpecial) {
                harness.addTick(false, -int16(uint16(i)), DUST_LOAN, DUST_LOAN, 0);
            } else if (special == 1) {
                harness.addTick(false, -int16(uint16(i)), REBASED_LOAN, REBASED_COLLATERAL, 0);
            } else {
                harness.addTick(false, -int16(uint16(i)), OVERSIZED_LOAN, OVERSIZED_LOAN, 0);
            }
        }
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
    }

    function test_liquidateUntilStable_ticksAboveTheThresholdLeaveTheDoorIdle() public {
        _seedAboveLadder(true, 12);
        _seedAboveLadder(false, 12);
        harness.setLowestTick(true, -200);
        (uint128 r0, uint128 r1) = harness.committedReserves();
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        assertEq(executed.liquidatedTicks0 + executed.liquidatedTicks1, 0, "nothing settles");
        assertFalse(executed.parked0 || executed.parked1, "nothing parks");
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans0, 12, "token0 loans kept");
        assertEq(loans1, 12, "token1 loans kept");
        (uint128 r0After, uint128 r1After) = harness.committedReserves();
        assertEq(r0After, r0, "token0 reserve kept");
        assertEq(r1After, r1, "token1 reserve kept");
    }

    function test_liquidateUntilStable_anIdleCallClearsAnEarlierParkedVerdict() public {
        _seedDustLadder(true, 64);
        _seedAboveLadder(false, 3);

        (bool first0, bool first1, bool second0, bool second1) = harness.executeStableTwice();

        assertTrue(first0 && first1, "the budget-spending pass parks both sides");
        assertFalse(second0 || second1, "the idle pass clears the verdict");
    }

    function testFuzz_previewPreamble_mirrorsTheDoorAroundTheThreshold(
        uint8 due0,
        uint8 above0,
        uint8 due1,
        uint8 above1,
        bool staleLowest0,
        bool staleLowest1
    ) public {
        _seedAboveLadder(true, bound(above0, 0, 20));
        _seedAboveLadder(false, bound(above1, 0, 20));
        _seedDustLadder(true, bound(due0, 0, 70));
        _seedDustLadder(false, bound(due1, 0, 70));
        if (staleLowest0) harness.setLowestTick(true, -200);
        if (staleLowest1) harness.setLowestTick(false, -200);
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        _assertMirrors(preview, executed);
        (uint256 loans0After, uint256 loans1After) = harness.storedLoans();
        assertEq(loans0 - loans0After, executed.totalPositions0, "token0 loans settled");
        assertEq(loans1 - loans1After, executed.totalPositions1, "token1 loans settled");
    }

    function _admitEveryPlan() internal {
        Liquidate.PlanSolves memory solves;
        vm.mockCall(
            address(LiquidatePreview),
            abi.encodeWithSelector(LiquidatePreview.planLiquidation.selector),
            abi.encode(true, true, false, false, solves)
        );
    }

    function _runDoor(bool keeper) internal returns (LiquidationResult memory result_) {
        result_ = keeper ? harness.executeSinglePass(Constants.PREAMBLE_LIQUIDATION_ITER) : harness.executeStable();
    }

    function _assertTheRefusedWalkTripsOnceAdmitted(bool keeper, bool isToken0) internal {
        uint256 snapshot = vm.snapshotState();
        harness.addTick(isToken0, -1, DOMAIN_CROSSING_LOAN, DOMAIN_CROSSING_LOAN, 0);
        LiquidationResult memory refused = _runDoor(keeper);
        assertEq(refused.liquidatedTicks0 + refused.liquidatedTicks1, 0);
        assertEq(refused.parked0, isToken0);
        assertEq(refused.parked1, !isToken0);
        _admitEveryPlan();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationUnpriceable.selector);
        _runDoor(keeper);

        vm.clearMockedCalls();
        vm.revertToState(snapshot);
    }

    function _assertAnAdmittedPricedCommitSettles(bool keeper) internal {
        uint256 snapshot = vm.snapshotState();
        harness.addTick(true, -1, DUST_LOAN, DUST_LOAN, 0);
        harness.addTick(false, -1, DUST_LOAN, DUST_LOAN, 0);
        _admitEveryPlan();

        LiquidationResult memory settled = _runDoor(keeper);

        assertEq(settled.liquidatedTicks0, 1);
        assertEq(settled.liquidatedTicks1, 1);
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans0 + loans1, 0);
        vm.clearMockedCalls();
        vm.revertToState(snapshot);
    }

    function test_liquidate_revertsLiquidationUnpriceableWhenAnAdmittedPlansCommitLeavesTheDomain() public {
        _assertTheRefusedWalkTripsOnceAdmitted(true, true);
        _assertTheRefusedWalkTripsOnceAdmitted(true, false);
    }

    function test_liquidateUntilStable_revertsLiquidationUnpriceableWhenAnAdmittedPlansCommitLeavesTheDomain() public {
        _assertTheRefusedWalkTripsOnceAdmitted(false, true);
        _assertTheRefusedWalkTripsOnceAdmitted(false, false);
    }

    function test_liquidateUntilStable_revertsLiquidationUnpriceableWhenOnlyTheSecondPassLeavesTheDomain() public {
        harness.setMultiplier(false, 2 * RAY);
        harness.addTick(true, -1, DUST_LOAN, LENT_COLLATERAL, LENT_COLLATERAL);
        harness.addTick(false, -1, SECOND_PASS_DOMAIN_CROSSING_LOAN, SECOND_PASS_DOMAIN_CROSSING_LOAN, 0);
        _admitEveryPlan();
        uint256 snapshot = vm.snapshotState();
        LiquidationResult memory firstPass = harness.executeSinglePass(Constants.PREAMBLE_LIQUIDATION_ITER);
        assertEq(firstPass.liquidatedTicks0, 1);
        assertEq(firstPass.liquidatedTicks1, 0);
        assertTrue(firstPass.parked1);
        vm.revertToState(snapshot);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationUnpriceable.selector);
        harness.executeStable();
    }

    function test_liquidate_anAdmittedPlanWhoseCommitStaysPricedSettlesOnBothDoors() public {
        _assertAnAdmittedPricedCommitSettles(true);
        _assertAnAdmittedPricedCommitSettles(false);
    }
}
