// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    LoanId,
    LoanParams,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolMintCallback } from "../../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;

contract PairCallMarkerClearedTest is UniPoolRouterFixture {
    bytes1 internal constant ADD_LIQUIDITY = bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY));
    bytes1 internal constant BORROW = bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE));
    bytes1 internal constant EXECUTE_FOR = bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR));
    bytes1 internal constant SWEEP = bytes1(uint8(Commands.SWEEP));

    uint128 internal constant DEPOSIT = 20_000e18;
    uint128 internal constant BORROW_AMOUNT = 5000e18;
    uint256 internal constant ROUTER_HELD = 1000e18;
    uint256 internal constant BAND_SLACK = 1e30;

    address internal alice;
    uint256 internal aliceKey;
    address internal mallory = makeAddr("mallory");
    LoanId internal aliceLoan;

    function setUp() public override {
        super.setUp();
        (alice, aliceKey) = makeAddrAndKey("alice");
        aliceLoan = _openToken0Loan(alice, BORROW_AMOUNT, 6);
        token0.mint(alice, 100_000e18);
        vm.prank(alice);
        token0.approve(address(router), type(uint256).max);

        token0.mint(lp, DEPOSIT);
        token1.mint(lp, DEPOSIT);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();

        token1.mint(borrower, 5_000_000e18);
        vm.prank(borrower);
        token1.approve(address(router), type(uint256).max);

        token0.mint(address(router), ROUTER_HELD);
        token1.mint(address(router), ROUTER_HELD);
    }

    /// forge-config: default.isolate = false
    function test_addLiquidity_onceTheCommandReturned_thePairsCallbacksAreRefusedInTheSameTransaction() public {
        uint256 lpBefore = lpOf(address(pair)).balanceOf(lp);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: DEPOSIT,
                amountBDesired: DEPOSIT,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: BAND_SLACK,
                vrBMaxDelta: BAND_SLACK,
                to: lp
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );

        vm.prank(lp);
        router.execute(abi.encodePacked(ADD_LIQUIDITY), inputs);

        assertGt(lpOf(address(pair)).balanceOf(lp), lpBefore, "the deposit ran through the mint callback");
        _assertThePairsCallbacksAreRefused();
    }

    /// forge-config: default.isolate = false
    function test_borrowMultiple_onceTheCommandReturned_thePairsCallbacksAreRefusedInTheSameTransaction() public {
        BorrowParams memory single = _buildToken0Borrow(borrower, BORROW_AMOUNT, 6);
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = single.loanParams;
        uint256 nextLoanId = LoanId.unwrap(_pair().getNextLoanId());
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );

        vm.prank(borrower);
        router.execute(abi.encodePacked(BORROW), inputs);

        assertEq(LoanId.unwrap(_pair().getNextLoanId()), nextLoanId + 1, "the loan was opened");
        assertEq(token0.balanceOf(borrower), BORROW_AMOUNT, "the borrowed amount reached the borrower");
        _assertThePairsCallbacksAreRefused();
    }

    /// forge-config: default.isolate = false
    function test_executeFor_onceASettledDelegationReturned_thePairsCallbacksAreRefusedInTheSameTransaction() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _signedClose();

        vm.prank(alice);
        router.execute(abi.encodePacked(EXECUTE_FOR), inputs);

        assertEq(_pair().getNonceBitmap(alice, 0), 1, "the delegation ran");
        assertEq(token0.balanceOf(alice), 100_000e18, "the repay was pulled through the repay callback");
        _assertThePairsCallbacksAreRefused();
    }

    /// forge-config: default.isolate = false
    function test_executeFor_refusedUnderTheAllowRevertFlag_theBatchGoesOnAndThePairsCallbacksAreRefused() public {
        tokenC.mint(address(router), ROUTER_HELD);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _signedClose();
        inputs[1] = abi.encode(address(tokenC), mallory, ROUTER_HELD, ROUTER_HELD);

        vm.prank(mallory);
        router.execute(abi.encodePacked(EXECUTE_FOR | Commands.FLAG_ALLOW_REVERT, SWEEP), inputs);

        assertEq(_pair().getNonceBitmap(alice, 0), 0, "the pair refused the delegation");
        assertTrue(_pair().getIsLoanActive(aliceLoan), "the loan is untouched");
        assertEq(tokenC.balanceOf(mallory), ROUTER_HELD, "the batch went on after the refused command");
        _assertThePairsCallbacksAreRefused();
    }

    function _pair() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _assertThePairsCallbacksAreRefused() internal {
        bytes memory fromTheRouter = abi.encode(IUniPoolModule.PaymentType.Transfer, address(router));

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolMintCallback(
            IUniPoolMintCallback.MintCallbackData({
                token0: address(token0),
                token1: address(token1),
                amount0: ROUTER_HELD,
                amount1: ROUTER_HELD,
                data: fromTheRouter
            })
        );

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolPairBorrowCallback(
            IERC20(address(token1)), ROUTER_HELD, address(pair), 0, address(pair), fromTheRouter
        );

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolPairRepayCallback(IERC20(address(token0)), ROUTER_HELD, address(pair), fromTheRouter);

        assertEq(token0.balanceOf(address(router)), ROUTER_HELD, "the router's token0 never left");
        assertEq(token1.balanceOf(address(router)), ROUTER_HELD, "the router's token1 never left");
    }

    function _signedClose() internal view returns (bytes memory input_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: aliceLoan,
                    amount: BORROW_AMOUNT,
                    to: alice,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.TransferFrom, alice)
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
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, _pair().hashDelegation(alice, delegation));
        input_ = abi.encode(
            address(pair), delegation, abi.encodePacked(r, s, v), LoanBook.batchesFor(address(pair), delegation)
        );
    }
}
