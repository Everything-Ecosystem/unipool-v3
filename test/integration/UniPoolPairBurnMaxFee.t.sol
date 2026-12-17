// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairBurnLegsFixture } from "./UniPoolPairBurnInterestLeg.t.sol";

contract UniPoolPairBurnMaxFeeTest is UniPoolPairBurnLegsFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant KEPT_PIPS = PIPS - FactoryConstants.MAX_BURN_FEE_PIPS;

    function setUp() public override {
        super.setUp();
        _setBurnFee(FactoryConstants.MAX_BURN_FEE_PIPS);
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(burnFeePips, 200_000, "the burn fee sits at its 20% maximum");
    }

    function _reserves() internal view returns (uint256 reserve0_, uint256 reserve1_) {
        (reserve0_, reserve1_) = IUniPoolPair(address(pair)).getReserves();
    }

    function test_burn_atTheMaximumBurnFeePaysTheFeeBearingFractionOfEachReserve() public {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 4;
        uint256 supply = IUniPoolPair(address(pair)).getLPSupply();
        (uint256 reserve0, uint256 reserve1) = _reserves();
        uint256 expected0 = reserve0.fullMulDiv(lpAmount * KEPT_PIPS, supply * PIPS);
        uint256 expected1 = reserve1.fullMulDiv(lpAmount * KEPT_PIPS, supply * PIPS);
        (, uint256 claim0) = _legs(true, lpAmount);
        (, uint256 claim1) = _legs(false, lpAmount);
        assertLe(claim0, expected0, "no interest leg on token0");
        assertLe(claim1, expected1, "no interest leg on token1");

        BurnLog memory b = _burnLogged(lp, lpAmount);

        assertFalse(b.feeExempt, "a partial burn bears the fee");
        assertEq(b.amount0, expected0, "token0 pays reserve * lp * (PIPS - fee) / (supply * PIPS), floored");
        assertEq(b.amount1, expected1, "token1 pays reserve * lp * (PIPS - fee) / (supply * PIPS), floored");
        assertEq(b.fronted0 + b.fronted1, 0, "nothing is fronted");
        assertApproxEqAbs(
            reserve0.fullMulDiv(lpAmount, supply) - b.amount0,
            reserve0.fullMulDiv(lpAmount, supply) / 5,
            1,
            "a fifth of the token0 slice stays in the pool"
        );
        (uint256 after0, uint256 after1) = _reserves();
        assertEq(after0, reserve0 - expected0, "the token0 reserve loses the payout alone");
        assertEq(after1, reserve1 - expected1, "the token1 reserve loses the payout alone");
    }

    function test_burn_atTheMaximumBurnFeeTheIncumbentsKeepTheRetainedPart() public {
        uint256 minted = _mintAs(entrant, 100e18);
        uint256 supply = IUniPoolPair(address(pair)).getLPSupply();
        uint256 incumbent = lpOf(address(pair)).balanceOf(lp);
        (uint256 reserve0, uint256 reserve1) = _reserves();
        uint256 retained0 = reserve0.fullMulDiv(minted, supply) - reserve0.fullMulDiv(minted * KEPT_PIPS, supply * PIPS);
        uint256 retained1 = reserve1.fullMulDiv(minted, supply) - reserve1.fullMulDiv(minted * KEPT_PIPS, supply * PIPS);
        assertGt(retained0, 19e18, "the entrant leaves about a fifth of its token0 behind");

        BurnLog memory b = _burnLogged(entrant, minted);

        assertFalse(b.feeExempt, "the entrant is not the last LP");
        assertEq(uint256(b.amount0) + retained0, reserve0.fullMulDiv(minted, supply), "token0: payout + fee = slice");
        assertEq(uint256(b.amount1) + retained1, reserve1.fullMulDiv(minted, supply), "token1: payout + fee = slice");
        (uint256 after0, uint256 after1) = _reserves();
        uint256 left = supply - minted;
        assertApproxEqAbs(
            after0.fullMulDiv(incumbent, left) - reserve0.fullMulDiv(incumbent, supply),
            retained0.fullMulDiv(incumbent, left),
            2,
            "the incumbent's token0 claim rises by its pro-rata share of the retained fee"
        );
        assertApproxEqAbs(
            after1.fullMulDiv(incumbent, left) - reserve1.fullMulDiv(incumbent, supply),
            retained1.fullMulDiv(incumbent, left),
            2,
            "the incumbent's token1 claim rises by its pro-rata share of the retained fee"
        );
    }

    function test_burn_atTheMaximumBurnFeeTheLastLpExitStaysFeeFree() public {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp);
        uint256 supply = IUniPoolPair(address(pair)).getLPSupply();
        assertEq(lpAmount, supply - IUniPoolPair(address(pair)).getLockedLiquidity(), "everything but the lock");
        (uint256 reserve0, uint256 reserve1) = _reserves();

        BurnLog memory b = _burnLogged(lp, lpAmount);

        assertTrue(b.feeExempt, "the last-LP exit is fee-exempt");
        assertEq(b.amount0, reserve0.fullMulDiv(lpAmount, supply), "token0 pays the whole slice, no fee");
        assertEq(b.amount1, reserve1.fullMulDiv(lpAmount, supply), "token1 pays the whole slice, no fee");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mintThenBurn_atTheMaximumBurnFeeNeverRaisesFrontedYield() public {
        _openToken0Loan(50e18, 50);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        int256 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);

        uint256 minted = _mintAs(entrant, 100e18);
        int256 frontAfterMint = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertLt(frontAfterMint, frontBefore, "the mint books its wedge cash as a credit");
        uint256 wedgeCash = uint256(frontBefore - frontAfterMint);

        BurnLog memory b = _burnLogged(entrant, minted);
        int256 frontAfterBurn = IUniPoolPair(address(pair)).getFrontedYield(true);

        assertGt(b.fronted0, 0, "the burn books an interest leg");
        assertEq(frontAfterBurn, frontAfterMint + int256(uint256(b.fronted0)), "the ledger moves by the booked leg");
        assertLe(b.fronted0, wedgeCash.fullMulDiv(KEPT_PIPS, PIPS) + 2, "the leg booked is the fee-net wedge share");
        assertLt(frontAfterBurn, frontBefore, "the round trip lowers frontedYield: the retained fee stays as credit");
    }
}
