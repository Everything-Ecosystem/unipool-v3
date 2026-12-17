// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";

contract TryGetDSeededHarness {
    function cold(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function warm(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDSeeded(ann, gamma, x0, x1, dSeed);
    }

    function coldGas(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external view returns (uint256 gas_) {
        uint256 g0 = gasleft();
        CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
        gas_ = g0 - gasleft();
    }

    function warmGas(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        external
        view
        returns (uint256 gas_)
    {
        uint256 g0 = gasleft();
        CryptoSwapMath._tryGetDSeeded(ann, gamma, x0, x1, dSeed);
        gas_ = g0 - gasleft();
    }

    function y(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_) {
        y_ = CryptoSwapMath._getY(ann, gamma, x, d);
    }
}

contract CryptoSwapMathTryGetDSeededTest is Test {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;

    TryGetDSeededHarness internal h;

    function setUp() public {
        h = new TryGetDSeededHarness();
    }

    function testFuzz_tryGetDSeeded_zeroSeedIsTheColdSolve(uint256 seed0, uint256 seed1) public view {
        (uint256 x0, uint256 x1) = _balances(seed0, seed1);
        (bool coldCall, bytes memory coldRet) = address(h).staticcall(abi.encodeCall(h.cold, (ANN, GAMMA, x0, x1)));
        (bool warmCall, bytes memory warmRet) = address(h).staticcall(abi.encodeCall(h.warm, (ANN, GAMMA, x0, x1, 0)));
        assertEq(warmCall, coldCall);
        assertEq(warmRet, coldRet);
    }

    function testFuzz_tryGetDSeeded_anySeedKeepsTheColdVerdictAndRoot(uint256 seed0, uint256 seed1, uint256 dSeed)
        public
        view
    {
        (uint256 x0, uint256 x1) = _balances(seed0, seed1);
        dSeed = bound(dSeed, 1, 2 * (x0 + x1));
        _assertWarmMatchesCold(x0, x1, dSeed);
    }

    function testFuzz_tryGetDSeeded_postSwapRootFromThePreSwapD(
        uint256 seed0,
        uint256 seed1,
        uint256 moveSeed,
        uint256 feeBps
    ) public view {
        (uint256 x0, uint256 x1) = _balances(seed0, seed1);
        (uint256 dPre, bool okPre) = _coldIfInScale(x0, x1);
        vm.assume(okPre);
        uint256 dx = x0 * bound(moveSeed, 1e10, 5e16) / 1e18;
        (bool yCall, bytes memory yRet) = address(h).staticcall(abi.encodeCall(h.y, (ANN, GAMMA, x0 + dx, dPre)));
        vm.assume(yCall);
        uint256 post1 = abi.decode(yRet, (uint256));
        uint256 post0 = x0 + dx + dx * bound(feeBps, 0, 100) / 10_000;
        _assertWarmMatchesCold(post0, post1, dPre);
    }

    function test_tryGetDSeeded_seedOutsideTheBracketIsClamped() public view {
        uint256 x0 = 2e24;
        uint256 x1 = 1.2e24;
        (uint256 dCold,) = h.cold(ANN, GAMMA, x0, x1);
        _assertWarmMatchesCold(x0, x1, 1);
        _assertWarmMatchesCold(x0, x1, 10 * (x0 + x1));
        (uint256 dLow,) = h.warm(ANN, GAMMA, x0, x1, 1);
        (uint256 dHigh,) = h.warm(ANN, GAMMA, x0, x1, 10 * (x0 + x1));
        assertLe(_dist(dLow, dCold), _tolerance(dCold));
        assertLe(_dist(dHigh, dCold), _tolerance(dCold));
    }

    function test_tryGetDSeeded_warmStartSkipsTheColdStepsOffPeg() public view {
        uint256 x0 = 2e24;
        uint256 x1 = 1.4e24;
        (uint256 dPre,) = h.cold(ANN, GAMMA, x0, x1);
        uint256 dx = x0 / 1000;
        uint256 post1 = h.y(ANN, GAMMA, x0 + dx, dPre);
        uint256 post0 = x0 + dx + dx * 3 / 1000;
        uint256 coldGas = h.coldGas(ANN, GAMMA, post0, post1);
        uint256 warmGas = h.warmGas(ANN, GAMMA, post0, post1, dPre);
        assertLt(warmGas + 15_000, coldGas);
    }

    function _assertWarmMatchesCold(uint256 x0, uint256 x1, uint256 dSeed) internal view {
        (bool coldCall, bytes memory coldRet) = address(h).staticcall(abi.encodeCall(h.cold, (ANN, GAMMA, x0, x1)));
        (bool warmCall, bytes memory warmRet) =
            address(h).staticcall(abi.encodeCall(h.warm, (ANN, GAMMA, x0, x1, dSeed)));
        assertEq(warmCall, coldCall);
        if (!coldCall) {
            assertEq(warmRet, coldRet);
            return;
        }
        (uint256 dCold, bool okCold) = abi.decode(coldRet, (uint256, bool));
        (uint256 dWarm, bool okWarm) = abi.decode(warmRet, (uint256, bool));
        assertEq(okWarm, okCold);
        if (!okCold) {
            assertEq(dWarm, dCold);
            return;
        }
        assertLe(_dist(dWarm, dCold), _tolerance(dCold));
    }

    function _coldIfInScale(uint256 x0, uint256 x1) internal view returns (uint256 d_, bool ok_) {
        (bool call, bytes memory ret) = address(h).staticcall(abi.encodeCall(h.cold, (ANN, GAMMA, x0, x1)));
        if (!call) return (0, false);
        (d_, ok_) = abi.decode(ret, (uint256, bool));
    }

    function _balances(uint256 seed0, uint256 seed1) internal pure returns (uint256 x0_, uint256 x1_) {
        uint256 exponent0 = 6 + seed0 % 28;
        uint256 exponent1 = exponent0 + seed1 % 9 - 4;
        x0_ = 10 ** exponent0 * (1000 + (seed0 >> 8) % 9000) / 1000;
        x1_ = 10 ** exponent1 * (1000 + (seed1 >> 8) % 9000) / 1000;
    }

    function _tolerance(uint256 d) internal pure returns (uint256 tolerance_) {
        tolerance_ = 4 + d / 1e25;
    }

    function _dist(uint256 a, uint256 b) internal pure returns (uint256 d_) {
        d_ = a > b ? a - b : b - a;
    }
}
