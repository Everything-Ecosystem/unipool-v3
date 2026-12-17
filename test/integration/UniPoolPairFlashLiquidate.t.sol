// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";

import { LiquidationResult, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { ExitSizerProjectionBase } from "./UniPoolPairExitSizerProjection.t.sol";

contract FlashLiquidateKeeper is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    uint256 public settledTicks0;
    uint256 public settledTicks1;
    uint256 public pairBalanceInFlash;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(address token, uint256 amount) external {
        PAIR.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        LiquidationResult memory res = PAIR.liquidate();
        settledTicks0 = res.liquidatedTicks0;
        settledTicks1 = res.liquidatedTicks1;
        pairBalanceInFlash = IERC20(token).balanceOf(address(PAIR));
        IERC20(token).approve(address(PAIR), amount + fee);
    }
}

contract SwapCallbackLiquidator is IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;

    uint256 internal iter;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function swapAndLiquidate(SwapParams calldata params, uint256 liquidateIter) external {
        iter = liquidateIter;
        PAIR.swap(params);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        if (iter == 0) PAIR.liquidate();
        else PAIR.liquidate(iter);
        token.transfer(address(PAIR), amount);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolSwapCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolPairFlashLiquidateTest is ExitSizerProjectionBase {
    uint256 internal constant DUE_WARP = 60 days;

    function _seedDueLadder() internal {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + DUE_WARP);
        pair.updateState();
        _assertCascadeIsPending("due ladder");
    }

    function _pairState() internal view returns (bytes32 hash_) {
        hash_ = keccak256(
            abi.encode(token0.balanceOf(address(pair)), token1.balanceOf(address(pair)), pair.ledger0(), pair.ledger1())
        );
    }

    function _liveLoans() internal view returns (uint256 live0_, uint256 live1_) {
        (live0_, live1_) = LiveLoans.count(IUniPoolPair(address(pair)));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_settlesADueLadderInsideAFlashLoanAndTheBookStaysBacked() public {
        _seedDueLadder();
        (uint256 live0Before,) = _liveLoans();
        uint256 snap = vm.snapshotState();
        LiquidationResult memory alone = pair.liquidate();
        bytes32 aloneState = _pairState();
        vm.revertToState(snap);
        assertGt(alone.liquidatedTicks0, 0, "setup: a standalone liquidate settles no tick");

        FlashLiquidateKeeper keeper = new FlashLiquidateKeeper(IUniPoolPair(address(pair)));
        uint256 balance0 = token0.balanceOf(address(pair));
        uint256 amount = balance0 / 2;
        keeper.flash(address(token0), amount);

        assertEq(keeper.settledTicks0(), alone.liquidatedTicks0, "the mid-flash walk settled other token0 ticks");
        assertEq(keeper.settledTicks1(), alone.liquidatedTicks1, "the mid-flash walk settled other token1 ticks");
        assertEq(keeper.pairBalanceInFlash(), balance0 - amount, "the walk ran with the flashed principal out");
        assertEq(token0.balanceOf(address(pair)), balance0, "the flash was repaid in full");
        assertEq(_pairState(), aloneState, "the mid-flash settle committed other state than a standalone liquidate");
        (uint256 live0After,) = _liveLoans();
        assertLt(live0After, live0Before, "the mid-flash walk closed no loan");
        _assertSolvent("after the mid-flash liquidation");
    }

    function test_liquidate_reenteredFromASwapCallbackReverts() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        SwapCallbackLiquidator liquidator = new SwapCallbackLiquidator(IUniPoolPair(address(pair)));
        token0.mint(address(liquidator), 1000e18);
        SwapParams memory params = SwapParams({
            amountIn: 1000e18, amountOut: 0, isToken0Out: false, to: address(liquidator), callBackData: ""
        });

        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        liquidator.swapAndLiquidate(params, 0);

        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        liquidator.swapAndLiquidate(params, 400);
    }
}
