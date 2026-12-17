// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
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
import { IMorphoFlashLoanCallback } from "../../../src/interfaces/IMorphoFlashLoanCallback.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolMintCallback } from "../../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairRepayCallback } from "../../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { IUniPoolPairViews } from "../../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { IUniPoolSwapCallback } from "../../../src/interfaces/IUniPoolSwapCallback.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract BorrowCallbackFeeder {
    IERC20 internal immutable TOKEN;
    address internal immutable PAYER;

    constructor(IERC20 token, address payer) {
        TOKEN = token;
        PAYER = payer;
    }

    function borrow(BorrowMultipleParams calldata) external returns (LoanId[] memory loanIds_, uint128 collateral_) {
        IUniPoolPairBorrowCallback(msg.sender)
            .uniPoolPairBorrowCallback(
                TOKEN, 1e18, address(this), 0, address(this), abi.encode(IUniPoolModule.PaymentType.Transfer, PAYER)
            );
        (loanIds_, collateral_) = (new LoanId[](0), 0);
    }
}

contract MintCallbackFeeder {
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;
    address internal immutable PAYER;

    constructor(IERC20 token0, IERC20 token1, address payer) {
        TOKEN0 = token0;
        TOKEN1 = token1;
        PAYER = payer;
    }

    function getTokens() external view returns (IERC20 token0_, IERC20 token1_) {
        (token0_, token1_) = (TOKEN0, TOKEN1);
    }

    function previewMintBasis() external pure returns (uint256 basis0_, uint256 basis1_) {
        (basis0_, basis1_) = (0, 0);
    }

    function mint(uint128 amount0, uint128 amount1, address, bytes calldata) external returns (uint256 liquidity_) {
        IUniPoolMintCallback(msg.sender)
            .uniPoolMintCallback(
                IUniPoolMintCallback.MintCallbackData({
                token0: address(TOKEN0),
                token1: address(TOKEN1),
                amount0: amount0,
                amount1: amount1,
                data: abi.encode(IUniPoolModule.PaymentType.Transfer, PAYER)
            })
            );
        liquidity_ = 0;
    }
}

contract UniPoolRouterGuardsTest is UniPoolRouterFixture {
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant ADD_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
    bytes internal constant REMOVE_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));

    uint128 internal constant DEBT = 5000e18;
    uint128 internal constant ADD = 20_000e18;

    address internal user;
    uint256 internal userKey;
    address internal victim = makeAddr("victim");
    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        (user, userKey) = makeAddrAndKey("user");
        token0.mint(victim, 100_000e18);
        token1.mint(victim, 100_000e18);
        vm.startPrank(victim);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        token0.mint(lp, 1_000_000e18);
        token1.mint(lp, 1_000_000e18);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_executeFor_signedRepayPullingFromAThirdParty_revertsInvalidPayer() public {
        LoanId loanId = _openToken0Loan(user, DEBT, 6);
        bytes[] memory inputs = _executeForInputs(loanId, abi.encode(IUniPoolModule.PaymentType.TransferFrom, victim));

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterExecutionFailed.selector,
                0,
                abi.encodeWithSelector(IUniPoolModule.UniPoolModuleInvalidPayer.selector)
            )
        );
        LoanBook.routerExecute(router, EXECUTE_FOR, inputs);

        assertEq(token0.balanceOf(victim), 100_000e18, "the third party paid nothing");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the loan is still open");
    }

    function test_executeFor_signedRepayNamingAThirdPartyTransferPayer_revertsInvalidPayer() public {
        LoanId loanId = _openToken0Loan(user, DEBT, 6);
        token0.mint(address(router), DEBT);
        bytes[] memory inputs = _executeForInputs(loanId, abi.encode(IUniPoolModule.PaymentType.Transfer, victim));

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterExecutionFailed.selector,
                0,
                abi.encodeWithSelector(IUniPoolModule.UniPoolModuleInvalidPayer.selector)
            )
        );
        LoanBook.routerExecute(router, EXECUTE_FOR, inputs);

        assertEq(token0.balanceOf(address(router)), DEBT, "the router paid nothing");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the loan is still open");
    }

    function test_uniPoolMintCallback_transferPayerOtherThanTheRouter_revertsInvalidPayer() public {
        MintCallbackFeeder feeder = new MintCallbackFeeder(IERC20(address(token0)), IERC20(address(token1)), stranger);
        vm.mockCall(address(factory), abi.encodeCall(IUniPoolFactory.isPair, (address(feeder))), abi.encode(true));
        token0.mint(address(router), 1e18);
        token1.mint(address(router), 1e18);

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPayer.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(feeder), address(token0), address(token1), 1e18, 1e18, 0, 0, lp)
        );

        assertEq(token0.balanceOf(address(router)), 1e18, "the router paid nothing");
        assertEq(token1.balanceOf(address(router)), 1e18, "the router paid nothing");
    }

    function test_uniPoolMintCallback_outsideALiquidityDeposit_revertsUnexpectedCallback() public {
        token0.mint(address(router), 1e18);
        token1.mint(address(router), 1e18);

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolMintCallback(
            IUniPoolMintCallback.MintCallbackData({
                token0: address(token0),
                token1: address(token1),
                amount0: 1e18,
                amount1: 1e18,
                data: abi.encode(IUniPoolModule.PaymentType.Transfer, address(router))
            })
        );

        assertEq(token0.balanceOf(address(router)), 1e18, "the router paid nothing");
        assertEq(token1.balanceOf(address(router)), 1e18, "the router paid nothing");
    }

    function test_uniPoolPairBorrowCallback_transferPayerOtherThanTheRouter_revertsInvalidPayer() public {
        BorrowCallbackFeeder feeder = new BorrowCallbackFeeder(IERC20(address(token1)), stranger);
        vm.mockCall(address(factory), abi.encodeCall(IUniPoolFactory.isPair, (address(feeder))), abi.encode(true));
        token1.mint(address(router), 1e18);
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = LoanParams({ amountOut: 1e18, liquidationTick: 0, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true,
            loanParams: loans,
            owner: ActionConstants.MSG_SENDER,
            to: ActionConstants.MSG_SENDER,
            callbackData: ""
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(feeder), params, IUniPoolModule.PaymentType.Transfer);

        vm.prank(user);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPayer.selector);
        LoanBook.routerExecute(router, BORROW, inputs);
    }

    function test_uniPoolSwapCallback_zeroAmount_revertsInvalidAmount() public {
        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidAmount.selector);
        router.uniPoolSwapCallback(IERC20(address(token0)), 0, _swapCallbackData());
    }

    function test_uniPoolSwapCallback_askingForTheOutputToken_revertsUnexpectedCallback() public {
        token1.mint(address(router), 1e18);

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(IERC20(address(token1)), 1e18, _swapCallbackData());
    }

    function test_supportsInterface_advertisesExactlyTheFourPairCallbacksAndErc165() public view {
        assertTrue(router.supportsInterface(type(IUniPoolMintCallback).interfaceId), "mint callback");
        assertTrue(router.supportsInterface(type(IUniPoolSwapCallback).interfaceId), "swap callback");
        assertTrue(router.supportsInterface(type(IUniPoolPairBorrowCallback).interfaceId), "borrow callback");
        assertTrue(router.supportsInterface(type(IUniPoolPairRepayCallback).interfaceId), "repay callback");
        assertTrue(router.supportsInterface(type(IERC165).interfaceId), "erc165");
        assertFalse(router.supportsInterface(type(IUniPoolFlashBorrower).interfaceId), "no pair flash entry");
        assertFalse(router.supportsInterface(type(IMorphoFlashLoanCallback).interfaceId), "no morpho flash entry");
        assertFalse(router.supportsInterface(0xffffffff), "the invalid id");
    }

    function test_dispatch_aCallerOtherThanTheRouter_revertsInvalidSelfCall() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolRouter.RouterInvalidSelfCall.selector);
        router.dispatch(bytes1(uint8(Commands.SWEEP)), abi.encode(address(token0), stranger, uint256(0), uint256(0)));
    }

    function test_execute_commandsAndInputsOfDifferentLengths_revertLengthMismatch() public {
        vm.expectRevert(IUniPoolRouter.RouterLengthMismatch.selector);
        LoanBook.routerExecute(router, abi.encodePacked(SWEEP, SWEEP), _sweepInputs());
    }

    function test_execute_pastTheDeadline_revertsDeadlinePassed() public {
        token0.mint(address(router), 1e18);

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterTransactionDeadlinePassed.selector);
        router.execute(SWEEP, _sweepInputs(), vm.getBlockTimestamp() - 1);

        vm.prank(trader);
        router.execute(SWEEP, _sweepInputs(), vm.getBlockTimestamp());
        assertEq(token0.balanceOf(trader), 1e18, "a batch at its deadline runs");
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_execute_resetsTheLockerSoALaterCallbackCannotPullFromTheLastInitiator() public {
        vm.prank(victim);
        LoanBook.routerExecute(router, SWEEP, _sweepInputs());

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPayer.selector);
        router.uniPoolSwapCallback(IERC20(address(token0)), 1e18, _pullFromVictim());
        assertEq(token0.balanceOf(victim), 100_000e18, "the last initiator's allowance was not reachable");

        vm.prank(victim);
        router.setLocker();
        vm.prank(address(pair));
        router.uniPoolSwapCallback(IERC20(address(token0)), 1e18, _pullFromVictim());
        assertEq(token0.balanceOf(victim), 100_000e18 - 1e18, "a locker left standing would have been pulled from");
    }

    function test_addLiquidity_zeroRecipient_revertsZeroAddress() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleZeroAddress.selector);
        LoanBook.routerExecute(
            router,
            ADD_LIQUIDITY,
            _addInputs(address(pair), address(token0), address(token1), ADD, ADD, 0, 0, address(0))
        );
    }

    function test_addLiquidity_unknownPair_revertsInvalidPair() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(stranger, address(token0), address(token1), ADD, ADD, 0, 0, lp)
        );
    }

    function test_addLiquidity_tokensOtherThanThePairs_revertInvalidTokens() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pair), address(token0), address(tokenC), ADD, ADD, 0, 0, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pair), address(tokenC), address(token1), ADD, ADD, 0, 0, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pair), address(token0), address(token0), ADD, ADD, 0, 0, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pairBC), address(token0), address(token1), ADD, ADD, 0, 0, lp)
        );
    }

    function test_addLiquidity_counterpartBelowItsMinimum_revertsSlippageTooHigh() public {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint128 bOptimal = uint128(uint256(ADD) * basis1 / basis0);
        uint128 aOptimal = uint128(uint256(ADD / 4) * basis0 / basis1);
        assertLt(bOptimal, ADD, "token1 is the counterpart of a full token0 leg");
        assertLt(aOptimal, ADD, "token0 is the counterpart of a short token1 leg");

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(
            router,
            ADD_LIQUIDITY,
            _addInputs(address(pair), address(token0), address(token1), ADD, ADD, 0, bOptimal + 1, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(
            router,
            ADD_LIQUIDITY,
            _addInputs(address(pair), address(token0), address(token1), ADD, ADD / 4, aOptimal + 1, 0, lp)
        );

        uint256 lpBefore = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        LoanBook.routerExecute(
            router,
            ADD_LIQUIDITY,
            _addInputs(address(pair), address(token0), address(token1), ADD, ADD, 0, bOptimal, lp)
        );
        assertGt(lpOf(address(pair)).balanceOf(lp), lpBefore, "the counterpart at its minimum mints");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_addLiquidity_wholeSideBelowItsMinimum_revertsSlippageTooHigh() public {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint128 bOptimal = uint128(uint256(ADD) * basis1 / basis0);
        assertLt(bOptimal, ADD, "token0 is deposited whole against a token1 counterpart");
        assertGt(bOptimal, ADD / 4, "token1 is deposited whole against a token0 counterpart");

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pair), address(token0), address(token1), ADD, ADD, ADD + 1, 0, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(
            router,
            ADD_LIQUIDITY,
            _addInputs(address(pair), address(token0), address(token1), ADD, ADD / 4, 0, ADD / 4 + 1, lp)
        );

        uint256 lpBefore = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        LoanBook.routerExecute(
            router,
            ADD_LIQUIDITY,
            _addInputs(address(pair), address(token0), address(token1), ADD, ADD, ADD, bOptimal, lp)
        );
        assertGt(lpOf(address(pair)).balanceOf(lp), lpBefore, "both sides at their minimums mint");
    }

    function test_addLiquidity_zeroBasisBelowItsMinimum_revertsSlippageTooHigh() public {
        vm.mockCall(
            address(pair), abi.encodeCall(IUniPoolPairViews.previewMintBasis, ()), abi.encode(uint256(0), uint256(0))
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pair), address(token0), address(token1), ADD, ADD, ADD + 1, 0, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(
            router, ADD_LIQUIDITY, _addInputs(address(pair), address(token0), address(token1), ADD, ADD, 0, ADD + 1, lp)
        );
    }

    function test_removeLiquidity_zeroRecipient_revertsZeroAddress() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleZeroAddress.selector);
        LoanBook.routerExecute(
            router,
            REMOVE_LIQUIDITY,
            _removeInputs(address(pair), address(token0), address(token1), 1e18, 0, address(0))
        );
    }

    function test_removeLiquidity_unknownPair_revertsInvalidPair() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        LoanBook.routerExecute(
            router, REMOVE_LIQUIDITY, _removeInputs(stranger, address(token0), address(token1), 1e18, 0, lp)
        );
    }

    function test_removeLiquidity_tokensOtherThanThePairs_revertInvalidTokens() public {
        IERC20 lpToken = lpOf(address(pair));
        uint256 lpBalance = lpToken.balanceOf(lp);
        vm.prank(lp);
        lpToken.approve(address(router), type(uint256).max);

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        LoanBook.routerExecute(
            router, REMOVE_LIQUIDITY, _removeInputs(address(pair), address(token0), address(tokenC), 1e18, 0, lp)
        );

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        LoanBook.routerExecute(
            router, REMOVE_LIQUIDITY, _removeInputs(address(pair), address(tokenC), address(token1), 1e18, 0, lp)
        );

        assertEq(lpToken.balanceOf(lp), lpBalance, "no LP was burned");
    }

    function test_removeLiquidity_outputBelowItsMinimum_revertsSlippageTooHigh() public {
        IERC20 lpToken = lpOf(address(pair));
        uint256 lpBalance = lpToken.balanceOf(lp);
        vm.prank(lp);
        lpToken.approve(address(router), type(uint256).max);
        bytes[] memory inputs =
            _removeInputs(address(pair), address(token0), address(token1), lpBalance / 10, type(uint256).max, lp);

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        LoanBook.routerExecute(router, REMOVE_LIQUIDITY, inputs);

        assertEq(lpToken.balanceOf(lp), lpBalance, "no LP was burned");
    }

    function _executeForInputs(LoanId loanId, bytes memory callbackData)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: DEBT,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: true,
                    callbackData: callbackData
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
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            address(pair), delegation, abi.encodePacked(r, s, v), LoanBook.batchesFor(address(pair), delegation)
        );
    }

    function _swapCallbackData() internal view returns (bytes memory data_) {
        data_ = abi.encode(
            IUniPoolModule.SwapCallbackData({
                path: abi.encodePacked(address(token0), address(pair), address(token1)),
                payer: address(router),
                payment: IUniPoolModule.PaymentType.Transfer
            })
        );
    }

    function _pullFromVictim() internal view returns (bytes memory data_) {
        data_ = abi.encode(
            IUniPoolModule.SwapCallbackData({
                path: abi.encodePacked(address(token0), address(pair), address(token1)),
                payer: victim,
                payment: IUniPoolModule.PaymentType.TransferFrom
            })
        );
    }

    function _sweepInputs() internal view returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _addInputs(
        address target,
        address tokenA,
        address tokenB,
        uint128 amountADesired,
        uint128 amountBDesired,
        uint128 amountAMin,
        uint128 amountBMin,
        address to
    ) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: target,
                tokenA: tokenA,
                tokenB: tokenB,
                amountADesired: amountADesired,
                amountBDesired: amountBDesired,
                amountAMin: amountAMin,
                amountBMin: amountBMin,
                vrAMaxDelta: 1e6,
                vrBMaxDelta: 1e6,
                to: to
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _removeInputs(
        address target,
        address tokenA,
        address tokenB,
        uint256 liquidity,
        uint256 amountAMin,
        address to
    ) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: target,
                tokenA: tokenA,
                tokenB: tokenB,
                liquidity: liquidity,
                amountAMin: amountAMin,
                amountBMin: 0,
                to: to
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }
}
