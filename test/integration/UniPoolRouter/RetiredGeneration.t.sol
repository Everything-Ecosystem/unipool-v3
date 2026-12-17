// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanParams,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolMintCallback } from "../../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolRouterRetiredGenerationTest is UniPoolRouterFixture {
    bytes internal constant BORROW_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant LIQUIDATE_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LIQUIDATE)));
    bytes internal constant SWAP_EXACT_IN_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));

    uint128 internal constant BORROW_AMOUNT = 5000e18;
    uint128 internal constant SWAP_AMOUNT = 1000e18;

    IUniPoolPair internal retired;
    IUniPoolPair internal latest;

    address internal alice;
    uint256 internal aliceKey;
    address internal stranger;

    function setUp() public override {
        super.setUp();
        retired = IUniPoolPair(address(pair));

        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        (latest,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);

        (alice, aliceKey) = makeAddrAndKey("alice");
        stranger = makeAddr("stranger");

        token0.mint(alice, 1_000_000e18);
        token1.mint(alice, 5_000_000e18);
        token0.mint(trader, 1_000_000e18);
        vm.startPrank(alice);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
    }

    function test_isPair_namesBothGenerationsOfTheFixtureCouple() public view {
        assertTrue(address(retired) != address(latest));
        address[] memory generations = factory.getPairsOf(address(token0), address(token1));
        assertEq(generations.length, 2);
        assertEq(generations[0], address(retired));
        assertEq(generations[1], address(latest));
        assertTrue(factory.isPair(address(retired)));
        assertTrue(factory.isPair(address(latest)));
    }

    function test_borrowMultiple_opensOnTheRetiredGeneration() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(retired), _borrowParams(retired, alice), IUniPoolModule.PaymentType.TransferFrom);

        vm.prank(alice);
        LoanBook.routerExecute(router, BORROW_COMMAND, inputs);

        assertEq(OwnedLoans.countActive(retired, alice), 1);
        assertEq(OwnedLoans.countActive(latest, alice), 0);
        assertEq(token0.balanceOf(address(router)), 0);
        assertEq(token1.balanceOf(address(router)), 0);
    }

    function test_borrowMultiple_opensOnTheLatestGeneration() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(latest), _borrowParams(latest, alice), IUniPoolModule.PaymentType.TransferFrom);

        vm.prank(alice);
        LoanBook.routerExecute(router, BORROW_COMMAND, inputs);

        assertEq(OwnedLoans.countActive(latest, alice), 1);
        assertEq(OwnedLoans.countActive(retired, alice), 0);
    }

    function test_executeFor_repaysOnTheRetiredGeneration() public {
        LoanId loanId = _openLoanDirectly(retired, alice);
        Delegation memory d = _closeDelegation(loanId, alice);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            abi.encode(address(retired), d, _sign(retired, aliceKey, d), LoanBook.batchesFor(address(retired), d));
        uint256 collateral = retired.getLoan(loanId).collateral;
        uint256 aliceToken1Before = token1.balanceOf(alice);

        vm.prank(alice);
        LoanBook.routerExecute(router, EXECUTE_FOR_COMMAND, inputs);

        assertEq(OwnedLoans.countActive(retired, alice), 0);
        assertEq(token1.balanceOf(alice) - aliceToken1Before, collateral);
        assertEq(retired.getNonceBitmap(alice, 0), 1);
        assertEq(token0.balanceOf(address(router)), 0);
        assertEq(token1.balanceOf(address(router)), 0);
    }

    function test_liquidate_runsOnTheRetiredGeneration() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(retired));

        LoanBook.routerExecute(router, LIQUIDATE_COMMAND, inputs);
    }

    function test_swapExactIn_reachesTheLatestGenerationWhenThePathNamesIt() public {
        _assertSwapReachesOnly(latest, retired);
    }

    function test_swapExactIn_reachesTheRetiredGenerationWhenThePathNamesIt() public {
        _assertSwapReachesOnly(retired, latest);
    }

    function test_uniPoolSwapCallback_rejectsAGenerationThePathDoesNotName() public {
        vm.prank(address(retired));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(IERC20(address(token0)), 1, _swapCallbackData(latest));

        vm.prank(address(latest));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolSwapCallback(IERC20(address(token0)), 1, _swapCallbackData(retired));
    }

    function test_uniPoolSwapCallback_rejectsAStranger() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolSwapCallback(IERC20(address(token0)), 1, _swapCallbackData(latest));
    }

    function test_uniPoolMintCallback_rejectsAStranger() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolMintCallback(_mintCallbackData());
    }

    function test_uniPoolMintCallback_rejectsAPairTheRouterIsNotInside() public {
        vm.prank(address(retired));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolMintCallback(_mintCallbackData());

        vm.prank(address(latest));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolMintCallback(_mintCallbackData());
    }

    function test_uniPoolPairBorrowCallback_rejectsAStranger() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolPairBorrowCallback(IERC20(address(token1)), 1, stranger, 0, stranger, _paymentData());
    }

    function test_uniPoolPairBorrowCallback_rejectsAPairTheRouterIsNotInside() public {
        vm.prank(address(pairBC));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolPairBorrowCallback(
            IERC20(address(token1)), 1, address(pairBC), 0, address(pairBC), _paymentData()
        );

        vm.prank(address(retired));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolPairBorrowCallback(
            IERC20(address(token1)), 1, address(retired), 0, address(retired), _paymentData()
        );
    }

    function test_uniPoolPairRepayCallback_rejectsAStranger() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.uniPoolPairRepayCallback(IERC20(address(token0)), 1, stranger, _paymentData());
    }

    function test_uniPoolPairRepayCallback_rejectsAPairTheRouterIsNotInside() public {
        vm.prank(address(pairBC));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolPairRepayCallback(IERC20(address(token0)), 1, address(pairBC), _paymentData());

        vm.prank(address(latest));
        vm.expectRevert(IUniPoolModule.UniPoolModuleUnexpectedCallback.selector);
        router.uniPoolPairRepayCallback(IERC20(address(token0)), 1, address(latest), _paymentData());
    }

    function _paymentData() internal view returns (bytes memory data_) {
        data_ = abi.encode(IUniPoolModule.PaymentType.TransferFrom, alice);
    }

    function _swapCallbackData(IUniPoolPair named) internal view returns (bytes memory data_) {
        data_ = abi.encode(
            IUniPoolModule.SwapCallbackData({
                path: abi.encodePacked(address(token0), address(named), address(token1)),
                payer: alice,
                payment: IUniPoolModule.PaymentType.TransferFrom
            })
        );
    }

    function _mintCallbackData() internal view returns (IUniPoolMintCallback.MintCallbackData memory data_) {
        data_ = IUniPoolMintCallback.MintCallbackData({
            token0: address(token0),
            token1: address(token1),
            amount0: 1,
            amount1: 1,
            data: abi.encode(IUniPoolModule.PaymentType.TransferFrom, alice)
        });
    }

    function _assertSwapReachesOnly(IUniPoolPair named, IUniPoolPair other) internal {
        uint256[4] memory namedBefore = _reservesAndBalances(named);
        uint256[4] memory otherBefore = _reservesAndBalances(other);
        uint256 traderBefore = token1.balanceOf(trader);
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(token0), address(named), address(token1));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(SWAP_AMOUNT, uint128(0), path, trader, IUniPoolModule.PaymentType.TransferFrom);

        vm.prank(trader);
        LoanBook.routerExecute(router, SWAP_EXACT_IN_COMMAND, inputs);

        uint256[4] memory namedAfter = _reservesAndBalances(named);
        uint256[4] memory otherAfter = _reservesAndBalances(other);
        assertGt(namedAfter[0], namedBefore[0]);
        assertLt(namedAfter[1], namedBefore[1]);
        assertEq(namedBefore[1] - namedAfter[1], token1.balanceOf(trader) - traderBefore);
        assertEq(namedAfter[2] - namedBefore[2], SWAP_AMOUNT);
        for (uint256 i; i < 4; ++i) {
            assertEq(otherAfter[i], otherBefore[i]);
        }
        assertEq(token0.balanceOf(address(router)), 0);
        assertEq(token1.balanceOf(address(router)), 0);
        _assertPairNotShort(named, IERC20(address(token0)), true, "named token0");
        _assertPairNotShort(named, IERC20(address(token1)), false, "named token1");
    }

    function _reservesAndBalances(IUniPoolPair target) internal view returns (uint256[4] memory values_) {
        (values_[0], values_[1]) = target.getReserves();
        values_[2] = token0.balanceOf(address(target));
        values_[3] = token1.balanceOf(address(target));
    }

    function _borrowParams(IUniPoolPair target, address asOwner)
        internal
        returns (BorrowMultipleParams memory params_)
    {
        target.updateState();
        (uint256 r0, uint256 r1) = target.getReserves();
        int24 liqTick = target.calcTickAtPrice(
            (r1 * 1e18) / r0, target.getInterestMultiplier0(), target.previewYieldAccumulator(true), true
        ) + target.getTickBuffer() + 6;
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] =
            LoanParams({ amountOut: BORROW_AMOUNT, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        params_ = BorrowMultipleParams({
            isToken0: true, loanParams: loanParams, owner: asOwner, to: asOwner, callbackData: ""
        });
    }

    function _openLoanDirectly(IUniPoolPair target, address asOwner) internal returns (LoanId loanId_) {
        BorrowMultipleParams memory params = _borrowParams(target, asOwner);
        vm.startPrank(asOwner);
        token1.approve(address(target), type(uint256).max);
        (LoanId[] memory loanIds,) = target.borrowTracked(params);
        vm.stopPrank();
        loanId_ = loanIds[0];
    }

    function _closeDelegation(LoanId loanId, address to) internal view returns (Delegation memory d_) {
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

    function _sign(IUniPoolPair target, uint256 key, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, target.hashDelegation(vm.addr(key), d));
        sig_ = abi.encodePacked(r, s, v);
    }
}
