// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_GAMMA_CHANGE, MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairBurnExitGateClassificationTest is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant HIGH_GAMMA = DefaultPairConfig.GAMMA * MAX_GAMMA_CHANGE;

    function _expectedPayout(bool isToken0, uint256 lpAmount) internal view returns (uint256 payout_) {
        uint256 supply = _supply();
        (uint256 numerator, uint256 denominator) = (lpAmount, supply);
        if (lpAmount < supply - _lock()) {
            (,, uint24 burnFeePips) = views.getFeesPips();
            (numerator, denominator) = (lpAmount * (PIPS - burnFeePips), supply * PIPS);
        }
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 principal = uint256(l.pricingReserve).fullMulDiv(numerator, denominator);
        uint256 claim = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY).fullMulDiv(numerator, denominator);
        payout_ = FixedPointMathLib.max(claim, principal);
    }

    function _pricesAt(uint256 gamma) internal view returns (bool ok_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        (uint64 ann,, uint256 priceScale,,,) = views.getCurveParams();
        (, ok_) = CryptoSwapMath._tryGetD(ann, gamma, r0, r1 * priceScale / WAD);
    }

    function _rampTo(uint256 ann, uint256 gamma) internal {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        factory.rampAGamma(uint64(ann), uint64(gamma), uint64(vm.getBlockTimestamp() + MIN_RAMP_TIME), _pairs());
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME + 1);
    }

    function _drainToken1UnderTheRampedFloor() internal {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        (uint256 r0,) = views.getReserves();
        uint256 chunk = r0 / 2;
        for (uint256 i; i < 96 && _pricesAt(HIGH_GAMMA) && chunk >= 1e18; ++i) {
            if (!_swap(true, chunk)) chunk /= 2;
        }
        assertTrue(_pricesAt(DefaultPairConfig.GAMMA), "the one-sided pool still prices at the default gamma");
        assertFalse(_pricesAt(HIGH_GAMMA), "and lies under the floor of the ramped gamma");
    }

    function _assertEveryBurnRefusedImpaired(uint256 balance) internal {
        uint256[3] memory amounts = [uint256(1), balance / 100, balance];
        for (uint256 i; i < amounts.length; ++i) {
            vm.prank(lp);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairImpairedBurn.selector);
            pair.burn(amounts[i], lp);
        }
        assertEq(_lpBalance(lp), balance, "every refused burn keeps the LP's position");
    }

    function test_burn_refusedImpairedOnTheOutOfRatioCurveAGammaRampCommits_andPassesOnceRampedBack() public {
        _deployPair(18, 18, 1_000_000e18, 1_000_000e18);
        _drainToken1UnderTheRampedFloor();
        assertEq(uint256(_status()), uint256(PRICED), "the drained pool is priced before the ramp");

        _rampTo(DefaultPairConfig.ANN, HIGH_GAMMA);
        assertEq(uint256(_status()), uint256(OUT_OF_RATIO), "the ramp leaves the committed curve out of ratio");
        uint256 balance = _lpBalance(lp);
        _assertEveryBurnRefusedImpaired(balance);

        _rampTo(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        assertEq(uint256(_status()), uint256(PRICED), "the ramp back prices the curve again");
        uint256 lpAmount = balance / 100;
        uint256 expected0 = _expectedPayout(true, lpAmount);
        uint256 expected1 = _expectedPayout(false, lpAmount);
        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(lpAmount, lp);
        assertEq(amount0, expected0, "the healed exit pays token0 pro rata");
        assertEq(amount1, expected1, "the healed exit pays token1 pro rata");
        assertGt(amount1, 0, "the drained side pays too");
    }

    function test_burn_aNonLastLpExitsWholeFromACommittedOutOfBoundsCurve() public {
        _deployPair(18, 18, 1e18, 1e18);
        IERC20 lpToken = lpOf(address(pair));
        vm.startPrank(lp);
        lpToken.transfer(newcomer, 1e8);
        lpToken.transfer(trader, 1e8);
        vm.stopPrank();
        uint256 balance = _lpBalance(lp);
        vm.prank(lp);
        pair.burn(balance, lp);
        assertEq(uint256(_status()), uint256(OUT_OF_BOUNDS), "the shrink commits a dust-scale curve");

        uint256 stake = _lpBalance(newcomer);
        assertLt(stake, _supply() - _lock(), "another LP stays behind the newcomer");
        uint256 expected0 = _expectedPayout(true, stake);
        uint256 expected1 = _expectedPayout(false, stake);
        assertGt(expected0, 0, "the stake is worth token0");
        assertGt(expected1, 0, "the stake is worth token1");

        vm.prank(newcomer);
        (uint128 amount0, uint128 amount1) = pair.burn(stake, newcomer);
        assertEq(amount0, expected0, "the exit pays its token0 share");
        assertEq(amount1, expected1, "the exit pays its token1 share");
        assertEq(_lpBalance(newcomer), 0, "the whole stake is burned");
        assertGt(_lpBalance(trader), 0, "the other LP still holds shares");
    }
}
