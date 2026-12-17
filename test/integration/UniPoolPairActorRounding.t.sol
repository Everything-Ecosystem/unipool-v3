// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { randomCurve, randomTier } from "../utils/PairCreationConfig.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { console } from "forge-std/console.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;

contract UniPoolPairActorRoundingTest is UniPoolPairActorRoundingFixture {
    struct Case {
        bool isToken0Out;
        int24 tick;
        uint128 wall;
        uint256 id;
        uint256 slackBefore;
        uint256 claimsBefore;
        uint128 budget;
        uint128 out;
        uint128 used;
        uint256 credit;
    }

    struct FillCase {
        bool isToken0Out;
        bool zeroFees;
        int24 tick;
        uint128 wall;
        uint128 budget;
        uint256 slackBefore;
        uint256 claimsBefore;
    }

    uint256 internal feeSeed;

    function _restingTick(bool isToken0Out, uint256 distance) internal view returns (int24 tick_) {
        int24 spot = _spotTick();
        tick_ = isToken0Out ? spot - int16(uint16(distance)) : spot + 1 + int16(uint16(distance));
    }

    function _open(uint256 pick, bool isToken0Out, uint128 wallUnits, uint128 wallOdd)
        internal
        returns (Case memory c_)
    {
        _deploy(_config(pick));
        _zeroFees();
        c_.isToken0Out = isToken0Out;
        c_.tick = _restingTick(isToken0Out, 2);
        c_.wall = _minOrder(isToken0Out) * wallUnits + wallOdd;
        c_.id = _place(maker, isToken0Out, c_.tick, c_.wall, false);
        _assertNotShort();
        c_.slackBefore = _slack(!isToken0Out);
        c_.claimsBefore = _ledger(!isToken0Out).fillClaimsOwed;
    }

    function _fill(Case memory c) internal {
        (uint128 quotedOut, uint128 quotedUsed) = ipair.quoteFillTick(c.isToken0Out, c.tick, c.budget);
        (c.out, c.used) = _fillTick(c.isToken0Out, c.tick, c.budget);
        assertEq(c.out, quotedOut, "quote == execution (out)");
        assertEq(c.used, quotedUsed, "quote == execution (used)");
        c.credit = _ledger(!c.isToken0Out).fillClaimsOwed - c.claimsBefore;
        assertEq(c.credit, _valueFloor(c.isToken0Out, c.out, c.tick), "the makers are credited the floor");
        assertEq(_slack(!c.isToken0Out) - c.slackBefore, c.used - c.credit, "the crumb sits in the pair, in no ledger");
    }

    function _wallLimitedFillTick(uint256 pick, bool isToken0Out) internal {
        Case memory c = _open(pick, isToken0Out, 7, 13);
        uint256 exactCeil = _valueCeil(isToken0Out, c.wall, c.tick);
        if (exactCeil > 1) {
            (uint128 lessOut,) = ipair.quoteFillTick(isToken0Out, c.tick, uint128(exactCeil - 1));
            assertLt(lessOut, c.wall, "one unit less than the ceiling cannot buy the wall");
        }
        c.budget = uint128(exactCeil * 2 + 5);
        _fill(c);
        assertEq(c.out, c.wall, "the whole wall filled");
        assertEq(c.used, exactCeil, "the taker pays the ceiling of the wall's value");
        assertLe(c.used - c.credit, 1, "under one raw IN unit stays in the pair");
        _collectSoleMaker(c);
        _assertNotShort();
    }

    function _collectSoleMaker(Case memory c) internal {
        uint256 makerBefore = _token(!c.isToken0Out).balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = ipair.collectOrder(c.id, address(0));
        assertEq(claimed, 0, "paid real");
        assertEq(_token(!c.isToken0Out).balanceOf(maker) - makerBefore, collected, "the maker received its collect");
        assertLe(collected, c.credit, "never above its credit");
        assertLe(c.credit - collected, 1, "the sole maker draws its credit");
        assertGe(_slack(!c.isToken0Out) - c.slackBefore, c.used - c.credit, "the collect never draws the crumb");
    }

    function _takerLimitedFillTick(uint256 pick, bool isToken0Out) internal {
        Case memory c = _open(pick, isToken0Out, 1000, 13);
        c.budget = uint128(_valueCeil(isToken0Out, c.wall, c.tick) / 3 + 7);
        _fill(c);
        assertLt(c.out, c.wall, "taker-limited");
        assertEq(c.used, c.budget, "the whole budget is spent");
        assertLe(c.used - c.credit, _valueCeil(isToken0Out, 1, c.tick), "under one OUT unit's value stays in the pair");
        _assertNotShort();
    }

    function test_fillTick_wallLimited_18_18_falling() public {
        _wallLimitedFillTick(0, true);
    }

    function test_fillTick_wallLimited_18_18_rising() public {
        _wallLimitedFillTick(0, false);
    }

    function test_fillTick_wallLimited_cheap6_18_falling() public {
        _wallLimitedFillTick(1, true);
    }

    function test_fillTick_wallLimited_cheap6_18_rising() public {
        _wallLimitedFillTick(1, false);
    }

    function test_fillTick_wallLimited_dear6_18_falling() public {
        _wallLimitedFillTick(2, true);
    }

    function test_fillTick_wallLimited_dear6_18_rising() public {
        _wallLimitedFillTick(2, false);
    }

    function test_fillTick_wallLimited_18_6_falling() public {
        _wallLimitedFillTick(3, true);
    }

    function test_fillTick_wallLimited_18_6_rising() public {
        _wallLimitedFillTick(3, false);
    }

    function test_fillTick_wallLimited_8_18_falling() public {
        _wallLimitedFillTick(4, true);
    }

    function test_fillTick_wallLimited_8_18_rising() public {
        _wallLimitedFillTick(4, false);
    }

    function test_fillTick_wallLimited_6_6_falling() public {
        _wallLimitedFillTick(5, true);
    }

    function test_fillTick_wallLimited_6_6_rising() public {
        _wallLimitedFillTick(5, false);
    }

    function test_fillTick_takerLimited_18_18_falling() public {
        _takerLimitedFillTick(0, true);
    }

    function test_fillTick_takerLimited_18_18_rising() public {
        _takerLimitedFillTick(0, false);
    }

    function test_fillTick_takerLimited_cheap6_18_falling() public {
        _takerLimitedFillTick(1, true);
    }

    function test_fillTick_takerLimited_cheap6_18_rising() public {
        _takerLimitedFillTick(1, false);
    }

    function test_fillTick_takerLimited_dear6_18_falling() public {
        _takerLimitedFillTick(2, true);
    }

    function test_fillTick_takerLimited_dear6_18_rising() public {
        _takerLimitedFillTick(2, false);
    }

    function test_fillTick_takerLimited_18_6_falling() public {
        _takerLimitedFillTick(3, true);
    }

    function test_fillTick_takerLimited_18_6_rising() public {
        _takerLimitedFillTick(3, false);
    }

    function test_fillTick_takerLimited_8_18_falling() public {
        _takerLimitedFillTick(4, true);
    }

    function test_fillTick_takerLimited_8_18_rising() public {
        _takerLimitedFillTick(4, false);
    }

    function test_fillTick_takerLimited_6_6_falling() public {
        _takerLimitedFillTick(5, true);
    }

    function test_fillTick_takerLimited_6_6_rising() public {
        _takerLimitedFillTick(5, false);
    }

    function test_fillTick_oneUnitWorthUnderOneUnitIsRefusedTwoUnitsFill() public {
        _deploy(_config(3));
        _zeroFees();
        int24 tick = _restingTick(true, 2);
        _place(maker, true, tick, _minOrder(true) * 7 + 13, false);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        ipair.quoteFillTick(true, tick, 1);
        token1.mint(taker, 1);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        ipair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 1, amountOut: 0, to: taker }));

        uint256 slackBefore = _slack(false);
        uint256 claimsBefore = _ledger(false).fillClaimsOwed;
        (uint128 out, uint128 used) = _fillTick(true, tick, 2);
        assertGt(out, 0, "two raw IN units fill");
        assertEq(used, 2);
        assertEq(_ledger(false).fillClaimsOwed - claimsBefore, 1, "the maker is credited one unit");
        assertEq(_slack(false) - slackBefore, 1, "the other unit stays in the pair");
        _assertNotShort();
    }

    function _placeWalls(uint256 nWalls) internal returns (int24 spot_) {
        spot_ = _spotTick();
        uint128 unit = _minOrder(true);
        for (uint256 i; i < nWalls; ++i) {
            _place(maker, true, spot_ - 1 - int16(uint16(i)), unit * uint128(3 + i) + uint128(11 * i + 7), false);
        }
    }

    function _swapThroughWalls(uint256 pick, uint256 nWalls) internal {
        _deploy(_config(pick));
        _zeroFees();
        int24 spot = _placeWalls(nWalls);
        uint256 slackBefore = _slack(false);
        uint256 claimsBefore = _ledger(false).fillClaimsOwed;
        uint128 amountIn = uint128(_config(pick).genesis1 / 5);

        (uint128 quotedOut,, uint256 residualNetIn,) = ipair.quoteAmountOut(true, amountIn);
        assertEq(_swap(true, amountIn), quotedOut, "exact-in quote == execution");
        for (uint256 i; i < nWalls; ++i) {
            assertEq(ipair.getExecTickVersionDead(spot - 1 - int16(uint16(i)), true), 1, "every wall consumed whole");
        }
        uint256 crumb = uint256(amountIn) - residualNetIn - (_ledger(false).fillClaimsOwed - claimsBefore);
        assertLe(crumb, nWalls, "under one raw IN unit per wall-limited fill");
        assertEq(_slack(false) - slackBefore, crumb, "the crumbs sit in the pair, in no ledger");
        _assertNotShort();
    }

    function test_swap_oneWall_18_18() public {
        _swapThroughWalls(0, 1);
    }

    function test_swap_eightWalls_18_18() public {
        _swapThroughWalls(0, 8);
    }

    function test_swap_eightWalls_cheap6_18() public {
        _swapThroughWalls(1, 8);
    }

    function test_swap_eightWalls_dear6_18() public {
        _swapThroughWalls(2, 8);
    }

    function test_swap_eightWalls_18_6() public {
        _swapThroughWalls(3, 8);
    }

    function test_swap_eightWalls_8_18() public {
        _swapThroughWalls(4, 8);
    }

    function test_swap_eightWalls_6_6() public {
        _swapThroughWalls(5, 8);
    }

    function _staleWall(uint256 pick) internal returns (int24 staleTick_) {
        _deploy(_config(pick));
        _zeroFees();
        int24 spot = _spotTick();
        staleTick_ = spot - 3;
        _place(maker, true, spot - 1, _minOrder(true) * 50 + 13, false);
        _place(maker2, true, staleTick_, _minOrder(true) * 50 + 17, false);
        factory.setFillTicks(1, 1, _pairs());
        _swap(true, uint128(_config(pick).genesis1 / 4));
        factory.setFillTicks(1, 8, _pairs());
        assertLt(
            pair.spotWad(),
            TickMath._calcPriceAtTick(staleTick_, OnePercentGrid.GRID),
            "the cap left the deeper wall traversed"
        );
        assertEq(ipair.getExecTickVersionDead(staleTick_, true), 0, "and resting");
    }

    function _assertExactOut(uint128 target) internal {
        (uint128 amountIn, uint128 delivered) = ipair.quoteAmountIn(true, target);
        assertGe(delivered, target, "the quote delivers the target");
        uint256 snap = vm.snapshotState();
        uint256 out = _swap(true, amountIn);
        assertEq(out, delivered, "the quoted input delivers the reported output");
        _assertNotShort();
        vm.revertToState(snap);
        if (amountIn > 1) {
            try ipair.quoteAmountOut(true, amountIn - 1) returns (uint128 less, uint256, uint256, uint256) {
                assertLt(less, target, "one unit less falls short");
            } catch { }
        }
    }

    function test_quoteAmountIn_dustTargetBehindAStaleWall_18_6() public {
        _staleWall(3);
        _assertExactOut(1e8);
        _assertExactOut(5e8);
        _assertExactOut(3e9 + 7);
    }

    function test_quoteAmountIn_dustTargetBehindAFarStaleWallTakesTheNextUnit() public {
        _deploy(_config(3));
        _zeroFees();
        int24 spot = _spotTick();
        int24 staleTick = spot - 3;
        _place(maker, true, spot - 1, _minOrder(true) * 50 + 13, false);
        _place(maker2, true, staleTick, _minOrder(true) * 50 + 17, false);
        factory.setFillTicks(1, 1, _pairs());
        _swap(true, uint128(_config(3).genesis1 * 3));
        factory.setFillTicks(1, 8, _pairs());
        assertLt(
            pair.spotWad() * 10,
            TickMath._calcPriceAtTick(staleTick, OnePercentGrid.GRID),
            "the stale wall prices ten times above the curve"
        );
        assertEq(_valueCeil(true, 1e8, staleTick), 1, "one raw IN unit is worth the target at the wall");
        (uint128 amountIn, uint128 delivered) = ipair.quoteAmountIn(true, 1e8);
        assertEq(amountIn, 2, "one unit buys an amount worth under one and fills nothing: two units close the quote");
        assertGe(delivered, 1e8);
        try ipair.quoteAmountOut(true, 1) returns (uint128 lessOut, uint256, uint256, uint256) {
            assertLt(lessOut, 1e8, "one unit falls short");
        } catch { }
        assertEq(_swap(true, amountIn), delivered, "the quoted input delivers the reported output");
        _assertNotShort();
    }

    function test_quoteAmountIn_staleWallTargets_18_18() public {
        _staleWall(0);
        _assertExactOut(1);
        _assertExactOut(1e18 + 7);
        _assertExactOut(uint128(_minOrder(true) * 30 + 3));
    }

    function test_quoteAmountIn_staleWallTargets_cheap6_18() public {
        _staleWall(1);
        _assertExactOut(1);
        _assertExactOut(3e6 + 7);
        _assertExactOut(uint128(_minOrder(true) * 30 + 3));
    }

    function _setUpBook(uint8 pick, bool zeroFees) internal {
        _deploy(_config(pick));
        if (zeroFees) _zeroFees();
        else if (feeSeed != 0) _drawFees();
        factory.setMakerFees(0, 0, _pairs());
        vm.prank(address(factory));
        ipair.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
    }

    function _drawFees() internal {
        uint256 kind = feeSeed % 4;
        (uint24 lpSwapFeePips,,) = ipair.getFeesPips();
        uint64 swapFeeGamma = [uint64(2.3e14), 5e15, 1e17][(feeSeed >> 8) % 3];
        uint24 utilizationFeeMaxPips = [uint24(10_000), 20_000][(feeSeed >> 16) % 2];
        if (kind % 2 == 1) factory.setDynamicFee(2 * lpSwapFeePips, swapFeeGamma, _pairs());
        if (kind >= 2) factory.setUtilizationFee(utilizationFeeMaxPips, 10_000, _pairs());
        console.log("dynamic fee gamma", kind % 2 == 1 ? swapFeeGamma : 0);
        console.log("utilization fee max pips", kind >= 2 ? utilizationFeeMaxPips : 0);
    }

    function _logPair(uint8 pick) internal view {
        console.log("curve ann", curveAnn);
        console.log("curve gamma", curveGamma);
        console.log("tick tier", curveTier);
        console.log("token0 decimals", _config(pick).dec0);
        console.log("token1 decimals", _config(pick).dec1);
    }

    function _tryPlace(address who, bool isToken0, int24 tick, uint128 amount, bool lent) internal returns (bool ok_) {
        _token(isToken0).mint(who, amount);
        vm.prank(who);
        _token(isToken0).approve(address(pair), type(uint256).max);
        vm.prank(who);
        try ipair.placeOrder(isToken0, tick, amount, lent, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(ipair), bookBatch);
            ok_ = true;
        } catch { }
    }

    function testFuzz_fillTick_takerPaysTheCeilingMakersGetTheFloorTheCrumbStays(
        uint8 pick,
        bool isToken0Out,
        bool lent,
        bool zeroFees,
        uint8 distance,
        uint64 wallSeed,
        uint256 budgetSeed
    ) public {
        _setUpBook(pick, zeroFees);
        FillCase memory f;
        f.isToken0Out = isToken0Out;
        f.zeroFees = zeroFees;
        f.tick = isToken0Out
            ? _spotTick() - 1 - int16(uint16(distance % 24))
            : _spotTick() + 2 + int16(uint16(distance % 24));
        f.wall = _minOrder(isToken0Out) * uint128(1 + wallSeed % 1000) + uint128(wallSeed % 997);
        vm.assume(_tryPlace(maker, isToken0Out, f.tick, f.wall, lent));
        uint256 cost = _valueCeil(isToken0Out, f.wall, f.tick);
        f.budget = uint128(bound(budgetSeed, 1, cost * 2 + 10));
        _checkFill(f);
    }

    function _checkFill(FillCase memory f) internal {
        f.slackBefore = _slack(!f.isToken0Out);
        f.claimsBefore = _ledger(!f.isToken0Out).fillClaimsOwed;
        _token(!f.isToken0Out).mint(taker, f.budget);
        vm.prank(taker);
        _token(!f.isToken0Out).approve(address(pair), type(uint256).max);

        (bool quoted, uint128 quotedOut, uint128 quotedUsed) = _tryQuoteFillTick(f);
        vm.prank(taker);
        try ipair.fillTick(
            FillTickParams({ isToken0Out: f.isToken0Out, tick: f.tick, amountIn: f.budget, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            assertTrue(quoted, "the execution fills where the quote does");
            assertEq(out, quotedOut, "quote == execution (out)");
            assertEq(used, quotedUsed, "quote == execution (used)");
            _checkFilled(f, out, used);
        } catch {
            assertFalse(quoted, "the execution refuses where the quote does");
        }
        _assertNotShort();
    }

    function _checkFilled(FillCase memory f, uint128 out, uint128 used) internal view {
        uint256 credit = _ledger(!f.isToken0Out).fillClaimsOwed - f.claimsBefore;
        assertEq(credit, _valueFloor(f.isToken0Out, out, f.tick), "the makers are credited the floor");
        uint256 crumb = _slack(!f.isToken0Out) - f.slackBefore;
        assertLe(crumb, _valueCeil(f.isToken0Out, 1, f.tick), "under one OUT unit's value stays in the pair");
        if (!f.zeroFees) return;
        assertEq(crumb, used - credit, "the whole crumb sits in the pair, in no ledger");
        if (out == f.wall) {
            assertEq(used, _valueCeil(f.isToken0Out, f.wall, f.tick), "a whole wall costs its ceiling");
        } else if (used < f.budget) {
            assertEq(used, _valueCeil(f.isToken0Out, out, f.tick), "a clamped fill costs its ceiling");
        }
    }

    function _tryQuoteFillTick(FillCase memory f) internal view returns (bool ok_, uint128 out_, uint128 used_) {
        try ipair.quoteFillTick(f.isToken0Out, f.tick, f.budget) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
    }

    function _placeRandomWalls(bool isToken0Out, uint256 n, uint64 wallSeed, uint256 stride)
        internal
        returns (uint256 worstUnit_, uint256 wallOut_)
    {
        int24 spot = _spotTick();
        for (uint256 i; i < n; ++i) {
            int24 tick = isToken0Out ? spot - 1 - int16(uint16(i * stride)) : spot + 2 + int16(uint16(i * stride));
            uint128 wall = _minOrder(isToken0Out) * uint128(1 + (wallSeed >> (i * 4)) % 64) + uint128(i * 13 + 7);
            if (!_tryPlace(maker, isToken0Out, tick, wall, false)) continue;
            wallOut_ += wall;
            uint256 unit = _valueCeil(isToken0Out, 1, tick);
            if (unit > worstUnit_) worstUnit_ = unit;
        }
    }

    function testFuzz_swap_throughRandomWalls_quoteEqualsExecutionAndTheCrumbsStay(
        uint8 pick,
        bool isToken0Out,
        uint8 wallCount,
        uint64 wallSeed,
        uint256 amountSeed
    ) public {
        _setUpBook(pick, true);
        uint256 n = 1 + wallCount % 8;
        (uint256 worstUnit,) = _placeRandomWalls(isToken0Out, n, wallSeed, 2);
        uint128 amountIn =
            uint128(bound(amountSeed, 2, (isToken0Out ? _config(pick).genesis1 : _config(pick).genesis0) / 4));
        _checkSwap(isToken0Out, amountIn, n + worstUnit);
    }

    function _checkSwap(bool isToken0Out, uint128 amountIn, uint256 crumbBound) internal {
        uint256 slackBefore = _slack(!isToken0Out);
        uint256 claimsBefore = _ledger(!isToken0Out).fillClaimsOwed;
        try ipair.quoteAmountOut(isToken0Out, amountIn) returns (
            uint128 quotedOut, uint256, uint256 residualNetIn, uint256
        ) {
            assertEq(_swap(isToken0Out, amountIn), quotedOut, "exact-in quote == execution");
            uint256 crumb = uint256(amountIn) - residualNetIn - (_ledger(!isToken0Out).fillClaimsOwed - claimsBefore);
            assertEq(_slack(!isToken0Out) - slackBefore, crumb, "the crumbs sit in the pair, in no ledger");
            assertLe(crumb, crumbBound, "under one raw unit per wall-limited fill plus one taker-limited crumb");
            _assertNotShort();
        } catch { }
    }

    function testFuzz_quoteAmountIn_throughRandomWalls_isSufficientAndMatchesExecution(
        uint8 pick,
        bool isToken0Out,
        uint8 wallCount,
        uint64 wallSeed,
        uint256 targetSeed
    ) public {
        _setUpBook(pick, wallSeed % 2 == 0);
        (, uint256 wallOut) = _placeRandomWalls(isToken0Out, 1 + wallCount % 8, wallSeed, 1);
        uint128 target = uint128(bound(targetSeed, 1, wallOut * 2 + 1));
        try ipair.quoteAmountIn(isToken0Out, target) returns (uint128 amountIn, uint128 delivered) {
            assertGe(delivered, target, "the quote delivers the target");
            uint256 out = _swap(isToken0Out, amountIn);
            assertEq(out, delivered, "the quoted input delivers the reported output");
            _assertNotShort();
        } catch { }
    }

    function testFuzz_swap_throughRandomWallsOnAnyCurveAndGrid_quoteEqualsExecutionAndTheCrumbsStay(
        uint256 curveSeed,
        uint8 pick,
        bool isToken0Out,
        uint8 wallCount,
        uint64 wallSeed,
        uint256 amountSeed
    ) public {
        (curveAnn, curveGamma) = randomCurve(curveSeed);
        curveTier = randomTier(uint256(keccak256(abi.encode(curveSeed))));
        _logPair(pick);
        testFuzz_swap_throughRandomWalls_quoteEqualsExecutionAndTheCrumbsStay(
            pick, isToken0Out, wallCount, wallSeed, amountSeed
        );
    }

    function testFuzz_quoteAmountIn_throughRandomWallsOnAnyCurveAndGrid_isSufficientAndMatchesExecution(
        uint256 curveSeed,
        uint8 pick,
        bool isToken0Out,
        uint8 wallCount,
        uint64 wallSeed,
        uint256 targetSeed
    ) public {
        (curveAnn, curveGamma) = randomCurve(curveSeed);
        curveTier = randomTier(uint256(keccak256(abi.encode(curveSeed))));
        feeSeed = uint256(keccak256(abi.encode(curveSeed, "fee")));
        _logPair(pick);
        testFuzz_quoteAmountIn_throughRandomWalls_isSufficientAndMatchesExecution(
            pick, isToken0Out, wallCount, wallSeed, targetSeed
        );
    }
}
