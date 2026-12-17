// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract SliceCustodyFixture is RegisteredWeightFixture {
    uint256 internal constant SLICERS = 8;

    function _slicer(uint256 i) internal pure returns (address slicer_) {
        slicer_ = address(uint160(0x5000 + i));
    }

    function _min0() internal view returns (uint256 min_) {
        (min_,) = _view().getMinTokenAmounts();
    }

    function _bucket(int24 tick, bool lent) internal view returns (ExecBucket memory bucket_) {
        bucket_ = lent ? _view().getExecBucket(tick, true) : _view().getExecBucketDead(tick, true);
    }

    function _wallPrincipal(int24 tick, bool lent) internal view returns (uint256 resting_) {
        ExecBucket memory b = _bucket(tick, lent);
        resting_ = ExecMath._bucketResting(lent ? b.orderYieldPrincipalNorm : b.orderFixedNorm, b.remainingFactor);
    }

    function _resting(uint256 id, int24 tick, bool lent) internal view returns (uint256 resting_) {
        ExecBucket memory b = _bucket(tick, lent);
        resting_ = ExecMath._memberResting(
            _order(id).inputAmount, _order(id).entryFactor, b.scale - _order(id).entryScale, b.remainingFactor
        );
    }

    function _version(int24 tick, bool lent) internal view returns (uint256 version_) {
        version_ = lent ? _view().getExecTickVersion(tick, true) : _view().getExecTickVersionDead(tick, true);
    }

    function _slice(address who, uint256 id, uint256 amountOut) internal returns (uint256 got0_) {
        uint256 before = token0.balanceOf(who);
        vm.prank(who);
        uint256 cancelled = pair.cancelOrder(id, amountOut, false, address(0));
        got0_ = token0.balanceOf(who) - before;
        assertEq(cancelled, got0_, "the slice reports other than it paid");
    }

    function _cancelWhole(address who, uint256 id, bool requireCash) internal returns (uint256 got0_) {
        uint256 before = token0.balanceOf(who);
        vm.prank(who);
        pair.cancelOrder(id, 0, requireCash, address(0));
        got0_ = token0.balanceOf(who) - before;
    }

    function _fillWall(int24 tick, bool lent) internal {
        uint128 cost = _costOf(_wallPrincipal(tick, lent), tick);
        _fill(tick, cost + cost / 100 + 2);
    }

    function _assertWallsWithinCustody(int24 tickS, int24 tickV, bool lent, string memory when) internal view {
        uint256 wall = _wallPrincipal(tickS, lent);
        assertLe(
            wall + _wallPrincipal(tickV, lent),
            pair.ledger0().orderBalance,
            string.concat(when, ": the walls rest on more than the side's custody")
        );
        ExecBucket memory b = _bucket(tickS, lent);
        if (lent) {
            assertLe(
                ExecMath._bucketResting(b.orderNormShares, b.remainingFactor),
                b.restingShares,
                string.concat(when, ": the wall rests on more shares than its ledger holds")
            );
        }
        assertLe(wall, b.filledYieldValue, string.concat(when, ": the wall rests on more than its own custody"));
    }

    struct Scene {
        bool lent;
        int24 tickV;
        int24 tickS;
        uint256 idV;
        uint256 placedV;
        uint256[SLICERS] ids;
    }

    function _placeWalls(uint256 seed, bool lent) internal returns (Scene memory scene_) {
        scene_.lent = lent;
        scene_.tickV = _spotTick() - 1;
        scene_.tickS = _spotTick() - 2;
        uint256 unit = 10 ** token0.decimals();
        scene_.placedV = _bound(uint256(keccak256(abi.encode(seed, "v"))), 4 * unit, 3000 * unit);
        scene_.idV = _place(makerA, uint128(scene_.placedV), scene_.tickV, lent);
        for (uint256 i; i < SLICERS; ++i) {
            uint256 size = _bound(uint256(keccak256(abi.encode(seed, "a", i))), 4 * unit, 3000 * unit);
            scene_.ids[i] = _place(_slicer(i), uint128(size), scene_.tickS, lent);
        }
        uint256 bps = _bound(uint256(keccak256(abi.encode(seed, "f"))), 300, 5000);
        if (lent) _fillLentFraction(scene_.tickS, bps);
        else _fillDeadFraction(scene_.tickS, bps);
    }

    function _sliceEveryMaker(Scene memory scene, uint256 seed) internal {
        uint256 min0 = _min0();
        for (uint256 i; i < SLICERS; ++i) {
            uint256 room = _resting(scene.ids[i], scene.tickS, scene.lent) - min0;
            uint256 pick = uint256(keccak256(abi.encode(seed, "s", i)));
            uint256 want = pick % 4 == 0 ? room : _bound(pick, 2, room);
            uint256 got = _slice(_slicer(i), scene.ids[i], want);
            assertLe(got, want, "a slice paid above its request");
            assertLe(want - got, 1, "a slice paid more than one wei under its request");
            assertGe(_resting(scene.ids[i], scene.tickS, scene.lent), min0, "a slice left its order under the minimum");
            _assertWallsWithinCustody(scene.tickS, scene.tickV, scene.lent, "after a slice");
        }
    }

    function _slicesKeepTheWallWithinItsCustody(uint256 seed, bool lent) internal {
        Scene memory scene = _placeWalls(seed, lent);
        vm.assume(_version(scene.tickS, lent) == 0);
        _assertWallsWithinCustody(scene.tickS, scene.tickV, lent, "after the fill");
        _sliceEveryMaker(scene, seed);

        _fillWall(scene.tickS, lent);
        assertEq(_version(scene.tickS, lent), 1, "the sliced wall was not consumed whole");
        assertGe(pair.ledger0().orderBalance, scene.placedV, "the fill drew on the co-side maker's custody");
        assertEq(
            _cancelWhole(makerA, scene.idV, lent),
            scene.placedV,
            "the co-side maker's whole cancel paid other than it placed"
        );
        for (uint256 i; i < SLICERS; ++i) {
            _cancelWhole(_slicer(i), scene.ids[i], false);
        }
        assertEq(pair.ledger0().orderBalance, 0, "custody survives every exit");
        assertEq(pair.ledger0().lentOrderTotal, 0, "lent occupancy survives every exit");
        _assertPoolNotShort();
    }

    function testFuzz_cancelOrder_nonLentSlices_keepTheWallWithinItsCustody(uint256 seed) public {
        _slicesKeepTheWallWithinItsCustody(seed, false);
    }

    function testFuzz_cancelOrder_lentSlices_keepTheWallWithinItsCustody(uint256 seed) public {
        _slicesKeepTheWallWithinItsCustody(seed, true);
    }
}

contract UniPoolPairSliceCustodyTest is SliceCustodyFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
    }

    function _inForMultipleOf(uint256 unit, int24 tick) internal pure returns (uint128 in_, uint256 out_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        for (uint256 i = 1; i < 256; ++i) {
            uint256 out = i * b / WAD;
            if (out != 0 && out % unit == 0) return (uint128(i), out);
        }
        revert("no exact multiple");
    }

    function test_cancelOrder_maximalSlicesByFiveMakers_leaveTheCoSideMakerItsWholeCustody() public {
        int24 tickV = _spotTick() - 1;
        int24 tickS = _spotTick() - 2;
        uint256 idV = _place(makerA, 5e18, tickV, false);
        uint256[5] memory ids;
        for (uint256 i; i < 5; ++i) {
            ids[i] = _place(_slicer(i), 2e18, tickS, false);
        }
        uint256 takerBefore = token0.balanceOf(taker);
        (uint128 amountIn, uint256 consumed) = _inForMultipleOf(5, tickS);
        _fill(tickS, amountIn);
        assertEq(_wallPrincipal(tickS, false), 1e19 - consumed, "the fill consumed an exact multiple of the makers");

        uint256 min0 = _min0();
        uint256 paid;
        for (uint256 i; i < 5; ++i) {
            uint256 want = _resting(ids[i], tickS, false) - min0;
            uint256 got = _slice(_slicer(i), ids[i], want);
            assertEq(got, want - 1, "an off-lattice slice pays one wei under its request");
            assertEq(_resting(ids[i], tickS, false), min0, "the slicer keeps exactly the placement minimum");
            paid += got;
        }
        ExecBucket memory sliced = _bucket(tickS, false);
        assertEq(sliced.filledYieldValue, 5 * (min0 + 1), "the bucket's custody holds one wei per slicer");
        assertEq(_wallPrincipal(tickS, false), 5 * min0 + 4, "the wall reconstructs four wei above the minimums");
        assertEq(pair.ledger0().orderBalance, 5e18 + 5 * (min0 + 1), "the side's custody covers both walls");

        _fillWall(tickS, false);
        uint256 takerOut = token0.balanceOf(taker) - takerBefore;
        assertEq(takerOut + paid, 1e19 - 1, "the slicers and the taker leave with one wei less than was deposited");
        assertEq(pair.ledger0().orderBalance, 5e18, "the co-side maker's custody is whole");
        assertEq(_cancelWhole(makerA, idV, false), 5e18, "the co-side maker's whole cancel pays its placement");
        assertEq(pair.ledger0().orderBalance, 0, "no custody survives the last exit");
        _assertPoolNotShort();
    }

    function test_cancelOrder_aSliceThatWouldPayNothing_isRefused() public {
        int24 tick = _spotTick() - 1;
        uint256 id = _place(makerA, 2e18 + 19, tick, false);
        _place(makerB, 3e18 + 11, tick, false);
        _fillDeadFraction(tick, 3100);
        assertGt(
            mulmod(_order(id).inputAmount, _bucket(tick, false).remainingFactor, RAY),
            0,
            "the order rests on the lattice"
        );
        vm.prank(makerA);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.cancelOrder(id, 1, false, address(0));
        assertEq(_slice(makerA, id, 2), 1, "a two-wei slice pays its one wei");
        assertLe(_wallPrincipal(tick, false), _bucket(tick, false).filledYieldValue, "the wall outgrew its custody");
    }

    function test_cancelOrder_aOneWeiSliceWhoseNormReadsAWei_isPaidIt() public {
        int24 tick = _spotTick() - 1;
        uint256 id = _place(makerA, 2e18 + 7, tick, false);
        _place(makerB, 3e18 + 11, tick, false);
        _fillDeadFraction(tick, 3100);
        uint256 custodyBefore = _bucket(tick, false).filledYieldValue;
        assertEq(_slice(makerA, id, 1), 1, "the norm the one-wei ask removes reads one wei");
        assertEq(custodyBefore - _bucket(tick, false).filledYieldValue, 1, "custody is debited by what was paid");
        assertLe(_wallPrincipal(tick, false), _bucket(tick, false).filledYieldValue, "the wall outgrew its custody");
        _assertPoolNotShort();
    }

    function test_closeLiquidity_aFractionClose_paysTheCustodyItFrees() public {
        int24 tick = _spotTick() - 1;
        _placeLiquidity(makerA, 10_000e18 + 7, 0, tick);
        _placeLiquidity(makerB, 7000e18 + 13, 0, tick);
        _fillDeadFraction(tick, 3100);
        uint256 custodyBefore = _bucket(tick, false).filledYieldValue;
        uint256 balanceBefore = token0.balanceOf(makerA);

        vm.prank(makerA);
        (uint256 paid0,) = pair.closeLiquidity(tick, 0.37e18, address(0));

        assertEq(paid0, custodyBefore - _bucket(tick, false).filledYieldValue, "the pot leg paid the custody it freed");
        assertEq(token0.balanceOf(makerA) - balanceBefore, paid0, "the pot leg reports what it paid");
        assertLe(_wallPrincipal(tick, false), _bucket(tick, false).filledYieldValue, "the wall outgrew its custody");
        _assertPoolNotShort();
    }
}

contract UniPoolPairSliceCustodyInput6Test is SliceCustodyFixture {
    function setUp() public {
        _deploy(6, 18, 2_000_000e6, 1000e18);
    }
}
