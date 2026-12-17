// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairBorrow as Borrow } from "../../../src/libraries/UniPoolPairBorrow.sol";
import { UniPoolPairSwap as Swap } from "../../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract BorrowCostFloorHarness {
    function seed(uint128 pricingReserve) external {
        Utils._getMainStorage().token1.pricingReserve = pricingReserve;
    }

    function covers(uint128 borrowed, uint256 solvedD, bool strict) external view returns (bool covered_) {
        Swap.SwapInfo memory swapInfo;
        swapInfo.curve.reserve0 = 1000;
        swapInfo.curve.reserve1 = 1000;
        covered_ = Borrow._coversBorrowCost(swapInfo, borrowed, type(uint128).max, solvedD, strict);
    }
}

contract BorrowCostFloorTest is Test {
    BorrowCostFloorHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        harness = new BorrowCostFloorHarness();
        harness.seed(1e22);
    }

    function test_coversBorrowCost_aDebtPastTheCurveBalance_refusesWithoutReverting() public view {
        assertFalse(harness.covers(1e18, 1, false), "a quote past the curve's balance refuses");
    }

    function test_coversBorrowCost_anUnpricedCurve_refusesWithoutReverting() public view {
        assertFalse(harness.covers(1e18, 0, false), "a curve that did not price refuses");
    }

    function test_coversBorrowCost_strict_revertsWithTheQuotesError() public {
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        harness.covers(1e18, 1, true);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        harness.covers(1e18, 0, true);
    }

    function test_coversBorrowCost_aDebtAtTheReserve_refusesOrRevertsWhenStrict() public {
        harness.seed(1e18);

        assertFalse(harness.covers(1e18, 1, false), "a debt at the reserve refuses");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        harness.covers(1e18, 1, true);
    }
}
