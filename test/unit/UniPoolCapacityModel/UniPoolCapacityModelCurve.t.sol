// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { UniPoolCapacityModelCurveFixture } from "./UniPoolCapacityModelCurveFixture.sol";
import { stdError } from "forge-std/StdError.sol";

contract UniPoolCapacityModelCurveTest is UniPoolCapacityModelCurveFixture {
    using FixedPointMathLib for uint256;

    bytes4 internal constant DOMAIN = UniPoolCapacityModelCurve.UniPoolCapacityModelCurveDomain.selector;

    uint256 internal constant MIN_P = 1e7;

    uint256 internal constant MAX_P = 1e29;

    uint256 internal constant ANY_HINT = 1;

    uint256 internal constant ABOVE_THE_KNEE = 1e17;

    uint256 internal constant DUST_PRICE_SCALE = 1e5;

    uint256 internal constant BALANCED = 1e24;

    uint256 internal constant PRICE_SCALE_UNDER_ONE_PER_FLOOR_PRICE = 1e15;

    uint256 internal constant INVARIANT_OFF_THE_RESERVES = 1_993_400e18;

    uint256 internal constant STALE_CHECKPOINT = 2e24;

    int24 internal constant UNDER_THE_GRID = OnePercentGrid.MIN_TICK - 1;

    function test_grossBorrowCapacity_scalesBySideCapOverTheReserveBucket() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        ctx.borrowLimitBps = 8500;
        uint256 reserveCap = uint256(ctx.curve.reserve0) * 8500 / BPS;
        ctx.sideCap = reserveCap;
        (uint256 tickFlat, uint256 rangeFlat) = model.grossBorrowCapacity(ctx);
        assertEq(tickFlat, tickCap);
        assertEq(rangeFlat, rangeCap);
        ctx.sideCap = reserveCap + 450_000e18;
        (uint256 tickScaled, uint256 rangeScaled) = model.grossBorrowCapacity(ctx);
        assertEq(tickScaled, tickCap * ctx.sideCap / reserveCap);
        assertEq(rangeScaled, rangeCap * ctx.sideCap / reserveCap);
        (uint256 tickFor, uint256 rangeFor) = model.grossBorrowCapacityFor(ctx, 1, 1);
        assertEq(tickFor, tickScaled);
        assertEq(rangeFor, rangeScaled);
        ctx.borrowLimitBps = 0;
        (uint256 tickNoBucket, uint256 rangeNoBucket) = model.grossBorrowCapacity(ctx);
        assertEq(tickNoBucket, tickCap);
        assertEq(rangeNoBucket, rangeCap);
    }

    function test_grossBorrowCapacity_matchesBisectionOracle_nearPegToken0() public view {
        _assertOracle(_ctx(), 23_740_729_108_703_260_759_828, 52_423_770_875_526_240_078_973, "gallery");
    }

    function test_grossBorrowCapacity_matchesBisectionOracle_token1Side() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.isToken0 = false;
        _assertOracle(ctx, 16_208_933_378_691_257_112_558, 41_574_129_915_296_854_082_766, "token1");
    }

    function test_grossBorrowCapacity_matchesBisectionOracle_imbalancedPool() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.reserve0 = 2_600_000e18;
        ctx.curve.reserve1 = 700_000e18;
        ctx.tick = -30;
        ctx.rangeLower = -30;
        ctx.rangeUpper = -20;
        _assertOracle(ctx, 13_406_709_618_477_302_623_614, 34_262_891_641_772_237_880_269, "imbalanced");
    }

    function test_grossBorrowCapacity_matchesBisectionOracle_interestMultiplier() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.interestMultiplier = RAY * 3 / 2;
        ctx.tick = -20;
        ctx.rangeLower = -20;
        ctx.rangeUpper = -10;
        _assertOracle(ctx, 24_800_530_569_247_341_921_000, 53_933_031_008_400_914_935_140, "multiplier");
    }

    function test_grossBorrowCapacity_matchesBisectionOracle_tickInsideTruncatedRange() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.tick = -55;
        ctx.rangeLower = -58;
        ctx.rangeUpper = -50;
        _assertOracle(ctx, 19_276_931_689_657_324_040_222, 40_275_358_874_026_540_968_354, "truncated");
    }

    function test_grossBorrowCapacity_tickLegsTelescopeToRange() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.maxBorrowPerTickBps = uint32(BPS);
        ctx.maxBorrowPerTickRangeBps = uint32(BPS);
        uint256 sum;
        for (int24 tick = ctx.rangeLower; tick < ctx.rangeUpper; tick++) {
            ctx.tick = tick;
            (uint256 tickCap,) = model.grossBorrowCapacity(ctx);
            sum += tickCap;
        }
        (, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertLe(sum, rangeCap, "each tick leg shrinks inward, so their sum never exceeds the range leg");
        assertApproxEqRel(sum, rangeCap, 1e15, "the tick legs telescope to the range leg");
    }

    function test_grossBorrowCapacity_nearPegTickNeverOutCapsTheSide() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 tickCap,) = model.grossBorrowCapacity(ctx);
        assertLt(tickCap, uint256(ctx.curve.reserve0) * ctx.maxBorrowPerTickBps / BPS, "a tick never out-caps the side");
    }

    function test_grossBorrowCapacity_pricesStatesTheBisectionDraftCouldNot() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.tick = 300;
        ctx.rangeLower = 300;
        ctx.rangeUpper = 310;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0, "far tick prices");
        assertGt(rangeCap, tickCap, "and its range");

        ctx = _ctx();
        ctx.curve.ann = 4 * 10_000;
        ctx.curve.gamma = MAX_GAMMA;
        ctx.tick = 120;
        ctx.rangeLower = 120;
        ctx.rangeUpper = 130;
        (tickCap, rangeCap) = model.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0, "low-amplification pool prices");
        assertGt(rangeCap, tickCap, "and its range");
    }

    function test_grossBorrowCapacity_failsClosedInsteadOfReverting() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.reserve1 = 1;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);

        ctx = _ctx();
        ctx.curve.reserve0 = 0;
        (tickCap, rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function test_grossBorrowCapacity_failsClosedOnUnreachablePrice() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.tick = OnePercentGrid.MAX_TICK - 1;
        ctx.rangeLower = OnePercentGrid.MAX_TICK - 1;
        ctx.rangeUpper = OnePercentGrid.MAX_TICK;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0, "a price the invariant cannot reach prices at zero");
        assertEq(rangeCap, 0, "on both legs");
    }

    function test_grossBorrowCapacity_emptyRangeReturnsZeroRangeCap() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.rangeLower = -50;
        ctx.rangeUpper = -50;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0, "the tick leg prices independently of the range leg");
        assertEq(rangeCap, 0, "a truncated-empty range prices at zero");
    }

    function test_curveBorrowCapacities_revertsWhereGrossFailsClosed() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.reserve1 = 1;
        vm.expectRevert();
        model.curveBorrowCapacities(ctx);
    }

    function test_grossBorrowCapacity_gasWithinBudget() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        uint256 gasBefore = gasleft();
        model.grossBorrowCapacity(ctx);
        uint256 used = gasBefore - gasleft();
        console2.log("grossBorrowCapacity gas (gallery context):", used);
        assertLt(used, GAS_BUDGET);
    }

    function test_grossOrderCapacity_matchesTheStaticLadderOrientation() public view {
        ICapacityModel.OrderCapacityContext memory ctx;
        ctx.grid = OnePercentGrid.GRID;
        ctx.inputIsToken0 = true;
        ctx.tick = 50;
        ctx.rangeLower = 50;
        ctx.rangeUpper = 60;
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        uint256 sum;
        for (int24 tick = ctx.rangeLower; tick < ctx.rangeUpper; tick++) {
            ctx.tick = tick;
            (uint256 tickCap,) = model.grossOrderCapacity(ctx);
            assertGt(tickCap, 0);
            sum += tickCap;
        }
        (, uint256 rangeCap) = model.grossOrderCapacity(ctx);
        assertLe(sum, rangeCap);
        assertApproxEqRel(sum, rangeCap, 1e15, "order tick legs telescope to the range leg");

        ctx.inputIsToken0 = false;
        ctx.tick = 90;
        ctx.rangeLower = 90;
        ctx.rangeUpper = 100;
        (uint256 tickCap1, uint256 rangeCap1) = model.grossOrderCapacity(ctx);
        assertGt(tickCap1, 0);
        assertGt(rangeCap1, tickCap1);
    }

    function test_grossOrderCapacity_emptyRangeReturnsZeroRangeCap() public view {
        ICapacityModel.OrderCapacityContext memory ctx;
        ctx.grid = OnePercentGrid.GRID;
        ctx.inputIsToken0 = false;
        ctx.tick = 90;
        ctx.rangeLower = 90;
        ctx.rangeUpper = 100;
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        (, uint256 rangeCap) = model.grossOrderCapacity(ctx);
        assertGt(rangeCap, 0, "a whole range has depth");

        ctx.rangeLower = 100;
        (, uint256 emptyRangeCap) = model.grossOrderCapacity(ctx);
        assertEq(emptyRangeCap, 0, "an empty range prices at zero");
    }

    function test_grossOrderCapacity_tickLegsTelescopeOnATenthPercentGrid() public view {
        ICapacityModel.OrderCapacityContext memory ctx;
        ctx.grid = TickMath._buildGrid(999_500_333_083_533, 10);
        ctx.inputIsToken0 = true;
        ctx.rangeLower = 500;
        ctx.rangeUpper = 510;
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        uint256 sum;
        for (int24 tick = ctx.rangeLower; tick < ctx.rangeUpper; tick++) {
            ctx.tick = tick;
            (uint256 tickCap,) = model.grossOrderCapacity(ctx);
            assertGt(tickCap, 0);
            sum += tickCap;
        }
        (, uint256 rangeCap) = model.grossOrderCapacity(ctx);
        assertLe(sum, rangeCap);
        assertApproxEqRel(sum, rangeCap, 1e16, "the finer grid's tick legs telescope to its range leg");
        ctx.grid = OnePercentGrid.GRID;
        ctx.tick = 50;
        ctx.rangeLower = 50;
        ctx.rangeUpper = 51;
        (uint256 onePercentTick,) = model.grossOrderCapacity(ctx);
        assertApproxEqRel(rangeCap, onePercentTick, 2e16, "ten 0.1% ticks span about one 1% tick of depth");
    }

    function test_grossBorrowCapacity_tickLegsTelescopeOnATenthPercentGrid() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.grid = TickMath._buildGrid(999_500_333_083_533, 10);
        ctx.currentTick = -700;
        ctx.rangeLower = -600;
        ctx.rangeUpper = -590;
        ctx.maxBorrowPerTickBps = uint32(BPS);
        ctx.maxBorrowPerTickRangeBps = uint32(BPS);
        uint256 sum;
        for (int24 tick = ctx.rangeLower; tick < ctx.rangeUpper; tick++) {
            ctx.tick = tick;
            (uint256 tickCap,) = model.grossBorrowCapacity(ctx);
            assertGt(tickCap, 0);
            sum += tickCap;
        }
        (, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertLe(sum, rangeCap);
        assertApproxEqRel(sum, rangeCap, 1e16, "the finer grid's tick legs telescope to its range leg");
    }

    function test_grossBorrowCapacity_failsClosedPastThePriceableRange() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.tick = 2200;
        ctx.rangeLower = 2200;
        ctx.rangeUpper = 2210;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0, "a target inside the priceable range prices");
        assertGt(rangeCap, 0);

        ctx.tick = 2600;
        ctx.rangeLower = 2600;
        ctx.rangeUpper = 2610;
        (tickCap, rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0, "a target past 1e-11 fails closed");
        assertEq(rangeCap, 0);
    }

    function test_grossBorrowCapacity_failsClosedPastTheTradeableWindowAboveTheKnee() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.ann = 4 * 10_000 * 10_000;
        ctx.curve.gamma = 1e17;
        int24 spotTick = 70;
        ctx.currentTick = -spotTick;
        ctx.tick = -spotTick + 10;
        ctx.rangeLower = ctx.tick;
        ctx.rangeUpper = ctx.tick + 10;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0, "a liquidation price inside the window prices");
        assertGt(rangeCap, 0);

        ctx.tick = -spotTick + 120;
        ctx.rangeLower = ctx.tick;
        ctx.rangeUpper = ctx.tick + 10;
        (tickCap, rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0, "a liquidation price no swap can reach admits nothing");
        assertEq(rangeCap, 0);

        ctx.curve.gamma = MAX_GAMMA_SMALL;
        (tickCap,) = model.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0, "at the knee the same leg prices as before");
    }

    function test_grossBorrowCapacity_aCeilingCurveOnAOnePercentGridAdmitsNoRange() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.ann = MAX_A;
        ctx.curve.gamma = MAX_GAMMA;
        for (int24 t = -200; t <= 200; t += 5) {
            ctx.tick = t;
            ctx.rangeLower = t;
            ctx.rangeUpper = t + 10;
            (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
            assertEq(tickCap + rangeCap, 0, "a 10% range overruns a +-3.4% window");
        }
    }

    function test_grossBorrowCapacity_pricesOnTheSuppliedInvariantAsIs() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.reserve1 = 1_150_000e18;
        (uint256 coldTick, uint256 coldRange) = model.grossBorrowCapacity(ctx);
        ctx.curve.invariantD = _solvedD(ctx.curve);
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, coldTick, "the reserves' own solve prices exactly as the model's own solve");
        assertEq(rangeCap, coldRange);
        ctx.curve.invariantD += ctx.curve.invariantD / 1e4;
        (tickCap, rangeCap) = model.grossBorrowCapacity(ctx);
        assertApproxEqRel(tickCap, coldTick + coldTick / 1e4, 1e13, "a supplied D is priced on, never re-solved");
        assertApproxEqRel(rangeCap, coldRange + coldRange / 1e4, 1e13);
    }

    function test_grossBorrowCapacity_failsClosedOnASuppliedInvariantOutsideTheDomain() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.invariantD = MAX_D + 1;
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);

        ctx.curve.invariantD = MIN_D - 1;
        (tickCap, rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function testFuzz_grossOrderCapacity_invariantHintOnlySeedsTheSolve(uint256 hint) public view {
        ICapacityModel.OrderCapacityContext memory ctx;
        ctx.grid = OnePercentGrid.GRID;
        ctx.tick = 90;
        ctx.rangeLower = 90;
        ctx.rangeUpper = 100;
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        ctx.curve.reserve1 = 1_150_000e18;
        (uint256 coldTick, uint256 coldRange) = model.grossOrderCapacity(ctx);
        assertGt(coldTick, 0);
        ctx.curve.invariantD = bound(hint, 1, 1e30);
        (uint256 warmTick, uint256 warmRange) = model.grossOrderCapacity(ctx);
        assertApproxEqRel(warmTick, coldTick, 1e6, "a hint moves the solve's start, not its answer");
        assertApproxEqRel(warmRange, coldRange, 1e6);
    }

    function testFuzz_grossBorrowCapacity_neverExceedsTheBisectionReference(
        bool isToken0,
        uint256 annSeed,
        uint256 gammaSeed,
        uint256 displacementSeed,
        uint256 distanceSeed
    ) public view {
        (ICapacityModel.BorrowCapacityContext memory ctx, uint256 d) =
            _fuzzContext(isToken0, annSeed, gammaSeed, displacementSeed, distanceSeed);
        (uint256 refTick, uint256 refRange) = _referenceCaps(ctx, d);
        vm.assume(refTick > 1e12);
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertLe(tickCap, refTick, "tick never above the exact depth");
        assertLe(rangeCap, refRange, "range never above the exact depth");
        assertApproxEqRel(tickCap, refTick, 1e15, "tick within 0.1% of the exact depth");
        assertApproxEqRel(rangeCap, refRange, 1e15, "range within 0.1% of the exact depth");
    }

    function testFuzz_grossBorrowCapacity_sideCapMovesNothingWithoutAReserveBucket(
        bool isToken0,
        uint256 annSeed,
        uint256 gammaSeed,
        uint256 displacementSeed,
        uint256 distanceSeed,
        uint256 sideCap
    ) public view {
        (ICapacityModel.BorrowCapacityContext memory ctx,) =
            _fuzzContext(isToken0, annSeed, gammaSeed, displacementSeed, distanceSeed);
        (ICapacityModel.BorrowCapacityContext memory moved,) =
            _fuzzContext(isToken0, annSeed, gammaSeed, displacementSeed, distanceSeed);
        moved.sideCap = sideCap;
        _assertSameCaps(model, ctx, moved);
    }

    function testFuzz_grossBorrowCapacity_sideCapAtOrUnderTheReserveBucketMovesNothing(
        bool isToken0,
        uint256 annSeed,
        uint256 gammaSeed,
        uint256 displacementSeed,
        uint256 distanceSeed,
        uint16 borrowLimitBps,
        uint256 sideCap
    ) public view {
        (ICapacityModel.BorrowCapacityContext memory ctx,) =
            _fuzzContext(isToken0, annSeed, gammaSeed, displacementSeed, distanceSeed);
        (ICapacityModel.BorrowCapacityContext memory moved,) =
            _fuzzContext(isToken0, annSeed, gammaSeed, displacementSeed, distanceSeed);
        moved.borrowLimitBps = borrowLimitBps;
        uint256 reserveCap = uint256(isToken0 ? moved.curve.reserve0 : moved.curve.reserve1) * borrowLimitBps / BPS;
        moved.sideCap = bound(sideCap, 0, reserveCap);
        _assertSameCaps(model, ctx, moved);
    }

    function testFuzz_grossBorrowCapacity_neverExceedsTheBisectionReferenceAcrossPriceScales(
        bool isToken0,
        uint256 exponentSeed,
        uint256 mantissaSeed,
        uint256 distanceSeed
    ) public view {
        uint256 priceScale = _priceScale(exponentSeed, mantissaSeed);
        vm.assume(isToken0 ? priceScale <= 1e24 : priceScale >= 1e12);
        (ICapacityModel.BorrowCapacityContext memory ctx, uint256 d) =
            _balancedContext(isToken0, priceScale, bound(distanceSeed, MIN_SPOT_DISTANCE, 600));
        (uint256 refTick, uint256 refRange) = _referenceCaps(ctx, d);
        vm.assume(refTick > 1e9);
        _assertWithinReference(ctx, refTick, refRange);
    }

    function testFuzz_grossBorrowCapacity_token1LegsMatchTheStaticOrderLegs(
        uint256 exponentSeed,
        uint256 mantissaSeed,
        uint256 distanceSeed
    ) public view {
        (ICapacityModel.BorrowCapacityContext memory ctx,) = _balancedContext(
            false, _priceScale(exponentSeed, mantissaSeed), bound(distanceSeed, MIN_SPOT_DISTANCE, 2300)
        );
        ICapacityModel.OrderCapacityContext memory orderCtx;
        orderCtx.grid = ctx.grid;
        orderCtx.tick = ctx.tick;
        orderCtx.rangeLower = ctx.rangeLower;
        orderCtx.rangeUpper = ctx.rangeUpper;
        orderCtx.maxLentOrderPerTickBps = ctx.maxBorrowPerTickBps;
        orderCtx.maxLentOrderPerTickRangeBps = ctx.maxBorrowPerTickRangeBps;
        orderCtx.curve = ctx.curve;
        (uint256 orderTick, uint256 orderRange) = model.grossOrderCapacity(orderCtx);
        vm.assume(orderTick > 0);
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, orderTick, "a token1 loan's tick leg is the static order leg at the same tick");
        assertEq(rangeCap, orderRange, "and so is its range leg");
    }

    function test_grossBorrowCapacity_token1PricesALoanPricePastWadSquared() public view {
        (ICapacityModel.BorrowCapacityContext memory ctx, uint256 d) = _balancedContext(false, 1e30, 1400);
        assertGt(Ticks._calcPriceAtTick(ctx.tick, RAY, RAY, true, OnePercentGrid.GRID), WAD * WAD);
        (uint256 refTick, uint256 refRange) = _referenceCaps(ctx, d);
        assertGt(refTick, 1e12, "the leg has real depth");
        _assertWithinReference(ctx, refTick, refRange);
    }

    function test_grossBorrowCapacity_token0PricesABandPriceBelowOneWei() public view {
        (ICapacityModel.BorrowCapacityContext memory ctx, uint256 d) =
            _balancedContext(true, UniPoolPairConstants.MIN_PRICE_SCALE, 1000);
        assertGt(Ticks._calcPriceAtTick(ctx.tick, RAY, RAY, true, OnePercentGrid.GRID), WAD * WAD);
        (uint256 refTick, uint256 refRange) = _referenceCaps(ctx, d);
        assertGt(refTick, 1e12, "the leg has real depth");
        _assertWithinReference(ctx, refTick, refRange);
    }

    function test_grossOrderCapacity_pricesEveryTickOfThePriceableRangeAtEveryCornerUpToTheKnee() public view {
        ICapacityModel.OrderCapacityContext memory ctx;
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(1_000_000), 1);
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        ctx.curve.priceScale = WAD;
        ctx.curve.reserve0 = 1e24;
        ctx.curve.reserve1 = 1e24;
        uint256[2] memory anns = [MIN_A, MAX_A];
        uint256[2] memory gammas = [MIN_GAMMA, MAX_GAMMA_SMALL];
        for (uint256 corner; corner < 4; ++corner) {
            ctx.curve.ann = anns[corner % 2];
            ctx.curve.gamma = gammas[corner / 2];
            for (int24 tick = -36; tick <= 35; ++tick) {
                ctx.inputIsToken0 = tick < 0;
                ctx.tick = tick;
                ctx.rangeLower = tick;
                ctx.rangeUpper = tick;
                (uint256 tickCap,) = model.grossOrderCapacity(ctx);
                assertGt(tickCap, 0, "every tick from 2^-36 to 2^36, the peg's own included, prices at every corner");
            }
        }
    }

    function test_curveBorrowCapacities_theK0FloorCutsNoPointOfAnAdmittedCurve() public pure {
        ICapacityModel.CurveSnapshot memory c;
        c.ann = MAX_A;
        c.gamma = MAX_GAMMA;
        (uint256 x0, uint256 x1) = _referencePoint(c, WAD, 1e6 - 1, true);
        assertEq(x0, 0, "under the floor the loosest admitted curve's smaller balance rounds to zero");
        assertGt(x1, 0);
        c.ann = MIN_A;
        c.gamma = MIN_GAMMA;
        (x0, x1) = _referencePoint(c, WAD, 1e6, true);
        assertEq(x0, 0, "at the floor the steepest admitted curve evaluates, its smaller balance rounded to zero");
        assertGt(x1, 0);
    }

    function test_curveBorrowCapacities_aSeedUnderTheK0FloorStillPricesOnTheSteepestCurve() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.isToken0 = false;
        ctx.curve.ann = MIN_A;
        ctx.curve.gamma = MIN_GAMMA;
        ctx.curve.priceScale = WAD;
        ctx.curve.invariantD = 1e24;
        ctx.curve.reserve0 = 5e23;
        ctx.curve.reserve1 = 5e23;
        ctx.tick = -70;
        ctx.rangeLower = -70;
        ctx.rangeUpper = -70;
        (uint256 seededAtThePeg,) = model.grossBorrowCapacity(ctx);
        assertGt(seededAtThePeg, 0, "the tick prices on the steepest admitted curve");
        ctx.curve.reserve0 = 7.6e16;
        ctx.curve.reserve1 = 1.52e17;
        (uint256 seededUnderTheFloor,) = model.grossBorrowCapacity(ctx);
        assertApproxEqRel(
            seededUnderTheFloor, seededAtThePeg, 1e15, "a first probe under the floor reads beyond it, never overflows"
        );
    }

    function test_curveBorrowCapacities_endsOnALegPastTheK0Floor_pricingToTheFloorInwardOrFailingClosed() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _pastTheFloorCtx(11);
        uint256 lowerTarget = Ticks._calcPriceAtTick(11, RAY, RAY, true, ctx.grid);
        lowerTarget += FixedPointMathLib.mulDivUp(lowerTarget, 2, 1e6);
        uint256 upperTarget = Ticks._calcPriceAtTick(12, RAY, RAY, false, ctx.grid);
        upperTarget -= FixedPointMathLib.mulDivUp(upperTarget, 2, 1e6);
        (uint256 floor0, uint256 floor1) = _referencePoint(ctx.curve, 2e24, 1e6, false);
        uint256 floorPrice = CryptoSwapMath._getP(ctx.curve.ann, ctx.curve.gamma, floor0, floor1, 2e24);
        assertGt(floorPrice, lowerTarget, "the curve reaches the tick's lower edge above the floor");
        assertLt(floorPrice, upperTarget, "and its upper edge only under it");
        (uint256 lowerBalance,) = _referenceBalance(ctx, 2e24, lowerTarget);
        (uint256 upperBalance,) = _referenceBalance(ctx, 2e24, upperTarget);
        (uint256 tickCap,) = model.grossBorrowCapacity(ctx);
        assertApproxEqRel(tickCap, (lowerBalance - floor1) * 2, 1e14, "the leg past the floor prices to the floor");
        assertLt(tickCap, (lowerBalance - upperBalance) * 2, "never past it");
        (tickCap,) = model.grossBorrowCapacity(_pastTheFloorCtx(12));
        assertEq(tickCap, 0, "a leg whose inward side lies under the floor fails closed");
    }

    function _assertSameCaps(
        ICapacityModel capacityModel,
        ICapacityModel.BorrowCapacityContext memory ctx,
        ICapacityModel.BorrowCapacityContext memory moved
    ) internal view {
        (uint256 tickCap, uint256 rangeCap) = capacityModel.grossBorrowCapacity(ctx);
        (uint256 movedTick, uint256 movedRange) = capacityModel.grossBorrowCapacity(moved);
        assertEq(movedTick, tickCap, "the tick cap reads neither the escrow terms nor the side cap");
        assertEq(movedRange, rangeCap, "nor does the range cap");
        (uint256 gateTick, uint256 gateRange) = capacityModel.grossBorrowCapacityFor(ctx, tickCap, rangeCap);
        (movedTick, movedRange) = capacityModel.grossBorrowCapacityFor(moved, tickCap, rangeCap);
        assertEq(movedTick, gateTick, "nor the gate's tick cap");
        assertEq(movedRange, gateRange, "nor the gate's range cap");
    }

    function _solvedD(ICapacityModel.CurveSnapshot memory c) internal pure returns (uint256 d) {
        bool ok;
        (d, ok) = CryptoSwapMath._tryGetD(
            c.ann,
            c.gamma,
            uint256(c.reserve0) * c.precision0,
            FixedPointMathLib.fullMulDiv(uint256(c.reserve1) * c.precision1, c.priceScale, WAD)
        );
        require(ok);
    }

    function _orderCtx(bool inputIsToken0) internal pure returns (ICapacityModel.OrderCapacityContext memory ctx) {
        ctx.grid = OnePercentGrid.GRID;
        ctx.inputIsToken0 = inputIsToken0;
        ctx.tick = inputIsToken0 ? int24(53) : int24(76);
        (ctx.rangeLower, ctx.rangeUpper) = inputIsToken0 ? (int24(50), int24(60)) : (int24(70), int24(80));
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
    }

    function _galleries() internal pure returns (ICapacityModel.BorrowCapacityContext[] memory ctxs) {
        ctxs = new ICapacityModel.BorrowCapacityContext[](6);
        ctxs[0] = _ctx();
        ctxs[1] = _ctx();
        ctxs[1].isToken0 = false;
        ctxs[1].tick = 80;
        (ctxs[1].rangeLower, ctxs[1].rangeUpper) = (int24(80), int24(90));
        ctxs[2] = _ctx();
        ctxs[2].curve.reserve0 = 2_600_000e18;
        ctxs[2].curve.reserve1 = 700_000e18;
        ctxs[3] = _ctx();
        ctxs[3].interestMultiplier = 1_050_000_000_000_000_000_000_000_000;
        ctxs[4] = _ctx();
        ctxs[4].rangeLower = -58;
        ctxs[5] = _ctx();
        ctxs[5].tick = -56;
    }

    function _hint(bool isOrder, bool isToken0, int24 tick, uint256 legs)
        internal
        pure
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
    {
        hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] =
            IUniPoolCapacityModelCurve.CapacityHint({ isOrder: isOrder, isToken0: isToken0, tick: tick, legs: legs });
    }

    function _borrowHint(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs)
        internal
        pure
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
    {
        hints = _hint(false, ctx.isToken0, ctx.tick, legs);
    }

    function _tryBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (bool ok, uint256 tickCap, uint256 rangeCap)
    {
        try model.curveBorrowCapacitiesHinted(ctx, legs) returns (uint256 t, uint256 r) {
            (ok, tickCap, rangeCap) = (true, t, r);
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector);
        }
    }

    function _tryOrder(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (bool ok, uint256 tickCap, uint256 rangeCap)
    {
        try model.curveOrderCapacitiesHinted(ctx, legs) returns (uint256 t, uint256 r) {
            (ok, tickCap, rangeCap) = (true, t, r);
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector);
        }
    }

    function _assertProducedLowerBound(ICapacityModel.BorrowCapacityContext memory ctx, string memory label)
        internal
        view
    {
        uint256 legs = model.curveBorrowHints(ctx);
        assertNotEq(legs, 0, string.concat(label, ": the hint view records points"));
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, legs);
        assertLt(hintedTick, tickCap, string.concat(label, ": the hinted tick cap sits strictly under the search"));
        assertLe(hintedRange, rangeCap, string.concat(label, ": the hinted range cap never above the search"));
        assertGe(hintedTick + tickCap / 100_000, tickCap, string.concat(label, ": within 1e-5 of the tick cap"));
    }

    function test_curveBorrowHints_theProducedHintPricesALowerBoundOfTheSearch() public view {
        ICapacityModel.BorrowCapacityContext[] memory ctxs = _galleries();
        for (uint256 i; i < ctxs.length; ++i) {
            _assertProducedLowerBound(ctxs[i], string.concat("gallery ", vm.toString(i)));
        }
    }

    function test_curveOrderHints_theProducedHintPricesALowerBoundOfTheSearch() public view {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            uint256 legs = model.curveOrderHints(ctx);
            assertNotEq(legs, 0, "the hint view records points");
            (uint256 tickCap, uint256 rangeCap) = model.curveOrderCapacities(ctx);
            (uint256 hintedTick, uint256 hintedRange) = model.curveOrderCapacitiesHinted(ctx, legs);
            assertLt(hintedTick, tickCap, "the hinted tick cap sits strictly under the search");
            assertLt(hintedRange, rangeCap, "the hinted range cap sits strictly under the search");
            assertGe(hintedTick + tickCap / 100_000, tickCap, "within 1e-5 of the tick cap");
        }
    }

    function test_curveBorrowHints_onTheFinestGridTheProducedHintPricesWithinAThousandthOfTheTickCap() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(17), 10);
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, model.curveBorrowHints(ctx));
        assertLt(hintedTick, tickCap, "the hinted tick cap sits strictly under the search");
        assertLe(hintedRange, rangeCap, "the hinted range cap never above the search");
        assertGe(hintedTick + tickCap / 1000, tickCap, "within a thousandth of a 0.17 bp tick's cap");
        assertGe(hintedRange + rangeCap / 10_000, rangeCap, "within 1e-4 of a ten-tick range's cap");
    }

    function _assertProducedBorrowHintsWithin(uint24 tier, uint256 tickDen, uint256 rangeDen) internal view {
        ICapacityModel.BorrowCapacityContext[] memory ctxs = _galleries();
        for (uint256 i; i < ctxs.length; ++i) {
            ctxs[i].grid = TickMath._buildGrid(TickMath._calcLnBase(tier), 10);
            string memory label = string.concat("gallery ", vm.toString(i));
            (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctxs[i]);
            (uint256 hintedTick, uint256 hintedRange) =
                model.curveBorrowCapacitiesHinted(ctxs[i], model.curveBorrowHints(ctxs[i]));
            assertLt(hintedTick, tickCap, string.concat(label, ": the hinted tick cap sits strictly under the search"));
            assertLe(hintedRange, rangeCap, string.concat(label, ": the hinted range cap never above the search"));
            assertGe(hintedTick + tickCap / tickDen, tickCap, string.concat(label, ": the tick cap within its bound"));
            assertGe(
                hintedRange + rangeCap / rangeDen, rangeCap, string.concat(label, ": the range cap within its bound")
            );
        }
    }

    function _assertProducedOrderHintsWithin(uint24 tier, uint256 tickDen, uint256 rangeDen) internal view {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(tier), 10);
            string memory label = string.concat("side ", vm.toString(side));
            (uint256 tickCap, uint256 rangeCap) = model.curveOrderCapacities(ctx);
            (uint256 hintedTick, uint256 hintedRange) =
                model.curveOrderCapacitiesHinted(ctx, model.curveOrderHints(ctx));
            assertLt(hintedTick, tickCap, string.concat(label, ": the hinted tick cap sits strictly under the search"));
            assertLe(hintedRange, rangeCap, string.concat(label, ": the hinted range cap never above the search"));
            assertGe(hintedTick + tickCap / tickDen, tickCap, string.concat(label, ": the tick cap within its bound"));
            assertGe(
                hintedRange + rangeCap / rangeDen, rangeCap, string.concat(label, ": the range cap within its bound")
            );
        }
    }

    function test_curveBorrowHints_onTheOneBasisPointGridTheProducedHintPricesWithinTwoTenThousandthsOfTheTickCap()
        public
        view
    {
        _assertProducedBorrowHintsWithin(100, 5000, 50_000);
    }

    function test_curveBorrowHints_onTheTenBasisPointGridTheProducedHintPricesWithinTwoHundredThousandthsOfTheTickCap()
        public
        view
    {
        _assertProducedBorrowHintsWithin(1000, 50_000, 500_000);
    }

    function test_curveOrderHints_onTheOneBasisPointGridTheProducedHintPricesWithinTwoTenThousandthsOfTheTickCap()
        public
        view
    {
        _assertProducedOrderHintsWithin(100, 5000, 50_000);
    }

    function test_curveOrderHints_onTheTenBasisPointGridTheProducedHintPricesWithinTwoHundredThousandthsOfTheTickCap()
        public
        view
    {
        _assertProducedOrderHintsWithin(1000, 50_000, 500_000);
    }

    function test_curveOrderHints_theProducedHintCertifiesWhereTheAbsoluteMarginOutweighsTheWindow() public view {
        ICapacityModel.OrderCapacityContext memory ctx;
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(1_000_000), 1);
        ctx.inputIsToken0 = true;
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        ctx.curve.ann = MIN_A;
        ctx.curve.gamma = MIN_GAMMA;
        ctx.curve.priceScale = WAD;
        ctx.curve.reserve0 = 1e24;
        ctx.curve.reserve1 = 1e24;
        int24[4] memory ticks = [int24(-33), -30, -27, -24];
        for (uint256 i; i < ticks.length; ++i) {
            (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (ticks[i], ticks[i], ticks[i]);
            (uint256 tickCap,) = model.curveOrderCapacities(ctx);
            (bool ok, uint256 hintedTick,) = _tryOrder(ctx, model.curveOrderHints(ctx));
            assertTrue(ok, "a target under 64 wei per 1e9 of it still gets a certified hint");
            assertLt(hintedTick, tickCap, "and it prices under the search");
        }
    }

    function _justUnderThePegCtx(uint256 ann, uint256 gamma, uint256 scale)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx)
    {
        ctx.isToken0 = false;
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(17), 10);
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper, ctx.currentTick) = (-1, -1, -1, -2);
        ctx.maxBorrowPerTickBps = uint32(BPS);
        ctx.maxBorrowPerTickRangeBps = uint32(BPS);
        ctx.interestMultiplier = RAY;
        ctx.curve.ann = ann;
        ctx.curve.gamma = gamma;
        ctx.curve.reserve0 = uint128(scale * 1e6);
        ctx.curve.reserve1 = 1e24;
        ctx.curve.priceScale = scale;
        ctx.curve.precision0 = 1;
        ctx.curve.precision1 = 1;
        ctx.curve.invariantD = 2 * scale * 1e6;
    }

    function _assertNeitherPricedNorAdmittedAboveTheSearch(
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 legs
    ) internal {
        (uint256 tickCap,) = model.curveBorrowCapacities(ctx);
        (bool ok, uint256 hintedTick,) = _tryBorrow(ctx, legs);
        if (ok) assertLe(hintedTick, tickCap, "a certified hint never prices above the search");
        model.setCapacityHints(address(this), _borrowHint(ctx, legs));
        (uint256 gateTick,) = model.grossBorrowCapacityFor(ctx, tickCap + 1, 0);
        assertLt(gateTick, tickCap + 1, "the gate never admits a need the search refuses");
    }

    /// forge-config: default.isolate = false
    function test_curveBorrowCapacitiesHinted_noHintBeatsASecantLandingAtTheEdgeOfItsWindow() public {
        uint256[2][8] memory curves = [
            [uint256(389_778), 6_405_723_037_381],
            [uint256(17_056_032), 92_437_420_470],
            [uint256(169_804), 108_198_994_498],
            [uint256(18_156_529), 99_365_609_192],
            [uint256(68_029_614), 19_747_762_034],
            [uint256(255_355_775), 25_752_884_509],
            [uint256(374_357_167), 28_581_449_054_701],
            [uint256(53_775_864), 17_292_277_571]
        ];
        uint256[8] memory edgeK0s = [
            uint256(999_999_983_465_778_791),
            999_999_854_527_047_435,
            999_999_997_173_613_500,
            999_999_841_525_953_120,
            999_999_913_274_922_590,
            999_999_810_459_848_748,
            999_949_947_125_637_243,
            999_999_929_517_893_161
        ];
        for (uint256 i; i < curves.length; ++i) {
            ICapacityModel.BorrowCapacityContext memory ctx =
                _justUnderThePegCtx(curves[i][0], curves[i][1], 999_998e12);
            _assertNeitherPricedNorAdmittedAboveTheSearch(ctx, edgeK0s[i]);
            uint256 produced = model.curveBorrowHints(ctx);
            _assertNeitherPricedNorAdmittedAboveTheSearch(
                ctx, Forge.forgedBorrowLegs(IUniPoolCapacityModelCurve(address(model)), ctx, produced)
            );
        }
    }

    /// forge-config: default.isolate = false
    function test_curveBorrowCapacitiesHinted_aHintOnAPegSnappedLegIsNeverRead() public {
        uint256[2][3] memory curves = [[uint256(400_000), 1e16], [uint256(4000), 1e10], [uint256(400_000_000), 2e16]];
        uint256 certified;
        for (uint256 i; i < curves.length; ++i) {
            ICapacityModel.BorrowCapacityContext memory ctx =
                _justUnderThePegCtx(curves[i][0], curves[i][1], 999_997_500_000e6);
            uint256 upperTarget = Forge.borrowLegs(ctx)[1].pStar;
            assertGt(upperTarget, WAD, "the leg's target sits above the peg");
            assertLe((upperTarget - WAD) * 1e6, upperTarget, "inside the peg's window");
            uint256 produced = model.curveBorrowHints(ctx);
            for (uint256 j = 1; j <= 3; ++j) {
                uint256 inside = WAD + (upperTarget - WAD) * j / 4;
                uint256 legs = Forge.withLane(produced, 1, Forge.k0At(ctx.curve, ctx.curve.invariantD, inside, false));
                (bool ok,,) = _tryBorrow(ctx, legs);
                if (ok) ++certified;
                _assertNeitherPricedNorAdmittedAboveTheSearch(ctx, legs);
            }
        }
        assertGt(certified, 0, "the lane on the snapped leg is ignored, so the hint certifies on its other legs");
    }

    function _windowPositions() internal pure returns (int256[5] memory positions) {
        positions = [Forge.OUTER_EDGE, -0.5e18, Forge.CENTRE, 0.5e18, Forge.INNER_EDGE];
    }

    function test_curveBorrowCapacitiesHinted_rejectsEveryPointTheSearchCanLandOn() public view {
        ICapacityModel.BorrowCapacityContext[] memory ctxs = _galleries();
        int256[5] memory positions = _windowPositions();
        uint256 rejected;
        for (uint256 i; i < ctxs.length; ++i) {
            uint256 produced = model.curveBorrowHints(ctxs[i]);
            for (uint256 j; j < positions.length; ++j) {
                uint256 window = Forge.borrowWindowLegs(ctxs[i], positions[j]);
                (bool ok,,) = _tryBorrow(ctxs[i], window);
                assertFalse(ok, "every leg in the search's window: rejected");
                for (uint256 leg; leg < 4; ++leg) {
                    if (Forge.lane(window, leg) == 0) continue;
                    (ok,,) = _tryBorrow(ctxs[i], Forge.withLane(produced, leg, Forge.lane(window, leg)));
                    assertFalse(ok, "one leg in the search's window: rejected");
                    ++rejected;
                }
            }
        }
        assertGt(rejected, 60, "the window was probed on every leg");
    }

    function test_curveOrderCapacitiesHinted_rejectsEveryPointTheSearchCanLandOn() public view {
        int256[5] memory positions = _windowPositions();
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            uint256 produced = model.curveOrderHints(ctx);
            for (uint256 j; j < positions.length; ++j) {
                uint256 window = Forge.orderWindowLegs(ctx, positions[j]);
                (bool ok,,) = _tryOrder(ctx, window);
                assertFalse(ok, "every leg in the search's window: rejected");
                for (uint256 leg; leg < 4; ++leg) {
                    if (Forge.lane(window, leg) == 0) continue;
                    (ok,,) = _tryOrder(ctx, Forge.withLane(produced, leg, Forge.lane(window, leg)));
                    assertFalse(ok, "one leg in the search's window: rejected");
                }
            }
        }
    }

    function test_curveBorrowCapacitiesHinted_aPointInwardOfTheWindowPricesUnderTheSearch() public view {
        ICapacityModel.BorrowCapacityContext[] memory ctxs = _galleries();
        for (uint256 i; i < ctxs.length; ++i) {
            (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctxs[i]);
            (bool ok, uint256 hintedTick, uint256 hintedRange) =
                _tryBorrow(ctxs[i], Forge.borrowWindowLegs(ctxs[i], 2.5e18));
            assertTrue(ok, "a point a window and a half inward is certified");
            assertLt(hintedTick, tickCap, "and prices under the search's tick cap");
            assertLe(hintedRange, rangeCap, "and range cap");
        }
    }

    function test_curveBorrowCapacitiesHinted_certifiesNothingAboveTheGammaKnee() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.ann = 4 * 10_000 * 10_000;
        ctx.curve.gamma = 1e17;
        assertGt(ctx.curve.gamma, MAX_GAMMA_SMALL, "above the knee");
        (uint256 tickCap,) = model.curveBorrowCapacities(ctx);
        assertGt(tickCap, 0, "the search prices the leg");
        (bool ok,,) = _tryBorrow(ctx, model.curveBorrowHints(ctx));
        assertFalse(ok, "the produced hint is not certified");
        (ok,,) = _tryBorrow(ctx, Forge.borrowWindowLegs(ctx, 3e18));
        assertFalse(ok, "nor any inward point");
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacity_neverReadsAStoredHint() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
        model.setCapacityHints(address(this), _borrowHint(ctx, model.curveBorrowHints(ctx)));
        (uint256 previewTick, uint256 previewRange) = model.grossBorrowCapacity(ctx);
        assertEq(previewTick, tickCap, "the preview prices the search with a hint stored");
        assertEq(previewRange, rangeCap);
    }

    /// forge-config: default.isolate = false
    function test_grossOrderCapacity_neverReadsAStoredHint() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(true);
        (uint256 tickCap, uint256 rangeCap) = model.curveOrderCapacities(ctx);
        model.setCapacityHints(address(this), _hint(true, true, ctx.tick, model.curveOrderHints(ctx)));
        (uint256 previewTick, uint256 previewRange) = model.grossOrderCapacity(ctx);
        assertEq(previewTick, tickCap, "the preview prices the search with a hint stored");
        assertEq(previewRange, rangeCap);
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacityFor_servesTheHintedBoundOnlyWhereItAdmitsTheNeed() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
        uint256 legs = model.curveBorrowHints(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, legs);
        (uint256 t, uint256 r) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(t, tickCap, "no hint stored: the search");
        assertEq(r, rangeCap);

        model.setCapacityHints(address(this), _borrowHint(ctx, legs));
        (t, r) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(t, hintedTick, "a need the bound admits: the hinted bound");
        assertEq(r, hintedRange);
        (t, r) = model.grossBorrowCapacityFor(ctx, hintedTick, hintedRange);
        assertEq(t, hintedTick, "a need at the bound: the hinted bound");
        assertEq(r, hintedRange);
        (t, r) = model.grossBorrowCapacityFor(ctx, hintedTick + 1, 0);
        assertEq(t, tickCap, "a tick need past the bound: the search");
        assertEq(r, rangeCap);
        (t, r) = model.grossBorrowCapacityFor(ctx, 0, hintedRange + 1);
        assertEq(t, tickCap, "a range need past the bound: the search");
        assertEq(r, rangeCap);
        (t, r) = model.grossBorrowCapacityFor(ctx, tickCap, rangeCap);
        assertEq(t, tickCap, "the search's own caps as the need: the search");
        assertEq(r, rangeCap);
    }

    /// forge-config: default.isolate = false
    function test_grossOrderCapacityFor_servesTheHintedBoundOnlyWhereItAdmitsTheNeed() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(false);
        (uint256 tickCap, uint256 rangeCap) = model.curveOrderCapacities(ctx);
        uint256 legs = model.curveOrderHints(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveOrderCapacitiesHinted(ctx, legs);
        model.setCapacityHints(address(this), _hint(true, false, ctx.tick, legs));
        (uint256 t, uint256 r) = model.grossOrderCapacityFor(ctx, hintedTick, hintedRange);
        assertEq(t, hintedTick, "a need at the bound: the hinted bound");
        assertEq(r, hintedRange);
        (t, r) = model.grossOrderCapacityFor(ctx, hintedTick + 1, hintedRange);
        assertEq(t, tickCap, "a need past the bound: the search");
        assertEq(r, rangeCap);
        (t, r) = model.grossOrderCapacityFor(ctx, hintedTick, hintedRange + 1);
        assertEq(t, tickCap, "a range need past the bound: the search");
        assertEq(r, rangeCap);
    }

    /// forge-config: default.isolate = false
    function test_setCapacityHints_isKeyedByPairDomainSideAndTick() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 searchTick, uint256 searchRange) = model.curveBorrowCapacities(ctx);
        uint256 legs = model.curveBorrowHints(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, legs);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHint(ctx, legs);

        model.setCapacityHints(address(0xBEEF), hints);
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, searchTick, "another pair's hint is not read");
        assertEq(rangeCap, searchRange);

        hints[0].isOrder = true;
        model.setCapacityHints(address(this), hints);
        (tickCap,) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, searchTick, "the order domain's hint is not read by a borrow query");

        hints[0].isOrder = false;
        hints[0].isToken0 = !ctx.isToken0;
        model.setCapacityHints(address(this), hints);
        (tickCap,) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, searchTick, "the other side's hint is not read");

        hints[0].isToken0 = ctx.isToken0;
        hints[0].tick = ctx.tick + 1;
        model.setCapacityHints(address(this), hints);
        (tickCap,) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, searchTick, "another tick's hint is not read");

        hints[0].tick = ctx.tick;
        model.setCapacityHints(address(this), hints);
        (tickCap, rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, hintedTick, "the query's own hint prices it at the certified points");
        assertEq(rangeCap, hintedRange);

        hints[0].legs = 0;
        model.setCapacityHints(address(this), hints);
        (tickCap,) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, searchTick, "a cleared hint leaves the search");
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacityFor_aMissingLegFallsBackToTheSearch() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 searchTick, uint256 searchRange) = model.curveBorrowCapacities(ctx);
        uint256 legs = Forge.withLane(model.curveBorrowHints(ctx), 1, 0);
        vm.expectRevert(UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector);
        model.curveBorrowCapacitiesHinted(ctx, legs);
        model.setCapacityHints(address(this), _borrowHint(ctx, legs));
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, searchTick, "a hint missing a leg is dropped whole");
        assertEq(rangeCap, searchRange);
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacityFor_aGarbageHintFallsBackToTheSearch() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 searchTick, uint256 searchRange) = model.curveBorrowCapacities(ctx);
        uint256[4] memory garbage = [uint256(keccak256("garbage")), type(uint256).max, 1, 1 << 63];
        for (uint256 i; i < garbage.length; ++i) {
            (bool ok,,) = _tryBorrow(ctx, garbage[i]);
            assertFalse(ok, "a garbage hint certifies nothing");
            model.setCapacityHints(address(this), _borrowHint(ctx, garbage[i]));
            (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick, "a garbage hint is dropped, the search answers");
            assertEq(rangeCap, searchRange);
        }
    }

    function test_curveBorrowCapacitiesHinted_aHintRecordedOnMovedTargetsIsALowerBoundOrRejected() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 searchTick, uint256 searchRange) = model.curveBorrowCapacities(ctx);
        uint256[4] memory multipliers = [RAY + RAY / 333_333, RAY - RAY / 333_333, RAY + RAY / 1000, RAY + 1];
        uint256 rejected;
        for (uint256 i; i < multipliers.length; ++i) {
            ICapacityModel.BorrowCapacityContext memory moved = _ctx();
            moved.interestMultiplier = multipliers[i];
            (bool ok, uint256 tickCap, uint256 rangeCap) = _tryBorrow(ctx, model.curveBorrowHints(moved));
            if (!ok) {
                ++rejected;
                continue;
            }
            assertLe(tickCap, searchTick, "a certified stale hint never prices above the search");
            assertLe(rangeCap, searchRange);
        }
        assertGt(rejected, 0, "a target moved past the slack rejects the hint");
    }

    function test_curveBorrowCapacitiesHinted_costsLessThanTheSearch() public view {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        uint256 legs = model.curveBorrowHints(ctx);
        uint256 gasBefore = gasleft();
        model.curveBorrowCapacities(ctx);
        uint256 searched = gasBefore - gasleft();
        gasBefore = gasleft();
        model.curveBorrowCapacitiesHinted(ctx, legs);
        uint256 hinted = gasBefore - gasleft();
        console2.log("curveBorrowCapacities gas (gallery context):", searched);
        console2.log("curveBorrowCapacitiesHinted gas (gallery context):", hinted);
        assertLt(hinted * 2, searched, "a certified query costs less than half the search");
    }

    function _borrowTickCtx(bool isToken0, int24 tick)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx)
    {
        ctx = _ctx();
        ctx.isToken0 = isToken0;
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (tick, tick, tick);
    }

    function _orderTickCtx(bool inputIsToken0, int24 tick)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx)
    {
        ctx = _orderCtx(inputIsToken0);
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (tick, tick, tick);
    }

    function _balancedAt(ICapacityModel.CurveSnapshot memory curve, uint256 priceScale, uint256 value) internal pure {
        curve.priceScale = priceScale;
        curve.reserve0 = uint128(value);
        curve.reserve1 = uint128(value.fullMulDiv(WAD, priceScale));
    }

    function _shiftedUp(uint256 price) internal pure returns (uint256 shifted) {
        shifted = price + price.mulDivUp(2, 1e6);
    }

    function _shiftedDown(uint256 price) internal pure returns (uint256 shifted) {
        shifted = price - price.mulDivUp(2, 1e6);
    }

    function _edgesCross(Forge.Leg[4] memory legs) internal pure returns (bool cross) {
        cross = legs[0].inwardUp ? legs[0].pStar > legs[1].pStar : legs[0].pStar < legs[1].pStar;
    }

    function _assertBorrowPrices(ICapacityModel.BorrowCapacityContext memory ctx) internal view {
        (uint256 tickCap,) = model.curveBorrowCapacities(ctx);
        assertGt(tickCap, 0);
        assertGt(model.curveBorrowHints(ctx), 0);
        (uint256 grossTick,) = model.grossBorrowCapacity(ctx);
        assertEq(grossTick, tickCap);
    }

    function _assertOrderPrices(ICapacityModel.OrderCapacityContext memory ctx) internal view {
        (uint256 tickCap,) = model.curveOrderCapacities(ctx);
        assertGt(tickCap, 0);
        assertGt(model.curveOrderHints(ctx), 0);
        (uint256 grossTick,) = model.grossOrderCapacity(ctx);
        assertEq(grossTick, tickCap);
    }

    function _assertBorrowFailsClosedOnDomain(ICapacityModel.BorrowCapacityContext memory ctx) internal {
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowHints(ctx);
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
        (tickCap, rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function _assertOrderFailsClosedOnDomain(ICapacityModel.OrderCapacityContext memory ctx) internal {
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderHints(ctx);
        (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
        (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function test_curveBorrowCapacities_outOfRatioPoolRevertsDomain() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        _assertBorrowPrices(ctx);
        ctx.curve.reserve1 = 1;
        _assertBorrowFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacitiesHinted(ctx, ANY_HINT);
    }

    function test_curveOrderCapacities_outOfRatioPoolRevertsDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            _assertOrderPrices(ctx);
            ctx.curve.reserve1 = 1;
            _assertOrderFailsClosedOnDomain(ctx);
            vm.expectRevert(DOMAIN);
            model.curveOrderCapacitiesHinted(ctx, ANY_HINT);
        }
    }

    function test_curveBorrowCapacities_suppliedDPastItsDomainRevertsDomain() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        _balancedAt(ctx.curve, ctx.curve.priceScale, MIN_D / 2);
        ctx.curve.invariantD = MIN_D;
        _assertBorrowPrices(ctx);
        ctx.curve.invariantD = MIN_D - 1;
        _assertBorrowFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacitiesHinted(ctx, ANY_HINT);

        _balancedAt(ctx.curve, ctx.curve.priceScale, MAX_D / 2);
        ctx.curve.invariantD = MAX_D;
        _assertBorrowPrices(ctx);
        ctx.curve.invariantD = MAX_D + 1;
        _assertBorrowFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacitiesHinted(ctx, ANY_HINT);
    }

    function test_curveBorrowCapacities_unsuppliedDSolvedPastItsDomainRevertsDomain() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        _balancedAt(ctx.curve, ctx.curve.priceScale, MIN_D / 2);
        _assertBorrowPrices(ctx);
        ctx.curve.reserve0 -= 1;
        _assertBorrowFailsClosedOnDomain(ctx);

        _balancedAt(ctx.curve, ctx.curve.priceScale, MAX_D / 2);
        _assertBorrowPrices(ctx);
        ctx.curve.reserve0 += 2;
        _assertBorrowFailsClosedOnDomain(ctx);
    }

    function test_curveOrderCapacities_solvedDPastItsDomainRevertsDomainWhateverTheSuppliedOne() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(true);
        _balancedAt(ctx.curve, ctx.curve.priceScale, MIN_D / 2);
        _assertOrderPrices(ctx);
        ctx.curve.reserve0 -= 1;
        _assertOrderFailsClosedOnDomain(ctx);
        ctx.curve.invariantD = MIN_D;
        _assertOrderFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacitiesHinted(ctx, ANY_HINT);

        ctx.curve.invariantD = 0;
        _balancedAt(ctx.curve, ctx.curve.priceScale, MAX_D / 2);
        _assertOrderPrices(ctx);
        ctx.curve.reserve0 += 2;
        _assertOrderFailsClosedOnDomain(ctx);
        ctx.curve.invariantD = MAX_D;
        _assertOrderFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacitiesHinted(ctx, ANY_HINT);
    }

    function test_curveBorrowCapacities_targetBelowMinPRevertsDomain() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _borrowTickCtx(false, -2475);
        uint256 lowerPrice = _shiftedUp(Ticks._calcPriceAtTick(ctx.tick, RAY, RAY, true, ctx.grid));
        _balancedAt(ctx.curve, lowerPrice.fullMulDiv(WAD, MIN_P), 1e24);
        assertEq(Forge.borrowLegs(ctx)[0].pStar, MIN_P);
        _assertBorrowPrices(ctx);

        _balancedAt(ctx.curve, lowerPrice.fullMulDiv(WAD, MIN_P - 1), 1e24);
        assertEq(Forge.borrowLegs(ctx)[0].pStar, MIN_P - 1);
        assertGt(Forge.borrowLegs(ctx)[1].pStar, MIN_P);
        _assertBorrowFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacitiesHinted(ctx, ANY_HINT);
    }

    function test_curveBorrowCapacities_targetAboveMaxPRevertsDomain() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _borrowTickCtx(true, -2614);
        uint256 lowerPrice = _shiftedUp(Ticks._calcPriceAtTick(ctx.tick, RAY, RAY, true, ctx.grid));
        uint256 reciprocalAtMaxP = WAD * WAD / MAX_P;
        _balancedAt(ctx.curve, (reciprocalAtMaxP * WAD).divUp(lowerPrice), 1e24);
        assertEq(Forge.borrowLegs(ctx)[0].pStar, MAX_P);
        _assertBorrowPrices(ctx);

        _balancedAt(ctx.curve, ((reciprocalAtMaxP - 1) * WAD).divUp(lowerPrice), 1e24);
        assertEq(Forge.borrowLegs(ctx)[0].pStar, WAD * WAD / (reciprocalAtMaxP - 1));
        assertGt(Forge.borrowLegs(ctx)[0].pStar, MAX_P);
        assertLt(Forge.borrowLegs(ctx)[1].pStar, MAX_P);
        _assertBorrowFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacitiesHinted(ctx, ANY_HINT);
    }

    function test_curveOrderCapacities_targetBelowMinPRevertsDomain() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderTickCtx(false, -2475);
        uint256 lowerPrice = _shiftedUp(TickMath._calcPriceAtTick(ctx.tick, ctx.grid));
        _balancedAt(ctx.curve, lowerPrice.fullMulDiv(WAD, MIN_P), 1e24);
        assertEq(Forge.orderLegs(ctx)[0].pStar, MIN_P);
        _assertOrderPrices(ctx);

        _balancedAt(ctx.curve, lowerPrice.fullMulDiv(WAD, MIN_P - 1), 1e24);
        assertEq(Forge.orderLegs(ctx)[0].pStar, MIN_P - 1);
        assertGt(Forge.orderLegs(ctx)[1].pStar, MIN_P);
        _assertOrderFailsClosedOnDomain(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacitiesHinted(ctx, ANY_HINT);
    }

    function test_curveOrderCapacities_targetAboveMaxPRevertsDomain() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderTickCtx(true, 5599);
        uint256 upperPrice = _shiftedDown(TickMath._calcPriceAtTick(ctx.tick + 1, ctx.grid));
        _balancedAt(ctx.curve, upperPrice.fullMulDiv(WAD, MAX_P), 1e24);
        assertEq(Forge.orderLegs(ctx)[1].pStar, MAX_P);
        _assertOrderPrices(ctx);

        _balancedAt(ctx.curve, upperPrice.fullMulDiv(WAD, MAX_P + 1), 1e24);
        assertEq(Forge.orderLegs(ctx)[1].pStar, MAX_P + 1);
        assertLt(Forge.orderLegs(ctx)[0].pStar, MAX_P);
        _assertOrderFailsClosedOnDomain(ctx);
    }

    function test_curveBorrowCapacities_legPastTheBracketFloorAboveTheKneeRevertsDomain() public {
        int24[2] memory lastInside = [int24(-109), -31];
        int24[2] memory firstPast = [int24(-110), -30];
        for (uint256 i; i < 2; ++i) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowTickCtx(true, lastInside[i]);
            (ctx.curve.ann, ctx.curve.gamma) = (MAX_A, ABOVE_THE_KNEE);
            _assertBorrowPrices(ctx);

            ctx = _borrowTickCtx(true, firstPast[i]);
            (ctx.curve.ann, ctx.curve.gamma) = (MAX_A, ABOVE_THE_KNEE);
            _assertBorrowFailsClosedOnDomain(ctx);
            ctx.curve.gamma = MAX_GAMMA_SMALL;
            _assertBorrowPrices(ctx);
        }
    }

    function test_curveOrderCapacities_legPastTheBracketFloorAboveTheKneeRevertsDomain() public {
        int24[2] memory lastInside = [int24(30), 108];
        int24[2] memory firstPast = [int24(29), 109];
        for (uint256 i; i < 2; ++i) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderTickCtx(i == 0, lastInside[i]);
            (ctx.curve.ann, ctx.curve.gamma) = (MAX_A, ABOVE_THE_KNEE);
            _assertOrderPrices(ctx);

            ctx = _orderTickCtx(i == 0, firstPast[i]);
            (ctx.curve.ann, ctx.curve.gamma) = (MAX_A, ABOVE_THE_KNEE);
            _assertOrderFailsClosedOnDomain(ctx);
            ctx.curve.gamma = MAX_GAMMA_SMALL;
            _assertOrderPrices(ctx);
        }
    }

    function test_curveBorrowCapacities_inwardEndUnderTheK0FloorRevertsDomain() public {
        int24[2] memory lastInside = [int24(-12), 11];
        int24[2] memory firstPast = [int24(-13), 12];
        for (uint256 i; i < 4; ++i) {
            ICapacityModel.BorrowCapacityContext memory ctx = _pastTheFloorCtx(lastInside[i % 2]);
            ctx.isToken0 = i < 2;
            _assertBorrowPrices(ctx);

            ctx = _pastTheFloorCtx(firstPast[i % 2]);
            ctx.isToken0 = i < 2;
            _assertBorrowFailsClosedOnDomain(ctx);
        }
    }

    function test_curveBorrowCapacities_tickWhoseShiftedEdgesCrossAtTheGridBottomRevertsDomain() public {
        uint256[2] memory priceScales = [DUST_PRICE_SCALE, WAD * WAD / DUST_PRICE_SCALE];
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowTickCtx(side == 1, OnePercentGrid.MIN_TICK + 700);
            _balancedAt(ctx.curve, priceScales[side], 1e24);
            assertFalse(_edgesCross(Forge.borrowLegs(ctx)));
            _assertBorrowPrices(ctx);

            ctx.tick = OnePercentGrid.MIN_TICK + 5;
            assertTrue(_edgesCross(Forge.borrowLegs(ctx)));
            _assertBorrowFailsClosedOnDomain(ctx);
        }
    }

    function test_curveOrderCapacities_tickWhoseShiftedEdgesCrossAtTheGridBottomRevertsDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderTickCtx(side == 0, OnePercentGrid.MIN_TICK + 700);
            _balancedAt(ctx.curve, DUST_PRICE_SCALE, 1e24);
            assertFalse(_edgesCross(Forge.orderLegs(ctx)));
            _assertOrderPrices(ctx);

            ctx.tick = OnePercentGrid.MIN_TICK + 5;
            assertTrue(_edgesCross(Forge.orderLegs(ctx)));
            _assertOrderFailsClosedOnDomain(ctx);
        }
    }

    function _invalidInput() internal pure returns (bytes memory err_) {
        err_ = abi.encodeWithSelector(CryptoSwapMath.CryptoSwapInvalidInput.selector);
    }

    function _assertBorrowRevertsAndPricesZero(ICapacityModel.BorrowCapacityContext memory ctx, bytes memory err)
        internal
    {
        vm.expectRevert(err);
        model.curveBorrowCapacities(ctx);
        vm.expectRevert(err);
        model.curveBorrowHints(ctx);
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
        (tickCap, rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function _assertOrderRevertsAndPricesZero(ICapacityModel.OrderCapacityContext memory ctx, bytes memory err)
        internal
    {
        vm.expectRevert(err);
        model.curveOrderCapacities(ctx);
        vm.expectRevert(err);
        model.curveOrderHints(ctx);
        (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
        (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function test_curveBorrowCapacities_emptyPoolWithoutAnInvariantRevertsInvalidInput() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (uint256 tickCap,) = model.curveBorrowCapacities(ctx);
        assertGt(tickCap, 0);

        (ctx.curve.reserve0, ctx.curve.reserve1) = (0, 0);
        _assertBorrowRevertsAndPricesZero(ctx, _invalidInput());
    }

    function test_curveOrderCapacities_emptyPoolRevertsInvalidInputWhateverTheCheckpointSeed() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            (uint256 tickCap,) = model.curveOrderCapacities(ctx);
            assertGt(tickCap, 0);

            (ctx.curve.reserve0, ctx.curve.reserve1) = (0, 0);
            _assertOrderRevertsAndPricesZero(ctx, _invalidInput());
            ctx.curve.invariantD = STALE_CHECKPOINT;
            _assertOrderRevertsAndPricesZero(ctx, _invalidInput());
        }
    }

    function test_curveCapacities_curveParameterPastItsRangeRevertsInvalidInputWhereTheModelSolvesTheInvariant()
        public
    {
        uint256[2][4] memory past = [
            [MIN_A - 1, uint256(1e16)],
            [MAX_A + 1, uint256(1e16)],
            [uint256(4e6), MIN_GAMMA - 1],
            [uint256(4e6), MAX_GAMMA + 1]
        ];
        for (uint256 i; i < 4; ++i) {
            ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
            (ctx.curve.ann, ctx.curve.gamma) = (past[i][0], past[i][1]);
            _assertBorrowRevertsAndPricesZero(ctx, _invalidInput());
            for (uint256 side; side < 2; ++side) {
                ICapacityModel.OrderCapacityContext memory orderCtx = _orderCtx(side == 0);
                (orderCtx.curve.ann, orderCtx.curve.gamma) = (past[i][0], past[i][1]);
                _assertOrderRevertsAndPricesZero(orderCtx, _invalidInput());
                orderCtx.curve.invariantD = STALE_CHECKPOINT;
                _assertOrderRevertsAndPricesZero(orderCtx, _invalidInput());
            }
        }
    }

    function test_curveBorrowCapacities_contextCarryingItsInvariantPricesAnAmplificationPastTheRangeUnchecked()
        public
        view
    {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        uint256 x1 = uint256(ctx.curve.reserve1) * ctx.curve.priceScale / WAD;
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(MAX_A, ctx.curve.gamma, ctx.curve.reserve0, x1);
        assertTrue(ok);
        (ctx.curve.ann, ctx.curve.invariantD) = (MAX_A + 1, d);

        (uint256 tickCap,) = model.curveBorrowCapacities(ctx);
        assertGt(tickCap, 0);
        (uint256 grossTick,) = model.grossBorrowCapacity(ctx);
        assertEq(grossTick, tickCap);
    }

    function test_curveBorrowCapacities_legUnderTheGridFloorRevertsPriceTooSmall() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) =
        (OnePercentGrid.MIN_TICK, OnePercentGrid.MIN_TICK, OnePercentGrid.MIN_TICK);
        ctx.interestMultiplier = 2 * RAY;
        _assertBorrowRevertsAndPricesZero(
            ctx, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector)
        );
    }

    function test_curveCapacities_tickOffTheGridRevertsTickMathInvalidTick() public {
        bytes memory err = abi.encodeWithSelector(TickMath.TickMathInvalidTick.selector);
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (UNDER_THE_GRID, UNDER_THE_GRID, UNDER_THE_GRID);
        _assertBorrowRevertsAndPricesZero(ctx, err);
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory orderCtx = _orderCtx(side == 0);
            (orderCtx.tick, orderCtx.rangeLower, orderCtx.rangeUpper) = (UNDER_THE_GRID, UNDER_THE_GRID, UNDER_THE_GRID);
            _assertOrderRevertsAndPricesZero(orderCtx, err);
        }
    }

    function test_curveBorrowCapacities_token0TargetPastWadSquaredRevertsFullMulDivFailed() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.priceScale = PRICE_SCALE_UNDER_ONE_PER_FLOOR_PRICE;
        ctx.curve.reserve0 = uint128(BALANCED);
        ctx.curve.reserve1 = uint128(BALANCED * WAD / PRICE_SCALE_UNDER_ONE_PER_FLOOR_PRICE);
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) =
        (OnePercentGrid.MIN_TICK, OnePercentGrid.MIN_TICK, OnePercentGrid.MIN_TICK);
        _assertBorrowRevertsAndPricesZero(ctx, abi.encodeWithSelector(FixedPointMathLib.FullMulDivFailed.selector));
    }

    function test_curveBorrowCapacities_oneSidedPoolCarryingAnInvariantRevertsInTheSpotMath() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.invariantD = STALE_CHECKPOINT;
        ctx.curve.reserve0 = 0;
        _assertBorrowRevertsAndPricesZero(ctx, abi.encodeWithSelector(FixedPointMathLib.LnWadUndefined.selector));

        ctx = _ctx();
        ctx.curve.invariantD = STALE_CHECKPOINT;
        ctx.curve.reserve1 = 0;
        _assertBorrowRevertsAndPricesZero(ctx, abi.encodeWithSelector(FixedPointMathLib.FullMulDivFailed.selector));
    }

    function test_curveBorrowCapacities_aDOffTheReservesUnderflowsTheSpot() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _ctx();
        ctx.curve.priceScale = WAD;
        (ctx.curve.reserve0, ctx.curve.reserve1) = (uint128(BALANCED), uint128(BALANCED));
        ctx.curve.invariantD = INVARIANT_OFF_THE_RESERVES;
        _assertBorrowRevertsAndPricesZero(ctx, stdError.arithmeticError);
    }

    function _borrowCtx(bool isToken0) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        ctx = _ctx();
        if (isToken0) return ctx;
        ctx.isToken0 = false;
        ctx.tick = 80;
        (ctx.rangeLower, ctx.rangeUpper) = (int24(80), int24(90));
    }

    function _swapped(uint256 legs, uint256 legA, uint256 legB) internal pure returns (uint256 swapped) {
        swapped = Forge.withLane(Forge.withLane(legs, legA, Forge.lane(legs, legB)), legB, Forge.lane(legs, legA));
    }

    function test_curveBorrowCapacitiesHinted_tickLanesCertifiedPastEachOtherRevertDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowCtx(side == 0);
            uint256 produced = model.curveBorrowHints(ctx);
            (uint256 hintedTick,) = model.curveBorrowCapacitiesHinted(ctx, produced);
            assertGt(hintedTick, 0);
            vm.expectRevert(DOMAIN);
            model.curveBorrowCapacitiesHinted(ctx, _swapped(produced, 0, 1));
        }
    }

    function test_curveBorrowCapacitiesHinted_lowerLaneOnTheUpperLanesPointRevertsDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowCtx(side == 0);
            uint256 produced = model.curveBorrowHints(ctx);
            uint256 upperLane = Forge.lane(produced, 1);
            (uint256 searchTick,) = model.curveBorrowCapacities(ctx);
            (uint256 sliver,) = model.curveBorrowCapacitiesHinted(ctx, Forge.withLane(produced, 0, upperLane + 1));
            assertGt(sliver, 0);
            assertLt(sliver, searchTick / 1e9);
            vm.expectRevert(DOMAIN);
            model.curveBorrowCapacitiesHinted(ctx, Forge.withLane(produced, 0, upperLane));
        }
    }

    function test_curveBorrowCapacitiesHinted_rangeLaneOnTheTickLanesPointRevertsDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowCtx(side == 0);
            uint256 produced = model.curveBorrowHints(ctx);
            uint256 lowerLane = Forge.lane(produced, 0);
            (uint256 hintedTick,) = model.curveBorrowCapacitiesHinted(ctx, produced);
            (, uint256 searchRange) = model.curveBorrowCapacities(ctx);
            (uint256 tickCap, uint256 sliver) =
                model.curveBorrowCapacitiesHinted(ctx, Forge.withLane(produced, 3, lowerLane - 1));
            assertEq(tickCap, hintedTick);
            assertGt(sliver, 0);
            assertLt(sliver, searchRange / 1e9);
            vm.expectRevert(DOMAIN);
            model.curveBorrowCapacitiesHinted(ctx, Forge.withLane(produced, 3, lowerLane));
        }
    }

    function test_curveOrderCapacitiesHinted_tickLanesCertifiedPastEachOtherRevertDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            uint256 produced = model.curveOrderHints(ctx);
            (uint256 hintedTick,) = model.curveOrderCapacitiesHinted(ctx, produced);
            assertGt(hintedTick, 0);
            vm.expectRevert(DOMAIN);
            model.curveOrderCapacitiesHinted(ctx, _swapped(produced, 0, 1));
        }
    }

    function test_curveOrderCapacitiesHinted_rangeLanesCertifiedPastEachOtherRevertDomain() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            uint256 produced = model.curveOrderHints(ctx);
            (, uint256 hintedRange) = model.curveOrderCapacitiesHinted(ctx, produced);
            assertGt(hintedRange, 0);
            vm.expectRevert(DOMAIN);
            model.curveOrderCapacitiesHinted(ctx, _swapped(produced, 2, 3));
        }
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacityFor_legsCertifiedPastEachOtherFallBackToTheSearch() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowCtx(side == 0);
            (uint256 searchTick, uint256 searchRange) = model.curveBorrowCapacities(ctx);
            uint256 produced = model.curveBorrowHints(ctx);
            (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, produced);
            assertLt(hintedTick, searchTick);

            model.setCapacityHints(address(this), _hint(false, ctx.isToken0, ctx.tick, produced));
            (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
            assertEq(tickCap, hintedTick);
            assertEq(rangeCap, hintedRange);

            model.setCapacityHints(address(this), _hint(false, ctx.isToken0, ctx.tick, _swapped(produced, 0, 1)));
            (tickCap, rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick);
            assertEq(rangeCap, searchRange);
        }
    }

    /// forge-config: default.isolate = false
    function test_grossOrderCapacityFor_legsCertifiedPastEachOtherFallBackToTheSearch() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            (uint256 searchTick, uint256 searchRange) = model.curveOrderCapacities(ctx);
            uint256 produced = model.curveOrderHints(ctx);
            (uint256 hintedTick, uint256 hintedRange) = model.curveOrderCapacitiesHinted(ctx, produced);
            assertLt(hintedTick, searchTick);

            model.setCapacityHints(address(this), _hint(true, ctx.inputIsToken0, ctx.tick, produced));
            (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, hintedTick);
            assertEq(rangeCap, hintedRange);

            model.setCapacityHints(address(this), _hint(true, ctx.inputIsToken0, ctx.tick, _swapped(produced, 0, 1)));
            (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick);
            assertEq(rangeCap, searchRange);
        }
    }
}
