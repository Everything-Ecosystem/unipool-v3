// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MAX_RAMP_TIME,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    MIN_RAMP_TIME
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "../../../src/libraries/UniPoolPairRamp.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SolvedCheckpointRampHarness {
    IUniPoolPairCore.Storage internal s;

    function setRamp(
        uint256 initialAnn,
        uint256 initialGamma,
        uint256 initialTime,
        uint256 futureAnn,
        uint256 futureGamma,
        uint256 futureTime
    ) external {
        s.initialAnn = uint64(initialAnn);
        s.initialGamma = uint64(initialGamma);
        s.initialAGammaTime = uint64(initialTime);
        s.futureAnn = uint64(futureAnn);
        s.futureGamma = uint64(futureGamma);
        s.futureAGammaTime = uint64(futureTime);
    }

    function setCurve(uint128 reserve0, uint128 reserve1, uint256 priceScale) external {
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = priceScale;
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
    }

    function checkpointCold() external returns (uint256 d_, bool ok_) {
        (d_, ok_) = coldD();
        if (ok_) Ramp._checkpointD(s, d_);
    }

    function checkpointScaled(uint256 d) external {
        Ramp._checkpointScaledD(s, d);
    }

    function currentAGamma() public view returns (uint256 ann_, uint256 gamma_) {
        (ann_, gamma_) = Ramp._currentAGamma(s);
    }

    function stamps() external view returns (uint64 ann_, uint64 gamma_) {
        (ann_, gamma_) = (s.invariantDAnn, s.invariantDGamma);
    }

    function solvedCheckpoint() external view returns (uint256 d_) {
        (uint256 ann, uint256 gamma) = currentAGamma();
        d_ = Ramp._solvedCheckpoint(s, ann, gamma);
    }

    function servedD() external view returns (uint256 d_) {
        (, d_) = PriceEma.spotWadAndD(s, false);
    }

    function coldD() public view returns (uint256 d_, bool ok_) {
        (uint256 ann, uint256 gamma) = currentAGamma();
        uint256 value0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 value1 = (uint256(s.token1.pricingReserve) * s.precision1) * s.priceScale / WAD;
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }
}

contract SolvedCheckpointRampTest is Test {
    SolvedCheckpointRampHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new SolvedCheckpointRampHarness();
        vm.warp(1_700_000_000);
    }

    function testFuzz_servedD_equalsTheColdSolveAtTheRampedParameters(
        uint256 sA,
        uint256 sG,
        uint256 sTargetA,
        uint256 sTargetG,
        uint256 sDur,
        uint256 sElapsed,
        uint256 sR,
        uint256 sScale
    ) public {
        (uint256 ann0, uint256 gamma0) = _ramp(sA, sG, sTargetA, sTargetG, sDur);
        _curve(sR, sScale);
        (uint256 checkpoint, bool solved) = h.checkpointCold();
        vm.assume(solved);
        vm.warp(vm.getBlockTimestamp() + _elapsed(sElapsed, sDur));
        (uint256 cold, bool ok) = h.coldD();
        vm.assume(ok);
        assertEq(h.servedD(), cold, "the committed-reserve read serves the cold solve at the current parameters");
        (uint256 ann, uint256 gamma) = h.currentAGamma();
        if (ann != ann0 || gamma != gamma0) {
            assertEq(h.solvedCheckpoint(), 0, "a checkpoint solved under other parameters is never a candidate");
        } else {
            assertEq(h.solvedCheckpoint(), checkpoint, "unchanged parameters keep the checkpoint a candidate");
            assertEq(cold, checkpoint, "and it is the cold solve at them");
        }
    }

    function testFuzz_servedD_equalsTheColdSolveAfterAScaledCheckpoint(
        uint256 sA,
        uint256 sG,
        uint256 sTargetA,
        uint256 sTargetG,
        uint256 sDur,
        uint256 sElapsed,
        uint256 sR,
        uint256 sScale
    ) public {
        _ramp(sA, sG, sTargetA, sTargetG, sDur);
        _curve(sR, sScale);
        (uint256 checkpoint, bool solved) = h.checkpointCold();
        vm.assume(solved);
        h.checkpointScaled(checkpoint);
        vm.warp(vm.getBlockTimestamp() + _elapsed(sElapsed, sDur));
        (uint256 cold, bool ok) = h.coldD();
        vm.assume(ok);
        assertEq(h.solvedCheckpoint(), 0, "a scaled checkpoint is never a candidate");
        assertEq(h.servedD(), cold);
    }

    function test_oneSecondRampStep_movesTheStampOffTheCheckpoint() public {
        h.setRamp(4_000_000, 1e16, vm.getBlockTimestamp(), 4_000_000 + 86_400, 1e16, vm.getBlockTimestamp() + 86_400);
        _curve(5e17, 1e18);
        h.checkpointCold();
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint256 ann,) = h.currentAGamma();
        assertEq(ann, 4_000_001);
        assertEq(h.solvedCheckpoint(), 0);
        (uint256 cold,) = h.coldD();
        assertEq(h.servedD(), cold);
    }

    function test_oneSecondRampStep_belowTheInterpolationStepKeepsTheCheckpoint() public {
        h.setRamp(4_000_000, 1e16, vm.getBlockTimestamp(), 4_000_001, 1e16, vm.getBlockTimestamp() + 86_400);
        _curve(5e17, 1e18);
        (uint256 checkpoint,) = h.checkpointCold();
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint256 ann, uint256 gamma) = h.currentAGamma();
        assertEq(ann, 4_000_000);
        assertEq(gamma, 1e16);
        assertEq(h.solvedCheckpoint(), checkpoint);
        (uint256 cold,) = h.coldD();
        assertEq(cold, checkpoint);
        assertEq(h.servedD(), checkpoint);
    }

    function _ramp(uint256 sA, uint256 sG, uint256 sTargetA, uint256 sTargetG, uint256 sDur)
        internal
        returns (uint256 ann0_, uint256 gamma0_)
    {
        ann0_ = _logBetween(sA, MIN_A, MAX_A);
        gamma0_ = _logBetween(sG, MIN_GAMMA, MAX_GAMMA);
        uint256 ann1 = bound(sTargetA, _max(MIN_A, ann0_ / MAX_A_CHANGE), _min(MAX_A, ann0_ * MAX_A_CHANGE));
        uint256 gamma1 =
            bound(sTargetG, _max(MIN_GAMMA, gamma0_ / MAX_GAMMA_CHANGE), _min(MAX_GAMMA, gamma0_ * MAX_GAMMA_CHANGE));
        uint256 duration = bound(sDur, MIN_RAMP_TIME, MAX_RAMP_TIME);
        h.setRamp(ann0_, gamma0_, vm.getBlockTimestamp(), ann1, gamma1, vm.getBlockTimestamp() + duration);
    }

    function _curve(uint256 sR, uint256 sScale) internal {
        uint256 scale = _logBetween(sScale, 2 * MIN_D, MAX_D / 2);
        uint256 ratio = sR % 3 == 0 ? WAD - bound(sR, 0, WAD >> 20) : _logBetween(sR, WAD / 9000, WAD);
        uint256 x0 = scale / 2;
        uint256 x1 = scale / 2 * ratio / WAD;
        vm.assume(x0 <= type(uint128).max && x1 <= type(uint128).max);
        if (sR % 2 == 1) (x0, x1) = (x1, x0);
        h.setCurve(uint128(x0), uint128(x1), WAD);
    }

    function _elapsed(uint256 sElapsed, uint256 sDur) internal pure returns (uint256 elapsed_) {
        uint256 duration = bound(sDur, MIN_RAMP_TIME, MAX_RAMP_TIME);
        uint256 mode = sElapsed % 4;
        if (mode == 0) return 0;
        if (mode == 1) return 1;
        if (mode == 2) return bound(sElapsed >> 2, 2, duration);
        return duration + bound(sElapsed >> 2, 0, 1 days);
    }

    function _logBetween(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        uint256 top = bound(seed, lo, hi);
        uint256 shift = bound(uint256(keccak256(abi.encode(seed))), 0, 60);
        v_ = top >> shift;
        if (v_ < lo) v_ = lo + (seed % lo);
        if (v_ > hi) v_ = hi;
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
