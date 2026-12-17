// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairPullSaturatedBalanceTest is UniPoolPairFillFixture, IUniPoolPairRepayCallback {
    using FixedPointMathLib for uint256;

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolPairRepayCallback).interfaceId || interfaceId == 0x01ffc9a7;
    }

    function uniPoolPairRepayCallback(IERC20, uint256, address, bytes calldata) external { }

    function test_repay_saturatedPairBalanceRevertsInsufficientPayment() public {
        token1.mint(address(this), type(uint256).max - token1.totalSupply());
        (LoanId loanId,) = _openToken1Loan(address(this), 1000e18, 1);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);

        token1.transfer(address(pair), token1.balanceOf(address(this)));
        assertEq(token1.balanceOf(address(pair)), type(uint256).max, "the pair holds the whole supply");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.repay(_repayParams(loanId, loan.amount));
    }

    function test_borrow_saturatedCollateralBalanceRevertsInsufficientLoanFee() public {
        BorrowParams memory bp = _token1BorrowParams(borrower, 1000e18, 1);
        token0.mint(borrower, 5_000_000e18);
        _mockPairBalance(token0, type(uint256).max);

        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        pair.borrow(bp);
        vm.stopPrank();
    }

    function test_mint_saturatedBalanceRevertsInsufficientPayment() public {
        token0.mint(owner, 100e18);
        token1.mint(owner, 50e18);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        _mockPairBalance(token0, type(uint256).max);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.mint(20e18, 10e18, owner, "");
    }

    function test_lendAssets_saturatedBalanceRevertsInsufficientPayment() public {
        token0.mint(maker, 100e18);
        _mockPairBalance(token0, type(uint256).max);

        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.lendAssets(true, 100e18, address(0));
        vm.stopPrank();
    }

    function test_placeOrder_saturatedBalanceRevertsInsufficientPayment() public {
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) - 5;
        token0.mint(maker, 100e18);
        _mockPairBalance(token0, type(uint256).max);

        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.placeOrderTracked(true, tick, 100e18, false, address(0));
        vm.stopPrank();
    }

    function test_repay_atTheSaturatedBoundaryRepaysInFull() public {
        (LoanId loanId,) = _openToken1Loan(borrower, 1000e18, 1);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 amountToRepay =
            uint256(loan.scaledDebt).fullMulDivUp(IUniPoolPair(address(pair)).getInterestMultiplier1(), RAY);

        token1.mint(address(pair), type(uint256).max - amountToRepay - token1.balanceOf(address(pair)));
        token1.mint(borrower, amountToRepay - token1.balanceOf(borrower));
        assertEq(token1.totalSupply(), type(uint256).max, "the supply is saturated");

        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool success, uint256 remaining) = pair.repay(_repayParams(loanId, loan.amount));
        vm.stopPrank();

        assertTrue(success, "the repay at the boundary succeeds");
        assertEq(remaining, 0, "the loan is closed");
        assertEq(token1.balanceOf(address(pair)), type(uint256).max, "the pair now holds the whole supply");
    }

    function _mockPairBalance(IERC20 token, uint256 balance) internal {
        vm.mockCall(
            address(token), abi.encodeWithSelector(IERC20.balanceOf.selector, address(pair)), abi.encode(balance)
        );
    }

    function _repayParams(LoanId loanId, uint128 amount) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }
}
