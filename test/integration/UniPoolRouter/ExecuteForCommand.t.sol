// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { Action, Delegation, LoanId, RepayParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolRouterExecuteForCommandTest is UniPoolRouterFixture {
    bytes internal constant EXECUTE_FOR_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant TOLERANT_COMMAND =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)) | Commands.FLAG_ALLOW_REVERT);
    uint128 internal constant BORROW_AMOUNT = 5000e18;

    bytes[] internal inputs = new bytes[](1);

    address internal alice;
    uint256 internal aliceKey;
    address internal mallory;
    LoanId internal loanId;

    function setUp() public override {
        super.setUp();
        (alice, aliceKey) = makeAddrAndKey("alice");
        mallory = makeAddr("mallory");
        loanId = _openToken0Loan(alice, BORROW_AMOUNT, 6);
        token0.mint(alice, 100_000e18);
        vm.prank(alice);
        token0.approve(address(router), type(uint256).max);
    }

    function test_executeFor_ownerClosesTheirLoanThroughTheRouter() public {
        Delegation memory d = _closeDelegation(alice);
        inputs[0] = abi.encode(address(pair), d, _sign(aliceKey, d), LoanBook.batchesFor(address(pair), d));
        uint256 collateral = IUniPoolPair(address(pair)).getLoan(loanId).collateral;
        uint256 aliceToken0Before = token0.balanceOf(alice);
        uint256 aliceToken1Before = token1.balanceOf(alice);

        vm.prank(alice);
        LoanBook.routerExecute(router, EXECUTE_FOR_COMMAND, inputs);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), alice), 0, "loan closed");
        assertEq(token1.balanceOf(alice) - aliceToken1Before, collateral, "alice received her collateral");
        assertEq(aliceToken0Before - token0.balanceOf(alice), BORROW_AMOUNT, "alice paid the same-block debt");
        assertEq(token0.balanceOf(address(router)), 0, "router token0 after");
        assertEq(token1.balanceOf(address(router)), 0, "router token1 after");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(alice, 0), 1, "the delegation's nonce is consumed");
    }

    function test_executeFor_strangerCannotRunTheOwnersDelegation() public {
        Delegation memory d = _closeDelegation(alice);
        inputs[0] = abi.encode(address(pair), d, _sign(aliceKey, d), LoanBook.batchesFor(address(pair), d));

        vm.prank(mallory);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterExecutionFailed.selector,
                0,
                abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairUnauthorized.selector)
            )
        );
        LoanBook.routerExecute(router, EXECUTE_FOR_COMMAND, inputs);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), alice), 1, "alice's loan is untouched");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(alice, 0), 0, "alice's nonce is untouched");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(mallory, 0), 0, "the failed attempt left no nonce");
    }

    function test_executeFor_strangerAttempt_isToleratedUnderTheAllowRevertFlag() public {
        Delegation memory d = _closeDelegation(alice);
        inputs[0] = abi.encode(address(pair), d, _sign(aliceKey, d), LoanBook.batchesFor(address(pair), d));

        vm.prank(mallory);
        LoanBook.routerExecute(router, TOLERANT_COMMAND, inputs);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), alice), 1, "alice's loan is untouched");
    }

    function _closeDelegation(address to) internal view returns (Delegation memory d_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: BORROW_AMOUNT,
                    to: to,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.TransferFrom, alice)
                })
            )
        });
        d_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(uint256 key, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, IUniPoolPair(address(pair)).hashDelegation(vm.addr(key), d));
        sig_ = abi.encodePacked(r, s, v);
    }
}
