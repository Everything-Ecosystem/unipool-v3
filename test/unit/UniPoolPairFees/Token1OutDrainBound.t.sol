// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";

contract UniPoolPairFeesToken1OutDrainBoundTest is Test {
    uint24 internal constant LP_PIPS = 3000;
    uint24 internal constant PROTOCOL_PIPS = 500;
    uint24 internal constant STATIC_PIPS = LP_PIPS + PROTOCOL_PIPS;
    uint24 internal constant MAX_PIPS = 90_000;
    uint16 internal constant START_BPS = 8500;
    uint128 internal constant RESERVE = 1e24;

    function _curve(uint128 reserve1, uint256 precision0) internal pure returns (CryptoSwapMath.CurveState memory) {
        return CryptoSwapMath.CurveState({
            ann: 4_000_000,
            gamma: 1e16,
            priceScale: WAD,
            d: 0,
            precision0: precision0,
            precision1: 1,
            reserve0: RESERVE,
            reserve1: reserve1
        });
    }

    function _fees(uint256 free1, uint256 priceBuy, uint256 priceSell) internal pure returns (FeeParams memory) {
        return FeeParams({
            lpSwapFeePips: LP_PIPS,
            lpSwapOutFeePips: LP_PIPS,
            swapFeeGamma: 0,
            protocolSwapFeePips: PROTOCOL_PIPS,
            utilizationFeeMaxPips: MAX_PIPS,
            utilizationStartBps: START_BPS,
            freeReserve0: RESERVE,
            freeReserve1: free1,
            priceBuy: priceBuy,
            priceSell: priceSell
        });
    }

    function _rampMeanToFullDepletion(uint256 reserve1, uint256 free1) internal pure returns (uint256) {
        uint256 before = Availability._utilizationFeePipsAt(reserve1 - free1, reserve1, START_BPS, MAX_PIPS);
        return (before + MAX_PIPS + 1) / 2;
    }

    function test_totalSwapFeePips_zeroBuyAnchorChargesTheRampMeanToFullDepletion() public pure {
        CryptoSwapMath.CurveState memory curve = _curve(RESERVE, 1);
        uint256[4] memory frees = [uint256(RESERVE) * 20 / 100, uint256(RESERVE) * 10 / 100, RESERVE / 1000, 1];
        uint256[4] memory sizes = [uint256(1), 1e18, 1e30, type(uint128).max];
        for (uint256 f; f < frees.length; ++f) {
            FeeParams memory fees = _fees(frees[f], 0, WAD);
            for (uint256 k; k < sizes.length; ++k) {
                assertEq(
                    FeesLib._totalSwapFeePips(curve, 0, sizes[k], fees),
                    STATIC_PIPS + _rampMeanToFullDepletion(RESERVE, frees[f]),
                    "a zero buy anchor prices the token1-out drain as unbounded"
                );
            }
        }
    }

    function test_totalSwapFeePips_zeroBuyAnchorPinnedVectors() public pure {
        CryptoSwapMath.CurveState memory curve = _curve(RESERVE, 1);
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(uint256(RESERVE) * 20 / 100, 0, WAD)),
            STATIC_PIPS + 45_000,
            "below the ramp start: the mean of zero and the max"
        );
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(uint256(RESERVE) * 10 / 100, 0, WAD)),
            STATIC_PIPS + 60_000,
            "at 90% depletion: the mean of a third of the max and the max"
        );
    }

    function test_totalSwapFeePips_zeroBuyAnchorChargesNothingOnAnUnattributedSide() public pure {
        CryptoSwapMath.CurveState memory curve = _curve(RESERVE, 1);
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, type(uint128).max, _fees(RESERVE, 0, WAD)),
            STATIC_PIPS,
            "no debt on the out side: even an unbounded drain leaves the ramp at zero"
        );
    }

    function test_totalSwapFeePips_finiteBuyAnchorKeepsADustSwapAtTheStandingRamp() public pure {
        CryptoSwapMath.CurveState memory curve = _curve(RESERVE, 1);
        uint256 free1 = uint256(RESERVE) * 10 / 100;
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(free1, WAD, WAD)),
            STATIC_PIPS + 30_001,
            "a priced buy anchor bounds a 1-wei drain to the standing ramp"
        );
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(free1, 0, WAD)),
            STATIC_PIPS + 60_000,
            "the zero buy anchor alone lifts the same swap to the full-depletion mean"
        );
    }

    function test_totalSwapFeePips_zeroSellAnchorIsNotTheToken1OutSentinel() public pure {
        CryptoSwapMath.CurveState memory curve = _curve(RESERVE, 1);
        uint256 free1 = uint256(RESERVE) * 10 / 100;
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(free1, WAD, 0)),
            STATIC_PIPS + 30_001,
            "the token1-out drain reads the buy anchor, never the sell anchor"
        );
    }

    function test_totalSwapFeePips_token1OutDrainIsTheInputAtTheBuyAnchorRoundedUp() public pure {
        uint256 free1 = 333_333_333_334;
        CryptoSwapMath.CurveState memory curve = _curve(uint128(free1 + 10), 1e12);
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(free1, 3e18, 2e18)),
            STATIC_PIPS + 45_000,
            "ceil(1e12 / 3) reaches the free reserve: full depletion"
        );
    }

    function test_totalSwapFeePips_token1OutDrainOneWeiShortOfTheFreeReserve() public pure {
        uint256 free1 = 333_333_333_335;
        CryptoSwapMath.CurveState memory curve = _curve(uint128(free1 + 10), 1e12);
        assertEq(Availability._utilizationFeePipsAt(10, 11, START_BPS, MAX_PIPS), 35_455, "ramp at 10 attributed of 11");
        assertEq(
            FeesLib._totalSwapFeePips(curve, 0, 1, _fees(free1, 3e18, 2e18)),
            STATIC_PIPS + 17_728,
            "the drain stops one wei short of the free reserve: the ramp at 10 of 11"
        );
    }
}
