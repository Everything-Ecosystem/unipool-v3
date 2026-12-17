// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "./UniPoolPairOutOfRatioTerminal.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairMoveLoanUnpriceableCurveTest is UniPoolPairMoveLoanTickFixture {
    uint8 internal constant OUT_OF_RATIO = 1;
    int24 internal constant STEP = 3;

    function _drainOtherSide(bool loanIsToken0) internal {
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairDrainHarness()));
        UniPoolPairDrainHarness(address(pair)).drainPricingReserve(!loanIsToken0);
        assertEq(_v().getCurveStatus(), OUT_OF_RATIO, "setup: the drained curve is out of ratio");
    }

    function _repayInFull(address who, LoanId id) internal returns (bool success_) {
        LoanInfo memory loan = _v().getLoan(id);
        MockERC20 debt = loan.isToken0 ? token0 : token1;
        debt.mint(who, 2 * uint256(loan.amount));
        vm.startPrank(who);
        debt.approve(address(pair), type(uint256).max);
        (success_,) = pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _assertRefusedBothWaysThenRepaid(LoanId id, uint128 collateral) internal {
        LoanInfo memory before = _v().getLoan(id);
        MockERC20 collateralToken = before.isToken0 ? token1 : token0;
        uint256 balance = collateralToken.balanceOf(alice);

        vm.prank(alice);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.moveLoanTick(_params(id, before.tick + STEP));

        vm.prank(alice);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.moveLoanTick(_params(id, before.tick - STEP));

        assertTrue(_repayInFull(alice, id), "the repay reported a liquidation");
        assertFalse(_v().getIsLoanActive(id), "the full repay closed the loan");
        assertEq(collateralToken.balanceOf(alice) - balance, collateral, "the full repay returned the collateral");
    }

    function test_moveLoanTick_token1LoanOnAnOutOfRatioCurve_refusesBothDirectionsAndRepayStillCloses() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        _drainOtherSide(false);

        _assertRefusedBothWaysThenRepaid(id, collateral);
    }

    function test_moveLoanTick_token0LoanOnAnOutOfRatioCurve_refusesBothDirectionsAndRepayStillCloses() public {
        (LoanId id, uint128 collateral) = _openToken0Loan(alice, AMOUNT, 10);
        _drainOtherSide(true);

        _assertRefusedBothWaysThenRepaid(id, collateral);
    }
}
