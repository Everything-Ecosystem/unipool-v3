// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { UniPoolRouterForkFixture } from "./UniPoolRouterForkFixture.sol";
import { ForkRoutes } from "./fixtures/ForkRoutes.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;

contract UniPoolPairMoveLoanTickForkTest is UniPoolRouterForkFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;

    function test_moveLoanTick_onBase_addsThenFreesMarginOnAWethUsdcLoan() public {
        LoanId loanId = _openLoan();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        LoanInfo memory before = pair.getLoan(loanId);
        uint256 traderWeth = IERC20(WETH).balanceOf(trader);
        uint256 pairWeth = IERC20(WETH).balanceOf(address(pair));

        vm.startPrank(trader, trader);
        IERC20(WETH).approve(address(pair), type(uint256).max);
        uint128 up = pair.moveLoanTick(_params(loanId, before.tick + 12, address(0), ""));
        uint128 down = pair.moveLoanTick(_params(loanId, before.tick - 6, address(0), ""));
        vm.stopPrank();

        LoanInfo memory loan = pair.getLoan(loanId);
        assertGt(up, before.collateral, "a higher tick holds more WETH");
        assertLt(down, before.collateral, "a lower tick holds less WETH");
        assertEq(loan.tick, before.tick - 6, "the loan sits on the last tick");
        assertEq(loan.amount, before.amount, "the USDC principal is untouched");
        assertEq(loan.scaledDebt, before.scaledDebt, "the scaled debt is untouched");
        assertEq(IERC20(WETH).balanceOf(trader), traderWeth + before.collateral - down, "the wallet nets the moves");
        assertEq(IERC20(WETH).balanceOf(address(pair)), pairWeth + down - before.collateral, "so does the pair");
        assertApproxEqRel(down, _coverage(loanId), 1e9, "(1 + penalty) x debt at the trigger price, 6/18 decimals");
        _assertPairNotShort();
    }

    function test_moveLoanTick_onBase_throughTheRouterWithAPermit2TopUp() public {
        LoanId loanId = _openLoan();
        LoanInfo memory before = pair.getLoan(loanId);
        int24 dest = before.tick + 15;
        deal(WETH, trader, IERC20(WETH).balanceOf(trader) + 5 ether);
        uint256 traderWeth = IERC20(WETH).balanceOf(trader);

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _permitInput(WETH, 5 ether);
        inputs[1] = _executeForInput(
            _params(loanId, dest, address(0), abi.encode(IUniPoolModule.PaymentType.Permit2, trader))
        );

        vm.prank(trader, trader);
        LoanBook.routerExecute(router, abi.encodePacked(PERMIT, EXECUTE_FOR), inputs);

        LoanInfo memory loan = pair.getLoan(loanId);
        assertEq(loan.tick, dest, "the loan moved up");
        assertEq(traderWeth - IERC20(WETH).balanceOf(trader), loan.collateral - before.collateral, "Permit2 pulled it");
        _assertRouterEmpty();
        _assertPairNotShort();
    }

    function test_moveLoanTick_onBase_gasAgainstTheMorphoRoll() public {
        LoanId loanId = _openLoan();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        int24 dest = pair.getLoan(loanId).tick + 20;
        deal(WETH, trader, IERC20(WETH).balanceOf(trader) + 10 ether);
        uint256 snap = vm.snapshotState();

        (uint256 rollGas, uint256 rollBytes) = _rollThroughMorpho(loanId, dest);
        LoanInfo memory rolled = pair.getLoan(OwnedLoans.ids(pair, trader)[0]);
        assertEq(rolled.tick, dest, "the roll reopened on the destination");
        vm.revertToState(snap);
        (uint256 moveGas, uint256 moveBytes) = _moveDirect(loanId, dest);

        console2.log("Base fork, Morpho-flash roll +20 ticks: gas", rollGas);
        console2.log("  calldata bytes", rollBytes);
        console2.log("Base fork, moveLoanTick +20 ticks: gas", moveGas);
        console2.log("  calldata bytes", moveBytes);
        assertLt(moveGas, rollGas, "the move is cheaper than the roll");
        assertEq(pair.getLoan(loanId).tick, dest, "the move kept the loan and its id");
    }

    function _rollThroughMorpho(LoanId loanId, int24 dest) internal returns (uint256 gas_, uint256 calldataBytes_) {
        LoanInfo memory loan = pair.getLoan(loanId);
        uint256 debt =
            uint256(loan.scaledDebt).fullMulDivUp(pair.previewInterestMultiplier1(vm.getBlockTimestamp()), RAY);
        Delegation memory delegation = _delegation(_repayAction(loanId, loan.amount));
        bytes[] memory sub = new bytes[](2);
        sub[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
        sub[1] = _borrowInput(uint128(debt), dest);
        bytes[] memory roll = new bytes[](5);
        roll[0] = _permitInput(WETH, 10 ether);
        roll[1] = _pullInput(WETH, 10 ether);
        roll[2] = _flashInput(MORPHO, debt, abi.encodePacked(EXECUTE_FOR, BORROW), sub);
        roll[3] = _sweepInput(WETH);
        roll[4] = _sweepInput(USDC);
        bytes memory commands = abi.encodePacked(PERMIT, PULL, FLASH, SWEEP, SWEEP);
        calldataBytes_ = abi.encodeWithSignature("execute(bytes,bytes[])", commands, roll).length;

        vm.prank(trader, trader);
        uint256 g0 = gasleft();
        LoanBook.routerExecute(router, commands, roll);
        gas_ = g0 - gasleft();
    }

    function _moveDirect(LoanId loanId, int24 dest) internal returns (uint256 gas_, uint256 calldataBytes_) {
        MoveLoanTickParams memory params = _params(loanId, dest, address(0), "");
        calldataBytes_ =
        abi.encodeCall(IUniPoolPairCore.moveLoanTick, (params, LoanBook.batchOf(address(pair), params.loanId))).length;
        vm.startPrank(trader, trader);
        IERC20(WETH).approve(address(pair), type(uint256).max);
        uint256 g0 = gasleft();
        pair.moveLoanTick(params);
        gas_ = g0 - gasleft();
        vm.stopPrank();
    }

    function _openLoan() internal returns (LoanId loanId_) {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({
            amountOut: ForkRoutes.DEBT, liquidationTick: _liquidationTick(), maxCollateralIn: type(uint128).max
        });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: false, loanParams: loanParams, owner: trader, to: trader, callbackData: ""
        });
        deal(WETH, trader, 10 ether);
        vm.startPrank(trader, trader);
        IERC20(WETH).approve(address(pair), type(uint256).max);
        (LoanId[] memory ids,) = pair.borrowTracked(params);
        IERC20(WETH).approve(address(pair), 0);
        vm.stopPrank();
        loanId_ = ids[0];
    }

    function _params(LoanId loanId, int24 tick, address to, bytes memory callbackData)
        internal
        pure
        returns (MoveLoanTickParams memory params_)
    {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: to, callbackData: callbackData
        });
    }

    function _coverage(LoanId loanId) internal view returns (uint256 required_) {
        LoanInfo memory loan = pair.getLoan(loanId);
        uint256 m = pair.getInterestMultiplier1();
        uint256 debt = uint256(loan.scaledDebt).fullMulDivUp(m, RAY);
        uint256 price = pair.calcPriceAtTick(loan.tick, m, RAY, true);
        required_ = debt.fullMulDivUp(price * (BPS + pair.getLiquidationPenaltyBps()) * 1e12, 1e18 * BPS);
    }

    function _executeForInput(MoveLoanTickParams memory params) internal view returns (bytes memory input_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
        Delegation memory delegation = _delegation(actions);
        input_ =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
    }

    function _repayAction(LoanId loanId, uint128 amount) internal view returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(router),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: true,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.Transfer, address(router))
                })
            )
        });
    }

    function _delegation(Action[] memory actions) internal view returns (Delegation memory delegation_) {
        delegation_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderKey, pair.hashDelegation(trader, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }
}
