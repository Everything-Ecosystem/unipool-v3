// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { ExecBucket, FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { OrderExitLedgerHarness, deployOrderExitLedgerHarness } from "../harness/OrderExitLedgerHarness.t.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { LentMirrorBase } from "./UniPoolPairLentMirrorFixture.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract OrderExitLedgerFixture is LentMirrorBase {
    uint128 internal constant ANY_INPUT = type(uint96).max;

    struct Snap {
        ExecBucket bucket;
        Ledger side;
        uint256 paid;
        uint256 filled;
    }

    function _installExitHarness() internal {
        address beacon = address(uint160(uint256(vm.load(address(pair), BEACON_SLOT))));
        vm.etch(UpgradeableBeacon(beacon).implementation(), address(deployOrderExitLedgerHarness()).code);
    }

    function _listed(bool isToken0, int24 tick) internal view returns (bool listed_) {
        listed_ = OrderExitLedgerHarness(address(pair)).execBitmapSet(isToken0, tick);
    }

    function _tokenOf(bool isToken0) internal view returns (DecimalMockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _sideOf(bool isToken0) internal view returns (Ledger memory side_) {
        side_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _bucketOf(bool isToken0, bool lent, int24 tick) internal view returns (ExecBucket memory bucket_) {
        bucket_ = lent ? _view().getExecBucket(tick, isToken0) : _view().getExecBucketDead(tick, isToken0);
    }

    function _versionOf(bool isToken0, bool lent, int24 tick) internal view returns (uint256 version_) {
        version_ = lent ? _view().getExecTickVersion(tick, isToken0) : _view().getExecTickVersionDead(tick, isToken0);
    }

    function _placeOn(bool isToken0, address who, uint128 amount, int24 tick, bool lent)
        internal
        returns (uint256 id_)
    {
        DecimalMockERC20 token = _tokenOf(isToken0);
        token.mint(who, amount);
        vm.startPrank(who);
        token.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(isToken0, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fillOn(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out_) {
        DecimalMockERC20 tokenIn = _tokenOf(!isToken0Out);
        tokenIn.mint(taker, amountIn);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        (out_,) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _wallCost(bool isToken0Out, int24 tick) internal view returns (uint128 cost_) {
        (, cost_) = _view().quoteFillTick(isToken0Out, tick, ANY_INPUT);
    }

    function _fillShare(bool isToken0Out, int24 tick, uint256 bps) internal {
        _fillOn(isToken0Out, tick, uint128(uint256(_wallCost(isToken0Out, tick)) * bps / 1e4));
    }

    function _swapOut(bool isToken0Out, uint128 amountIn) internal returns (uint256 out_) {
        DecimalMockERC20 tokenIn = _tokenOf(!isToken0Out);
        DecimalMockERC20 tokenOut = _tokenOf(isToken0Out);
        tokenIn.mint(taker, amountIn);
        uint256 before = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out_ = tokenOut.balanceOf(taker) - before;
    }

    function _exit(bool isToken0, address who, uint256 id, uint256 amountOut)
        internal
        returns (uint256 paid_, uint256 filled_)
    {
        DecimalMockERC20 tokenIn = _tokenOf(isToken0);
        DecimalMockERC20 tokenOut = _tokenOf(!isToken0);
        uint256 inBefore = tokenIn.balanceOf(who);
        uint256 outBefore = tokenOut.balanceOf(who);
        vm.prank(who);
        uint256 cancelled = pair.cancelOrder(id, amountOut, true, address(0));
        paid_ = tokenIn.balanceOf(who) - inBefore;
        filled_ = tokenOut.balanceOf(who) - outBefore;
        assertEq(cancelled, paid_, "the cancel reports other than it paid");
    }

    function _restingOf(uint256 id) internal view returns (uint256 value_) {
        (,, value_) = pair.memberResting(OrderBook.batchOf(address(pair), id), id);
    }

    function _snap(bool isToken0, bool lent, int24 tick, uint256 paid, uint256 filled)
        internal
        view
        returns (Snap memory snap_)
    {
        snap_.bucket = _bucketOf(isToken0, lent, tick);
        snap_.side = _sideOf(isToken0);
        snap_.paid = paid;
        snap_.filled = filled;
    }

    function _assertPaysItsAsk(bool lent, uint256 sharePrice, uint256 want, uint256 paid) internal pure {
        if (lent) {
            assertLe(paid, want + sharePrice, "a lent slice pays a share price or more above its ask");
        } else {
            assertLe(paid, want, "a non-lent slice pays above its ask");
            assertLe(want - paid, 2, "a non-lent slice pays more than two wei under its ask");
        }
    }

    function _sliceThenRest(bool isToken0, bool lent, address who, uint256 id, uint16[5] memory bps)
        internal
        returns (uint256 paid_, uint256 filled_)
    {
        uint256 sharePrice = _sideOf(isToken0).supplyIndex / RAY;
        for (uint256 i; i < bps.length; ++i) {
            uint256 want = _restingOf(id) * bps[i] / 1e4 + i;
            (uint256 paid, uint256 filled) = _exit(isToken0, who, id, want);
            assertGt(paid, 0, "a slice pays");
            _assertPaysItsAsk(lent, sharePrice, want, paid);
            assertEq(_order(id).owner, who, "a slice keeps the order");
            paid_ += paid;
            filled_ += filled;
        }
        (uint256 restPaid, uint256 restFilled) = _exit(isToken0, who, id, 0);
        assertEq(_order(id).owner, address(0), "the rest's cancel prunes the order");
        paid_ += restPaid;
        filled_ += restFilled;
    }

    function _assertSameNorms(ExecBucket memory sliced, ExecBucket memory whole) internal pure {
        assertEq(sliced.orderNormShares, whole.orderNormShares, "the share norm pool kept phantom norm");
        assertEq(
            sliced.orderYieldPrincipalNorm, whole.orderYieldPrincipalNorm, "the yield principal norm kept phantom norm"
        );
        assertEq(sliced.orderFixedNorm, whole.orderFixedNorm, "the fixed norm pool kept phantom norm");
        assertEq(sliced.potNorm, whole.potNorm, "the pot norm moved");
        assertEq(sliced.remainingFactor, whole.remainingFactor, "the factor moved");
        assertEq(sliced.scale, whole.scale, "the scale moved");
        assertEq(sliced.count, whole.count, "the membership differs");
        assertEq(sliced.outputOwed, whole.outputOwed, "the pot the members draw on differs");
        assertEq(sliced.yieldFillAcc, whole.yieldFillAcc, "the fill accumulator moved");
    }
}

contract UniPoolPairSliceTelescopeTest is OrderExitLedgerFixture {
    uint256 internal constant SEASONED = 3 * RAY + 7;
    uint256 internal constant SLICES = 5;

    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installExitHarness();
        pair.forceSupplyIndex(true, SEASONED);
    }

    function _scene(bool lent) internal returns (int24 tick_, uint256 idA_, uint256 idB_) {
        tick_ = _spotTick() - 2;
        idB_ = _placeOn(true, makerB, 3000e18 + 17, tick_, lent);
        _fillShare(true, tick_, 2700);
        idA_ = _placeOn(true, makerA, 5000e18 + 101, tick_, lent);
        _fillShare(true, tick_, 3100);
        assertEq(_versionOf(true, lent, tick_), 0, "the wall is only partly filled");
        assertLt(
            _bucketOf(true, lent, tick_).remainingFactor,
            _order(idA_).entryFactor,
            "the slicer rests on a filled factor"
        );
    }

    function _slicesOf() internal pure returns (uint16[5] memory bps_) {
        bps_ = [uint16(1429), 3333, 909, 4000, 2500];
    }

    function _assertSlicesThenRestAreOneWholeCancel(bool lent) internal {
        (int24 tick, uint256 idA, uint256 idB) = _scene(lent);
        uint256 snapshot = vm.snapshotState();

        (uint256 wholePaid, uint256 wholeFilled) = _exit(true, makerA, idA, 0);
        Snap memory whole = _snap(true, lent, tick, wholePaid, wholeFilled);
        (uint256 coPaidWhole,) = _exit(true, makerB, idB, 0);
        Ledger memory wholeEnd = pair.ledger0();

        vm.revertToState(snapshot);
        (uint256 slicedPaid, uint256 slicedFilled) = _sliceThenRest(true, lent, makerA, idA, _slicesOf());
        Snap memory sliced = _snap(true, lent, tick, slicedPaid, slicedFilled);

        _assertSameNorms(sliced.bucket, whole.bucket);
        assertGt(whole.filled, 0, "the slicer had filled output to settle");
        assertEq(sliced.filled, whole.filled, "the slices settle the filled output the whole cancel does");

        assertGe(sliced.bucket.filledYieldValue, whole.bucket.filledYieldValue, "the slices took more custody");
        uint256 residue = sliced.bucket.filledYieldValue - whole.bucket.filledYieldValue;
        assertLe(residue, SLICES, "each slice's floored custody debit leaves at most one wei behind");
        assertEq(
            sliced.side.orderBalance - whole.side.orderBalance, residue, "orderBalance holds other than the residue"
        );
        if (lent) {
            assertEq(
                sliced.side.lentOrderTotal - whole.side.lentOrderTotal,
                residue,
                "lentOrderTotal holds other than the residue"
            );
            uint256 shareResidue = sliced.bucket.restingShares - whole.bucket.restingShares;
            assertLe(shareResidue, SLICES, "each slice's floored share burn leaves at most one share behind");
            assertEq(
                sliced.side.totalSupplyShares - whole.side.totalSupplyShares,
                shareResidue,
                "the supply holds other than the unburned share residue"
            );
            assertLe(sliced.paid, whole.paid, "the slices paid above the whole cancel");
        } else {
            assertEq(sliced.side.lentOrderTotal, whole.side.lentOrderTotal, "a non-lent exit moved lentOrderTotal");
            assertEq(sliced.bucket.restingShares, whole.bucket.restingShares, "a non-lent exit moved restingShares");
            assertEq(whole.paid - sliced.paid, residue, "the slices are paid the whole cancel less the residue");
        }

        (uint256 coPaidSliced,) = _exit(true, makerB, idB, 0);
        assertEq(coPaidSliced, coPaidWhole, "the co-resident's cancel pays the same after the slices");
        Ledger memory slicedEnd = pair.ledger0();
        assertEq(slicedEnd.orderBalance, 0, "the last exit leaves custody behind");
        assertEq(wholeEnd.orderBalance, 0, "the last exit leaves custody behind");
        assertEq(slicedEnd.lentOrderTotal, wholeEnd.lentOrderTotal, "the lent occupancy differs after the last exit");
        assertEq(slicedEnd.totalSupplyShares, wholeEnd.totalSupplyShares, "the supply differs after the last exit");
        _assertPoolNotShort();
    }

    function test_cancelOrder_lentSlicesThenTheRest_leaveTheBucketAsOneWholeCancelBesideACoResident() public {
        _assertSlicesThenRestAreOneWholeCancel(true);
    }

    function test_cancelOrder_nonLentSlicesThenTheRest_leaveTheBucketAsOneWholeCancelBesideACoResident() public {
        _assertSlicesThenRestAreOneWholeCancel(false);
    }
}

contract UniPoolPairLentCustodyReleaseTest is OrderExitLedgerFixture {
    uint256 internal constant SEASONED = 3 * RAY + 7;
    uint256 internal constant MEMBERS = 5;

    struct Scene {
        int24 tick;
        int24 tickV;
        uint256 idV;
        uint256 placedV;
        uint256 mirrorV;
        uint256 sharesBefore;
        uint256[MEMBERS] ids;
        address[MEMBERS] who;
    }

    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installExitHarness();
        pair.forceSupplyIndex(true, SEASONED);
    }

    function _scene() internal returns (Scene memory s_) {
        s_.tickV = _spotTick() - 1;
        s_.tick = _spotTick() - 2;
        s_.idV = _placeOn(true, makerA, 1234e18 + 7, s_.tickV, true);
        s_.placedV = _order(s_.idV).inputAmount;
        s_.mirrorV = _harness().lentBucketAt(s_.tickV, 0).filledYieldValue;
        assertEq(s_.mirrorV, s_.placedV, "the neighbour's mirror holds its escrow");
        s_.sharesBefore = pair.ledger0().totalSupplyShares;

        uint128[MEMBERS] memory sizes = [uint128(2000e18 + 3), 777e18 + 11, 2500e18 + 29, 333e18 + 1, 1500e18 + 13];
        for (uint256 i; i < 3; ++i) {
            s_.who[i] = _slicer(i);
            s_.ids[i] = _placeOn(true, s_.who[i], sizes[i], s_.tick, true);
        }
        _fillShare(true, s_.tick, 3700);
        for (uint256 i = 3; i < MEMBERS; ++i) {
            s_.who[i] = _joiner(i);
            s_.ids[i] = _placeOn(true, s_.who[i], sizes[i], s_.tick, true);
        }
        _fillShare(true, s_.tick, 2300);
        _exit(true, s_.who[0], s_.ids[0], _restingOf(s_.ids[0]) / 3);
        _exit(true, s_.who[3], s_.ids[3], _restingOf(s_.ids[3]) / 4);
        _fillShare(true, s_.tick, 1100);
        assertEq(_versionOf(true, true, s_.tick), 0, "the bucket is only partly filled");
        assertGt(_harness().lentBucketAt(s_.tick, 0).filledYieldValue, 0, "the bucket holds custody");
    }

    function _assertNeighbourSpared(Scene memory s) internal {
        assertEq(_harness().lentBucketAt(s.tickV, 0).filledYieldValue, s.mirrorV, "the neighbour's mirror was released");
        assertEq(pair.ledger0().orderBalance, s.placedV, "orderBalance holds other than the neighbour's escrow");
        assertEq(pair.ledger0().lentOrderTotal, s.placedV, "lentOrderTotal holds other than the neighbour's escrow");
        (uint256 paidV,) = _exit(true, makerA, s.idV, 0);
        assertEq(paidV, s.placedV, "the neighbour's cancel pays other than it escrowed");
        assertEq(pair.ledger0().orderBalance, 0, "custody survives the last exit");
        assertEq(pair.ledger0().lentOrderTotal, 0, "lent occupancy survives the last exit");
        _assertPoolNotShort();
    }

    function test_cancelOrder_everyMemberOfAPartlyFilledLentBucketExitsByCash_leavesNoCustodyAndSparesTheNeighbour()
        public
    {
        Scene memory s = _scene();
        for (uint256 i; i < MEMBERS; ++i) {
            (uint256 paid,) = _exit(true, s.who[i], s.ids[i], 0);
            assertGt(paid, 0, "every member exits by cash");
        }
        ExecBucket memory emptied = _harness().lentBucketAt(s.tick, 0);
        assertEq(emptied.filledYieldValue, 0, "the emptied bucket kept its custody mirror");
        assertEq(emptied.restingShares, 0, "the emptied bucket kept shares");
        assertEq(emptied.count, 0, "a member survived");
        assertEq(pair.ledger0().totalSupplyShares, s.sharesBefore, "a share the bucket minted survives it");
        _assertNeighbourSpared(s);
    }

    function test_fillTick_aWholeConsumeOfAPartlyFilledLentBucket_leavesNoCustodyAndSparesTheNeighbour() public {
        Scene memory s = _scene();
        _fillOn(true, s.tick, _wallCost(true, s.tick));
        assertEq(_versionOf(true, true, s.tick), 1, "the fill consumed the bucket whole");
        assertEq(pair.ledger0().orderBalance, s.placedV, "the consume left custody beside the neighbour's escrow");
        assertEq(pair.ledger0().lentOrderTotal, s.placedV, "the consume left lent occupancy beside the neighbour's");
        assertEq(pair.ledger0().totalSupplyShares, s.sharesBefore, "a share the bucket minted survives the consume");
        for (uint256 i; i < MEMBERS; ++i) {
            (uint256 paid, uint256 filled) = _exit(true, s.who[i], s.ids[i], 0);
            assertEq(paid, 0, "a consumed member has no resting leg to pay");
            assertGt(filled, 0, "a consumed member settles its filled output");
        }
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the closed slot's output residue survives its last claimant");
        _assertNeighbourSpared(s);
    }
}

contract UniPoolPairSubBucketListingTest is OrderExitLedgerFixture {
    uint128 internal constant LENT = 4000e18 + 3;
    uint128 internal constant DEAD = 3000e18 + 5;
    uint128 internal constant SWEEP_IN = 200_000e18;

    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installExitHarness();
    }

    function _bothOnOneTick() internal returns (int24 tick_, uint256 lentId_, uint256 deadId_) {
        tick_ = _spotTick() - 2;
        lentId_ = _placeOn(true, makerA, LENT, tick_, true);
        deadId_ = _placeOn(true, makerB, DEAD, tick_, false);
        assertTrue(_listed(true, tick_), "the two sub-buckets list their tick");
    }

    function test_cancelOrder_theLastNonLentMemberBesideALentOne_keepsTheTickListedAndTheSwapFillsTheLentOrder()
        public
    {
        (int24 tick, uint256 lentId, uint256 deadId) = _bothOnOneTick();
        _exit(true, makerB, deadId, 0);
        assertEq(_bucketOf(true, false, tick).count, 0, "the non-lent sub-bucket emptied");
        assertTrue(_listed(true, tick), "the tick stays listed while its lent sub-bucket rests");

        _swapOut(true, SWEEP_IN);
        ExecBucket memory lent = _bucketOf(true, true, tick);
        assertTrue(
            _versionOf(true, true, tick) == 1 || lent.remainingFactor < RAY, "the swap filled the surviving lent order"
        );
        (, uint256 filled) = _exit(true, makerA, lentId, 0);
        assertGt(filled, 0, "the lent maker collects what the swap filled");
        _assertPoolNotShort();
    }

    function test_cancelOrder_theLastLentMemberBesideANonLentOne_keepsTheTickListedAndTheSwapFillsTheNonLentOrder()
        public
    {
        (int24 tick, uint256 lentId, uint256 deadId) = _bothOnOneTick();
        _exit(true, makerA, lentId, 0);
        assertEq(_bucketOf(true, true, tick).count, 0, "the lent sub-bucket emptied");
        assertTrue(_listed(true, tick), "the tick stays listed while its non-lent sub-bucket rests");

        _swapOut(true, SWEEP_IN);
        ExecBucket memory dead = _bucketOf(true, false, tick);
        assertTrue(
            _versionOf(true, false, tick) == 1 || dead.remainingFactor < RAY,
            "the swap filled the surviving non-lent order"
        );
        (, uint256 filled) = _exit(true, makerB, deadId, 0);
        assertGt(filled, 0, "the non-lent maker collects what the swap filled");
        _assertPoolNotShort();
    }

    function test_cancelOrder_theLastMemberOfBothSubBuckets_unlistsTheTick() public {
        (int24 tick, uint256 lentId, uint256 deadId) = _bothOnOneTick();
        _exit(true, makerB, deadId, 0);
        _exit(true, makerA, lentId, 0);
        assertFalse(_listed(true, tick), "an emptied tick stays listed");

        _swapOut(true, SWEEP_IN);
        assertEq(_versionOf(true, true, tick), 0, "the swap closed a lent slot at an empty tick");
        assertEq(_versionOf(true, false, tick), 0, "the swap closed a non-lent slot at an empty tick");
        assertFalse(_listed(true, tick), "the swap re-listed an empty tick");
        assertEq(pair.ledger0().orderBalance, 0, "custody survives both exits");
        _assertPoolNotShort();
    }
}
