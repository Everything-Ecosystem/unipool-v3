// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    UniPoolPairBoundSeamHarness,
    deployUniPoolPairBoundSeamHarness
} from "../harness/UniPoolPairBoundSeamHarness.t.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairSweepRisingBoundTest is UniPoolPairFillFixture {
    uint256 internal constant INERT = type(uint256).max;
    uint256 internal constant WALL = 40_000e18;
    uint256 internal constant BUDGET = 900_000e18;

    UniPoolPairBoundSeamHarness internal seam;
    int24 internal near;
    int24 internal far;
    uint256 internal cutoff;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairBoundSeamHarness()));
        seam = UniPoolPairBoundSeamHarness(address(pair));
        int24 st = _spotTick();
        near = st + 2;
        far = st + 6;
        _place(near);
        _place(far);
        uint256 bNear = TickMath._calcPriceAtTick(near, tickGrid);
        uint256 bFar = TickMath._calcPriceAtTick(far, tickGrid);
        cutoff = (bNear + bFar) / 2;
        assertGt(cutoff, bNear, "the bound lies past the near wall");
        assertLt(cutoff, bFar, "and short of the far wall");
    }

    function _place(int24 tick) internal {
        token1.mint(maker, WALL);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, uint128(WALL), false, address(0));
        vm.stopPrank();
    }

    function _filledTicks(Vm.Log[] memory logs) internal view returns (int24[] memory ticks_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (_isFill(logs[i])) ++n;
        }
        ticks_ = new int24[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (_isFill(logs[i])) ticks_[n++] = int24(int256(uint256(logs[i].topics[1])) >> 232);
        }
    }

    function _isFill(Vm.Log memory log) internal view returns (bool fill_) {
        fill_ = log.emitter == address(pair) && log.topics.length > 1
            && log.topics[0] == IUniPoolPairCore.OrderFilled.selector;
    }

    function _sweep(uint256 net, uint256 boundPrice)
        internal
        returns (Sweep.SweepResult memory res_, int24[] memory ticks_)
    {
        vm.recordLogs();
        res_ = seam.sweepNetWithBound(false, net, boundPrice);
        ticks_ = _filledTicks(vm.getRecordedLogs());
    }

    function _assertSameResult(Sweep.SweepResult memory a, Sweep.SweepResult memory b, string memory what)
        internal
        pure
    {
        assertEq(a.takerOut, b.takerOut, string.concat(what, ": the same taker output"));
        assertEq(a.residualNetIn, b.residualNetIn, string.concat(what, ": the same curve input"));
        assertEq(a.residualOut, b.residualOut, string.concat(what, ": the same curve output"));
        assertEq(a.makerFeeReserved, b.makerFeeReserved, string.concat(what, ": the same maker fee"));
        assertEq(a.plan, b.plan, string.concat(what, ": the same plan"));
    }

    function test_sweepWithBound_risingSweep_fillsTheWallInsideTheBoundAndLeavesTheOneBeyondResting() public {
        uint256 snap = vm.snapshotState();
        (Sweep.SweepResult memory inert, int24[] memory inertTicks) = _sweep(BUDGET, INERT);
        assertEq(inertTicks.length, 2, "with the inert bound the budget fills both walls");
        assertEq(inert.plan, 2, "and plans both");
        vm.revertToState(snap);

        (Sweep.SweepResult memory bounded, int24[] memory ticks) = _sweep(BUDGET, cutoff);
        assertEq(ticks.length, 1, "under the bound the same budget fills one wall");
        assertEq(ticks[0], near, "the wall inside the bound");
        assertEq(bounded.plan, 1, "the plan holds the wall inside the bound only");
        assertEq(_p().getExecTickVersionDead(far, false), 0, "the wall beyond the bound is left resting");
        assertGt(_p().getExecBucketDead(far, false).count, 0, "with its order");
        assertGt(bounded.residualNetIn, 0, "the curve takes the flow the far wall would have");
        assertLt(bounded.takerOut, inert.takerOut, "the curve past the bound pays less than the far wall");
    }

    function test_quoteSweep_risingUnderABound_matchesTheBoundedSweep() public {
        uint256[5] memory budgets = [uint256(1000e18), 60_000e18, 150_000e18, 400_000e18, BUDGET];
        for (uint256 i; i < budgets.length; ++i) {
            string memory what = string.concat("budget ", vm.toString(budgets[i]));
            uint256 snap = vm.snapshotState();
            Sweep.SweepResult memory quoted = seam.quoteSweepNetWithBound(false, budgets[i], cutoff);
            (Sweep.SweepResult memory swept, int24[] memory ticks) = _sweep(budgets[i], cutoff);
            _assertSameResult(quoted, swept, what);
            assertLe(ticks.length, 1, string.concat(what, ": never a wall beyond the bound"));
            vm.revertToState(snap);
        }
    }

    function test_quoteSweepIn_risingUnderABound_plansOnlyTheWallInsideIt() public {
        Sweep.SweepResult memory bounded = seam.quoteSweepNetWithBound(false, BUDGET, cutoff);
        uint256 target = bounded.takerOut;
        (uint256 netIn,) = seam.quoteSweepInWithBound(false, target, cutoff);
        (uint256 inertIn,) = seam.quoteSweepInWithBound(false, target, INERT);
        assertLe(netIn, BUDGET, "the budget delivering the target bounds its inverse");
        assertLt(inertIn, netIn, "without the bound the far wall cheapens the same target");

        Sweep.SweepResult memory at = seam.quoteSweepNetWithBound(false, netIn, cutoff);
        assertGe(at.takerOut, target, "the bounded inverse budget delivers the target under the bound");
        assertEq(at.plan, 1, "planning the wall inside the bound only");
        assertLt(
            seam.quoteSweepNetWithBound(false, netIn - 1, cutoff).takerOut,
            target,
            "one wei less falls short under the bound"
        );
        assertLt(
            seam.quoteSweepNetWithBound(false, inertIn, cutoff).takerOut,
            target,
            "the unbounded inverse budget falls short under the bound"
        );

        (Sweep.SweepResult memory swept, int24[] memory ticks) = _sweep(netIn, cutoff);
        _assertSameResult(at, swept, "the bounded sweep of the inverse budget");
        assertEq(ticks.length, 1, "fills one wall");
        assertEq(ticks[0], near, "the one inside the bound");
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }
}
