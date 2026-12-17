// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_FEE_GAMMA, MIN_D } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";

contract DynamicFeeHarness {
    function getFeeRate(uint256 midFeePips, uint256 outFeePips, uint256 feeGamma, uint256 x0, uint256 x1)
        external
        pure
        returns (uint256)
    {
        return CryptoSwapMath._getFeeRate(midFeePips, outFeePips, feeGamma, x0, x1);
    }

    function getDynamicFeePips(
        CryptoSwapMath.CurveState memory st,
        uint256 i,
        uint256 dx,
        uint256 midFeePips,
        uint256 outFeePips,
        uint256 feeGamma
    ) external pure returns (uint256) {
        return CryptoSwapMath._getDynamicFeePips(st, i, dx, midFeePips, outFeePips, feeGamma);
    }

    function getY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath._getY(ann, gamma, x, d);
    }
}

contract CryptoSwapMathDynamicFeeTest is Test {
    uint256 internal constant MID = 42_500;
    uint256 internal constant OUT = 85_000;
    uint256 internal constant GAMMA = 23 * 10 ** 14;
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant CURVE_GAMMA = 1e16;

    DynamicFeeHarness internal harness;

    function setUp() public {
        harness = new DynamicFeeHarness();
    }

    function _curveState(uint128 reserve0, uint128 reserve1) internal pure returns (CryptoSwapMath.CurveState memory) {
        return CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: CURVE_GAMMA,
            priceScale: WAD,
            d: CryptoSwapMath._getD(ANN, CURVE_GAMMA, reserve0, reserve1),
            precision0: 1,
            precision1: 1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function test_getFeeRate_balancedIsMid() public pure {
        assertEq(CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, 1e18, 1e18), MID);
        assertEq(CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, 5 * 10 ** 20, 5 * 10 ** 20), MID);
    }

    function test_getFeeRate_deepImbalanceIsOut() public pure {
        assertApproxEqAbs(CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, 10 ** 22, 10 ** 18), OUT, 100);
    }

    function test_getFeeRate_referenceVectors() public pure {
        assertEq(CryptoSwapMath._getFeeRate(42_500, 85_000, 23 * 10 ** 14, 2 * 10 ** 18, 10 ** 18), 84_139);
        assertEq(CryptoSwapMath._getFeeRate(42_500, 85_000, 10 ** 17, 2 * 10 ** 18, 10 ** 18), 64_869);
        assertEq(CryptoSwapMath._getFeeRate(42_500, 85_000, 10 ** 18, 2 * 10 ** 18, 10 ** 18), 46_751);
    }

    function test_getFeeRate_symmetric() public pure {
        assertEq(
            CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, 3 * 10 ** 20, 7 * 10 ** 20),
            CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, 7 * 10 ** 20, 3 * 10 ** 20)
        );
    }

    function test_getFeeRate_revertsOnZeroBalances() public {
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        harness.getFeeRate(MID, OUT, GAMMA, 0, 0);
    }

    function testFuzz_getFeeRate_boundedByMidAndOut(uint256 x0, uint256 x1, uint256 feeGamma, uint256 mid, uint256 out)
        public
        pure
    {
        x0 = bound(x0, 10 ** 9, 10 ** 33);
        x1 = bound(x1, 10 ** 9, 10 ** 33);
        feeGamma = bound(feeGamma, 1, MAX_FEE_GAMMA);
        mid = bound(mid, 0, 400_000);
        out = bound(out, mid, 400_000);

        uint256 fee = CryptoSwapMath._getFeeRate(mid, out, feeGamma, x0, x1);
        assertGe(fee, mid);
        assertLe(fee, out);
    }

    function testFuzz_getFeeRate_monotoneTowardBalance(uint256 x0, uint256 x1, uint256 shift) public pure {
        x0 = bound(x0, 10 ** 9, 10 ** 30);
        x1 = bound(x1, x0, 10 ** 30);
        shift = bound(shift, 0, (x1 - x0) / 2);

        uint256 feeImbalanced = CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, x0, x1);
        uint256 feeBalanced = CryptoSwapMath._getFeeRate(MID, OUT, GAMMA, x0 + shift, x1 - shift);
        assertLe(feeBalanced, feeImbalanced);
    }

    function test_getDynamicFeePips_smallSwapOnBalancedPoolNearMid() public pure {
        CryptoSwapMath.CurveState memory st = _curveState(10 ** 24, 10 ** 24);
        uint256 fee = CryptoSwapMath._getDynamicFeePips(st, 0, 10 ** 18, MID, OUT, GAMMA);
        assertGe(fee, MID);
        assertLe(fee, MID + 200);
    }

    function test_getDynamicFeePips_improvingDirectionCheaper() public pure {
        CryptoSwapMath.CurveState memory st = _curveState(3 * 10 ** 24, 10 ** 24);
        uint256 dx = 5 * 10 ** 23;
        uint256 feeImproving = CryptoSwapMath._getDynamicFeePips(st, 1, dx, MID, OUT, GAMMA);
        uint256 feeWorsening = CryptoSwapMath._getDynamicFeePips(st, 0, dx, MID, OUT, GAMMA);
        assertLt(feeImproving, feeWorsening);
        assertGe(feeImproving, MID);
        assertLe(feeWorsening, OUT);
    }

    function test_getDynamicFeePips_largerSwapPaysMoreInWorseningDirection() public pure {
        CryptoSwapMath.CurveState memory st = _curveState(10 ** 24, 10 ** 24);
        uint256 feeSmall = CryptoSwapMath._getDynamicFeePips(st, 0, 10 ** 22, MID, OUT, GAMMA);
        uint256 feeLarge = CryptoSwapMath._getDynamicFeePips(st, 0, 5 * 10 ** 23, MID, OUT, GAMMA);
        assertLe(feeSmall, feeLarge);
    }

    function test_getDynamicFeePips_unpriceablePostStateIsOut() public pure {
        CryptoSwapMath.CurveState memory st = _curveState(3 * 10 ** 24, 10 ** 24);
        assertEq(CryptoSwapMath._getDynamicFeePips(st, 0, 10 ** 30, MID, OUT, GAMMA), OUT);
    }

    function test_getDynamicFeePips_revertsOnInvalidCoin() public {
        CryptoSwapMath.CurveState memory st = _curveState(10 ** 24, 10 ** 24);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidCoin.selector);
        harness.getDynamicFeePips(st, 2, 10 ** 18, MID, OUT, GAMMA);
    }

    function test_tryGetY_domainRejectionFalseWhileGetYReverts() public {
        (uint256 y, bool ok) = CryptoSwapMath._tryGetY(ANN, CURVE_GAMMA, 10 ** 24, MIN_D - 1);
        assertEq(y, 0);
        assertFalse(ok);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        harness.getY(ANN, CURVE_GAMMA, 10 ** 24, MIN_D - 1);
    }
}
