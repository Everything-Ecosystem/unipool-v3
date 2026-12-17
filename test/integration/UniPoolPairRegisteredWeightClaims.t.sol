// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, FlipCell, Order, PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import {
    DefaultPairConfig,
    ceilingCurvePairCreationConfig,
    defaultPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract RegisteredWeightFixture is Test {
    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = 10_000;
    }

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);
    address internal makerA = address(0x1A);
    address internal makerB = address(0x1B);
    address internal makerC = address(0x1C);

    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function _deploy(uint8 dec0, uint8 dec1, uint128 genesis0, uint128 genesis1) internal {
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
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
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), _tier(), genesis0, genesis1, lp, _pairConfig()
        );
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory pairs = _pairs();
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);
        factory.setDynamicFee(0, 1e16, pairs);
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
    }

    function _place(address who, uint128 amount, int24 tick, bool lent) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _placeLiquidity(address who, uint128 amount0, uint128 amount1, int24 tick)
        internal
        returns (uint256 shares_)
    {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        (uint128 shares,,) = pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
        vm.stopPrank();
        shares_ = shares;
    }

    function _costOf(uint256 amount0, int24 tick) internal view returns (uint128 cost_) {
        uint256 value = amount0 * 10 ** (18 - token0.decimals());
        cost_ = uint128(
            FixedPointMathLib.fullMulDiv(
                value, WAD, TickMath._calcPriceAtTick(tick, gridOf(IUniPoolPair(address(pair))))
            ) / 10 ** (18 - token1.decimals())
        );
    }

    function _fill(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _fillDeadFraction(int24 tick, uint256 bps) internal {
        ExecBucket memory bucket = _view().getExecBucketDead(tick, true);
        _fill(tick, _costOf(ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor) * bps / 1e4, tick));
    }

    function _fillLentFraction(int24 tick, uint256 bps) internal {
        ExecBucket memory bucket = _view().getExecBucket(tick, true);
        uint256 resting = ExecMath._bucketResting(bucket.orderYieldPrincipalNorm, bucket.remainingFactor);
        _fill(tick, _costOf(resting * bps / 1e4, tick));
    }

    function _collect(address who, uint256 id) internal returns (uint256 got1_) {
        uint256 before = token1.balanceOf(who);
        vm.prank(who);
        pair.collectOrder(id, address(0));
        got1_ = token1.balanceOf(who) - before;
    }

    function _close(address who, int24 tick) internal returns (uint256 got0_, uint256 got1_) {
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.prank(who);
        pair.closeLiquidity(tick, WAD, address(0));
        got0_ = token0.balanceOf(who) - b0;
        got1_ = token1.balanceOf(who) - b1;
    }

    function _cell(int24 tick) internal view returns (FlipCell memory cell_) {
        cell_ = _view().getFlipCell(tick);
    }

    function _order(uint256 id) internal view returns (Order memory order_) {
        order_ = _view().getOrder(id);
    }

    function _assertOffLattice(uint256 id, uint256 qty) internal view {
        Order memory o = _order(id);
        assertLt(o.entryFactor, RAY, "the member joins a partially filled bucket");
        assertGt(mulmod(qty, RAY, o.entryFactor), 0, "the member's norm carries a nonzero fractional residue");
    }

    function _assertPoolNotShort() internal view {
        _assertSideNotShort(pair.ledger0(), token0.balanceOf(address(pair)), "token0");
        _assertSideNotShort(pair.ledger1(), token1.balanceOf(address(pair)), "token1");
    }

    function _assertSideNotShort(Ledger memory l, uint256 balance, string memory side) internal pure {
        uint256 owed = uint256(l.pricingReserve) + l.orderBalance + l.fillClaimsOwed + l.protocolFeesAccumulated;
        assertGe(balance, owed, string.concat(side, " is short of what it owes"));
    }
}

contract UniPoolPairRegisteredWeightClaimsTest is RegisteredWeightFixture {
    uint128 internal constant SIZE = 10_000e6;

    function setUp() public {
        _deploy(6, 18, 2_000_000e6, 1000e18);
    }

    function _deadWallWithOffLatticeJoiners() internal returns (int24 tick_, uint256 idA_, uint256 idB_, uint256 idC_) {
        tick_ = _spotTick() - 3;
        idA_ = _place(makerA, SIZE, tick_, false);
        _fillDeadFraction(tick_, 3000);
        idB_ = _place(makerB, SIZE + 7, tick_, false);
        idC_ = _place(makerC, SIZE + 13, tick_, false);
        _assertOffLattice(idB_, SIZE + 7);
        _assertOffLattice(idC_, SIZE + 13);
        _fillDeadFraction(tick_, 4000);
        ExecBucket memory bucket = _view().getExecBucketDead(tick_, true);
        assertGt(bucket.remainingFactor, 0, "the second fill stays partial");
        assertLt(bucket.remainingFactor, _order(idB_).entryFactor, "the joiners were filled too");
    }

    function test_collectOrder_offLatticeJoinersDoNotShortTheLastCollector() public {
        (, uint256 idA, uint256 idB, uint256 idC) = _deadWallWithOffLatticeJoiners();

        uint256 snapshot = vm.snapshotState();
        uint256 aFirst = _collect(makerA, idA);
        uint256 bSecond = _collect(makerB, idB);
        uint256 cLast = _collect(makerC, idC);
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        uint256 cFirst = _collect(makerC, idC);
        uint256 bMiddle = _collect(makerB, idB);
        uint256 aLast = _collect(makerA, idA);
        _assertPoolNotShort();

        assertGt(aFirst, 0, "the victim is paid");
        assertEq(aLast, aFirst, "the on-lattice maker is paid the same settling first or last");
        assertEq(bMiddle, bSecond, "a joiner's payout does not depend on the settle order");
        assertEq(cLast, cFirst, "the last joiner is paid the same settling first or last");
    }

    function test_collectOrder_membersNeverOutdrawTheAccruedPot() public {
        (int24 tick, uint256 idA, uint256 idB, uint256 idC) = _deadWallWithOffLatticeJoiners();
        uint256 pot = _view().getExecBucketDead(tick, true).outputOwed;

        uint256 snapshot = vm.snapshotState();
        uint256 soloA = _collect(makerA, idA);
        vm.revertToState(snapshot);
        uint256 soloB = _collect(makerB, idB);
        vm.revertToState(snapshot);
        uint256 soloC = _collect(makerC, idC);
        vm.revertToState(snapshot);

        assertLe(soloA + soloB + soloC, pot, "the members' unclamped claims fit in the pot the fills accrued");
        _collect(makerA, idA);
        _collect(makerB, idB);
        _collect(makerC, idC);
        assertEq(
            _view().getExecBucketDead(tick, true).outputOwed,
            pot - soloA - soloB - soloC,
            "settling everyone draws exactly the claims, the residue stays"
        );
        _assertPoolNotShort();
    }

    function test_collectOrder_closedSlotResidueGoesToTheSurplusNotTheLastClaimant() public {
        int24 tick = _spotTick() - 3;
        uint256 idA = _place(makerA, SIZE, tick, false);
        _fillDeadFraction(tick, 3000);
        uint256 idB = _place(makerB, SIZE + 7, tick, false);
        uint256 idC = _place(makerC, SIZE + 13, tick, false);
        _assertOffLattice(idB, SIZE + 7);
        _assertOffLattice(idC, SIZE + 13);
        ExecBucket memory bucket = _view().getExecBucketDead(tick, true);
        _fill(tick, _costOf(ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor), tick) * 2);
        assertEq(_view().getExecTickVersionDead(tick, true), 1, "the wall is consumed whole and its slot closed");
        uint256 reserved = pair.ledger1().fillClaimsOwed;

        uint256 snapshot = vm.snapshotState();
        uint256 aFirst = _collect(makerA, idA);
        uint256 bMiddle = _collect(makerB, idB);
        uint256 cLast = _collect(makerC, idC);
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last claimant's settle releases the closed slot's residue");
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        uint256 cFirst = _collect(makerC, idC);
        uint256 bSecond = _collect(makerB, idB);
        uint256 aLast = _collect(makerA, idA);
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the last claimant's settle releases the closed slot's residue");
        _assertPoolNotShort();

        assertGt(aFirst, 0, "the victim is paid");
        assertEq(bSecond, bMiddle, "a claimant is paid exactly its claim whatever the order");
        assertEq(aLast, aFirst, "the last claimant is paid exactly its claim, not the residue");
        assertEq(cLast, cFirst, "the last claimant is paid exactly its claim, not the residue");
        assertLe(
            reserved - (aFirst + bMiddle + cLast),
            5,
            "the residue released as surplus is at most one floor per member and per fill"
        );
    }

    function test_collectOrder_lentOffLatticeJoinersSettleWithinDustOfTheSettleOrder() public {
        int24 tick = _spotTick() - 3;
        (uint256 onTick,) = _view().getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 8);
        assertGt(size, 1000e6, "the tick admits lent orders");
        uint256 idA = _place(makerA, size, tick, true);
        _fillLentFraction(tick, 300);
        uint256 idB = _place(makerB, size + 613, tick, true);
        uint256 idC = _place(makerC, size + 235, tick, true);
        _assertOffLattice(idB, _order(idB).inputShares);
        _assertOffLattice(idC, _order(idC).inputShares);
        _fillLentFraction(tick, 9500);
        ExecBucket memory bucket = _view().getExecBucket(tick, true);
        assertGt(bucket.remainingFactor, 0, "the second fill stays partial");

        uint256 snapshot = vm.snapshotState();
        uint256 aFirst = _collect(makerA, idA);
        _collect(makerB, idB);
        uint256 cLast = _collect(makerC, idC);
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        uint256 cFirst = _collect(makerC, idC);
        _collect(makerB, idB);
        uint256 aLast = _collect(makerA, idA);
        _assertPoolNotShort();

        assertGt(aFirst, 0, "the victim is paid");
        assertApproxEqAbs(aLast, aFirst, 2, "the victim's pro-rata slice moves by floor dust only");
        assertApproxEqAbs(cLast, cFirst, 2, "the joiner's pro-rata slice moves by floor dust only");
    }

    function test_closeLiquidity_offLatticeJoinerDoesNotShortTheLastRedeemer() public {
        int24 tick = _spotTick();
        _placeLiquidity(makerA, SIZE, 0, tick);
        _fillDeadFraction(tick, 3000);
        _placeLiquidity(makerB, SIZE + 7, type(uint96).max, tick);
        _fillDeadFraction(tick, 4000);
        assertGt(_view().getExecBucketDead(tick, true).remainingFactor, 0, "the second fill stays partial");

        uint256 snapshot = vm.snapshotState();
        (uint256 aFirst0, uint256 aFirst1) = _close(makerA, tick);
        (uint256 bLast0, uint256 bLast1) = _close(makerB, tick);
        assertEq(_cell(tick).totalShares, 0, "no share stays unowned");
        assertEq(_cell(tick).idle0 + _cell(tick).idle1, 0, "the last redeemer takes the idle legs");
        assertEq(_view().getExecBucketDead(tick, true).potNorm, 0, "the last redeemer takes the token0 pot");
        assertEq(_view().getExecBucketDead(tick, false).potNorm, 0, "the last redeemer takes the token1 pot");
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        (uint256 bFirst0, uint256 bFirst1) = _close(makerB, tick);
        (uint256 aLast0, uint256 aLast1) = _close(makerA, tick);
        assertEq(_cell(tick).totalShares, 0, "no share stays unowned");
        _assertPoolNotShort();

        assertGt(aFirst1, 0, "the victim redeems a token1 leg");
        assertApproxEqAbs(aLast0, aFirst0, 2, "the victim's token0 leg moves by per-leg floor dust only");
        assertApproxEqAbs(aLast1, aFirst1, 2, "the victim's token1 leg moves by per-leg floor dust only");
        assertApproxEqAbs(bLast0, bFirst0, 2, "the joiner's token0 leg moves by per-leg floor dust only");
        assertApproxEqAbs(bLast1, bFirst1, 2, "the joiner's token1 leg moves by per-leg floor dust only");
    }

    function testFuzz_collectOrder_payoutIsPermutationIndependent(
        uint64 qa,
        uint64 qb,
        uint64 qc,
        uint16 firstBps,
        uint16 secondBps
    ) public {
        (uint128 minAmount,) = _view().getMinTokenAmounts();
        qa = uint64(bound(qa, uint256(minAmount) * 4, 50_000e6));
        qb = uint64(bound(qb, uint256(minAmount) * 4, 50_000e6));
        qc = uint64(bound(qc, uint256(minAmount) * 4, 50_000e6));
        firstBps = uint16(bound(firstBps, 500, 8000));
        secondBps = uint16(bound(secondBps, 500, 8000));

        int24 tick = _spotTick() - 3;
        uint256 idA = _place(makerA, qa, tick, false);
        _fillDeadFraction(tick, firstBps);
        vm.assume(_view().getExecTickVersionDead(tick, true) == 0);
        uint256 idB = _place(makerB, qb, tick, false);
        uint256 idC = _place(makerC, qc, tick, false);
        vm.assume(mulmod(qb, RAY, _order(idB).entryFactor) != 0);
        _fillDeadFraction(tick, secondBps);
        vm.assume(_view().getExecTickVersionDead(tick, true) == 0);
        uint256 pot = _view().getExecBucketDead(tick, true).outputOwed;

        uint256 snapshot = vm.snapshotState();
        uint256 a1 = _collect(makerA, idA);
        uint256 b1 = _collect(makerB, idB);
        uint256 c1 = _collect(makerC, idC);
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        uint256 c2 = _collect(makerC, idC);
        uint256 b2 = _collect(makerB, idB);
        uint256 a2 = _collect(makerA, idA);
        _assertPoolNotShort();

        assertEq(a2, a1, "the first maker's payout is order-independent");
        assertEq(b2, b1, "the middle maker's payout is order-independent");
        assertEq(c2, c1, "the last maker's payout is order-independent");
        assertLe(a1 + b1 + c1, pot, "the members never outdraw the accrued pot");
    }

    function testFuzz_collectOrder_lentPayoutMovesByFloorDustOnly(
        uint16 firstBps,
        uint16 secondBps,
        uint32 offsetB,
        uint32 offsetC
    ) public {
        firstBps = uint16(bound(firstBps, 100, 1000));
        secondBps = uint16(bound(secondBps, 8500, 9500));
        int24 tick = _spotTick() - 3;
        (uint256 onTick,) = _view().getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 8);

        uint256 idA = _place(makerA, size, tick, true);
        _fillLentFraction(tick, firstBps);
        vm.assume(_view().getExecTickVersion(tick, true) == 0);
        uint256 idB = _place(makerB, size + uint128(bound(offsetB, 1, 1e6)), tick, true);
        uint256 idC = _place(makerC, size + uint128(bound(offsetC, 1, 1e6)), tick, true);
        vm.assume(mulmod(_order(idB).inputShares, RAY, _order(idB).entryFactor) != 0);
        _fillLentFraction(tick, secondBps);
        vm.assume(_view().getExecTickVersion(tick, true) == 0);
        ExecBucket memory bucket = _view().getExecBucket(tick, true);
        uint256 yieldPot = bucket.outputOwed;

        uint256 snapshot = vm.snapshotState();
        uint256 a1 = _collect(makerA, idA);
        uint256 b1 = _collect(makerB, idB);
        uint256 c1 = _collect(makerC, idC);
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        uint256 c2 = _collect(makerC, idC);
        uint256 b2 = _collect(makerB, idB);
        uint256 a2 = _collect(makerA, idA);
        _assertPoolNotShort();

        assertApproxEqAbs(a2, a1, 2, "settling after two others moves a slice by at most their two floors");
        assertApproxEqAbs(b2, b1, 1, "settling after one other moves a slice by at most its floor");
        assertApproxEqAbs(c2, c1, 2, "settling after two others moves a slice by at most their two floors");
        assertLe(a1 + b1 + c1, yieldPot, "the members never outdraw the yield pot");
    }

    function testFuzz_collectOrder_lentDrawsStayWithinFloorDustAcrossTheFillRange(
        uint64 qa,
        uint64 qb,
        uint64 qc,
        uint16 firstBps,
        uint16 secondBps
    ) public {
        int24 tick = _spotTick() - 3;
        (uint256 onTick,) = _view().getAvailableLentOrder(tick, true);
        (uint128 minAmount,) = _view().getMinTokenAmounts();
        qa = uint64(bound(qa, uint256(minAmount) * 4, onTick / 8));
        qb = uint64(bound(qb, uint256(minAmount) * 4, onTick / 8));
        qc = uint64(bound(qc, uint256(minAmount) * 4, onTick / 8));
        firstBps = uint16(bound(firstBps, 100, 9000));
        secondBps = uint16(bound(secondBps, 100, 9500));

        uint256 idA = _place(makerA, qa, tick, true);
        _fillLentFraction(tick, firstBps);
        vm.assume(_view().getExecTickVersion(tick, true) == 0);
        uint256 idB = _place(makerB, qb, tick, true);
        uint256 idC = _place(makerC, qc, tick, true);
        vm.assume(mulmod(_order(idB).inputShares, RAY, _order(idB).entryFactor) != 0);
        _fillLentFraction(tick, secondBps);
        vm.assume(_view().getExecTickVersion(tick, true) == 0);
        ExecBucket memory bucket = _view().getExecBucket(tick, true);
        uint256 yieldPot = bucket.outputOwed;

        uint256 snapshot = vm.snapshotState();
        uint256 a1 = _collect(makerA, idA);
        uint256 b1 = _collect(makerB, idB);
        uint256 c1 = _collect(makerC, idC);
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        uint256 c2 = _collect(makerC, idC);
        uint256 b2 = _collect(makerB, idB);
        uint256 a2 = _collect(makerA, idA);
        _assertPoolNotShort();

        assertApproxEqAbs(a2, a1, 2, "settling after two others moves a slice by at most their two floors");
        assertApproxEqAbs(b2, b1, 1, "settling after one other moves a slice by at most its floor");
        assertApproxEqAbs(c2, c1, 2, "settling after two others moves a slice by at most their two floors");
        assertLe(a1 + b1 + c1, yieldPot, "the members never outdraw the yield pot");
        assertLe(a2 + b2 + c2, yieldPot, "the members never outdraw the yield pot");
    }

    function testFuzz_closeLiquidity_redemptionIsPermutationIndependent(
        uint64 qa,
        uint64 qb,
        uint16 firstBps,
        uint16 secondBps
    ) public {
        (uint128 minAmount,) = _view().getMinTokenAmounts();
        qa = uint64(bound(qa, uint256(minAmount) * 4, 50_000e6));
        qb = uint64(bound(qb, uint256(minAmount) * 4, 50_000e6));
        firstBps = uint16(bound(firstBps, 500, 8000));
        secondBps = uint16(bound(secondBps, 500, 8000));

        int24 tick = _spotTick();
        _placeLiquidity(makerA, qa, 0, tick);
        _fillDeadFraction(tick, firstBps);
        vm.assume(_view().getExecTickVersionDead(tick, true) == 0);
        _placeLiquidity(makerB, qb, type(uint96).max, tick);
        _fillDeadFraction(tick, secondBps);
        vm.assume(_view().getExecTickVersionDead(tick, true) == 0);

        uint256 snapshot = vm.snapshotState();
        (uint256 a10, uint256 a11) = _close(makerA, tick);
        (uint256 b10, uint256 b11) = _close(makerB, tick);
        assertEq(_cell(tick).totalShares, 0, "no share stays unowned");
        _assertPoolNotShort();
        vm.revertToState(snapshot);
        (uint256 b20, uint256 b21) = _close(makerB, tick);
        (uint256 a20, uint256 a21) = _close(makerA, tick);
        assertEq(_cell(tick).totalShares, 0, "no share stays unowned");
        _assertPoolNotShort();

        assertApproxEqAbs(a20, a10, 2, "the first owner's token0 leg moves by per-leg floor dust only");
        assertApproxEqAbs(b20, b10, 2, "the joiner's token0 leg moves by per-leg floor dust only");
        assertApproxEqAbs(a21, a11, 2, "the first owner's token1 leg moves by per-leg floor dust only");
        assertApproxEqAbs(b21, b11, 2, "the joiner's token1 leg moves by per-leg floor dust only");
    }
}

contract RegisteredWeightHandler is CommonBase, StdUtils {
    using OrderListsLib for OrderLists;

    UniPoolPairFillHarness internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    int24 public tick;
    address internal taker = address(0xB0B);
    address[3] public makers = [address(0x1A), address(0x1B), address(0x1C)];
    OrderLists internal orderLists;

    constructor(UniPoolPairFillHarness pair_, DecimalMockERC20 token0_, DecimalMockERC20 token1_, int24 tick_) {
        pair = pair_;
        token0 = token0_;
        token1 = token1_;
        tick = tick_;
    }

    function place(uint8 who, uint64 amount, bool liquidity) external {
        address maker = makers[who % 3];
        (uint128 minAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 size = uint128(bound(amount, uint256(minAmount) * 4, 50_000e6));
        token0.mint(maker, size);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        if (liquidity) {
            token1.mint(maker, size);
            token1.approve(address(pair), type(uint256).max);
            try pair.placeLiquidity(
                tick, size, IUniPoolPair(address(pair)).getFlipCell(tick).totalShares == 0 ? 0 : size, 0, address(0)
            ) { }
            catch (bytes memory reason) {
                _requirePlacementRevert(reason);
            }
        } else {
            try pair.placeOrder(true, tick, size, false, address(0)) returns (
                uint256 id, uint128, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                orderLists.add(maker, id);
            } catch (bytes memory reason) {
                _requirePlacementRevert(reason);
            }
        }
        vm.stopPrank();
    }

    function fill(uint16 bps) external {
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(tick, true);
        uint256 amount0 =
            ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor) * bound(bps, 100, 9000) / 1e4;
        uint256 value = amount0 * 10 ** (18 - token0.decimals());
        uint128 amountIn = uint128(
            FixedPointMathLib.fullMulDiv(
                value, WAD, TickMath._calcPriceAtTick(tick, gridOf(IUniPoolPair(address(pair))))
            ) / 10 ** (18 - token1.decimals())
        );
        if (amountIn == 0) return;
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) { }
        catch (bytes memory reason) {
            require(bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "unexpected fill revert");
        }
        vm.stopPrank();
    }

    function collect(uint8 who, uint256 idx) external {
        address maker = makers[who % 3];
        uint256 count = orderLists.count(maker);
        if (count == 0) return;
        uint256 id = orderLists.at(maker, idx % count);
        vm.prank(maker);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(IUniPoolPair(address(pair)), maker, id);
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(sel == IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "unexpected collect revert");
        }
    }

    function cancel(uint8 who, uint256 idx, uint256 seed) external {
        address maker = makers[who % 3];
        uint256 count = orderLists.count(maker);
        if (count == 0) return;
        uint256 id = orderLists.at(maker, idx % count);
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        vm.prank(maker);
        uint256 amountOut = seed % 3 == 0 ? 0 : 1 + seed % (uint256(o.inputAmount) + 1);
        try pair.cancelOrder(id, amountOut, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(IUniPoolPair(address(pair)), maker, id);
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderFilled.selector,
                "unexpected cancel revert"
            );
        }
    }

    function close(uint8 who, uint256 seed) external {
        vm.prank(makers[who % 3]);
        try pair.closeLiquidity(tick, bound(seed, 1, WAD), address(0)) { }
        catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "unexpected liquidity close revert"
            );
        }
    }

    function ordersOf(address maker) external view returns (uint256[] memory ids_) {
        ids_ = orderLists.ids[maker];
    }

    function _requirePlacementRevert(bytes memory reason) internal pure {
        bytes4 sel = bytes4(reason);
        require(
            sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
            "unexpected placement revert"
        );
    }
}

contract UniPoolPairRegisteredWeightInvariantsTest is RegisteredWeightFixture {
    RegisteredWeightHandler internal handler;

    function setUp() public virtual {
        _deploy(6, 18, 2_000_000e6, 1000e18);
        handler = new RegisteredWeightHandler(pair, token0, token1, _spotTick() - 3);
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 32
    function invariant_membersNeverOutdrawTheirAccumulators() public {
        int24 tick = handler.tick();
        uint256 pot = _view().getExecBucketDead(tick, true).outputOwed;
        uint256 supply = _cell(tick).totalShares;
        uint256 drawn;
        uint256 held;
        for (uint256 m = 0; m < 3; m++) {
            (uint256 memberDrawn, uint256 memberHeld) = _memberTotals(handler.makers(m), tick);
            drawn += memberDrawn;
            held += memberHeld;
        }
        assertLe(drawn, pot, "the live members' claims outdraw the fixed pot their fills accrued");
        assertEq(held, supply, "the positions hold exactly the cell's supply");
        _assertPoolNotShort();
    }

    function _memberTotals(address maker, int24 tick) internal returns (uint256 drawn_, uint256 held_) {
        uint256[] memory ids = handler.ordersOf(maker);
        for (uint256 i; i < ids.length; i++) {
            drawn_ += _soloCollect(maker, ids[i], tick);
        }
        if (_view().getLiquidityPosition(maker, tick).generation == _cell(tick).generation) {
            held_ = _view().getLiquidityPosition(maker, tick).shares;
        }
    }

    function _soloCollect(address maker, uint256 id, int24 tick) internal returns (uint256 draw_) {
        Order memory o = _order(id);
        bool live = o.bucketVersion == _view().getExecTickVersionDead(tick, true);
        uint256 pot = _view().getExecBucketDead(tick, true).outputOwed;
        uint256 snapshot = vm.snapshotState();
        vm.prank(maker);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch (bytes memory reason) {
            require(
                bytes4(reason) == IUniPoolPairCore.UniPoolPairNothingToCollect.selector,
                "unexpected solo collect revert"
            );
        }
        if (live) draw_ = pot - _view().getExecBucketDead(tick, true).outputOwed;
        vm.revertToState(snapshot);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 32
contract UniPoolPairRegisteredWeightInvariantsCeilingCurveTest is UniPoolPairRegisteredWeightInvariantsTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}
