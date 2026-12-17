// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { PIPS, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { CoveringGrossHarness } from "./CoveringGross.t.sol";

contract UniPoolPairFeesFeeRateCeilingTest is Test {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant RESERVE = 1e24;
    uint128 internal constant AMOUNT = 1e18;
    uint24 internal constant PROTOCOL_FEE = 7500;
    uint64 internal constant FEE_GAMMA = 2e15;

    CoveringGrossHarness internal harness;
    CryptoSwapMath.CurveState internal curve;

    function setUp() public {
        placePinnedLibraries();
        harness = new CoveringGrossHarness();
        curve = CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: WAD,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: RESERVE,
            reserve1: RESERVE
        });
        (uint256 d, bool ok) = harness.trySolveReserveD(curve);
        assertTrue(ok, "setup: the reserves do not price");
        curve.d = d;
    }

    function test_getAmountOut_aStaticRateOfPipsRevertsFeeExceedsMax() public {
        FeeParams memory atCeiling = _staticFees(PIPS);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeExceedsMax.selector);
        harness.getAmountOut(curve, true, AMOUNT, atCeiling);

        assertGt(
            harness.getAmountOut(curve, true, AMOUNT, _staticFees(PIPS - 1)), 0, "one pip under the ceiling quotes"
        );
    }

    function test_getAmountIn_aStaticRateOfPipsRevertsFeeExceedsMax() public {
        FeeParams memory atCeiling = _staticFees(PIPS);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeExceedsMax.selector);
        harness.getAmountIn(curve, true, AMOUNT, atCeiling);

        assertGt(
            harness.getAmountIn(curve, true, AMOUNT, _staticFees(PIPS - 1)),
            uint256(AMOUNT) * (PIPS - 1),
            "one pip under the ceiling grosses the output up"
        );
    }

    function test_fillChargedGross_aDynamicRateResolvingToPipsRevertsFeeExceedsMax() public {
        FeesLib.FillFeeSnapshot memory atCeiling = FeesLib.FillFeeSnapshot({ fees: _dynamicFees(PIPS), curve: curve });
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeExceedsMax.selector);
        harness.fillChargedGross(atCeiling, true, AMOUNT, 0, type(uint128).max);

        FeesLib.FillFeeSnapshot memory underCeiling =
            FeesLib.FillFeeSnapshot({ fees: _dynamicFees(PIPS - 1), curve: curve });
        assertGt(
            harness.fillChargedGross(underCeiling, true, AMOUNT, 0, type(uint128).max),
            uint256(AMOUNT) * (PIPS - 1),
            "one pip under the ceiling charges the covering gross"
        );
    }

    function _staticFees(uint256 totalPips) internal pure returns (FeeParams memory fees_) {
        fees_ = _fees(uint24(totalPips - PROTOCOL_FEE), uint24(totalPips - PROTOCOL_FEE), 0, PROTOCOL_FEE);
    }

    function _dynamicFees(uint256 midPips) internal pure returns (FeeParams memory fees_) {
        fees_ = _fees(uint24(midPips), 0, FEE_GAMMA, 0);
    }

    function _fees(uint24 lpFee, uint24 outFee, uint64 feeGamma, uint24 protocolFee)
        internal
        pure
        returns (FeeParams memory fees_)
    {
        fees_ = FeeParams({
            lpSwapFeePips: lpFee,
            lpSwapOutFeePips: outFee,
            swapFeeGamma: feeGamma,
            protocolSwapFeePips: protocolFee,
            utilizationFeeMaxPips: 0,
            utilizationStartBps: 0,
            freeReserve0: 0,
            freeReserve1: 0,
            priceBuy: WAD,
            priceSell: WAD
        });
    }
}
