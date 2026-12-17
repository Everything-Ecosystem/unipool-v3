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

contract SubQuantumFillHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    int16 public constant TICK = -70;

    MockERC20 public token0;
    MockERC20 public token1;

    constructor() {
        token0 = new MockERC20("Mock A", "MCKA");
        token1 = new MockERC20("Mock B", "MCKB");
    }

    function seed(uint256 normShares, uint128 factor, uint256 indexMul) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 resting = ExecMath._bucketResting(normShares, factor);
        uint256 value = resting * indexMul;

        s.precision0 = 1e18;
        s.tickGrid = OnePercentGrid.GRID;
        s.precision1 = 1e18;
        s.borrowLimitBps = 8500;
        s.lendBorrowBps = 9000;
        s.lpSwapFeePips = 3000;
        s.makerFeeLentPips = 100_000;
        s.makerFeeNonLentPips = 900_000;
        s.minTokenAmount0 = uint128(indexMul * ExecMath.MIN_ENTRY_FACTOR);
        s.token0.tokenAddress = token0;
        s.token1.tokenAddress = token1;
        s.token0.supplyIndex = indexMul * RAY;
        s.token1.supplyIndex = RAY;
        s.token0.interestMultiplier = uint184(RAY);
        s.token1.interestMultiplier = uint184(RAY);
        s.token0.pricingReserve = uint128(value);
        s.token1.pricingReserve = uint128(value);
        s.token0.orderBalance = uint128(value);
        s.token0.lentOrderTotal = uint128(value);
        s.token0.totalSupplyShares = uint160(resting);

        ExecBucket storage b = _bucket();
        b.remainingFactor = factor;
        b.count = 1;
        b.orderNormShares = normShares;
        b.restingShares = resting;
        b.orderYieldPrincipalNorm = ExecMath._normalize(value, factor);
        ExecVersions._setTag(s.token0, TICK, true, ExecMath.SLOT_OPEN);

        s.token0.execBitmap.set(Utils._calcBitmapIndex(TICK));
        token0.mint(address(this), value * 6);
        token1.mint(address(this), value);
    }

    function fill(uint256 netAmountIn) external returns (uint256 takerOut, uint256 netUsed, uint256 makerFee) {
        return Sweep.fillAtTick(Utils._getMainStorage(), true, TICK, netAmountIn, Utils._getMainStorage().lpSwapFeePips);
    }

    function quoteFill(uint256 netAmountIn)
        external
        view
        returns (uint256 takerOut, uint256 netUsed, uint256 makerFee)
    {
        return SweepInverse.quoteFillAtTick(Utils._getMainStorage(), true, TICK, netAmountIn, Utils._parked(true));
    }

    function bucketState() external view returns (uint256 factor_, uint256 restingShares_, uint232 version_) {
        ExecBucket storage b = _bucket();
        (uint232 version,) = ExecVersions._read(Utils._getMainStorage().token0, TICK, true);
        return (b.remainingFactor, b.restingShares, version);
    }

    function _bucket() private view returns (ExecBucket storage bucket) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint232 version,) = ExecVersions._read(s.token0, TICK, true);
        bucket = s.token0.execTick[Ticks._calcTickId(TICK, version)];
    }
}

contract SubQuantumFillParityTest is Test {
    SubQuantumFillHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new SubQuantumFillHarness();
    }

    function _assertTwinsAgree(uint256 netAmountIn, string memory tag) internal {
        (uint256 qOut, uint256 qUsed, uint256 qFee) = harness.quoteFill(netAmountIn);
        (uint256 rOut, uint256 rUsed, uint256 rFee) = harness.fill(netAmountIn);
        assertEq(qOut, rOut, string.concat(tag, ": takerOut"));
        assertEq(qUsed, rUsed, string.concat(tag, ": netUsed"));
        assertEq(qFee, rFee, string.concat(tag, ": makerFeeReserved"));
    }

    function test_quoteFillAtTick_matchesExecutionAcrossTheSubQuantumGuard() public {
        harness.seed(5e26, uint128(RAY), 4);
        for (uint256 i = 1; i <= 24; ++i) {
            _assertTwinsAgree(i, "sub-quantum walk");
        }
    }

    function test_quoteFillAtTick_matchesExecutionBelowFullFactor() public {
        harness.seed(5e26, uint128(RAY - 1), 4);
        for (uint256 i = 1; i <= 24; ++i) {
            _assertTwinsAgree(i, "sub-quantum below-RAY walk");
        }
    }

    function test_fillAtTick_subQuantumFillIsDeclinedAndLeavesTheWallResting() public {
        harness.seed(5e26, uint128(RAY - 1), 4);
        (uint256 factorBefore, uint256 restingBefore, uint232 versionBefore) = harness.bucketState();

        (uint256 outDust, uint256 usedDust,) = harness.fill(4);
        assertEq(outDust, 0, "sub-quantum fill declined");
        assertEq(usedDust, 0, "sub-quantum fill consumed no budget");
        (uint256 factorAfter, uint256 restingAfter, uint232 versionAfter) = harness.bucketState();
        assertEq(factorAfter, factorBefore, "declined fill left the factor untouched");
        assertEq(restingAfter, restingBefore, "declined fill left the share ledger untouched");
        assertEq(versionAfter, versionBefore, "declined fill left the version untouched");

        (uint256 outLive,,) = harness.fill(5);
        assertGt(outLive, 0, "the harness is in the live fill regime one wei above the guard");
    }

    function testFuzz_quoteFillAtTick_matchesExecutionAcrossTheSubQuantumBoundary(
        uint256 rawShares,
        uint128 rawFactor,
        uint256 rawIndex,
        uint256 rawIn
    ) public {
        uint256 normShares = bound(rawShares, 1e24, 9e26);
        uint128 factor = uint128(bound(rawFactor, RAY / 2, RAY));
        uint256 indexMul = bound(rawIndex, 1, 4000);
        harness.seed(normShares, factor, indexMul);
        _assertTwinsAgree(bound(rawIn, 1, 1e6), "sub-quantum fuzz");
    }

    function testFuzz_quoteFillAtTick_matchesExecutionOnLandedFills(uint256 rawShares, uint128 rawFactor, uint256 rawIn)
        public
    {
        uint256 normShares = bound(rawShares, 1e18, 1e24);
        uint128 factor = uint128(bound(rawFactor, RAY / 2, RAY));
        harness.seed(normShares, factor, 2);
        _assertTwinsAgree(bound(rawIn, 1, 1e24), "landed fill fuzz");
    }
}
