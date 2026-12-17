// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairSwapResidualGateEdgeTest is UniPoolPairFillFixture {
    uint256 internal constant DEBT = 790_000e18;
    uint256 internal constant GAP = 5000e18;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (1_000_000e18, 1_000_000e18);
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _borrowUpTo(bool isToken0, uint256 target) internal {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, 100_000_000e18);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        int24 base = _baseTick(isToken0);
        uint256 borrowed;
        for (int24 offset = 2; offset < 40 && borrowed < target; ++offset) {
            (uint256 onTick, uint256 inRange) = _view().getAvailableBorrow(base + offset, isToken0);
            uint256 amount = onTick < inRange ? onTick : inRange;
            if (amount < 1e18) continue;
            if (amount > target - borrowed) amount = target - borrowed;
            _borrowAt(isToken0, base + offset, uint128(amount));
            borrowed += amount;
        }
        assertEq(borrowed, target, "setup: the side borrowed the whole target");
    }

    function _baseTick(bool isToken0) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        uint256 price = isToken0 ? r1 * WAD / r0 : r0 * WAD / r1;
        uint256 multiplier = isToken0 ? _view().getInterestMultiplier0() : _view().getInterestMultiplier1();
        tick_ = _view().calcTickAtPrice(price, multiplier, _view().previewYieldAccumulator(isToken0), true)
            + _view().getTickBuffer();
    }

    function _borrowAt(bool isToken0, int24 tick, uint128 amount) internal {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        pair.borrowTracked(bp);
    }

    function _firstInputReaching(bool isToken0Out, uint256 target) internal view returns (uint128 hi_) {
        uint128 lo = 1;
        hi_ = 1e18;
        while (pair.pureCurveOut(isToken0Out, hi_) < target) {
            lo = hi_;
            hi_ *= 2;
        }
        while (lo + 1 < hi_) {
            uint128 mid = lo + (hi_ - lo) / 2;
            if (pair.pureCurveOut(isToken0Out, mid) < target) lo = mid;
            else hi_ = mid;
        }
    }

    function _armTaker(bool isToken0Out, uint128 amountIn) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
    }

    function _params(bool isToken0Out, uint128 amountIn) internal view returns (SwapParams memory params_) {
        params_ =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" });
    }

    function _landingInput(bool isToken0Out) internal returns (uint128 amountIn_, uint256 residual_) {
        _borrowUpTo(isToken0Out, DEBT);
        uint256 free = _view().getFreeReserve(isToken0Out);
        amountIn_ = _firstInputReaching(isToken0Out, free - GAP);
        residual_ = pair.pureCurveOut(isToken0Out, amountIn_);
        assertLt(residual_, free, "setup: the residual sits under the free reserve before the last borrow");
    }

    function _settleFreeAt(bool isToken0Out, uint256 freeTarget) internal {
        _borrowUpTo(isToken0Out, _view().getFreeReserve(isToken0Out) - freeTarget);
        assertEq(_view().getFreeReserve(isToken0Out), freeTarget, "setup: the debt leaves the target free reserve");
        assertEq(pair.committedFreeReserve(isToken0Out), freeTarget, "setup: the view reads the committed quantity");
    }

    function _assertBothRefuse(bool isToken0Out, uint128 amountIn) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _view().quoteAmountOut(isToken0Out, amountIn);

        _armTaker(isToken0Out, amountIn);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(_params(isToken0Out, amountIn));
    }

    function _assertLands(bool isToken0Out, uint128 amountIn, uint256 residual) internal {
        (uint128 quoted, uint256 wallOut,, uint256 residualOut) = _view().quoteAmountOut(isToken0Out, amountIn);
        assertEq(wallOut, 0, "no wall in path: the residual is the whole output");
        assertEq(residualOut, residual, "the quote's residual is one wei under the free reserve");
        assertEq(quoted, residual, "the quote delivers the residual");

        MockERC20 tout = isToken0Out ? token0 : token1;
        uint256 before = tout.balanceOf(taker);
        _armTaker(isToken0Out, amountIn);
        vm.prank(taker);
        pair.swap(_params(isToken0Out, amountIn));
        assertEq(tout.balanceOf(taker) - before, residual, "a residual one wei under the free reserve lands");
        assertEq(_view().getFreeReserve(isToken0Out), 1, "the landed swap leaves exactly one wei free");
    }

    function _assertGateIsStrict(bool isToken0Out) internal {
        (uint128 amountIn, uint256 residual) = _landingInput(isToken0Out);
        uint256 snap = vm.snapshotState();

        _settleFreeAt(isToken0Out, residual);
        assertEq(pair.pureCurveOut(isToken0Out, amountIn), residual, "the extra debt leaves the curve unmoved");
        _assertBothRefuse(isToken0Out, amountIn);

        vm.revertToState(snap);
        _settleFreeAt(isToken0Out, residual + 1);
        _assertLands(isToken0Out, amountIn, residual);
    }

    function test_swap_residualEqualToTheFreeReserveReverts_token0Out() public {
        _assertGateIsStrict(true);
    }

    function test_swap_residualEqualToTheFreeReserveReverts_token1Out() public {
        _assertGateIsStrict(false);
    }
}
