// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanParams, OrderValue, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLentExitAfterDebtBypassFixture } from "./UniPoolPairLentExitAfterDebtAttack.t.sol";
import { defaultCurve } from "./UniPoolPairLentExitAfterDebtFixture.t.sol";

contract UniPoolPairLentExitAfterDebtClosedOrderTest is UniPoolPairLentExitAfterDebtBypassFixture {
    address internal fenceMaker = makeAddr("fenceMaker");
    address internal fenceTaker = makeAddr("fenceTaker");

    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_cancelOrder_forCashAfterABorrow_paysAWholeFilledLentOrderItsFilledOutputOnly() public {
        _setLendBorrowBps(9000);
        (uint256 filledId, bytes memory filledBatch, uint256 filledOutput) = _placeAndFillWhole();
        (uint256 restingId, bytes memory restingBatch) = _placeResting();
        assertFalse(_p().getOrderValue(restingBatch, restingId).closed, "setup: the control order rests");
        _borrowToken1();
        assertEq(_p().getLentExitCapacity(false), 0, "the fence is up on token1");

        _cancelClosedAndCheck(filledId, filledBatch, filledOutput);

        vm.prank(fenceMaker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().cancelOrder(restingId, 0, true, fenceMaker, restingBatch);
        _check("after the closed order's cancel");
    }

    function _place() internal returns (uint256 orderId_, bytes memory batch_) {
        token1.mint(fenceMaker, 1000e18);
        vm.startPrank(fenceMaker);
        token1.approve(address(_p()), type(uint256).max);
        (orderId_,, batch_) = _p().placeOrder(false, _orderTick(false), 1000e18, true, fenceMaker);
        vm.stopPrank();
    }

    function _placeResting() internal returns (uint256 orderId_, bytes memory batch_) {
        token1.mint(fenceMaker, 1000e18);
        vm.startPrank(fenceMaker);
        int24 tick = _orderTick(false);
        for (uint256 i; i < 2000; ++i) {
            try _p().placeOrder(false, tick, 1000e18, true, fenceMaker) returns (uint256 id, uint128, bytes memory b) {
                (orderId_, batch_) = (id, b);
                break;
            } catch {
                ++tick;
            }
        }
        vm.stopPrank();
        assertGt(batch_.length, 0, "setup: a lent token1 order rests above the moved spot");
    }

    function _placeAndFillWhole() internal returns (uint256 orderId_, bytes memory batch_, uint256 output_) {
        (orderId_, batch_) = _place();
        (uint256 reserve0,) = _p().getReserves();
        token0.mint(fenceTaker, reserve0);
        vm.startPrank(fenceTaker);
        token0.approve(address(_p()), type(uint256).max);
        _p()
            .swap(
                SwapParams({
                amountIn: uint128(reserve0 / 4), amountOut: 0, isToken0Out: false, to: fenceTaker, callBackData: ""
            })
            );
        vm.stopPrank();
        OrderValue memory filled = _p().getOrderValue(batch_, orderId_);
        assertTrue(filled.closed, "setup: the swap fills the lent order whole");
        assertEq(filled.value, 0, "setup: nothing of token1 rests");
        assertGt(filled.yieldOutput, 0, "setup: the fill owes the maker token0");
        output_ = filled.yieldOutput;
    }

    function _borrowToken1() internal {
        int24 loanTick = _loanTickAt(false, LOAN_MARGIN);
        vm.prank(fenceTaker);
        _p()
            .borrow(
                BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                amountOut: 500e18, liquidationTick: loanTick, maxCollateralIn: type(uint128).max
            }),
                owner: fenceTaker,
                to: fenceTaker,
                callbackData: ""
            })
            );
    }

    function _cancelClosedAndCheck(uint256 orderId, bytes memory batch, uint256 output) internal {
        (,, uint128 supplyBefore, uint128 lentOrderBefore, uint128 lentCollatBefore,) = _p().getSideLedger(false);
        uint256 token1Before = token1.balanceOf(fenceMaker);
        uint256 token0Before = token0.balanceOf(fenceMaker);
        vm.prank(fenceMaker);
        _p().cancelOrder(orderId, 0, true, fenceMaker, batch);
        (,, uint128 supplyAfter, uint128 lentOrderAfter, uint128 lentCollatAfter,) = _p().getSideLedger(false);
        assertEq(token1.balanceOf(fenceMaker), token1Before, "no token1 left in cash");
        assertEq(token0.balanceOf(fenceMaker) - token0Before, output, "only the token0 filled output left");
        assertEq(supplyAfter, supplyBefore, "token1 supply untouched");
        assertEq(lentOrderAfter, lentOrderBefore, "token1 lent orders untouched");
        assertEq(lentCollatAfter, lentCollatBefore, "token1 lent collateral untouched");
    }
}
