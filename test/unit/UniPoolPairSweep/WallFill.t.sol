// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

/// @title Unit test for {UniPoolPairSweep._computeWallFill}'s ZERO-PROCEEDS GUARD.
/// @notice A fill whose floored maker output is zero is NOT a fill: maker input must never be consumed for zero
/// proceeds (sub-output-quantum walls at extreme `B`, or sub-quantum partial remainders at any `B`). A taker-limited
/// fill spends the taker's whole budget and credits the makers the floor of what they sold.
contract WallFillTest is Test {
    uint256 constant WAD = 1e18;

    struct Case {
        bool isToken0Out;
        uint256 factor;
        uint256 resting;
        uint256 inRemaining;
        uint256 deliveryCap;
        uint256 minResidual;
        int24 tick;
    }

    using FixedPointMathLib for uint256;

    function _ctx(bool isToken0Out) private pure returns (Sweep.Ctx memory ctx) {
        ctx.isToken0Out = isToken0Out;
        ctx.precision0 = 1;
        ctx.precision1 = 1;
    }

    /// @notice FALLING: a token0-sell wall at an extreme HIGH `B` whose whole resting converts to zero token1 —
    /// the capacity-limited fill returns the all-zero split instead of consuming the maker input for nothing.
    function test_computeWallFill_wallLimitedZeroOutputIsNoFill() public pure {
        uint256 b = TickMath._calcPriceAtTick(3600, OnePercentGrid.GRID);
        uint256 orderResting = 1e15;
        assertEq(orderResting * WAD / b, 0, "precondition: the whole wall is worth zero output at B");
        Sweep.WallFill memory w = Sweep._computeWallFill(_ctx(true), b, 1e30, type(uint256).max, orderResting, 0);
        assertEq(w.filledInput, 0, "no maker input consumed");
        assertEq(w.makerOutput, 0, "no output owed");
    }

    /// @notice RISING mirror: a token1-sell wall at an extreme LOW `B` whose whole resting converts to zero token0
    /// returns the same all-zero split.
    function test_computeWallFill_zeroOutputGuardMirrorsRising() public pure {
        uint256 b = TickMath._calcPriceAtTick(-3600, OnePercentGrid.GRID);
        uint256 orderResting = 1e15;
        assertEq(orderResting * b / WAD, 0, "precondition: the whole wall is worth zero output at B");
        Sweep.WallFill memory w = Sweep._computeWallFill(_ctx(false), b, 1e30, type(uint256).max, orderResting, 0);
        assertEq(w.filledInput, 0, "no maker input consumed");
        assertEq(w.makerOutput, 0, "no output owed");
    }

    /// @notice A 1-wei wall remainder at a near-parity `B` floors to zero output and is skipped the same way — the
    /// partial-remainder case the placement gate cannot cover.
    function test_computeWallFill_oneWeiRemainderNearParitySkips() public pure {
        uint256 b = TickMath._calcPriceAtTick(69, OnePercentGrid.GRID);
        assertGt(b, WAD, "precondition: one wei of maker input is worth zero output at B");
        Sweep.WallFill memory w = Sweep._computeWallFill(_ctx(true), b, 1e24, type(uint256).max, 1, 0);
        assertEq(w.filledInput, 0, "no maker input consumed");
        assertEq(w.makerOutput, 0, "no output owed");
    }

    function test_computeWallFill_takerLimitedSpendsWholeBudgetAndCreditsTheFloor() public pure {
        uint256 b = TickMath._calcPriceAtTick(69, OnePercentGrid.GRID);
        Sweep.WallFill memory w = Sweep._computeWallFill(_ctx(true), b, 1000, type(uint256).max, 1e24, 0);
        assertEq(w.filledInput, 1000 * b / WAD, "taker flow valued at B");
        assertEq(w.flowUsed, 1000, "the whole budget is spent");
        assertEq(w.makerOutput, w.filledInput * WAD / b, "the makers are credited the floor of what they sold");
        assertEq(w.makerOutput, 999);
    }

    function _rescaleCtx(bool isToken0Out, uint256 minResidual) private pure returns (Sweep.Ctx memory ctx_) {
        ctx_.isToken0Out = isToken0Out;
        ctx_.precision0 = 1;
        ctx_.precision1 = 1;
        ctx_.minResidual = minResidual;
    }

    function _rescaleFill(Case memory c) private pure returns (uint256 newFactor_, bool fullyConsumed_) {
        uint256 keep = ExecMath._residualKeep(ExecMath.MIN_ENTRY_FACTOR, c.factor, c.resting);
        Sweep.WallFill memory w = Sweep._computeWallFill(
            _rescaleCtx(c.isToken0Out, c.minResidual),
            TickMath._calcPriceAtTick(c.tick, OnePercentGrid.GRID),
            c.inRemaining,
            c.deliveryCap,
            c.resting,
            keep
        );
        (newFactor_, fullyConsumed_) = ExecMath._applyFill(c.factor, c.resting, w.filledInput);
    }

    function testFuzz_computeWallFill_oneRescaleStepLiftsEveryPartialFillIntoTheLiveDomain(
        bool isToken0Out,
        uint256 factor,
        uint256 resting,
        uint256 inRemaining,
        uint256 deliveryCap,
        uint256 minResidual,
        int256 tickSeed
    ) public pure {
        Case memory c = Case({
            isToken0Out: isToken0Out,
            factor: bound(factor, ExecMath.RESCALE_FLOOR, RAY),
            resting: bound(resting, 1, 1e30),
            inRemaining: bound(inRemaining, 0, 1e36),
            deliveryCap: bound(deliveryCap, 0, type(uint128).max),
            minResidual: bound(minResidual, 0, 1e24),
            tick: int24(bound(tickSeed, -2000, 2000))
        });
        (uint256 newFactor, bool fullyConsumed) = _rescaleFill(c);
        if (fullyConsumed) return;
        assertLe(newFactor, c.factor, "a fill raised the factor");
        assertGe(newFactor, ExecMath.MIN_ENTRY_FACTOR, "a partial fill left the factor under the entry floor");
        if (newFactor < ExecMath.RESCALE_FLOOR) {
            uint256 lifted = newFactor * ExecMath.SCALE_STEP;
            assertGe(lifted, ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP, "one step left the factor too low");
            assertLt(lifted, RAY, "one step lifted the factor to RAY or above");
        }
    }

    function test_applyFill_landsExactlyOnTheRescaleFloor() public pure {
        (uint256 newFactor, bool fullyConsumed) = ExecMath._applyFill(RAY, 1e21, 1e21 - 1e15);
        assertFalse(fullyConsumed, "the fill closed the bucket");
        assertEq(newFactor, ExecMath.RESCALE_FLOOR, "the fill did not land on the rescale floor");
    }

    function test_applyFill_landsOneUnderTheRescaleFloor() public pure {
        (uint256 newFactor, bool fullyConsumed) = ExecMath._applyFill(RAY, 1e21 + 1, 1e21 + 1 - 1e15);
        assertFalse(fullyConsumed, "the fill closed the bucket");
        assertEq(newFactor, ExecMath.RESCALE_FLOOR - 1, "the fill did not land one under the rescale floor");
        assertLt(newFactor * ExecMath.SCALE_STEP, RAY, "one step from there reaches RAY");
    }

    function _decimalsCtx(bool isToken0Out, uint256 p0, uint256 p1) internal pure returns (Sweep.Ctx memory c) {
        c.isToken0Out = isToken0Out;
        c.inCoin = isToken0Out ? 1 : 0;
        c.outCoin = isToken0Out ? 0 : 1;
        c.precision0 = p0;
        c.precision1 = p1;
    }

    function _precision(uint8 pick) internal pure returns (uint256) {
        if (pick % 4 == 0) return 1;
        if (pick % 4 == 1) return 1e6;
        if (pick % 4 == 2) return 1e12;
        return 1e10;
    }

    function testFuzz_outToIn_floorsOnceOnTheValueAxis(uint128 amount, int16 tick, uint8 pick0, uint8 pick1)
        public
        pure
    {
        tick = int16(bound(int256(tick), -3000, 3000));
        uint256 p0 = _precision(pick0);
        uint256 p1 = _precision(pick1);
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertEq(
            Sweep._outToIn(true, amount, b, p0, p1), FixedPointMathLib.fullMulDiv(uint256(amount) * p0, WAD, b * p1)
        );
        assertEq(
            Sweep._outToIn(false, amount, b, p0, p1), FixedPointMathLib.fullMulDiv(uint256(amount) * p1, b, WAD * p0)
        );
    }

    function testFuzz_computeWallFill_takerLimitedFlowFloorsOnceOnTheValueAxis(
        uint128 budget,
        int16 tick,
        bool isToken0Out,
        uint8 pick0,
        uint8 pick1
    ) public pure {
        tick = int16(bound(int256(tick), -3000, 3000));
        uint256 p0 = _precision(pick0);
        uint256 p1 = _precision(pick1);
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint256 resting = type(uint128).max;
        vm.assume(budget < Sweep._outToInCeil(isToken0Out, resting, b, p0, p1));
        Sweep.WallFill memory w =
            Sweep._computeWallFill(_decimalsCtx(isToken0Out, p0, p1), b, budget, type(uint256).max, resting, 0);
        uint256 exact = isToken0Out
            ? FixedPointMathLib.fullMulDiv(uint256(budget) * p1, b, WAD * p0)
            : FixedPointMathLib.fullMulDiv(uint256(budget) * p0, WAD, b * p1);
        if (Sweep._outToIn(isToken0Out, exact, b, p0, p1) == 0) {
            assertEq(w.filledInput, 0, "a flow worth under one raw IN unit is not a fill");
        } else {
            assertEq(w.filledInput, exact);
        }
    }

    function test_outToIn_pricesTheSixDecimalMinimumAboveZero() public pure {
        uint256 b = TickMath._calcPriceAtTick(804, OnePercentGrid.GRID);
        assertEq(Sweep._outToIn(true, 1000, b, 1e12, 1), 335_440_486_104);
        assertEq(Sweep._outToIn(true, 2981, b, 1e12, 1), 999_948_089_078);
    }

    function _deliveredGrowth(uint256 filled, uint256 yieldValue, uint256 principal) private pure returns (uint256) {
        return filled.zeroFloorSub(principal.fullMulDiv(filled, yieldValue));
    }

    /// @notice Unit test for {UniPoolPairSweep._growthFundedCap} — the lent wall-fill GROWTH cap.
    /// A lent fill delivers `growth = yieldFilled − floor(principal·yieldFilled/yieldValue)` of accrued yield.
    /// The cap sizes the fill so that growth never exceeds `surplusBudget + frontBudget`, which is exactly the
    /// condition under which {UniPoolPairSweep._consumeFillBudgets} leaves no unfunded remainder to smear onto the
    /// shared
    /// `orderBalance`. This suite pins the cap's exactness — including the flooring seam, where the naive bound is
    /// off
    /// by one wei — and the two non-binding branches.
    function test_growthFundedCap_zeroRestingGrowthNeverBinds() public pure {
        assertEq(Sweep._growthFundedCap(1e24, 0, 0), type(uint256).max, "no growth to fund");
    }

    function test_growthFundedCap_fundingAtOrAboveRestingGrowthNeverBinds() public pure {
        assertEq(Sweep._growthFundedCap(1e24, 1000, 1000), type(uint256).max, "funding exactly covers the whole leg");
        assertEq(Sweep._growthFundedCap(1e24, 1000, 1001), type(uint256).max, "funding exceeds the whole leg");
    }

    function test_growthFundedCap_zeroFundingStopsAnyGrowingFill() public pure {
        assertEq(Sweep._growthFundedCap(1e24, 1, 0), 0, "no budget, no lent fill");
    }

    function test_growthFundedCap_clampsTheReportedUnfundedFill() public pure {
        uint256 principal = 50_000e18;
        uint256 yieldValue = 51_000e18;
        uint256 restingGrowth = yieldValue - principal;
        uint256 cap = Sweep._growthFundedCap(yieldValue, restingGrowth, 0);
        assertEq(cap, 0, "a fully unfunded wall fills nothing");
        assertEq(_deliveredGrowth(yieldValue, yieldValue, principal), restingGrowth, "the whole fill smears pre-cap");
    }

    function test_growthFundedCap_partialFundingFillsProportionally() public pure {
        uint256 principal = 50_000e18;
        uint256 yieldValue = 51_000e18;
        uint256 restingGrowth = yieldValue - principal;
        uint256 fundable = restingGrowth / 4;
        uint256 cap = Sweep._growthFundedCap(yieldValue, restingGrowth, fundable);
        assertEq(cap, yieldValue / 4, "a quarter of the funding fills a quarter of the wall");
        assertLe(_deliveredGrowth(cap, yieldValue, principal), fundable, "the capped fill is fully funded");
    }

    function testFuzz_growthFundedCap_cappedFillIsAlwaysFullyFunded(uint128 principal, uint128 growth, uint128 fundable)
        public
        pure
    {
        principal = uint128(bound(principal, 1, type(uint128).max - 1));
        growth = uint128(bound(growth, 1, type(uint128).max - principal));
        uint256 yieldValue = uint256(principal) + growth;
        uint256 cap = Sweep._growthFundedCap(yieldValue, growth, fundable);
        uint256 filled = FixedPointMathLib.min(cap, yieldValue);
        assertLe(
            _deliveredGrowth(filled, yieldValue, principal), fundable, "delivered growth outran the funding budget"
        );
    }

    function testFuzz_growthFundedCap_neverShavesAFundedFill(uint128 principal, uint128 growth, uint128 fundable)
        public
        pure
    {
        principal = uint128(bound(principal, 1, type(uint128).max - 1));
        growth = uint128(bound(growth, 1, type(uint128).max - principal));
        fundable = uint128(bound(fundable, growth, type(uint128).max));
        uint256 yieldValue = uint256(principal) + growth;
        assertEq(
            Sweep._growthFundedCap(yieldValue, growth, fundable),
            type(uint256).max,
            "a wall the budget can fund whole must not be clamped"
        );
    }

    function _actorCtx(bool isToken0Out, uint256 p0, uint256 p1, uint256 minResidual)
        internal
        pure
        returns (Sweep.Ctx memory c)
    {
        c.isToken0Out = isToken0Out;
        c.inCoin = isToken0Out ? 1 : 0;
        c.outCoin = isToken0Out ? 0 : 1;
        c.precision0 = p0;
        c.precision1 = p1;
        c.minResidual = minResidual;
    }

    function _actorPrecision(uint8 pick) internal pure returns (uint256) {
        if (pick % 3 == 0) return 1;
        if (pick % 3 == 1) return 1e10;
        return 1e12;
    }

    function _actorFill(Sweep.Ctx memory c, uint256 b, uint256 budget, uint256 resting)
        internal
        pure
        returns (Sweep.WallFill memory w)
    {
        w = Sweep._computeWallFill(c, b, budget, type(uint256).max, resting, 0);
    }

    function _ceil(Sweep.Ctx memory c, uint256 amountOut, uint256 b) internal pure returns (uint256) {
        return Sweep._outToInCeil(c.isToken0Out, amountOut, b, c.precision0, c.precision1);
    }

    function _floor(Sweep.Ctx memory c, uint256 amountOut, uint256 b) internal pure returns (uint256) {
        return Sweep._outToIn(c.isToken0Out, amountOut, b, c.precision0, c.precision1);
    }

    function test_computeWallFill_wallLimitedTakerPaysTheCeilingAndTheMakerIsCreditedTheFloor() public pure {
        Sweep.Ctx memory c = _actorCtx(true, 1, 1, 0);
        uint256 b = TickMath._calcPriceAtTick(69, OnePercentGrid.GRID);
        uint256 resting = 1e18 + 7;
        assertEq(_ceil(c, resting, b), _floor(c, resting, b) + 1, "the wall's exact value is not an integer");
        Sweep.WallFill memory w = _actorFill(c, b, 1e30, resting);
        assertEq(w.filledInput, resting, "wall-limited");
        assertEq(w.flowUsed, _ceil(c, resting, b), "the taker pays the ceiling");
        assertEq(w.makerOutput, _floor(c, resting, b), "the maker is credited the floor");
        assertEq(w.flowUsed - w.makerOutput, 1, "one raw IN unit stays in the pair");
    }

    function test_computeWallFill_risingWallLimitedMirrorsTheSplit() public pure {
        Sweep.Ctx memory c = _actorCtx(false, 1e12, 1, 0);
        uint256 b = TickMath._calcPriceAtTick(-37, OnePercentGrid.GRID);
        uint256 resting = 3e18 + 11;
        assertEq(_ceil(c, resting, b), _floor(c, resting, b) + 1, "the wall's exact value is not an integer");
        Sweep.WallFill memory w = _actorFill(c, b, 1e30, resting);
        assertEq(w.filledInput, resting);
        assertEq(w.flowUsed, _ceil(c, resting, b));
        assertEq(w.makerOutput, _floor(c, resting, b));
    }

    function test_computeWallFill_budgetOneUnitShortOfTheCeilingStaysTakerLimited() public pure {
        Sweep.Ctx memory c = _actorCtx(true, 1, 1, 0);
        uint256 b = TickMath._calcPriceAtTick(69, OnePercentGrid.GRID);
        uint256 resting = 1e18 + 7;
        uint256 capCost = _ceil(c, resting, b);
        Sweep.WallFill memory w = _actorFill(c, b, capCost - 1, resting);
        assertLt(w.filledInput, resting, "the floored cap cost no longer buys the whole wall");
        assertEq(w.flowUsed, capCost - 1);
        assertEq(w.makerOutput, _floor(c, w.filledInput, b));
        Sweep.WallFill memory whole = _actorFill(c, b, capCost, resting);
        assertEq(whole.filledInput, resting, "the ceiling buys it");
    }

    function test_computeWallFill_oneUnitWorthUnderOneUnitSkipsAndTwoUnitsFill() public pure {
        Sweep.Ctx memory c = _actorCtx(true, 1, 1e12, 0);
        uint256 b = TickMath._calcPriceAtTick(37, OnePercentGrid.GRID);
        assertGt(_floor(c, 1e30, b), 0, "a live wall");
        Sweep.WallFill memory one = _actorFill(c, b, 1, 1e30);
        assertEq(one.filledInput, 0, "one raw unit buys an amount worth under one unit: not a fill");
        assertEq(one.makerOutput, 0);
        assertEq(one.flowUsed, 0);
        Sweep.WallFill memory two = _actorFill(c, b, 2, 1e30);
        assertGt(two.filledInput, 0, "two raw units fill");
        assertEq(two.flowUsed, 2);
        assertEq(two.makerOutput, 1);
    }

    function test_computeWallFill_valuelessWallStaysUnfilledUnderAnyBudget() public pure {
        Sweep.Ctx memory c = _actorCtx(true, 1, 1, 0);
        uint256 b = TickMath._calcPriceAtTick(3600, OnePercentGrid.GRID);
        assertEq(_floor(c, 1e15, b), 0, "a wall worth under one raw IN unit");
        Sweep.WallFill memory w = _actorFill(c, b, type(uint128).max, 1e15);
        assertEq(w.filledInput, 0);
        assertEq(w.flowUsed, 0);
    }

    function test_outToInCeil_saturatesAtTheExtremeTickInsteadOfReverting() public pure {
        uint256 top = TickMath._calcPriceAtTick(OnePercentGrid.MAX_TICK, OnePercentGrid.GRID);
        uint256 bottom = TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK, OnePercentGrid.GRID);
        assertEq(Sweep._outToInCeil(false, type(uint128).max, top, 1, 1), type(uint256).max);
        assertEq(Sweep._outToInCeil(true, type(uint256).max / 2, bottom, 1, 1), type(uint256).max);
        assertGt(Sweep._outToInCeil(false, type(uint128).max, top, 1e12, 1), 1 << 200);
    }

    function testFuzz_computeWallFill_takerLimitedExactlyBelowTheCapCeiling(
        uint256 budget,
        uint256 resting,
        int16 tick,
        bool isToken0Out,
        uint8 pick0,
        uint8 pick1
    ) public pure {
        Sweep.Ctx memory c = _actorCtx(isToken0Out, _actorPrecision(pick0), _actorPrecision(pick1), 0);
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK));
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        resting = bound(resting, 1, 1e30);
        budget = bound(budget, 0, type(uint128).max);
        uint256 capCost = _ceil(c, resting, b);
        Sweep.WallFill memory w = _actorFill(c, b, budget, resting);
        if (_floor(c, resting, b) == 0) {
            assertEq(w.filledInput, 0, "a valueless wall never fills");
            return;
        }
        if (budget >= capCost) {
            assertEq(w.filledInput, resting, "a budget worth the cap buys the whole wall");
            assertEq(w.flowUsed, capCost, "at the ceiling of its value");
        } else {
            assertLt(w.filledInput, resting, "a budget under the ceiling cannot buy the whole wall");
            if (w.filledInput != 0) assertEq(w.flowUsed, budget, "and spends itself whole");
        }
    }

    function testFuzz_computeWallFill_wallLimitedTakerNeverPaysBelowTheExactValue(
        uint256 resting,
        int16 tick,
        bool isToken0Out,
        uint8 pick0,
        uint8 pick1
    ) public pure {
        Sweep.Ctx memory c = _actorCtx(isToken0Out, _actorPrecision(pick0), _actorPrecision(pick1), 0);
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK));
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        resting = bound(resting, 1, 1e30);
        uint256 capCost = _ceil(c, resting, b);
        vm.assume(capCost <= type(uint128).max);
        Sweep.WallFill memory w = _actorFill(c, b, capCost, resting);
        vm.assume(w.filledInput != 0);
        assertEq(w.filledInput, resting);
        assertGe(w.flowUsed, w.makerOutput, "the taker pays at least the maker's credit");
        assertLe(w.flowUsed - w.makerOutput, 1, "the wall-limited crumb is under one raw IN unit");
        Sweep.WallFill memory less = _actorFill(c, b, w.flowUsed - 1, resting);
        assertLt(less.filledInput, resting, "one unit less than the paid flow cannot buy the wall");
    }

    function testFuzz_computeWallFill_makersCreditedTheFloorAndTheCrumbStaysBounded(
        uint256 budget,
        uint256 resting,
        uint256 minResidual,
        int16 tick,
        bool isToken0Out,
        uint8 pick0,
        uint8 pick1
    ) public pure {
        Sweep.Ctx memory c = _actorCtx(isToken0Out, _actorPrecision(pick0), _actorPrecision(pick1), 0);
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK));
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        resting = bound(resting, 1, 1e30);
        c.minResidual = bound(minResidual, 0, resting);
        budget = bound(budget, 0, type(uint128).max);
        Sweep.WallFill memory w = Sweep._computeWallFill(c, b, budget, type(uint256).max, resting, 0);
        if (w.filledInput == 0) {
            assertEq(w.makerOutput, 0);
            assertEq(w.flowUsed, 0);
            return;
        }
        assertLe(w.filledInput, resting);
        assertEq(w.makerOutput, _floor(c, w.filledInput, b), "the makers are credited the floor");
        assertGe(w.makerOutput, 1, "a fill always pays the makers");
        assertGe(w.flowUsed, _ceil(c, w.filledInput, b), "the taker pays at least the ceiling of what it took");
        assertLe(w.flowUsed, budget, "never above the budget");
        uint256 crumb = w.flowUsed - w.makerOutput;
        if (w.flowUsed == budget) {
            assertLe(crumb, _ceil(c, 1, b), "a taker-limited crumb is under one OUT unit's value");
        } else {
            assertEq(w.flowUsed, _ceil(c, w.filledInput, b), "a wall-limited fill pays the ceiling");
            assertLe(crumb, 1);
        }
    }

    function _extremeCtx(bool isToken0Out, uint256 precision0, uint256 precision1)
        private
        pure
        returns (Sweep.Ctx memory ctx)
    {
        ctx.isToken0Out = isToken0Out;
        ctx.precision0 = precision0;
        ctx.precision1 = precision1;
    }

    function test_computeWallFill_projectionFlowAtExtremeBFillsWallLimited() public pure {
        uint256 b = TickMath._calcPriceAtTick(4000, OnePercentGrid.GRID);
        uint256 orderResting = 1e20;
        Sweep.WallFill memory w = Sweep._computeWallFill(
            _extremeCtx(true, 1, 1), b, Sweep.UNBOUNDED_FLOW, type(uint256).max, orderResting, 0
        );
        assertEq(w.filledInput, orderResting, "the whole wall fills under the projection flow");
        assertEq(w.makerOutput, orderResting * WAD / b, "maker output priced off the bounded cap");
        assertGt(w.makerOutput, 0, "the fill has proceeds");
    }

    function test_computeWallFill_projectionFlowAtMaxTickSkipsNotReverts() public pure {
        uint256 b = TickMath._calcPriceAtTick(OnePercentGrid.MAX_TICK, OnePercentGrid.GRID);
        Sweep.WallFill memory w =
            Sweep._computeWallFill(_extremeCtx(true, 1, 1), b, Sweep.UNBOUNDED_FLOW, type(uint256).max, 1e20, 0);
        assertEq(w.filledInput, 0, "zero-proceeds wall stays resting");
        assertEq(w.makerOutput, 0, "no output owed");
    }

    function test_computeWallFill_saturatedCapCostReadsTakerLimited() public pure {
        uint256 b = TickMath._calcPriceAtTick(13_000, OnePercentGrid.GRID);
        Sweep.WallFill memory w =
            Sweep._computeWallFill(_extremeCtx(false, 1, 1e12), b, 1e24, type(uint256).max, 1e30, 0);
        assertEq(w.filledInput, 0, "flow at an astronomical B floors to zero");
        assertEq(w.makerOutput, 0, "no output owed");
    }

    function test_computeWallFill_realBudgetAtExtremeBStillFills() public pure {
        uint256 b = TickMath._calcPriceAtTick(4000, OnePercentGrid.GRID);
        uint256 orderResting = 1e20;
        Sweep.WallFill memory w =
            Sweep._computeWallFill(_extremeCtx(true, 1, 1), b, 1e30, type(uint256).max, orderResting, 0);
        assertEq(w.filledInput, orderResting, "real budget covers the cap cost");
        assertEq(w.makerOutput, orderResting * WAD / b, "wall-limited pricing unchanged");
    }

    function test_outToIn_extremeBSaturatesInsteadOfReverting() public pure {
        uint256 b = TickMath._calcPriceAtTick(13_000, OnePercentGrid.GRID);
        assertEq(Sweep._outToIn(false, 1e30, b, 1, 1), type(uint256).max);
    }

    function test_flipToken1ValueOverflowRegionCannotProduceToken1() public pure {
        uint256 maxRaw = type(uint128).max;
        int24 lastFillableTick = TickMath._calcTickAtPrice(maxRaw * WAD, TickMath.Rounding.Down, OnePercentGrid.GRID);
        uint256 lastFillableB = TickMath._calcPriceAtTick(lastFillableTick, OnePercentGrid.GRID);

        // At every fillable 18/18 tick, even the largest possible token1 leg values safely.
        assertLe(maxRaw.fullMulDiv(lastFillableB, WAD), maxRaw * maxRaw);

        // Above that boundary, even the largest possible token0 source produces zero token1, so the placement and
        // wall-fill zero-output guards keep a token1 flip leg out of these ticks.
        uint256 firstUnfillableB = TickMath._calcPriceAtTick(lastFillableTick + 1, OnePercentGrid.GRID);
        assertGt(firstUnfillableB, maxRaw * WAD);
        assertEq(Sweep._outToIn(true, maxRaw, firstUnfillableB, 1, 1), 0);
    }

    function testFuzz_outToIn_matchesUnsaturatedFormulaWhenRepresentable(uint128 amount, int16 tick) public pure {
        tick = int16(bound(int256(tick), -3702, 3000));
        vm.assume(amount > 0);
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertEq(Sweep._outToIn(false, amount, b, 1, 1), uint256(amount) * b / WAD);
        assertEq(Sweep._outToIn(true, amount, b, 1, 1), uint256(amount) * WAD / b);
    }

    function _fills(bool isToken0Out, uint256 budget, uint256 b, uint256 p0, uint256 p1, uint256 resting)
        internal
        pure
        returns (uint256 filled)
    {
        Sweep.WallFill memory w =
            Sweep._computeWallFill(_decimalsCtx(isToken0Out, p0, p1), b, budget, type(uint256).max, resting, 0);
        filled = w.filledInput;
    }

    function outToInUp(bool isToken0Out, uint256 amountOut, uint256 b, uint256 p0, uint256 p1)
        external
        pure
        returns (uint256)
    {
        return Sweep._outToInUp(isToken0Out, amountOut, b, p0, p1);
    }

    function testFuzz_outToInUp_isTheSmallestBudgetWhoseFillReachesTheTarget(
        uint128 target,
        int16 tick,
        bool isToken0Out,
        uint8 pick0,
        uint8 pick1
    ) public {
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK));
        target = uint128(bound(target, 1, 1e30));
        uint256 p0 = _precision(pick0);
        uint256 p1 = _precision(pick1);
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint256 resting = type(uint128).max;

        try this.outToInUp(isToken0Out, target, b, p0, p1) returns (uint256 budget) {
            assertGe(budget, 1, "a nonzero target is never free");
            uint256 capCost = Sweep._outToInCeil(isToken0Out, resting, b, p0, p1);
            vm.assume(budget < capCost);
            if (_fills(isToken0Out, budget, b, p0, p1, resting) == 0) {
                assertEq(budget, 1, "only a one-wei budget can buy an amount worth under one unit");
                assertGe(_fills(isToken0Out, 2, b, p0, p1, resting), target, "two wei buy the target");
                return;
            }
            assertGe(_fills(isToken0Out, budget, b, p0, p1, resting), target, "the budget buys the target");
            if (budget > 1) {
                assertLt(_fills(isToken0Out, budget - 1, b, p0, p1, resting), target, "one wei less falls short");
            }
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector, "typed");
            assertLt(
                _fills(isToken0Out, type(uint128).max, b, p0, p1, resting),
                target,
                "refused only when no uint128 budget buys the target"
            );
        }
    }

    function test_outToInUp_extremePriceFloorsTheChargeAtOneWei() public pure {
        uint256 bottom = TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK, OnePercentGrid.GRID);
        assertEq(Sweep._outToInUp(false, 1, bottom, 1, 1), 1, "token1 out at the cheapest B costs one wei");
        assertGe(_fills(false, 1, bottom, 1, 1, 1e30), 1, "that wei buys at least the target");
        uint256 top = TickMath._calcPriceAtTick(OnePercentGrid.MAX_TICK, OnePercentGrid.GRID);
        assertEq(Sweep._outToInUp(true, 1, top, 1, 1), 1, "token0 out at the dearest B costs one wei");
        assertEq(_fills(true, 1, top, 1, 1, 1e60), 0, "that wei buys an amount worth under one wei: no fill");
        assertGe(_fills(true, 2, top, 1, 1, 1e60), 1, "two wei buy at least the target");
    }

    function test_outToInUp_revertsTypedInsteadOfSaturating() public {
        uint256 top = TickMath._calcPriceAtTick(OnePercentGrid.MAX_TICK, OnePercentGrid.GRID);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        this.outToInUp(false, 1e30, top, 1, 1);
        uint256 bottom = TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK, OnePercentGrid.GRID);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        this.outToInUp(true, 1e30, bottom, 1, 1);
        assertEq(Sweep._outToInUp(true, 1e30, top, 1, 1), 1, "a dear-for-the-maker B keeps the charge at one wei");
    }
}
