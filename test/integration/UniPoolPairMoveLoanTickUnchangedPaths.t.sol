// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, Delegation, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairMoveLoanTickUnchangedPathsTest is UniPoolPairMoveLoanTickFixture {
    uint256 internal constant SIGNER_PK = 0x5A3E71C4;

    address internal keeper = address(0x6EE9E9);

    function _expectUnchanged(address who, LoanId id, int24 tick) internal {
        vm.prank(who);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanTickUnchanged.selector);
        pair.moveLoanTick(_params(id, tick));
    }

    function _assertStillAt(LoanId id, LoanInfo memory held) internal view {
        LoanInfo memory loan = _v().getLoan(id);
        assertEq(loan.tick, held.tick, "the refused move left the loan on its tick");
        assertEq(loan.collateral, held.collateral, "the refused move left the collateral");
        assertEq(loan.tickVersion, held.tickVersion, "the refused move left the tick version");
    }

    function test_moveLoanTick_toTheTickAnEarlierMoveLeftItOn_isRefusedUnchanged_andItsBirthTickIsNot() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 birth = _v().getLoan(id).tick;
        _move(alice, id, birth + 7);
        LoanInfo memory moved = _v().getLoan(id);

        _expectUnchanged(alice, id, birth + 7);

        _assertStillAt(id, moved);
        _move(alice, id, birth);
        assertEq(_v().getLoan(id).tick, birth, "the loan moves back to the tick it was born on");
    }

    function test_moveLoanTick_aToken0LoanToItsOwnTick_isRefusedUnchanged() public {
        (LoanId id,) = _openToken0Loan(alice, AMOUNT, 10);
        LoanInfo memory held = _v().getLoan(id);
        assertTrue(held.isToken0, "setup: a token0 loan");

        _expectUnchanged(alice, id, held.tick);

        _assertStillAt(id, held);
    }

    function test_moveLoanTick_sameTick_isRefusedUnchangedUnderTheUpPause_andAnswersToTheDownBit() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        LoanInfo memory held = _v().getLoan(id);

        factory.pause(Constants.PAUSE_MOVE_LOAN_UP, _only());
        _expectUnchanged(alice, id, held.tick);

        factory.unpause(Constants.PAUSE_MOVE_LOAN_UP, _only());
        factory.pause(Constants.PAUSE_MOVE_LOAN_DOWN, _only());
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_MOVE_LOAN_DOWN)
        );
        pair.moveLoanTick(_params(id, held.tick));

        _assertStillAt(id, held);
    }

    function test_executeFor_aSignedMoveToTheLoansOwnTick_isRefusedUnchanged() public {
        address signer = vm.addr(SIGNER_PK);
        (LoanId id,) = _openToken1Loan(signer, AMOUNT, 10);
        LoanInfo memory held = _v().getLoan(id);
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(_params(id, held.tick))
        });
        Delegation memory d = Delegation({
            actions: actions,
            executor: keeper,
            nonce: 3,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _v().hashDelegation(signer, d));
        bytes[] memory batches = LoanBook.batchesFor(address(pair), d);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanTickUnchanged.selector);
        pair.executeFor(signer, d, abi.encodePacked(r, s, v), batches);

        _assertStillAt(id, held);
        assertEq(_v().getNonceBitmap(signer, 0), 0, "the refused delegation consumed no nonce");
    }
}
