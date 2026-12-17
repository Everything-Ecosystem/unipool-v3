// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";

contract UniPoolPairForceRepegMovesNoReserveTest is UniPoolPairPriceSurfaceFixture {
    using FixedPointMathLib for uint256;

    struct Forced {
        uint256 priceScaleOld;
        uint256 priceScaleNew;
        uint256 priceOracle;
        uint256 invariantD;
        uint256 virtualPrice;
        uint256 xcpProfit;
        uint256 valueLost;
    }

    struct Burn {
        uint128 tenth0;
        uint128 tenth1;
        uint128 all0;
        uint128 all1;
    }

    function _burnOutcome(uint256 lpAmount) internal returns (uint128 out0_, uint128 out1_) {
        uint256 snapshot = vm.snapshotState();
        vm.prank(lp);
        (out0_, out1_) = views.burn(lpAmount, lp);
        vm.revertToState(snapshot);
    }

    function _burnOutcomes() internal returns (Burn memory burn_) {
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        (burn_.tenth0, burn_.tenth1) = _burnOutcome(lpBalance / 10);
        (burn_.all0, burn_.all1) = _burnOutcome(lpBalance);
        assertGt(burn_.tenth0, 0);
        assertGt(burn_.tenth1, 0);
    }

    function _accruedVirtualPrice() internal view returns (uint256 virtualPrice_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) = views.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        uint256 d = CryptoSwapMath._getD(
            ann, gamma, reserve0 * precision0, (reserve1 * precision1).fullMulDiv(priceScale, WAD)
        );
        virtualPrice_ = WAD * CryptoSwapMath._getXcp(d, priceScale) / views.getLPSupply() + 1;
    }

    function _force() internal returns (Forced memory forced_) {
        vm.recordLogs();
        bool[] memory committed = factory.forceRepeg(_pairs());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(committed[0], "the forced step committed");
        assertEq(_count(logs, IUniPoolPairCore.RepegForced.selector), 1, "one forced step is announced");
        assertEq(_count(logs, IUniPoolPairCore.RepegCommitted.selector), 0, "a forced step is not a gated one");
        (, uint256 at) = _first(logs, IUniPoolPairCore.RepegForced.selector);
        assertEq(logs[at].topics.length, 1, "no field is indexed");
        assertEq(logs[at].data.length, 7 * 32, "seven words");
        forced_ = abi.decode(logs[at].data, (Forced));
    }

    function _assertTheEventIsTheCommittedState(Forced memory forced, Surface memory before) internal view {
        Surface memory after_ = _surface();
        assertEq(forced.priceScaleOld, before.priceScale, "the scale the step left");
        assertEq(forced.priceScaleNew, after_.priceScale, "the scale the step committed");
        assertTrue(after_.priceScale != before.priceScale, "the step moved the scale");
        assertEq(forced.priceOracle, after_.priceOracle, "the oracle the step chased");
        assertEq(forced.invariantD, after_.invariantD, "the invariant at the new scale");
        assertEq(forced.virtualPrice, after_.virtualPrice, "the virtual price at the new scale");
        assertEq(forced.xcpProfit, after_.xcpProfit, "the profit tracker");
        assertEq(after_.lastStepTimestamp, vm.getBlockTimestamp(), "the forced step is dated");
        assertEq(after_.priceTimestamp, vm.getBlockTimestamp(), "the oracle clock is stamped");
        uint256 ahead = after_.priceOracle > before.priceScale ? 1 : 0;
        assertEq(after_.priceScale > before.priceScale ? 1 : 0, ahead, "the step moved toward the oracle");
    }

    function _assertNoReserveMoved(Surface memory before, uint256[3] memory balances, Burn memory burnBefore) internal {
        Surface memory after_ = _surface();
        assertEq(after_.reserve0, before.reserve0, "the forced step moved token0's reserve");
        assertEq(after_.reserve1, before.reserve1, "the forced step moved token1's reserve");
        assertEq(token0.balanceOf(address(pair)), balances[0], "the forced step moved token0");
        assertEq(token1.balanceOf(address(pair)), balances[1], "the forced step moved token1");
        assertEq(views.getLPSupply(), balances[2], "the forced step moved the LP supply");
        Burn memory burnAfter = _burnOutcomes();
        assertEq(burnAfter.tenth0, burnBefore.tenth0, "a tenth of the position burns to another token0 amount");
        assertEq(burnAfter.tenth1, burnBefore.tenth1, "a tenth of the position burns to another token1 amount");
        assertEq(burnAfter.all0, burnBefore.all0, "the whole position burns to another token0 amount");
        assertEq(burnAfter.all1, burnBefore.all1, "the whole position burns to another token1 amount");
    }

    function test_factoryForceRepeg_movesNoReserveAndBooksExactlyTheVirtualPriceDrop() public {
        _driftPastTheFeeFundedRepeg();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        RepegPreview memory v = _preview();
        assertTrue(v.available && !v.gatePassed, "the drift left a step the fees do not fund");
        Surface memory before = _surface();
        uint256 accrued = _accruedVirtualPrice();
        assertApproxEqAbs(before.virtualPrice, accrued, 1, "the stored virtual price is the reserves' own");
        uint256[3] memory balances =
            [token0.balanceOf(address(pair)), token1.balanceOf(address(pair)), views.getLPSupply()];
        Burn memory burnBefore = _burnOutcomes();

        Forced memory forced = _force();

        _assertTheEventIsTheCommittedState(forced, before);
        assertEq(forced.priceScaleNew, v.candidate, "the previewed scale");
        assertEq(forced.virtualPrice, v.virtualPrice, "the previewed virtual price");
        assertLt(forced.virtualPrice, before.virtualPrice, "the unfunded step costs the LPs");
        assertEq(
            forced.valueLost,
            (accrued - forced.virtualPrice) * balances[2] / WAD,
            "the announced loss is the virtual price drop on the LP supply"
        );
        assertGt(forced.valueLost, 0);
        assertEq(forced.valueLost, v.valueLost, "the previewed loss");
        assertEq(
            forced.xcpProfit,
            before.xcpProfit.fullMulDiv(accrued, before.virtualPrice),
            "a forced step spends none of the profit tracker"
        );
        _assertNoReserveMoved(before, balances, burnBefore);
    }

    function test_factoryForceRepeg_onAStepThatRaisesTheVirtualPriceMovesNoReserveAndBooksNoLoss() public {
        pair.seedStarvedRepeg(8000, 100);
        Surface memory before = _surface();
        uint256[3] memory balances =
            [token0.balanceOf(address(pair)), token1.balanceOf(address(pair)), views.getLPSupply()];
        Burn memory burnBefore = _burnOutcomes();
        RepegPreview memory v = _preview();
        assertTrue(v.available && !v.gatePassed, "the seeded profit tracker starves the step");
        assertEq(v.valueLost, 0, "the preview announces a loss");

        Forced memory forced = _force();

        _assertTheEventIsTheCommittedState(forced, before);
        assertEq(forced.priceScaleNew, v.candidate, "the previewed scale");
        assertLt(forced.priceScaleNew, before.priceScale, "the step follows the oracle down");
        assertGe(forced.virtualPrice, before.virtualPrice, "the step lowered the virtual price");
        assertEq(forced.valueLost, 0, "a step that raises the virtual price costs nothing");
        _assertNoReserveMoved(before, balances, burnBefore);
    }
}
