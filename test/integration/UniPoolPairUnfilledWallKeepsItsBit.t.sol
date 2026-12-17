// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { ExecBucket, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UnfilledWallBitmapHarness, deployUnfilledWallBitmapHarness } from "../harness/UnfilledWallBitmapHarness.t.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";

contract UniPoolPairUnfilledWallKeepsItsBitTest is UniPoolPairAvailabilityFixture {
    uint128 internal constant LENT_WALL = 100e18;
    uint128 internal constant STEP_IN = 2e18;
    uint128 internal constant CROSS_IN = 30e18;
    uint128 internal constant HARVEST_IN = 10e18;
    uint128 internal constant SIDE_WALL = 1e18;
    uint128 internal constant LEFTOVER = 1e9;
    uint128 internal constant PUSH_IN = 10e18;

    address internal cellOwner = address(0xCE11);

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUnfilledWallBitmapHarness()));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_aLentWallLeftUnfilledByTheCapacityBudget_isHarvestedFirstByTheNextSwapAfterRepay() public {
        _openLending();
        int24 tick = _spotTick();
        uint256 b = _priceAt(tick);
        _bringSpotDownTo(b + b / 500);
        assertGt(pair.spotWad(), b, "the spot still rests above the wall's tick");
        _place(maker, true, LENT_WALL, tick, true);
        _borrowToken0ToTheCap();
        assertEq(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "the side sits at its cap");

        vm.recordLogs();
        _swap(CROSS_IN, true);
        assertEq(_decodeFills().length, 0, "the capacity budget leaves the lent wall unfilled");
        assertLt(pair.spotWad(), b, "the swap crossed the wall's tick");
        assertTrue(_listed(true, tick), "the unfilled lent wall keeps its bit");
        assertEq(pair.ledger0().lentOrderTotal, LENT_WALL, "the lent wall rests whole");

        _repayAll();
        vm.recordLogs();
        _swap(HARVEST_IN, true);
        Fill[] memory fills = _decodeFills();
        assertGt(fills.length, 0, "the next swap fills");
        assertEq(fills[0].tick, tick, "its first fill is the wall the capacity budget left behind");
        assertEq(fills[0].filledOutput, Sweep._outToIn(true, fills[0].filledInput, b, 1, 1), "at the wall's static B");
    }

    function test_swap_aPotOnlyWallTheLeftoverCannotTakeWhole_keepsItsBitAndIsHarvestedFirstByTheNextSwap() public {
        int24 low = _spotTick() + 2;
        int24 mid = low + 1;
        int24 high = low + 2;
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _feesOff();
        _place(maker, false, SIDE_WALL, low, false);
        _placeToken1Cell(mid, min1);
        _place(maker, false, SIDE_WALL, high, false);
        _pushSpotAbove(_priceAt(high + 1));
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(mid, false);
        assertEq(bucket.count, 0, "the wall is the cell's pot alone");
        assertGt(bucket.potNorm, 0, "the cell rests as a token1 pot");

        _assertTheLeftoverSkipsAndTheNextSwapHarvests(low, mid, high, min1);
    }

    function test_swap_aMinimumWallTheLeftoverCannotTakeWhole_keepsItsBitAndIsHarvestedFirstByTheNextSwap() public {
        int24 low = _spotTick() + 2;
        int24 mid = low + 1;
        int24 high = low + 2;
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _feesOff();
        _place(maker, false, SIDE_WALL, low, false);
        _place(maker2, false, min1, mid, false);
        _place(maker, false, SIDE_WALL, high, false);
        _pushSpotAbove(_priceAt(high + 1));
        assertEq(IUniPoolPair(address(pair)).getExecBucketDead(mid, false).count, 1, "one member rests at the tick");

        _assertTheLeftoverSkipsAndTheNextSwapHarvests(low, mid, high, min1);
    }

    function _assertTheLeftoverSkipsAndTheNextSwapHarvests(int24 low, int24 mid, int24 high, uint256 resting) internal {
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 bMid = _priceAt(mid);
        assertEq(_restingDead(false, mid), resting, "the middle wall rests");
        assertLe(resting, min1, "no fill may leave a residual under the minimum: the wall is all or nothing");
        assertGt(Sweep._outToInUp(false, resting, bMid, 1, 1), LEFTOVER, "the leftover cannot take it whole");
        assertTrue(_listed(false, mid), "the middle wall is listed");

        vm.recordLogs();
        _swap(uint128(Sweep._outToInUp(false, SIDE_WALL, _priceAt(low), 1, 1)) + LEFTOVER, false);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 2, "the low wall fills whole and the high wall takes the leftover");
        assertEq(fills[0].tick, low, "the low wall fills first");
        assertEq(fills[0].filledInput, SIDE_WALL, "whole");
        assertEq(fills[1].tick, high, "the leftover passes the middle wall to the high one");
        assertEq(_restingDead(false, mid), resting, "the middle wall rests untouched");
        assertTrue(_listed(false, mid), "the unfilled middle wall keeps its bit");

        vm.recordLogs();
        _swap(uint128(Sweep._outToInUp(false, resting, bMid, 1, 1)), false);
        fills = _decodeFills();
        assertEq(fills.length, 1, "the next swap takes one wall");
        assertEq(fills[0].tick, mid, "the wall left behind, first");
        assertEq(fills[0].filledInput, resting, "whole");
        assertEq(fills[0].filledOutput, Sweep._outToIn(false, resting, bMid, 1, 1), "at its static B");
    }

    function _openLending() internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
    }

    function _borrowToken0ToTheCap() internal {
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        for (uint256 j; j < 250; ++j) {
            uint256 remaining = cap - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 20e18 ? remaining : 20e18), int16(int256(6 + j)));
        }
        assertEq(pair.ledger0().totalBorrowed, cap, "the ladder borrowed the side to its cap");
    }

    function _feesOff() internal {
        vm.prank(address(factory));
        pair.setFees(0, 0, 0, 0);
        factory.setDynamicFee(0, 1e16, _pairs());
    }

    function _pushSpotAbove(uint256 target) internal {
        for (uint256 i; i < 40 && pair.spotWad() <= target; ++i) {
            token0.mint(taker, PUSH_IN);
            vm.startPrank(taker);
            token0.approve(address(pair), type(uint256).max);
            pair.swap(
                SwapParams({ amountIn: PUSH_IN, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }), 0
            );
            vm.stopPrank();
        }
        assertGt(pair.spotWad(), target, "the curve-only swaps left the walls behind the spot");
    }

    function _bringSpotDownTo(uint256 target) internal {
        for (uint256 i; i < 400 && pair.spotWad() > target; ++i) {
            _swap(STEP_IN, true);
        }
        assertLe(pair.spotWad(), target, "the spot came down to the target");
    }

    function _placeToken1Cell(int24 tick, uint128 amount) internal {
        token1.mint(cellOwner, amount);
        vm.startPrank(cellOwner);
        token1.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, 0, amount, 0, address(0));
        vm.stopPrank();
    }

    function _restingDead(bool isToken0, int24 tick) internal view returns (uint256) {
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(tick, isToken0);
        return ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor);
    }

    function _listed(bool isToken0, int24 tick) internal view returns (bool) {
        return UnfilledWallBitmapHarness(address(pair)).execBitmapSet(isToken0, tick);
    }

    function _priceAt(int24 tick) internal pure returns (uint256) {
        return TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }
}
