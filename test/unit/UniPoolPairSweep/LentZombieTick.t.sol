// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { ExecBucket } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "../../../src/libraries/UniPoolPairSweepInverse.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

struct ZombieSnapshot {
    uint256 count;
    uint256 factor;
    uint256 normShares;
    uint256 restingShares;
    uint256 orderBalance;
    uint256 lentOrderTotal;
    uint256 totalSupplyShares;
    uint232 version;
    bool bitmapSet;
}

contract LentZombieTickHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    int16 public constant TICK = -70;

    MockERC20 public token0;
    MockERC20 public token1;

    constructor() {
        token0 = new MockERC20("Mock A", "MCKA");
        token1 = new MockERC20("Mock B", "MCKB");
    }

    function seedSmallShareLentOrder() external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.precision0 = 1e18;
        s.tickGrid = OnePercentGrid.GRID;
        s.precision1 = 1e18;
        s.borrowLimitBps = 8500;
        s.lendBorrowBps = 9000;
        s.minTokenAmount0 = 1;
        s.token0.tokenAddress = token0;
        s.token1.tokenAddress = token1;
        s.token0.supplyIndex = 2 * RAY;
        s.token1.supplyIndex = RAY;
        s.token0.interestMultiplier = uint184(RAY);
        s.token1.interestMultiplier = uint184(RAY);
        s.token0.pricingReserve = 1000;
        s.token1.pricingReserve = 1000;
        s.token0.orderBalance = 2;
        s.token0.lentOrderTotal = 2;
        s.token0.totalSupplyShares = 1;
        ExecBucket storage b = _bucket();
        b.remainingFactor = uint128(RAY);
        b.count = 1;
        b.orderNormShares = 1;
        b.restingShares = 1;
        b.orderYieldPrincipalNorm = 2;
        ExecVersions._setTag(s.token0, TICK, true, ExecMath.SLOT_OPEN);
        s.token0.execBitmap.set(Utils._calcBitmapIndex(TICK));
        token0.mint(address(this), 1002);
        token1.mint(address(this), 1000);
    }

    function seedZombieState() external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.precision0 = 1e18;
        s.tickGrid = OnePercentGrid.GRID;
        s.precision1 = 1e18;
        s.borrowLimitBps = 8500;
        s.lendBorrowBps = 9000;
        s.minTokenAmount0 = 1;
        s.token0.tokenAddress = token0;
        s.token1.tokenAddress = token1;
        s.token0.supplyIndex = 2 * RAY;
        s.token1.supplyIndex = RAY;
        s.token0.interestMultiplier = uint184(RAY);
        s.token1.interestMultiplier = uint184(RAY);
        s.token0.pricingReserve = 1000;
        s.token1.pricingReserve = 1000;
        s.token0.orderBalance = 1;
        s.token0.lentOrderTotal = 1;
        s.token0.totalSupplyShares = 0;
        ExecBucket storage b = _bucket();
        b.remainingFactor = uint128(RAY / 2);
        b.count = 1;
        b.orderNormShares = 1;
        b.restingShares = 1;
        b.orderYieldPrincipalNorm = 2;
        ExecVersions._setTag(s.token0, TICK, true, ExecMath.SLOT_OPEN);
        s.token0.execBitmap.set(Utils._calcBitmapIndex(TICK));
        token0.mint(address(this), 1001);
        token1.mint(address(this), 1000);
    }

    function fill(uint256 netAmountIn) external returns (uint256 takerOut, uint256 netUsed, uint256 makerFee) {
        return Sweep.fillAtTick(Utils._getMainStorage(), true, TICK, netAmountIn, 0);
    }

    function quoteFill(uint256 netAmountIn)
        external
        view
        returns (uint256 takerOut, uint256 netUsed, uint256 makerFee)
    {
        return SweepInverse.quoteFillAtTick(Utils._getMainStorage(), true, TICK, netAmountIn, Utils._parked(true));
    }

    function snapshot() external view returns (ZombieSnapshot memory snap) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        ExecBucket storage b = _bucket();
        snap.count = b.count;
        snap.factor = b.remainingFactor;
        snap.normShares = b.orderNormShares;
        snap.restingShares = ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
        snap.orderBalance = s.token0.orderBalance;
        snap.lentOrderTotal = s.token0.lentOrderTotal;
        snap.totalSupplyShares = s.token0.totalSupplyShares;
        (snap.version,) = ExecVersions._read(s.token0, TICK, true);
        snap.bitmapSet = s.token0.execBitmap.get(Utils._calcBitmapIndex(TICK));
    }

    function _bucket() private view returns (ExecBucket storage bucket) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint232 version,) = ExecVersions._read(s.token0, TICK, true);
        bucket = s.token0.execTick[Ticks._calcTickId(TICK, version)];
    }
}

contract LentZombieTickTest is Test {
    LentZombieTickHarness harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new LentZombieTickHarness();
    }

    function test_fillAtTick_partialFillFlooringTheLastShareBurnsItAndLeavesAValuelessMember() public {
        harness.seedSmallShareLentOrder();

        (uint256 takerOut,,) = harness.fill(3);

        ZombieSnapshot memory snap = harness.snapshot();
        assertGt(takerOut, 0, "the partial fill landed");
        assertEq(snap.version, 0, "a partial fill, not a whole consume");
        assertEq(snap.count, 1, "the member still rests");
        assertGt(snap.factor, 0, "the slot stays open");
        assertEq(snap.restingShares, 0, "the residual floors under one supply share");
        assertEq(snap.totalSupplyShares, 0, "the floored share is burned with the fill, never left unowned");

        (uint256 nextOut, uint256 nextUsed,) = harness.fill(100);
        assertEq(nextOut, 0, "the valueless member fills nothing");
        assertEq(nextUsed, 0, "the valueless member takes no flow");
        assertFalse(harness.snapshot().bitmapSet, "the valueless bucket leaves the bitmap");
    }

    function test_fillAtTick_fullConsumeStillFillsAndClearsTick() public {
        harness.seedSmallShareLentOrder();

        (uint256 takerOut, uint256 netUsed,) = harness.fill(5);

        assertEq(takerOut, 2);
        assertEq(netUsed, 5);
        ZombieSnapshot memory snap = harness.snapshot();
        assertEq(snap.version, 1);
        assertEq(snap.restingShares, 0);
        assertEq(snap.totalSupplyShares, 0);
        assertEq(snap.orderBalance, 0);
        assertEq(snap.lentOrderTotal, 0);
        assertFalse(snap.bitmapSet);
    }

    function test_fillAtTick_valuelessPopulatedBucketClearsBitmap() public {
        harness.seedZombieState();

        (uint256 takerOut, uint256 netUsed,) = harness.fill(100);

        assertEq(takerOut, 0);
        assertEq(netUsed, 0);
        ZombieSnapshot memory snap = harness.snapshot();
        assertEq(snap.count, 1);
        assertEq(snap.orderBalance, 1);
        assertEq(snap.lentOrderTotal, 1);
        assertFalse(snap.bitmapSet, "valueless populated bucket kept its bitmap bit");
    }

    function test_quoteFillAtTick_matchesExecutionOnClampedPartialFill() public {
        harness.seedSmallShareLentOrder();

        (uint256 quotedOut, uint256 quotedUsed,) = harness.quoteFill(3);
        (uint256 takerOut, uint256 netUsed,) = harness.fill(3);

        assertEq(quotedOut, takerOut);
        assertEq(quotedUsed, netUsed);
    }
}
