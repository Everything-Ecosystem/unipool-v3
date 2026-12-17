// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanParams,
    Order,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPair;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolRouterContractBalanceRecipesTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant REMOVE = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));
    bytes internal constant PLACE_ORDER = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDER)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint256 internal constant CONTRACT_BALANCE = ActionConstants.CONTRACT_BALANCE;
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    address internal constant ADDRESS_THIS = ActionConstants.ADDRESS_THIS;
    uint128 internal constant DEBT = 10_000e18;
    uint128 internal constant TOKEN1_DEMAND = 6000e18;
    uint128 internal constant ORDER_IN = 10_000e18;
    uint256 internal constant ACCRUAL = 365 days;

    IUniPoolPair internal p;
    address internal user;
    uint256 internal userKey;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        (user, userKey) = makeAddrAndKey("user");

        token0.mint(user, 1_000_000e18);
        token1.mint(user, 1_000_000e18);
        vm.startPrank(user);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_close_lentCollateralOfUnknownSizeIsSwappedWholeWithContractBalance() public {
        LoanId loanId = _openLoan(user, true, DEBT);
        vm.prank(user);
        pair.lendCollateral(loanId);
        _openLoan(borrower, false, TOKEN1_DEMAND);
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        uint256 posted = p.getLoan(loanId).collateral;
        uint256 released = _releasedCollateral(loanId);
        assertGt(released, posted, "the lent collateral grew: its size is only known at execution");
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);

        Delegation memory delegation = _repayDelegation(loanId);
        bytes[] memory sub = new bytes[](2);
        sub[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
        sub[1] = _swapAllInput(token1, token0, ADDRESS_THIS);
        bytes[] memory outer = new bytes[](2);
        outer[0] =
            abi.encode(address(pair), address(token0), uint256(2 * DEBT), abi.encodePacked(EXECUTE_FOR, SWAP_IN), sub);
        outer[1] = _sweepInput(token0);

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP), outer);

        assertEq(OwnedLoans.countActive(p, user), 0, "the loan is closed");
        assertEq(token1.balanceOf(user), userToken1Before, "the whole released collateral was swapped");
        assertGt(token0.balanceOf(user), userToken0Before, "the user is paid out in the borrowed token only");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_moveOrder_lentOrderOfUnknownValueIsReRestedWholeAtAnotherTick() public {
        _openLoan(borrower, false, TOKEN1_DEMAND);
        int24 fromTick = _spotTick() + 10;
        vm.prank(user);
        (uint256 orderId,) = pair.placeOrderTracked(false, fromTick, ORDER_IN, true, user);
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        int24 toTick = _spotTick() + 20;
        uint256 userToken1Before = token1.balanceOf(user);

        Delegation memory delegation = _cancelDelegation(orderId);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
        inputs[1] = abi.encode(
            address(pair), false, toTick, CONTRACT_BALANCE, false, MSG_SENDER, IUniPoolModule.PaymentType.Transfer
        );

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(EXECUTE_FOR, PLACE_ORDER), inputs);

        assertEq(p.getOrder(orderId).owner, address(0), "the old order is gone");
        Order memory order = p.getOrder(p.getNextOrderId() - 1);
        assertEq(order.owner, user, "the locker owns the moved order");
        assertEq(order.tick, toTick, "the order rests at the new tick");
        assertGt(order.inputAmount, ORDER_IN, "the moved order carries the grown value, unknown when signed");
        assertEq(token1.balanceOf(user), userToken1Before, "nothing of the cancel reached the wallet");
        _assertRouterEmpty();
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_burnToOneToken_theBurnsToken0IsSwappedWholeWithContractBalance() public {
        IERC20 lpToken = lpOf(address(pair));
        uint256 burned = lpToken.balanceOf(lp) / 10;
        vm.prank(lp);
        lpToken.approve(address(router), burned);
        uint256 lpToken0Before = token0.balanceOf(lp);
        uint256 lpToken1Before = token1.balanceOf(lp);

        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                liquidity: burned,
                amountAMin: 0,
                amountBMin: 0,
                to: ADDRESS_THIS
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
        inputs[1] = _swapAllInput(token0, token1, MSG_SENDER);
        inputs[2] = _sweepInput(token1);

        vm.prank(lp);
        LoanBook.routerExecute(router, abi.encodePacked(REMOVE, SWAP_IN, SWEEP), inputs);

        assertEq(token0.balanceOf(lp), lpToken0Before, "the burn's token0 was swapped whole");
        assertGt(token1.balanceOf(lp), lpToken1Before, "the LP is paid out in token1 only");
        assertEq(lpToken.balanceOf(address(router)), 0, "no LP stays on the router");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function _openLoan(address asOwner, bool isToken0, uint128 amount) internal returns (LoanId loanId_) {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({
            amountOut: amount, liquidationTick: _liquidationTick(isToken0), maxCollateralIn: type(uint128).max
        });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: isToken0, loanParams: loanParams, owner: asOwner, to: asOwner, callbackData: ""
        });
        MockERC20 collateralToken = isToken0 ? token1 : token0;
        collateralToken.mint(asOwner, 5_000_000e18);

        vm.startPrank(asOwner);
        collateralToken.approve(address(pair), type(uint256).max);
        (LoanId[] memory ids,) = p.borrowTracked(params);
        vm.stopPrank();
        loanId_ = ids[0];
    }

    function _liquidationTick(bool isToken0) internal returns (int24 tick_) {
        p.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        uint256 price = isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1;
        uint256 multiplier = isToken0 ? p.getInterestMultiplier0() : p.getInterestMultiplier1();
        tick_ = p.calcTickAtPrice(price, multiplier, p.previewYieldAccumulator(true), true) + p.getTickBuffer() + 40;
    }

    function _releasedCollateral(LoanId loanId) internal returns (uint256 released_) {
        uint256 snapshot = vm.snapshotState();
        uint256 before = token1.balanceOf(user);
        RepayParams memory params = _repayParams(loanId, user, "");
        vm.prank(user);
        pair.repay(params);
        released_ = token1.balanceOf(user) - before;
        vm.revertToState(snapshot);
    }

    function _repayDelegation(LoanId loanId) internal view returns (Delegation memory delegation_) {
        RepayParams memory params =
            _repayParams(loanId, address(router), abi.encode(IUniPoolModule.PaymentType.Transfer, address(router)));
        delegation_ = _delegation(Action({ kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(params) }));
    }

    function _repayParams(LoanId loanId, address to, bytes memory callbackData)
        internal
        view
        returns (RepayParams memory params_)
    {
        params_ = RepayParams({
            loanId: loanId,
            amount: DEBT,
            to: to,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: true,
            callbackData: callbackData
        });
    }

    function _cancelDelegation(uint256 orderId) internal view returns (Delegation memory delegation_) {
        delegation_ = _delegation(
            Action({
                kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
                data: abi.encode(orderId, uint256(0), true, address(router))
            })
        );
    }

    function _delegation(Action memory action) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = action;
        delegation_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, p.hashDelegation(user, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _swapAllInput(MockERC20 tokenIn, MockERC20 tokenOut, address to)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            CONTRACT_BALANCE,
            uint128(0),
            _path(address(tokenIn), address(tokenOut)),
            to,
            IUniPoolModule.PaymentType.Transfer
        );
    }

    function _sweepInput(MockERC20 token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(address(token), MSG_SENDER, uint256(0), uint256(0));
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _assertRouterEmpty() internal view {
        MockERC20[2] memory tokens = [token0, token1];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(tokens[i].balanceOf(address(router)), 0, "the router ends empty");
            assertEq(tokens[i].allowance(address(router), address(pair)), 0, "no allowance outlives the batch");
        }
    }
}
