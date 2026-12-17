// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairBurnClaimSideFixture } from "./UniPoolPairBurnDeadSideExemption.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairBurnDustRefusalClausesTest is UniPoolPairBurnClaimSideFixture {
    using FixedPointMathLib for uint256;

    function _feeBearingPayout(bool isToken0, uint256 lpAmount) internal view returns (uint256 payout_) {
        (,, uint24 burnFeePips) = views.getFeesPips();
        Ledger memory l = _ledger(isToken0);
        payout_ = uint256(l.pricingReserve).fullMulDiv(lpAmount * (PIPS - burnFeePips), _supply() * PIPS);
    }

    function test_burn_token0FloorsToZeroWhileToken1Pays_revertsUntilOneRawUnitOfToken0() public {
        _deployPair(18, 18, 1_000_000e18, 2_000_000e18);
        (,, uint24 burnFeePips) = views.getFeesPips();
        uint256 reserve0 = pair.ledger0().pricingReserve;
        uint256 lpForOneUnit = (_supply() * PIPS).divUp(reserve0 * (PIPS - burnFeePips));
        assertGt(lpForOneUnit, 1, "one LP wei is worth under one raw unit of token0");
        assertEq(_feeBearingPayout(true, lpForOneUnit - 1), 0, "token0 floors to zero just below the edge");
        assertGt(_feeBearingPayout(false, lpForOneUnit - 1), 0, "while token1 pays");

        uint256 balanceBefore = _lpBalance(lp);
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector);
        pair.burn(lpForOneUnit - 1, lp);
        assertEq(_lpBalance(lp), balanceBefore, "the refused burn keeps the LP's position");

        uint256 expected1 = _feeBearingPayout(false, lpForOneUnit);
        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(lpForOneUnit, lp);
        assertEq(amount0, 1, "one LP wei more pays one raw unit of token0");
        assertEq(amount1, expected1, "and token1 its pro-rata share");
    }

    function test_burn_aOneRawUnitSideRefusesEveryBurnUntilTheLastLpMintsMoreAndExitsWhole() public {
        _deployPair(18, 18, 1e18, 1e18);
        _harness().setSideClaim(true, 1, 1);
        _harness().setSideClaim(false, 3, 3);
        assertEq(uint256(_status()), uint256(OUT_OF_BOUNDS), "a dust-sized pool reads OutOfBounds");
        (uint256 basis0, uint256 basis1) = views.getMintBasis();
        assertEq(basis0, 1, "token0 holds one raw unit");
        assertEq(basis1, 3, "token1 holds three");

        uint256 balance = _lpBalance(lp);
        assertEq(balance, _supply() - _lock(), "the LP is the last LP");
        uint256[3] memory amounts = [uint256(1), balance / 2, balance];
        for (uint256 i; i < amounts.length; ++i) {
            vm.prank(lp);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector);
            pair.burn(amounts[i], lp);
        }
        assertEq(_lpBalance(lp), balance, "every refusal keeps the LP's position");
        (uint256 kept0, uint256 kept1) = views.getMintBasis();
        assertEq(kept0, basis0, "and the token0 claim stays in the pool");
        assertEq(kept1, basis1, "and the token1 claim stays in the pool");

        (uint256 deposit0, uint256 deposit1) = (basis0 * 1e18, basis1 * 1e18);
        _give(token0, lp, deposit0);
        _give(token1, lp, deposit1);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(uint128(deposit0), uint128(deposit1), lp, "");
        vm.stopPrank();
        assertEq(uint256(_status()), uint256(PRICED), "the inflow prices the pool again");

        uint256 combined = _lpBalance(lp);
        (uint256 expected0,) = _lastExitPayout(true, combined);
        (uint256 expected1,) = _lastExitPayout(false, combined);
        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(combined, lp);
        assertEq(amount0, expected0, "the combined exit pays token0");
        assertEq(amount1, expected1, "the combined exit pays token1");
        assertGe(amount0, deposit0, "the last LP gets its token0 deposit back");
        assertGe(amount1, deposit1, "the last LP gets its token1 deposit back");
    }
}
