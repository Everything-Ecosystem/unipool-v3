// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RoundingAttackFixture } from "./UniPoolPairRoundingAttackInvariants.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @notice A LENT sub-bucket keeps two norm pools for the same orders: `orderNormShares` (the yield-leg shares) and
/// `orderYieldPrincipalNorm` (the raw principal). On a side whose supply index never moved, both must reconstruct to
/// the same resting, so the sweep reads zero yield growth. One wei of difference is growth nobody can fund on a side
/// with no debt and no realized surplus, and {UniPoolPairSweep._growthFundedCap} then clamps the whole wall to zero:
/// every fill returns nothing and every sweep skips the wall. Every exit must therefore debit both pools on ONE
/// basis. Two geometries are pinned: a slice on a quiet pair, and a whole cancel of a co-maker.
contract UniPoolPairLentWallNormLockstepTest is RoundingAttackFixture {
    address internal maker = address(0xA11CE);
    address internal joiner = address(0xB0B);
    address internal third = address(0xC0C);
    address internal filler = address(0xF111);

    function setUp() public {
        _deploy(false);
    }

    /// the formal campaign's geometry: a 48.56% fill, then a slice of about a tenth of the placement
    function test_lentWall_partialCancelAfterAPartialFill_keepsBothNormPoolsInLockstep() public {
        uint256 id = _place(maker, 22_389_548_439_807_373_141_961);
        _fill(4856);
        _slice(maker, id, 2_148_819_916_737_543_681_391);
        _assertLockstepAndFillable("a slice after a partial fill");
    }

    function test_lentWall_aLaterJoinerAtTheSameTick_isNotBlockedByAnEarlierSlice() public {
        uint256 id = _place(maker, 22_389_548_439_807_373_141_961);
        _fill(4856);
        _slice(maker, id, 2_148_819_916_737_543_681_391);
        _place(joiner, 5000e18);
        _assertLockstepAndFillable("a joiner after the slice");
    }

    function test_lentWall_theSlicersWholeExit_leavesTheRemainingMakerFillable() public {
        uint256 id = _place(maker, 22_389_548_439_807_373_141_961);
        _place(joiner, 5000e18);
        _fill(4856);
        _slice(maker, id, 2_148_819_916_737_543_681_391);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        _assertLockstepAndFillable("the slicer's whole exit with a co-maker resting");
    }

    /// the whole-cancel geometry: two odd-sized makers, half the wall filled, one whole cancel
    function test_lentWall_wholeCancelOfACoMaker_keepsBothNormPoolsInLockstep() public {
        uint256 id = _place(maker, 998_000_016_511_942_396_485);
        _place(joiner, 998_000_000_000_000_006_765);
        _fill(5000);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        _assertLockstepAndFillable("a co-maker's whole cancel");
    }

    function testFuzz_lentWall_partialCancel_keepsBothNormPoolsInLockstep(
        uint96 amountSeed,
        uint16 fillSeed,
        uint256 sliceSeed
    ) public {
        uint256 id = _place(maker, uint128(bound(amountSeed, 4e18, 50_000e18)));
        _fill(uint16(bound(fillSeed, 500, 9000)));
        vm.assume(IUniPoolPair(address(pair)).getExecTickVersion(handler.tick(), true) == 0);
        _slice(maker, id, bound(sliceSeed, 1e15, _restingOf(id) / 2));
        _assertLockstep("a fuzzed slice after a partial fill");
    }

    function testFuzz_lentWall_wholeCancelOfACoMaker_keepsBothNormPoolsInLockstep(
        uint96 leaverSeed,
        uint96 stayerSeed,
        uint16 fillSeed
    ) public {
        uint256 id = _place(maker, uint128(bound(leaverSeed, 2e18, 1000e18)));
        _place(joiner, uint128(bound(stayerSeed, 2e18, 1000e18)));
        _fill(uint16(bound(fillSeed, 5000, 9990)));
        vm.assume(_lentVersion() == 0);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        _assertLockstepAndFillableWhenSubstantial("a fuzzed whole cancel of a co-maker");
        _assertPoolNotShort();
    }

    function testFuzz_lentWall_makersJoinedAtThreeFactors_keepBothNormPoolsInLockstepThroughEverySliceAndExit(
        uint96[3] memory sizeSeeds,
        uint16[4] memory fillSeeds,
        uint256 sliceSeed,
        uint8 firstOut
    ) public {
        address[3] memory makers = [maker, joiner, third];
        uint256[3] memory ids;
        for (uint256 i; i < 3; ++i) {
            ids[i] = _place(makers[i], uint128(bound(sizeSeeds[i], 4e18, 50_000e18)));
            _assertLockstepAndFillableWhenSubstantial("a join at a depleted factor");
            _fill(uint16(bound(fillSeeds[i], 300, 6000)));
            vm.assume(_lentVersion() == 0);
            _assertLockstepAndFillableWhenSubstantial("a fill after a join");
        }
        for (uint256 i; i < 3; ++i) {
            uint256 amountOut = bound(uint256(keccak256(abi.encode(sliceSeed, i))), 1e15, _restingOf(ids[i]) / 2);
            _slice(makers[i], ids[i], amountOut);
            _assertLockstepAndFillableWhenSubstantial("a slice by a maker joined at a depleted factor");
        }
        uint256 out = firstOut % 3;
        _cancelWhole(makers[out], ids[out]);
        _assertLockstepAndFillableWhenSubstantial("the first whole exit");
        _fill(uint16(bound(fillSeeds[3], 300, 6000)));
        vm.assume(_lentVersion() == 0);
        _assertLockstepAndFillableWhenSubstantial("a fill after a whole exit");
        out = (out + 1) % 3;
        _cancelWhole(makers[out], ids[out]);
        _assertLockstepAndFillableWhenSubstantial("the second whole exit");
        out = (out + 1) % 3;
        _cancelWhole(makers[out], ids[out]);
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucket(handler.tick(), true);
        assertEq(bucket.orderNormShares, 0, "the emptied bucket keeps share norm");
        assertEq(bucket.orderYieldPrincipalNorm, 0, "the emptied bucket keeps principal norm");
        assertEq(bucket.restingShares, 0, "the emptied bucket keeps shares");
        _assertPoolNotShort();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lentWall_atAGrownIndexWithTheLoanRepaid_staysFillableThroughASliceAndAWholeExit(
        uint96 leaverSeed,
        uint96 stayerSeed,
        uint16 fillSeed,
        uint256 sliceSeed
    ) public {
        handler.borrowToken0(50_000e18, 10);
        handler.warpAccrue(30 days);
        handler.repay(0, 0);
        assertEq(handler.borrows(), 1, "the loan never opened");
        assertEq(handler.repays(), 1, "the loan was never repaid");
        assertGt(pair.ledger0().supplyIndex, RAY, "the token0 index never moved");
        assertEq(pair.ledger0().totalBorrowed, 0, "token0 debt is still outstanding");
        assertEq(pair.frontableCeilingOf(true), 0, "something is left to front against");

        uint256 id = _place(maker, uint128(bound(leaverSeed, 4e18, 50_000e18)));
        _fill(uint16(bound(fillSeed, 300, 6000)));
        vm.assume(_lentVersion() == 0);
        _place(joiner, uint128(bound(stayerSeed, 4e18, 50_000e18)));
        _fill(uint16(bound(fillSeed, 300, 6000)));
        vm.assume(_lentVersion() == 0);
        _assertFillableWhenSubstantial("two joins and two fills at a grown index");
        _slice(maker, id, bound(sliceSeed, 1e15, _restingOf(id) / 2));
        _assertFillableWhenSubstantial("a slice at a grown index");
        _cancelWhole(maker, id);
        _assertFillableWhenSubstantial("a whole exit at a grown index");
        _assertPoolNotShort();
    }

    function _place(address who, uint128 amount) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, handler.tick(), amount, true, address(0));
        vm.stopPrank();
    }

    /// fills `bps` of the whole wall's cost at the tick (token1 in, token0 out)
    function _fill(uint16 bps) internal {
        uint128 amountIn = uint128(handler.wallCost() * bps / BPS);
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: handler.tick(), amountIn: amountIn, amountOut: 0, to: filler })
        );
        vm.stopPrank();
    }

    function _slice(address who, uint256 id, uint256 amountOut) internal {
        vm.prank(who);
        pair.cancelOrder(id, amountOut, false, address(0));
    }

    function _cancelWhole(address who, uint256 id) internal {
        vm.prank(who);
        pair.cancelOrder(id, 0, false, address(0));
    }

    function _lentVersion() internal view returns (uint256 version_) {
        version_ = IUniPoolPair(address(pair)).getExecTickVersion(handler.tick(), true);
    }

    function _restingOf(uint256 id) internal view returns (uint256 resting_) {
        IUniPoolPair views = IUniPoolPair(address(pair));
        Order memory o = views.getOrder(id);
        ExecBucket memory bucket = views.getExecBucket(handler.tick(), true);
        resting_ =
            ExecMath._memberResting(o.inputShares, o.entryFactor, bucket.scale - o.entryScale, bucket.remainingFactor);
    }

    /// at an unmoved index every placement adds the same norm to both pools, so every exit must remove the same
    /// norm from both: the pools are equal in norm units, not only in their (floored) reconstructions
    function _assertLockstep(string memory when) internal view {
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucket(handler.tick(), true);
        assertEq(pair.ledger0().supplyIndex, RAY, string.concat(when, ": the token0 index never moved"));
        assertEq(pair.frontableCeilingOf(true), 0, string.concat(when, ": nothing to front against"));
        assertEq(
            bucket.orderNormShares,
            bucket.orderYieldPrincipalNorm,
            string.concat(when, ": the two lent norm pools drifted apart")
        );
    }

    /// the pools agree, and a tenth of the wall fills: nothing on this side can fund growth, so a wall that reads
    /// any is clamped to zero
    function _assertLockstepAndFillable(string memory when) internal {
        _assertLockstep(when);
        _assertFillable(when);
    }

    function _assertLockstepAndFillableWhenSubstantial(string memory when) internal {
        _assertLockstep(when);
        _assertFillableWhenSubstantial(when);
    }

    function _assertFillableWhenSubstantial(string memory when) internal {
        IUniPoolPair views = IUniPoolPair(address(pair));
        ExecBucket memory bucket = views.getExecBucket(handler.tick(), true);
        (uint128 minAmount,) = views.getMinTokenAmounts();
        uint256 resting = ExecMath._bucketResting(bucket.orderYieldPrincipalNorm, bucket.remainingFactor);
        if (bucket.count != 0 && resting >= uint256(minAmount) * 4) _assertFillable(when);
    }

    function _assertFillable(string memory when) internal {
        uint128 out;
        try IUniPoolPair(address(pair)).quoteFillTick(true, handler.tick(), uint128(handler.wallCost() / 10)) returns (
            uint128 quoted, uint128
        ) {
            out = quoted;
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                string.concat(when, ": unexpected quote revert")
            );
        }
        assertGt(out, 0, string.concat(when, ": the lent wall is unfillable"));
    }
}
