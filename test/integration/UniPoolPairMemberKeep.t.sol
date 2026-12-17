// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract MemberKeepFixture is BackingSurplusOracle {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal whale = address(0x1A4E);
    address internal minnow = address(0x1417);
    address internal taker = address(0xB0B);

    int16 internal constant TICK = -1;
    int16 internal constant TICK1 = 1;
    uint128 internal constant WALL = 1_000_000e6;
    uint128 internal constant OFF_LATTICE_WALL = WALL + 1;

    UniPoolFactory internal factory;
    UpgradeableBeacon internal beacon;

    UniPoolPairFillHarness internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public virtual {
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        _deployPair();
    }

    function _deployPair() internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(6);
        token1.setDecimals(18);

        token0.mint(owner, WALL);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, WALL, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));

        factory.setSwapPriceToleranceBps(type(uint16).max, _one());
        _zeroFees(_one());
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _one() internal view returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }

    function _place(address maker, uint128 amount) internal returns (uint256 orderId) {
        orderId = _placeAt(maker, true, TICK, amount, false);
    }

    function _placeAt(address maker, bool isToken0, int24 tick, uint128 amount, bool lent)
        internal
        returns (uint256 orderId)
    {
        DecimalMockERC20 token = isToken0 ? token0 : token1;
        token.mint(maker, amount);
        vm.startPrank(maker);
        token.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(isToken0, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fillOutAt(bool isToken0Out, int24 tick, uint256 out) internal returns (uint256 filled_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToIn(isToken0Out, out, b, 1e12, 1));
        DecimalMockERC20 tokenIn = isToken0Out ? token1 : token0;
        DecimalMockERC20 tokenOut = isToken0Out ? token0 : token1;
        tokenIn.mint(taker, amountIn);
        uint256 before = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        filled_ = tokenOut.balanceOf(taker) - before;
    }

    function _fillOut(uint256 out) internal returns (uint256 filled_) {
        filled_ = _fillOutAt(true, TICK, out);
    }

    function _fillAllButOneUnit(uint256 resting) internal {
        _fillOut(resting - 1);
    }

    function _bucketAt(bool isToken0, int24 tick, bool lent) internal view returns (ExecBucket memory bucket_) {
        bucket_ = lent ? _views().getExecBucket(tick, isToken0) : _views().getExecBucketDead(tick, isToken0);
    }

    function _bucketResting(bool isToken0, int24 tick, bool lent) internal view returns (uint256 resting_) {
        ExecBucket memory b = _bucketAt(isToken0, tick, lent);
        resting_ = lent
            ? ExecMath._bucketResting(b.orderNormShares, b.remainingFactor)
            : ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor);
    }

    function _restingOf(uint256 orderId) internal view returns (uint256 memberResting, uint256 bucketResting) {
        (memberResting,,) = pair.memberResting(orderId);
        bucketResting = _bucketResting(true, TICK, false);
    }

    function _cancelWhole(address maker, uint256 orderId) internal returns (uint256 paidIn_, uint256 paidOut_) {
        Order memory o = _views().getOrder(orderId);
        DecimalMockERC20 tokenIn = o.inputIsToken0 ? token0 : token1;
        DecimalMockERC20 tokenOut = o.inputIsToken0 ? token1 : token0;
        uint256 inBefore = tokenIn.balanceOf(maker);
        uint256 outBefore = tokenOut.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        paidIn_ = tokenIn.balanceOf(maker) - inBefore;
        paidOut_ = tokenOut.balanceOf(maker) - outBefore;
    }

    function _exactResting(uint256 orderId) internal view returns (uint256 floorExact_) {
        Order memory o = _views().getOrder(orderId);
        ExecBucket memory b = _bucketAt(o.inputIsToken0, o.tick, o.isLent);
        uint256 lag = b.scale - o.entryScale;
        floorExact_ = FixedPointMathLib.fullMulDiv(
            o.isLent ? o.inputShares : o.inputAmount, b.remainingFactor, o.entryFactor
        ) / (ExecMath.SCALE_STEP ** lag);
    }
}

contract UniPoolPairMemberKeepTest is MemberKeepFixture {
    function _stageMinimumJoinerBehindAWhale() internal returns (uint256 whaleOrder, uint256 minnowOrder) {
        (uint128 minTokenAmount0,) = _views().getMinTokenAmounts();
        assertEq(minTokenAmount0, 1e3, "six-decimal grid floor");
        whaleOrder = _place(whale, WALL - minTokenAmount0);
        minnowOrder = _place(minnow, minTokenAmount0);
        _fillAllButOneUnit(WALL);
    }

    function _stageOffLatticeMinimumJoinerBehindAWhale() internal returns (uint256 whaleOrder, uint256 minnowOrder) {
        (uint128 minTokenAmount0,) = _views().getMinTokenAmounts();
        whaleOrder = _place(whale, OFF_LATTICE_WALL - minTokenAmount0);
        minnowOrder = _place(minnow, minTokenAmount0);
        _fillAllButOneUnit(OFF_LATTICE_WALL);
    }

    function test_fillTick_aDeepFillRescalesAndLeavesTheMinimumJoinerReadingZero() public {
        (uint256 whaleOrder, uint256 minnowOrder) = _stageMinimumJoinerBehindAWhale();

        ExecBucket memory bucket = _bucketAt(true, TICK, false);
        assertEq(bucket.scale, 1, "the fill under the rescale floor rescaled the bucket");
        assertEq(bucket.remainingFactor, ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP, "the factor stepped up");
        (uint256 minnowResting, uint256 bucketResting) = _restingOf(minnowOrder);
        (uint256 whaleResting,) = _restingOf(whaleOrder);
        assertEq(bucketResting, 1e3, "the bucket keeps the placement minimum");
        assertEq(minnowResting, 0, "the minimum joiner's share of it is under one raw unit");
        assertLe(whaleResting, bucketResting, "the whale never reads above the bucket");
        assertLe(bucketResting - whaleResting, 1, "the whale reads the bucket but for its own floor");
        _check("aDeepFillRescalesAndLeavesTheMinimumJoinerReadingZero");
    }

    function test_cancelOrder_aMemberReadingZeroIsPaidItsOutputAndNoPrincipal() public {
        (, uint256 minnowOrder) = _stageMinimumJoinerBehindAWhale();

        uint256 owed = pair.memberOutput(minnowOrder);
        assertGt(owed, 0, "the minimum joiner was filled almost whole");
        (uint256 paidIn, uint256 paidOut) = _cancelWhole(minnow, minnowOrder);
        assertEq(paidIn, 0, "a member reading zero is paid no principal");
        assertEq(paidOut, owed, "its whole cancel pays its full output");
        assertEq(_views().getOrder(minnowOrder).owner, address(0), "the order is pruned");
        _check("aMemberReadingZeroIsPaidItsOutputAndNoPrincipal");
    }

    function test_cancelOrder_aMemberReadingZeroCannotSlice() public {
        (, uint256 minnowOrder) = _stageMinimumJoinerBehindAWhale();

        vm.prank(minnow);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.cancelOrder(minnowOrder, 1, false, address(0));
        _check("aMemberReadingZeroCannotSlice");
    }

    function test_fillTick_theFactorKeepAloneBoundsAnOffLatticeFill() public {
        (uint256 whaleOrder, uint256 minnowOrder) = _stageOffLatticeMinimumJoinerBehindAWhale();

        assertEq(
            ExecMath._residualKeep(ExecMath.MIN_ENTRY_FACTOR, RAY, OFF_LATTICE_WALL),
            1001,
            "the factor keep rounds up off the lattice"
        );
        (uint256 minnowResting, uint256 bucketResting) = _restingOf(minnowOrder);
        (uint256 whaleResting,) = _restingOf(whaleOrder);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the fill rescaled the bucket");
        assertGe(bucketResting + 1, 1001, "the rescale loses under one raw unit of the factor keep");
        assertLe(bucketResting, 1001, "the fill took everything above the factor keep");
        assertEq(minnowResting, 0, "the minimum joiner reads zero");
        assertLe(whaleResting + minnowResting, bucketResting, "the members never read above the bucket");
        _check("theFactorKeepAloneBoundsAnOffLatticeFill");
    }

    function test_cancelOrder_bothMembersLeaveNoPrincipalBehind() public {
        (uint256 whaleOrder, uint256 minnowOrder) = _stageOffLatticeMinimumJoinerBehindAWhale();

        (uint256 whaleResting,) = _restingOf(whaleOrder);
        (uint256 paidMinnow,) = _cancelWhole(minnow, minnowOrder);
        (uint256 paidWhale,) = _cancelWhole(whale, whaleOrder);
        assertEq(paidMinnow, 0, "the member reading zero is paid no principal");
        assertEq(paidWhale, whaleResting, "the whale is paid what it reads");
        assertEq(pair.ledger0().orderBalance, 0, "the last exit releases the bucket's custody residue");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last exit releases the reserved output residue");
        _check("bothMembersLeaveNoPrincipalBehind");
    }

    function test_floorRaise_onlyMovesTheAmountFloor() public {
        (uint128 minTokenAmount0,) = _views().getMinTokenAmounts();
        uint256 whaleOrder = _place(whale, WALL - minTokenAmount0);
        uint256 minnowOrder = _place(minnow, minTokenAmount0);

        factory.setMinTokenAmount(true, minTokenAmount0 + 1, _one());
        _fillAllButOneUnit(WALL);

        (uint256 memberResting, uint256 bucketResting) = _restingOf(minnowOrder);
        assertGe(bucketResting + 1, minTokenAmount0 + 1, "the residual sits at the raised amount floor");
        assertEq(memberResting, 0, "the pre-raise minimum joiner reads zero");
        assertLt(_exactResting(minnowOrder), 2, "and loses under two raw units");
        (uint256 whaleResting,) = _restingOf(whaleOrder);
        assertGt(whaleResting, 0, "the whale keeps the residual");
        _check("onlyMovesTheAmountFloor");
    }

    function test_floorRaise_aLargerRaiseLeavesALargerResidualAndNoRescale() public {
        (uint128 minTokenAmount0,) = _views().getMinTokenAmounts();
        _place(whale, WALL - minTokenAmount0);
        uint256 minnowOrder = _place(minnow, minTokenAmount0);

        factory.setMinTokenAmount(true, minTokenAmount0 * 1000, _one());
        _fillAllButOneUnit(WALL);

        ExecBucket memory bucket = _bucketAt(true, TICK, false);
        assertEq(bucket.scale, 0, "a residual of a millionth of the wall stays above the rescale floor");
        Order memory o = _views().getOrder(minnowOrder);
        assertLt(
            uint256(o.inputAmount) * bucket.remainingFactor,
            o.entryFactor,
            "the minimum joiner's share is strictly under one raw input unit"
        );
        _check("aLargerRaiseLeavesALargerResidualAndNoRescale");
    }

    function test_floorRaise_repeatedRaisesDoNotCompoundTheLoss() public {
        (uint128 minTokenAmount0,) = _views().getMinTokenAmounts();
        _place(whale, WALL - minTokenAmount0);
        uint256 minnowOrder = _place(minnow, minTokenAmount0);

        factory.setMinTokenAmount(true, minTokenAmount0 + 1, _one());
        _fillAllButOneUnit(WALL);
        (uint256 restingAfterFirst,) = _restingOf(minnowOrder);
        assertEq(restingAfterFirst, 0, "setup: the first deep fill already took the joiner under one unit");

        factory.setMinTokenAmount(true, minTokenAmount0 * 1000, _one());
        (uint256 restingAfterSecond,) = _restingOf(minnowOrder);
        assertEq(restingAfterSecond, restingAfterFirst, "a second raise erodes nothing further");
    }

    function testFuzz_shareKeep_belowTheGridMinimumTheAmountFloorAlreadyForcesAllOrNothing(
        uint128 minResidual,
        uint256 supplyIndex,
        uint256 normShares,
        uint128 remainingFactor
    ) public pure {
        uint256 minRes = _bound(minResidual, 1, type(uint128).max);
        uint256 l = _bound(supplyIndex, RAY, RAY * 1e12);
        uint256 minShares = FixedPointMathLib.max(1, SupplyIndex._toShares(minRes, l));
        vm.assume(minShares > 1);
        uint256 norm = _bound(normShares, 1, minShares - 1);
        uint256 rf = _bound(remainingFactor, ExecMath.RESCALE_FLOOR, RAY);

        uint256 combined = SupplyIndex._toUnderlying(ExecMath._bucketResting(norm, rf), l);
        uint256 minKeep = FixedPointMathLib.max(minRes, ExecMath._residualKeep(ExecMath.MIN_ENTRY_FACTOR, rf, combined));
        assertEq(FixedPointMathLib.max(combined, minRes), minRes, "a sub-minimum bucket rests at or under the floor");
        assertEq(combined > minKeep ? combined - minKeep : 0, 0, "the clamp fills nothing whatever the share arm says");
    }
}
