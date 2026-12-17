// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../src/libraries/UniPoolPairSweepPlan.sol";
import { UnfilledWallBitmapHarness, deployUnfilledWallBitmapHarness } from "../harness/UnfilledWallBitmapHarness.t.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";

contract UniPoolPairWholeConsumeClearsBitTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant WALL_A = 6e18;
    uint128 internal constant WALL_B = 4e18;
    uint128 internal constant LARGE_WALL = 400e18;
    uint128 internal constant FILL_OFFER = 40e18;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUnfilledWallBitmapHarness()));
    }

    function _listed(bool isToken0, int24 tick) internal view returns (bool) {
        return UnfilledWallBitmapHarness(address(pair)).execBitmapSet(isToken0, tick);
    }

    function _bucket(bool isToken0, int24 tick) internal view returns (ExecBucket memory) {
        return IUniPoolPair(address(pair)).getExecBucketDead(tick, isToken0);
    }

    function _placePlainWall(bool inputIsToken0, int24 tick) internal {
        _place(maker, inputIsToken0, WALL_A, tick, false);
        _place(maker2, inputIsToken0, WALL_B, tick, false);
        assertTrue(_listed(inputIsToken0, tick), "arrangement: the plain wall is listed");
        assertEq(_bucket(inputIsToken0, tick).count, 2, "arrangement: two members rest at the tick");
        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, inputIsToken0).count, 0, "no lent member");
    }

    function _curve() internal view returns (CryptoSwapMath.CurveState memory c_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d, uint64 p0, uint64 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        c_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _budgetPast(bool inputIsToken0, int24 tick, uint256 size, uint256 costShareBps)
        internal
        view
        returns (uint128 gross_)
    {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        (uint256 positioning, bool inRange) = SweepPlan._curveInputToPriceForTest(_curve(), inputIsToken0, b);
        assertTrue(inRange, "arrangement: the wall lies inside the reconstruction bracket");
        uint256 cost = inputIsToken0 ? size.fullMulDivUp(WAD, b) : size.fullMulDivUp(b, WAD);
        uint256 net = positioning + cost * costShareBps / 10_000;
        (uint24 lpPips, uint24 protocolPips,) = IUniPoolPair(address(pair)).getFeesPips();
        gross_ = uint128(net.fullMulDivUp(PIPS, PIPS - lpPips - protocolPips));
    }

    function _fillTick(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out_) {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        (out_,) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _assertConsumedWhole(Fill[] memory fills, bool inputIsToken0, int24 tick) internal view {
        uint256 filled;
        for (uint256 i; i < fills.length; ++i) {
            if (fills[i].tick == tick) filled += fills[i].filledInput;
        }
        assertEq(filled, WALL_A + WALL_B, "the wall is consumed whole");
        assertEq(_bucket(inputIsToken0, tick).count, 0, "the current dead sub-bucket holds no member");
        assertEq(_bucket(inputIsToken0, tick).potNorm, 0, "nor a pot");
        assertFalse(_listed(inputIsToken0, tick), "the whole consume clears the tick's exec bit");
    }

    function test_swap_consumingAPlainToken0WallWhole_clearsItsExecBit() public {
        int24 tick = _spotTick() - 1;
        _placePlainWall(true, tick);
        uint128 budget = _budgetPast(true, tick, WALL_A + WALL_B, 20_000);
        vm.recordLogs();
        _swap(budget, true);
        _assertConsumedWhole(_decodeFills(), true, tick);
    }

    function test_swap_consumingAPlainToken1WallWhole_clearsItsExecBit() public {
        int24 tick = _spotTick() + 2;
        _placePlainWall(false, tick);
        uint128 budget = _budgetPast(false, tick, WALL_A + WALL_B, 20_000);
        vm.recordLogs();
        _swap(budget, false);
        _assertConsumedWhole(_decodeFills(), false, tick);
    }

    function test_fillTick_consumingAPlainWallWhole_clearsItsExecBitAndAFreshOrderListsItAgain() public {
        int24 tick = _spotTick() - 1;
        _placePlainWall(true, tick);
        vm.recordLogs();
        uint128 out = _fillTick(true, tick, FILL_OFFER);
        assertEq(out, WALL_A + WALL_B, "the tick fill pays the whole wall");
        _assertConsumedWhole(_decodeFills(), true, tick);

        _place(maker, true, WALL_A, tick, false);
        assertTrue(_listed(true, tick), "a fresh member on the bumped version sets the bit again");
        assertEq(_bucket(true, tick).count, 1, "the fresh member rests alone");
    }

    function test_swap_aPlainWallFilledInPart_keepsItsExecBit() public {
        int24 tick = _spotTick() - 1;
        _place(maker, true, LARGE_WALL, tick, false);
        uint128 budget = _budgetPast(true, tick, LARGE_WALL, 2500);
        vm.recordLogs();
        _swap(budget, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "the swap fills the wall");
        assertGt(fills[0].filledInput, 0, "the swap reaches the wall");
        assertLt(fills[0].filledInput, LARGE_WALL, "in part");
        assertEq(_bucket(true, tick).count, 1, "its member still rests");
        assertTrue(_listed(true, tick), "a wall filled in part keeps its exec bit");
    }
}
