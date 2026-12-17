// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { Action, BorrowParams, Delegation, LoanId, LoanInfo, MoveLoanTickParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolRouterMoveLoanTickRecipesTest is UniPoolRouterFixture {
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint128 internal constant DEBT = 10_000e18;

    address internal user;
    uint256 internal userKey;
    LoanId internal loanId;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        (user, userKey) = makeAddrAndKey("user");
        p = IUniPoolPair(address(pair));
        token1.mint(user, 1_000_000e18);
        vm.startPrank(user);
        token1.approve(address(permit2), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        BorrowParams memory bp = _buildToken0Borrow(user, DEBT, 40);
        vm.prank(user);
        (loanId,) = p.borrowTracked(bp);
    }

    function test_executeFor_moveLoanTick_addsMarginFromTheWalletThroughPermit2() public {
        LoanInfo memory before = p.getLoan(loanId);
        MoveLoanTickParams memory params =
            _params(before.tick + 15, address(0), abi.encode(IUniPoolModule.PaymentType.Permit2, user));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _executeForInput(params);
        uint256 wallet = token1.balanceOf(user);

        vm.prank(user);
        LoanBook.routerExecute(router, EXECUTE_FOR, inputs);

        LoanInfo memory loan = p.getLoan(loanId);
        assertEq(loan.tick, before.tick + 15, "the loan moved up");
        assertEq(wallet - token1.balanceOf(user), loan.collateral - before.collateral, "the wallet paid the top-up");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps nothing");
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_executeFor_moveLoanTick_addsMarginFromAPriorPull() public {
        LoanInfo memory before = p.getLoan(loanId);
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        uint128 required = p.moveLoanTick(_params(before.tick + 15, address(0), ""));
        vm.revertToState(snap);
        uint160 topUp = uint160(required - before.collateral);
        MoveLoanTickParams memory params =
            _params(before.tick + 15, address(0), abi.encode(IUniPoolModule.PaymentType.Transfer, address(router)));
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, topUp + 1e18);
        inputs[1] = _executeForInput(params);
        inputs[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        uint256 wallet = token1.balanceOf(user);

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(PULL, EXECUTE_FOR, SWEEP), inputs);

        assertEq(p.getLoan(loanId).collateral, required, "the loan holds the destination's collateral");
        assertEq(wallet - token1.balanceOf(user), topUp, "the surplus of the pull was swept back");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps nothing");
    }

    function test_executeFor_moveLoanTick_freesMarginToTheUser() public {
        LoanInfo memory before = p.getLoan(loanId);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _executeForInput(_params(before.tick - 20, user, ""));
        uint256 wallet = token1.balanceOf(user);

        vm.prank(user);
        LoanBook.routerExecute(router, EXECUTE_FOR, inputs);

        LoanInfo memory loan = p.getLoan(loanId);
        assertEq(loan.tick, before.tick - 20, "the loan moved down");
        assertEq(token1.balanceOf(user) - wallet, before.collateral - loan.collateral, "the user got the margin");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps nothing");
    }

    function test_executeFor_moveLoanTick_freesMarginIntoASwap() public {
        LoanInfo memory before = p.getLoan(loanId);
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        uint128 kept = p.moveLoanTick(_params(before.tick - 20, address(0), ""));
        vm.revertToState(snap);
        uint128 freed = before.collateral - kept;
        address[] memory path = _path(address(token1), address(token0));
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _executeForInput(_params(before.tick - 20, address(router), ""));
        inputs[1] =
            abi.encode(freed, uint128(0), path, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer);
        inputs[2] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        uint256 wallet0 = token0.balanceOf(user);

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(EXECUTE_FOR, SWAP_IN, SWEEP), inputs);

        assertEq(p.getLoan(loanId).collateral, kept, "the loan kept the destination's collateral");
        assertGt(token0.balanceOf(user), wallet0, "the freed margin reached the user as the other token");
        assertEq(token0.balanceOf(address(router)), 0, "the router keeps no token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps no token1");
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_executeFor_moveLoanTick_delegationNotPinnedToTheRouter_reverts() public {
        Delegation memory delegation = _delegation(_params(p.getLoan(loanId).tick + 5, address(0), ""));
        delegation.executor = address(0);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));

        vm.prank(user);
        vm.expectRevert(IUniPoolRouter.RouterInvalidExecutor.selector);
        LoanBook.routerExecute(router, EXECUTE_FOR, inputs);
    }

    function _params(int24 tick, address to, bytes memory callbackData)
        internal
        view
        returns (MoveLoanTickParams memory params_)
    {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: to, callbackData: callbackData
        });
    }

    function _delegation(MoveLoanTickParams memory params) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
        delegation_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _executeForInput(MoveLoanTickParams memory params) internal view returns (bytes memory input_) {
        Delegation memory delegation = _delegation(params);
        input_ =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, p.hashDelegation(user, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }
}
