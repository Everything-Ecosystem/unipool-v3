// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { Action, Delegation, OrderExit, OrderValue } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPair;

contract UniPoolRouterClosedSlotPathsTest is UniPoolRouterFixture {
    bytes internal constant SWAP_IN_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    address internal user = makeAddr("user");
    address internal alice;
    uint256 internal aliceKey;
    address internal bob = makeAddr("bob");
    uint256[] internal aliceIds;
    uint256[] internal bobIds;

    function setUp() public override {
        super.setUp();
        (alice, aliceKey) = makeAddrAndKey("alice");
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setFillTicks(0, 64, _pairs());
        token1.mint(user, 20_000_000e18);
        vm.startPrank(user);
        token1.approve(address(router), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        _openToken0Loan(borrower, 4000e18, 200);
        _swapOnPair(30_000e18, true, trader);
        _swapOnPair(70_000e18, false, trader);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        _swapOnPair(5000e18, true, trader);
        vm.warp(vm.getBlockTimestamp() + 90);
        pair.updateState();
        assertGt(IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, "the token0 debt accrued interest");
    }

    function _spot() internal view returns (int24 tick_) {
        (, uint256 last,,,) = IUniPoolPair(address(pair)).getOracleState();
        tick_ = TickMath._calcTickAtPrice(last, TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, uint128 size, int24 tick, bool lent) internal returns (uint256 id_) {
        token0.mint(who, size);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, size, lent, address(0));
        vm.stopPrank();
        if (who == alice) aliceIds.push(id_);
        else bobIds.push(id_);
    }

    function _book() internal {
        int24 st = _spot();
        _place(alice, 20_000e18 + 7, st, false);
        _place(bob, 9000e18 + 1, st, false);
        _place(alice, 7000e18 + 3, st, false);
        _place(alice, 15_000e18 + 13, st - 1, false);
        _place(bob, 6000e18 + 5, st - 1, false);
        _place(alice, 12_000e18 + 11, st - 2, false);
    }

    function _plan(uint128 amountIn) internal view returns (uint256 plan_) {
        plan_ = IUniPoolPair(address(pair)).quoteSwapPlan(true, amountIn);
    }

    function _swapInput(uint128 amountIn, address to, IUniPoolModule.PaymentType pay)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encodePacked(
            abi.encode(uint256(amountIn), uint128(0), _path(address(token1), address(token0)), to, pay),
            _plan(amountIn) + 1
        );
    }

    function _assertNotShort(string memory label) internal view {
        _assertPairNotShort(IUniPoolPair(address(pair)), IERC20(address(token0)), true, string.concat(label, " t0"));
        _assertPairNotShort(IUniPoolPair(address(pair)), IERC20(address(token1)), false, string.concat(label, " t1"));
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
    }

    function _allClosed(uint256[] memory ids) internal view returns (uint256 owed_) {
        for (uint256 i; i < ids.length; ++i) {
            OrderValue memory v = IUniPoolPair(address(pair)).getOrderValue(ids[i]);
            assertTrue(v.closed, string.concat("crossed order ", vm.toString(i), " reads closed"));
            assertEq(v.principal + v.shares + v.value, 0, "nothing rests on a closed slot");
            owed_ += v.fixedOutput + v.yieldOutput;
        }
    }

    function _claims() internal view returns (uint256 claims_) {
        (,,,,, claims_) = IUniPoolPair(address(pair)).getSideLedger(false);
    }

    function _aliceExits() internal view returns (Delegation memory d_, bytes memory sig_) {
        uint256 n = aliceIds.length;
        OrderExit[] memory exits = new OrderExit[](n - 1);
        for (uint256 j; j + 1 < n; ++j) {
            uint256 idx = n - 1 - j;
            exits[j] = OrderExit({
                kind: uint8(
                    j % 2 == 0 ? IUniPoolPairCore.ActionKind.CANCEL_ORDER : IUniPoolPairCore.ActionKind.COLLECT_ORDER
                ),
                orderId: aliceIds[idx],
                amount: 0,
                requireCash: false,
                tick: 0
            });
        }
        Action[] memory actions = new Action[](2);
        actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), data: abi.encode(exits, address(0)) });
        actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER), data: abi.encode(aliceIds[0], address(0))
        });
        d_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, IUniPoolPair(address(pair)).hashDelegation(alice, d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _executeForAlice() internal {
        uint256 owed = _allClosed(aliceIds);
        uint256 claimsBefore = _claims();
        (Delegation memory d, bytes memory sig) = _aliceExits();
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), d, sig, LoanBook.batchesFor(address(pair), d));
        uint256 before = token1.balanceOf(alice);
        vm.prank(alice);
        LoanBook.routerExecute(router, EXECUTE_FOR, inputs);
        assertEq(token1.balanceOf(alice) - before, owed, "the signed batch pays every closed output");
        for (uint256 i; i < aliceIds.length; ++i) {
            assertEq(
                IUniPoolPair(address(pair)).getOrder(aliceIds[i]).owner, address(0), "every closed order is pruned"
            );
        }
        assertLe(claimsBefore - _claims(), owed + aliceIds.length * 3, "the claims drop by the payouts and dust");
        assertGe(claimsBefore - _claims(), owed, "the claims drop at least by the payouts");
        _assertNotShort("executeFor");
    }

    function _bobExits() internal {
        uint256 owed = _allClosed(bobIds);
        uint256 before = token1.balanceOf(bob);
        for (uint256 i; i < bobIds.length; ++i) {
            vm.prank(bob);
            pair.collectOrder(bobIds[i], address(0));
        }
        assertEq(token1.balanceOf(bob) - before, owed, "the direct collects pay every closed output");
        _assertNotShort("collects");
    }

    function test_routerHintedSwap_closesWalls_andASignedBatchExitsThem() public {
        _book();
        uint256 claimsBefore = _claims();
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _swapInput(1_500_000e18, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(user);
        LoanBook.routerExecute(router, SWAP_IN_HINTED, inputs);
        assertGt(_claims(), claimsBefore, "the hinted swap reserved the closed walls' output");
        _assertNotShort("hinted swap");
        _executeForAlice();
        _bobExits();
    }

    function test_routerFlash_aHintedSwapInsideClosesWalls_andTheirExitsPay() public {
        _book();
        uint128 amount = 600_000e18;
        bytes[] memory sub = new bytes[](2);
        sub[0] = _swapInput(amount, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer);
        sub[1] = abi.encode(address(token1), uint256(amount), uint160(amount));
        bytes[] memory outer = new bytes[](2);
        outer[0] =
            abi.encode(address(pair), address(token1), uint256(amount), abi.encodePacked(SWAP_IN_HINTED, TOP_UP), sub);
        outer[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        uint256 before = token0.balanceOf(user);
        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP), outer);
        assertGt(token0.balanceOf(user), before, "the flash's swap delivered");
        _assertNotShort("flash");
        _executeForAlice();
        _bobExits();
    }
}
