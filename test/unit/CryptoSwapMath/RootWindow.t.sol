// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_X,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    MIN_X,
    MIN_X_RATIO
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { BigSign } from "../../utils/BigSign.sol";

contract RootWindowHarness {
    function cold(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function verified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
    }

    function dWithin(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, uint256 below, uint256 above)
        external
        pure
        returns (bool within_)
    {
        within_ = CryptoSwapMath._dWithin(ann, gamma, x0, x1, d, below, above);
    }

    function y(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function yWithin(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 y, uint256 below, uint256 above)
        external
        pure
        returns (bool within_)
    {
        within_ = CryptoSwapMath._yWithin(ann, gamma, x, d, y, below, above);
    }

    function coldGas(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external view returns (uint256 gas_) {
        uint256 g0 = gasleft();
        CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
        gas_ = g0 - gasleft();
    }

    function verifiedGas(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        view
        returns (uint256 gas_)
    {
        uint256 g0 = gasleft();
        CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
        gas_ = g0 - gasleft();
    }
}

contract CryptoSwapMathRootWindowTest is Test {
    uint256 internal constant D_SHIFT = 60;
    uint256 internal constant D_WEI = 16;
    uint256 internal constant Y_SHIFT = 50;
    uint256 internal constant Y_WEI = 256;

    RootWindowHarness internal h;

    function setUp() public {
        h = new RootWindowHarness();
    }

    function testFuzz_tryGetDVerified_servesTheColdIterateFromItself(uint256 sA, uint256 sG, uint256 sD, uint256 sR)
        public
        view
    {
        (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) = _state(sA, sG, sD, sR);
        (uint256 dCold, bool okCold) = h.cold(ann, gamma, x0, x1);
        vm.assume(okCold);
        uint256 slack = (dCold >> D_SHIFT) + D_WEI;
        assertTrue(h.dWithin(ann, gamma, x0, x1, dCold, slack, slack), "the cold iterate sits in its own window");
        (uint256 d, bool ok) = h.verified(ann, gamma, x0, x1, dCold);
        assertEq(d, dCold);
        assertTrue(ok);
        (uint256 dNext, bool okNext) = h.verified(ann, gamma, x0, x1, dCold + 1);
        assertEq(dNext, dCold + 1, "a candidate inside the window is served as is");
        assertTrue(okNext);
    }

    function testFuzz_tryGetDVerified_costsLessThanTheColdSolveOnADisplacedPool(
        uint256 sA,
        uint256 sG,
        uint256 sD,
        uint256 sR
    ) public view {
        uint256 ann = _logBetween(sA, MIN_A, MAX_A);
        uint256 gamma = _logBetween(sG, MIN_GAMMA, MAX_GAMMA);
        uint256 x0 = _logBetween(sD, 2 * MIN_D, MAX_D / 2) / 2;
        uint256 x1 = x0 * bound(sR, WAD / 50, WAD / 2) / WAD;
        (uint256 dCold, bool okCold) = h.cold(ann, gamma, x0, x1);
        vm.assume(okCold);
        assertLt(h.verifiedGas(ann, gamma, x0, x1, dCold), h.coldGas(ann, gamma, x0, x1));
    }

    function testFuzz_dWithin_onlyAcceptsAValueInsideTheWindowOfTheExactRoot(
        uint256 sA,
        uint256 sG,
        uint256 sD,
        uint256 sR,
        uint256 sOff,
        uint256 sBelow,
        uint256 sAbove
    ) public view {
        (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) = _state(sA, sG, sD, sR);
        (uint256 dCold, bool okCold) = h.cold(ann, gamma, x0, x1);
        vm.assume(okCold);
        uint256 span = 4 * ((dCold >> D_SHIFT) + D_WEI);
        uint256 d = dCold - span + bound(sOff, 0, 2 * span);
        uint256 below = bound(sBelow, 0, span);
        uint256 above = bound(sAbove, 0, span);
        if (!h.dWithin(ann, gamma, x0, x1, d, below, above)) return;
        assertLe(BigSign.signF(ann, gamma, x0, x1, d + below), 0, "the exact root is at most `below` under `d`");
        assertGe(BigSign.signF(ann, gamma, x0, x1, d - above), 0, "the exact root is at most `above` over `d`");
    }

    function testFuzz_tryGetDVerified_solvesColdOutsideTheWindow(
        uint256 sA,
        uint256 sG,
        uint256 sD,
        uint256 sR,
        uint256 sFar
    ) public view {
        (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) = _state(sA, sG, sD, sR);
        (uint256 dCold, bool okCold) = h.cold(ann, gamma, x0, x1);
        vm.assume(okCold);
        uint256 far = bound(sFar, dCold / 1e9 + 1, dCold / 2);
        uint256[6] memory candidates = [dCold + far, dCold - far, 1, type(uint128).max, 1 << 128, 2 * (x0 + x1)];
        for (uint256 i; i < candidates.length; ++i) {
            (uint256 d, bool ok) = h.verified(ann, gamma, x0, x1, candidates[i]);
            assertEq(d, dCold);
            assertEq(ok, okCold);
        }
    }

    function testFuzz_tryGetDVerified_keepsTheColdFailureSurface(uint256 sA, uint256 sG, uint256 sX, uint256 sMode)
        public
        view
    {
        uint256 ann = _logBetween(sA, MIN_A / 2, MAX_A * 2);
        uint256 gamma = _logBetween(sG, MIN_GAMMA / 2, MAX_GAMMA * 2);
        uint256 x0 = _logBetween(sX, MIN_X / 2, MAX_X * 2);
        uint256 x1 = sMode % 3 == 0 ? x0 * MIN_X_RATIO / WAD / 2 : x0 * (1 + sMode % 7) / 8;
        uint256 candidate = sMode % 2 == 0 ? x0 + x1 : 2 * FixedPointMathLib.sqrt(x0 * x1);
        (bool coldCall, bytes memory coldRet) = address(h).staticcall(abi.encodeCall(h.cold, (ann, gamma, x0, x1)));
        (bool verifiedCall, bytes memory verifiedRet) =
            address(h).staticcall(abi.encodeCall(h.verified, (ann, gamma, x0, x1, candidate)));
        assertEq(verifiedCall, coldCall, "same revert surface");
        if (!coldCall) {
            assertEq(verifiedRet, coldRet, "same revert data");
            return;
        }
        (uint256 dCold, bool okCold) = abi.decode(coldRet, (uint256, bool));
        (uint256 d, bool ok) = abi.decode(verifiedRet, (uint256, bool));
        assertEq(ok, okCold, "same verdict");
        uint256 slack = (dCold >> D_SHIFT) + D_WEI;
        assertLe(d > dCold ? d - dCold : dCold - d, okCold || dCold != 0 ? 2 * slack : 0, "same root up to the window");
    }

    function testFuzz_yWithin_acceptsTheColdNewtonBalance(uint256 sA, uint256 sG, uint256 sD, uint256 sR, uint256 sM)
        public
        view
    {
        (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) = _state(sA, sG, sD, sR);
        (uint256 d, bool okD) = h.cold(ann, gamma, x0, x1);
        vm.assume(okD);
        uint256 x = x0 + x0 * bound(sM, 1e10, 4e17) / WAD;
        (uint256 y, bool okY) = h.y(ann, gamma, x, d);
        vm.assume(okY);
        uint256 slack = (FixedPointMathLib.max(FixedPointMathLib.max(x, d), y) >> Y_SHIFT) + Y_WEI;
        assertTrue(h.yWithin(ann, gamma, x, d, y, slack, slack), "the cold balance sits in its own window");
    }

    function testFuzz_yWithin_onlyAcceptsAValueInsideTheWindowOfTheExactRoot(
        uint256 sA,
        uint256 sG,
        uint256 sD,
        uint256 sR,
        uint256 sM,
        uint256 sOff,
        uint256 sBelow,
        uint256 sAbove
    ) public view {
        (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) = _state(sA, sG, sD, sR);
        (uint256 d, bool okD) = h.cold(ann, gamma, x0, x1);
        vm.assume(okD);
        uint256 x = x0 + x0 * bound(sM, 1e10, 4e17) / WAD;
        (uint256 yCold, bool okY) = h.y(ann, gamma, x, d);
        vm.assume(okY);
        uint256 span = 4 * ((FixedPointMathLib.max(FixedPointMathLib.max(x, d), yCold) >> Y_SHIFT) + Y_WEI);
        vm.assume(yCold > span);
        uint256 y = yCold - span + bound(sOff, 0, 2 * span);
        uint256 below = bound(sBelow, 0, span);
        uint256 above = bound(sAbove, 0, span);
        if (!h.yWithin(ann, gamma, x, d, y, below, above)) return;
        assertGe(BigSign.signF(ann, gamma, x, y + below, d), 0, "the exact balance is at most `below` over `y`");
        assertLe(BigSign.signF(ann, gamma, x, y - above, d), 0, "the exact balance is at most `above` under `y`");
    }

    function test_dWithin_refusesOutOfScaleInputs() public view {
        assertFalse(h.dWithin(4_000_000, 1e16, 1e24, 1e24, 0, 1, 1));
        assertFalse(h.dWithin(4_000_000, 1e16, 1e24, 1e24, 1 << 128, 1, 1));
        assertFalse(h.dWithin(4_000_000, 1e16, MAX_X + 1, 1e24, 2e24, 1, 1));
        assertFalse(h.dWithin(4_000_000, 1e16, 0, 1e24, 2e24, 1, 1));
        assertFalse(h.yWithin(4_000_000, 1e16, 1e24, MIN_D - 1, 1e17, 1, 1));
        assertFalse(h.yWithin(4_000_000, 1e16, 1e24, 2e24, 2e24 << 6, 1, 1));
    }

    function _state(uint256 sA, uint256 sG, uint256 sD, uint256 sR)
        internal
        pure
        returns (uint256 ann_, uint256 gamma_, uint256 x0_, uint256 x1_)
    {
        ann_ = _logBetween(sA, MIN_A, MAX_A);
        gamma_ = _logBetween(sG, MIN_GAMMA, MAX_GAMMA);
        uint256 scale = _logBetween(sD, 2 * MIN_D, MAX_D / 2);
        uint256 ratio = sR % 3 == 0 ? WAD - bound(sR, 0, WAD >> 20) : _logBetween(sR, WAD / 9000, WAD);
        x0_ = scale / 2;
        x1_ = scale / 2 * ratio / WAD;
        if (sR % 2 == 1) (x0_, x1_) = (x1_, x0_);
    }

    function _logBetween(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        uint256 top = bound(seed, lo, hi);
        uint256 shift = bound(uint256(keccak256(abi.encode(seed))), 0, 60);
        v_ = top >> shift;
        if (v_ < lo) v_ = lo + (seed % lo);
        if (v_ > hi) v_ = hi;
    }
}
