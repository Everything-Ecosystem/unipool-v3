// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";

contract UniPoolPairBurnScaledCheckpointTest is UniPoolPairLockFixture {
    uint64 internal constant GAMMA = 145_000_000_000_000;
    uint256 internal constant GENESIS0 = 10_000e6;
    uint256 internal constant GENESIS1 = 0.1e8;
    uint256 internal constant DUST_BURNS = 600;
    uint256 internal constant ONE_BLOCK = 12;
    uint256 internal constant LOAN_TICK_MARGIN = 40;

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.curve.gamma = GAMMA;
    }

    function setUp() public override {
        super.setUp();
        _deployPair(6, 8, GENESIS0, GENESIS1);
    }

    function _burnDust(uint256 count) internal {
        uint256 lpStep = _supply() * 19 / (10 * GENESIS1);
        for (uint256 i; i < count; ++i) {
            vm.prank(lp);
            pair.burn(lpStep, lp);
        }
        vm.warp(vm.getBlockTimestamp() + ONE_BLOCK);
    }

    function _swapIn(bool token0In, uint256 amountIn) internal {
        _give(token0In ? token0 : token1, trader, amountIn);
        vm.prank(trader);
        pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !token0In, to: trader, callBackData: ""
            })
        );
    }

    function _restOrder(int24 tick) internal {
        _give(token0, maker, GENESIS0 / 100);
        vm.prank(maker);
        pair.placeOrder(true, tick, uint128(GENESIS0 / 100), false, maker);
    }

    function _loan() internal view returns (BorrowParams memory params_) {
        (bool priced, int24 tick) = _loanTick(true, LOAN_TICK_MARGIN);
        assertTrue(priced, "the loan tick prices");
        uint256 amount = _loanAmount(true, tick, 100) / 2;
        assertGt(amount, 0, "the tick admits a loan");
        params_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _borrow(BorrowParams memory params) internal {
        _give(token1, borrower, type(uint128).max);
        vm.prank(borrower);
        pair.borrow(params);
    }

    function test_swap_placeOrderAndBorrowAreOpenWithoutTheBurns() public {
        int24 orderTick = _spotTick() - 3;
        BorrowParams memory loan = _loan();
        _burnDust(0);

        _swapIn(true, GENESIS0 / 100);
        _swapIn(false, GENESIS1 / 100);
        _restOrder(orderTick);
        _borrow(loan);
    }

    function test_swap_token0InTradesAfterConsecutiveDustBurns() public {
        _burnDust(DUST_BURNS);

        _swapIn(true, GENESIS0 / 100);
    }

    function test_swap_token1InTradesAfterConsecutiveDustBurns() public {
        _burnDust(DUST_BURNS);

        _swapIn(false, GENESIS1 / 100);
    }

    function test_placeOrder_restsAfterConsecutiveDustBurns() public {
        int24 orderTick = _spotTick() - 3;
        _burnDust(DUST_BURNS);

        _restOrder(orderTick);
    }

    function test_borrow_opensAfterConsecutiveDustBurns() public {
        BorrowParams memory loan = _loan();
        _burnDust(DUST_BURNS);

        _borrow(loan);
    }

    function test_swap_tradesAfterTheLastLpExit() public {
        (,, bool feeExempt) = _burnAll(lp);
        assertTrue(feeExempt, "the last LP exits");
        assertEq(_status(), PRICED, "the lock's slice prices");
        vm.warp(vm.getBlockTimestamp() + ONE_BLOCK);

        _swapIn(true, GENESIS0 / 100_000);
    }

    function test_swap_tradesAfterConsecutiveDustBurnsAndAMint() public {
        _burnDust(DUST_BURNS);
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        _mintAs(newcomer, reserve0 / 1000, reserve1 / 1000);

        _swapIn(true, GENESIS0 / 100);
    }
}
