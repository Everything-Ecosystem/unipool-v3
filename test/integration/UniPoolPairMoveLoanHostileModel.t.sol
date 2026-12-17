// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockCapacityModelReverting, MockCapacityModelZero } from "./UniPoolPairCapacityModel.t.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairMoveLoanHostileModelTest is UniPoolPairMoveLoanTickFixture {
    int24 internal constant STEP = 3;

    function _setModel(ICapacityModel model) internal {
        factory.setCapacityModel(address(model), _only());
    }

    function _zeroRefusal(int24 dest) internal pure returns (bytes memory err_) {
        err_ = abi.encodeWithSelector(
            IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, false, dest, AMOUNT, uint256(0)
        );
    }

    function _repayInFull(address who, LoanId id) internal returns (bool success_) {
        LoanInfo memory loan = _v().getLoan(id);
        token1.mint(who, 2 * uint256(loan.amount));
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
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

    function _assertRepayCloses(LoanId id, uint128 collateral, string memory label) internal {
        uint256 balance0 = token0.balanceOf(alice);
        assertTrue(_repayInFull(alice, id), string.concat(label, ": the repay reported a liquidation"));
        assertFalse(_v().getIsLoanActive(id), string.concat(label, ": the loan is still open"));
        assertEq(token0.balanceOf(alice) - balance0, collateral, string.concat(label, ": the collateral came back"));
        _check(label);
    }

    function test_moveLoanTick_revertingModel_refusesBothDirectionsAndRepayStillCloses() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;
        _setModel(new MockCapacityModelReverting());

        vm.prank(alice);
        vm.expectRevert(MockCapacityModelReverting.MockCapacityModelBroken.selector);
        pair.moveLoanTick(_params(id, tick + STEP));

        vm.prank(alice);
        vm.expectRevert(MockCapacityModelReverting.MockCapacityModelBroken.selector);
        pair.moveLoanTick(_params(id, tick - STEP));

        _assertRepayCloses(id, collateral, "reverting model");
    }

    function test_moveLoanTick_zeroModel_refusesBothDirectionsTypedAndRepayStillCloses() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;
        _setModel(new MockCapacityModelZero());

        vm.prank(alice);
        vm.expectRevert(_zeroRefusal(tick + STEP));
        pair.moveLoanTick(_params(id, tick + STEP));

        vm.prank(alice);
        vm.expectRevert(_zeroRefusal(tick - STEP));
        pair.moveLoanTick(_params(id, tick - STEP));

        _assertRepayCloses(id, collateral, "zero model");
    }

    function test_moveLoanTick_hostileModelReplaced_movesBothWaysAgain() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;
        ICapacityModel curve = _v().getCapacityModel();
        ICapacityModel[2] memory hostile =
            [ICapacityModel(new MockCapacityModelReverting()), new MockCapacityModelZero()];
        bytes[2] memory refusals = [
            abi.encodeWithSelector(MockCapacityModelReverting.MockCapacityModelBroken.selector),
            _zeroRefusal(tick + STEP)
        ];

        for (uint256 i; i < hostile.length; ++i) {
            uint256 snap = vm.snapshotState();
            _setModel(hostile[i]);
            vm.prank(alice);
            vm.expectRevert(refusals[i]);
            pair.moveLoanTick(_params(id, tick + STEP));

            _setModel(curve);
            _move(alice, id, tick + STEP);
            assertEq(_v().getLoan(id).tick, tick + STEP, "the restored model admits the move up");
            _move(alice, id, tick - STEP);
            assertEq(_v().getLoan(id).tick, tick - STEP, "the restored model admits the move down");
            _check("model restored");
            vm.revertToState(snap);
        }
    }

    function test_lendUnlendAndTransferLoan_underAHostileModel_stayOpen() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        ICapacityModel[2] memory hostile =
            [ICapacityModel(new MockCapacityModelReverting()), new MockCapacityModelZero()];

        for (uint256 i; i < hostile.length; ++i) {
            uint256 snap = vm.snapshotState();
            _setModel(hostile[i]);

            vm.prank(alice);
            pair.lendCollateral(id);
            assertTrue(_v().getLoan(id).isLent, "lendCollateral stays open");

            vm.prank(alice);
            pair.unlendCollateral(id);
            assertFalse(_v().getLoan(id).isLent, "unlendCollateral stays open");

            vm.prank(alice);
            pair.transferLoan(id, bob);
            assertEq(_v().getLoan(id).owner, bob, "transferLoan stays open");

            assertEq(_v().getLoan(id).collateral, collateral, "the round trip kept the collateral");
            assertTrue(_repayInFull(bob, id), "the transferred loan repays");
            assertFalse(_v().getIsLoanActive(id), "the transferred loan closes");
            assertEq(token0.balanceOf(bob), collateral, "the new owner got the collateral back");
            _check("hostile model exits");
            vm.revertToState(snap);
        }
    }
}
