// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanParams,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract PaymentTypeNoneTest is UniPoolRouterFixture {
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_OUT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));
    bytes internal constant SWAP_IN_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED)));
    bytes internal constant SWAP_OUT_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED)));
    bytes internal constant ADD = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
    bytes internal constant REMOVE = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));

    IUniPoolModule.PaymentType internal constant NONE = IUniPoolModule.PaymentType.None;
    IUniPoolModule.PaymentType internal constant PULLED = IUniPoolModule.PaymentType.TransferFrom;

    uint128 internal constant AMOUNT = 1000e18;
    uint128 internal constant SWAP_OUT_AMOUNT = 100e18;
    uint128 internal constant DEBT = 5000e18;
    uint256 internal constant VR_SLACK = 1e18;

    IERC20 internal lpToken;
    address internal user;
    uint256 internal userKey;

    function setUp() public override {
        super.setUp();
        (user, userKey) = makeAddrAndKey("user");
        lpToken = lpOf(address(pair));
        token0.mint(user, 1_000_000e18);
        token1.mint(user, 1_000_000e18);
        uint256 lpShare = lpToken.balanceOf(lp) / 10;
        vm.prank(lp);
        lpToken.transfer(user, lpShare);
        vm.startPrank(user);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        lpToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_addLiquidity_paymentNone_revertsInvalidPaymentTypeInTheMintCallback() public {
        uint256 lpBefore = lpToken.balanceOf(user);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(ADD, _addInput(NONE));

        _run(ADD, _addInput(PULLED));
        assertGt(lpToken.balanceOf(user), lpBefore, "the same deposit mints once its payment is named");
    }

    function test_borrowMultiple_paymentNone_revertsInvalidPaymentTypeInTheBorrowCallback() public {
        BorrowMultipleParams memory params = _loan();
        uint256 token0Before = token0.balanceOf(user);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(BORROW, abi.encode(address(pair), params, NONE));

        _run(BORROW, abi.encode(address(pair), params, PULLED));
        assertEq(token0.balanceOf(user) - token0Before, DEBT, "the same borrow lands once its payment is named");
    }

    function test_swapExactIn_paymentNone_revertsInvalidPaymentTypeInTheSwapPayment() public {
        uint256 token1Before = token1.balanceOf(user);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(SWAP_IN, _swapInput(0, NONE));
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(SWAP_IN_HINTED, abi.encodePacked(_swapInput(0, NONE), uint256(1)));

        _run(SWAP_IN, _swapInput(0, PULLED));
        _run(SWAP_IN_HINTED, abi.encodePacked(_swapInput(0, PULLED), uint256(1)));
        assertGt(token1.balanceOf(user), token1Before, "the same swaps deliver once their payment is named");
    }

    function test_swapExactOut_paymentNone_revertsInvalidPaymentTypeInTheSwapPayment() public {
        uint256 token1Before = token1.balanceOf(user);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(SWAP_OUT, _swapInput(SWAP_OUT_AMOUNT, NONE));
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(SWAP_OUT_HINTED, abi.encodePacked(_swapInput(SWAP_OUT_AMOUNT, NONE), uint256(1)));

        _run(SWAP_OUT, _swapInput(SWAP_OUT_AMOUNT, PULLED));
        _run(SWAP_OUT_HINTED, abi.encodePacked(_swapInput(SWAP_OUT_AMOUNT, PULLED), uint256(1)));
        assertGt(token1.balanceOf(user), token1Before, "the same swaps deliver once their payment is named");
    }

    function test_removeLiquidity_paymentNone_revertsInvalidPaymentTypeInTheLpPull() public {
        uint256 lpBefore = lpToken.balanceOf(user);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(REMOVE, _removeInput(lpBefore / 2, NONE));

        _run(REMOVE, _removeInput(lpBefore / 2, PULLED));
        assertEq(lpToken.balanceOf(user), lpBefore - lpBefore / 2, "the same removal burns once its payment is named");
    }

    function test_executeFor_signedRepayWithPaymentNone_reportsInvalidPaymentTypeFromTheRepayCallback() public {
        LoanId loanId = _openToken0Loan(user, DEBT, 6);
        bytes memory unpaid = _signedRepayInput(loanId, NONE);
        bytes memory paid = _signedRepayInput(loanId, PULLED);

        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterExecutionFailed.selector,
                0,
                abi.encodeWithSelector(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector)
            )
        );
        _run(EXECUTE_FOR, unpaid);

        _run(EXECUTE_FOR, paid);
        assertEq(
            OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "the same repay closes the loan once paid"
        );
    }

    function _run(bytes memory command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(user);
        LoanBook.routerExecute(router, command, inputs);
    }

    function _addInput(IUniPoolModule.PaymentType payment) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: 2 * uint256(AMOUNT),
                amountBDesired: AMOUNT,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: VR_SLACK,
                vrBMaxDelta: VR_SLACK,
                to: ActionConstants.MSG_SENDER
            }),
            payment
        );
    }

    function _removeInput(uint256 liquidity, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                liquidity: liquidity,
                amountAMin: 0,
                amountBMin: 0,
                to: ActionConstants.MSG_SENDER
            }),
            payment
        );
    }

    function _swapInput(uint128 amountOut, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            uint256(AMOUNT), amountOut, _path(address(token0), address(token1)), ActionConstants.MSG_SENDER, payment
        );
    }

    function _loan() internal returns (BorrowMultipleParams memory params_) {
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = _buildToken0Borrow(user, DEBT, 6).loanParams;
        params_ = BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: user, to: user, callbackData: "" });
    }

    function _signedRepayInput(LoanId loanId, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: DEBT,
                    to: user,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(payment, user)
                })
            )
        });
        Delegation memory delegation = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, IUniPoolPair(address(pair)).hashDelegation(user, delegation));
        input_ = abi.encode(
            address(pair), delegation, abi.encodePacked(r, s, v), LoanBook.batchesFor(address(pair), delegation)
        );
    }
}
