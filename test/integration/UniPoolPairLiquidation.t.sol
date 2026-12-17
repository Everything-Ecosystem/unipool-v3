// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans, OwnedLoans } from "../utils/LoanLists.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationTest is UniPoolPairFillFixture {
    uint256 internal constant CAP = UniPoolPairConstants.PREAMBLE_LIQUIDATION_ITER;

    uint128 internal constant LOAN = 2e15;

    uint128 internal constant ABSORBED_LOAN = 15_000e18;

    function _seedUnderwaterToken0Backlog(uint256 n) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );

        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 baseTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int16 buffer = IUniPoolPair(address(pair)).getTickBuffer();

        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        for (uint256 i; i < n; ++i) {
            pair.borrowTracked(
                BorrowParams({
                    isToken0: true,
                    loanParams: LoanParams({
                        amountOut: LOAN,
                        liquidationTick: baseTick + buffer + int16(int256(i + 1)),
                        maxCollateralIn: type(uint128).max
                    }),
                    owner: borrower,
                    to: borrower,
                    callbackData: ""
                })
            );
        }
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    function _swapToken1ForToken0(address who) internal {
        token1.mint(who, 1e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: true, to: who, callBackData: "" }));
        vm.stopPrank();
    }

    function _swapToken0ForToken1(address who) internal {
        token0.mint(who, 1e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: false, to: who, callBackData: "" }));
        vm.stopPrank();
    }

    function test_swap_refillSucceedsWhileBacklogExceedsCap_settlingTheBudget() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, CAP + 16, "setup");

        _swapToken0ForToken1(taker);

        (uint256 loans0After,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0After, 16, "the preamble settles the budget's worth and the refill swap proceeds");
    }

    function test_swap_backlogSideOutRevertsWhileBacklogExceedsCap() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        token1.mint(taker, 1e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.swap(SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_distributeProtocolFees_succeedsWhileBacklogExceedsCap() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        pair.distributeProtocolFees();
        (uint256 loans0After,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertLt(loans0After, CAP + 16, "the preamble makes progress instead of reverting");
    }

    function test_borrow_revertsParkedWhileBacklogExceedsCap() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        token1.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({ amountOut: 1e18, liquidationTick: 0, maxCollateralIn: type(uint128).max }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function test_transferLoan_revertsParkedOnADueLoanAboveTheWalkStop() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        LoanId[] memory owned = OwnedLoans.ids(IUniPoolPair(address(pair)), borrower);
        LoanId loanId = owned[owned.length - 1];

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.transferLoan(loanId, taker);

        pair.liquidate(4 * CAP);
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "the refused loan was due");
    }

    function test_transferLoan_succeedsOnceTheParkedBacklogDrains() public {
        address holder = address(0xCAFE);
        (LoanId loanId,) = _openToken1Loan(holder, 100e18, 100);
        _seedUnderwaterToken0Backlog(CAP + 16);

        vm.prank(holder);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.transferLoan(loanId, taker);

        pair.liquidate(4 * CAP);
        vm.prank(holder);
        pair.transferLoan(loanId, taker);
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, taker, "transferred once the backlog drained");
    }

    function test_swap_succeedsAndClears_whenBacklogEqualsCap() public {
        _seedUnderwaterToken0Backlog(CAP);
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, CAP, "setup");

        _swapToken1ForToken0(taker);

        (uint256 loans0After,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0After, 0, "a within-budget backlog settles in-preamble and the action proceeds");
    }

    function test_swap_succeeds_whenBacklogExceedsCapByOne_leavingTheRemainder() public {
        _seedUnderwaterToken0Backlog(CAP + 1);
        _swapToken0ForToken1(taker);
        (uint256 loans0After,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0After, 1, "one loan outlives the budget and waits for the next call");
    }

    function test_boundedLiquidate_clearsBacklog_thenSwapSucceeds() public {
        _seedUnderwaterToken0Backlog(CAP + 16);

        uint256 guard;
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        while (loans0 != 0) {
            pair.liquidate(10);
            (loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
            guard += 1;
            assertLt(guard, CAP + 16, "bounded liquidations make progress");
        }

        _swapToken1ForToken0(taker);
        (uint256 loans0After,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0After, 0, "swap succeeds once the backlog is drained");
    }

    function test_preambleGas_isBounded_regardlessOfBacklogSize() public {
        _seedUnderwaterToken0Backlog(CAP * 3);
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(loans0, CAP, "setup exceeds the budget");

        token0.mint(taker, 1e18);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        SwapParams memory sp =
            SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" });
        uint256 g0 = gasleft();
        pair.swap(sp);
        uint256 used = g0 - gasleft();
        vm.stopPrank();

        assertLt(used, 6_000_000, "preamble liquidation is O(budget), not O(backlog)");
    }

    function test_borrow_revertsBelowTheSideMinimum() public {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 baseTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = baseTick + IUniPoolPair(address(pair)).getTickBuffer() + 1;

        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertGt(minTokenAmount, 1, "the dust floor must be live for this to bite");

        token1.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: minTokenAmount - 1, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: minTokenAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _openToken0Loan(address who, uint128 borrowAmount, int16 tickOffset) internal returns (int24 liqTick) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _openToken1LoanTicked(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (int24 liqTick)
    {
        BorrowParams memory bp = _token1BorrowParams(who, borrowAmount, tickOffset);
        liqTick = bp.loanParams.liquidationTick;
        token0.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _setupBothSidesUnderwater() internal {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        vm.prank(address(factory));
        pair.setLendBorrowBps(10_000);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);

        for (int16 m = 1; m <= 5; m++) {
            _openToken0Loan(borrower, 90_000e18, m);
        }
        for (int16 m = 1; m <= 5; m++) {
            _openToken1LoanTicked(borrower, 80_000e18, m);
        }
        _openToken1LoanTicked(maker, 5000e18, 14);

        vm.warp(vm.getBlockTimestamp() + 2190 days);
    }

    function test_liquidate_oneFullWidthPassReachesTheFixedPointAcrossBothSides() public {
        _setupBothSidesUnderwater();

        LiquidationResult memory pass1 = pair.liquidate(type(uint256).max);
        assertEq(pass1.liquidatedTicks0, 5, "pass 1 sweeps the whole token0 ladder");
        assertEq(
            pass1.liquidatedTicks1,
            6,
            "pass 1 walks token1 at the ENTRY-state threshold: the token0 sweep's mid-pass spot inflation no longer suppresses it"
        );

        (uint256 loans0Final, uint256 loans1Final) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0Final, 0, "no token0 loans survive pass 1");
        assertEq(loans1Final, 0, "no token1 loans survive pass 1 (victim included)");

        LiquidationResult memory pass2 = pair.liquidate(type(uint256).max);
        assertEq(pass2.liquidatedTicks0 + pass2.liquidatedTicks1, 0, "a second full-width pass finds nothing");
        _assertWedgeBoth();
    }

    function test_liquidate_zeroIterationsStillWalksOneTickPerSide() public {
        _setupBothSidesUnderwater();

        (uint256 loans0Before, uint256 loans1Before) = LiveLoans.count(IUniPoolPair(address(pair)));

        LiquidationResult memory res = pair.liquidate(0);
        assertEq(res.liquidatedTicks0, 1, "a zero budget still drains one token0 tick");
        assertEq(res.liquidatedTicks1, 1, "a zero budget still drains one token1 tick");
        assertTrue(res.parked0, "the surviving token0 backlog parks");
        assertTrue(res.parked1, "the surviving token1 backlog parks");

        (uint256 loans0After, uint256 loans1After) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0After, loans0Before - 1, "one token0 loan closes");
        assertEq(loans1After, loans1Before - 1, "one token1 loan closes");

        LiquidationResult memory pass = pair.liquidate(type(uint256).max);
        assertEq(pass.liquidatedTicks0, 4, "the rest of the token0 ladder survives");
        assertEq(pass.liquidatedTicks1, 5, "the rest of the token1 ladder survives");
    }

    function test_previewReserves_matchTheCommittedFullWidthPass() public {
        _setupBothSidesUnderwater();

        (uint256 preview0, uint256 preview1) = IUniPoolPair(address(pair)).previewReserves();
        LiquidationResult memory pass1 = pair.liquidate(type(uint256).max);
        assertEq(preview0, uint256(pass1.reserve0), "preview reserve0 == committed pass reserve0");
        assertEq(preview1, uint256(pass1.reserve1), "preview reserve1 == committed pass reserve1");
    }

    function test_stabilizePreamble_settlesTheCrossSideCascadeInOneTx() public {
        _setupBothSidesUnderwater();

        pair.distributeProtocolFees();

        (uint256 loans0, uint256 loans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, 0, "one liquidateUntilStable preamble settles the token0 ladder");
        assertEq(loans1, 0, "one liquidateUntilStable preamble settles both token1 tiers and the victim");
        _assertWedgeBoth();
    }

    function _seedDefaultedLoan() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );

        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 baseTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);

        token1.mint(borrower, 500_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: ABSORBED_LOAN,
                    liquidationTick: baseTick + IUniPoolPair(address(pair)).getTickBuffer() + 1,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 7300 days);
        pair.updateState();

        Ledger memory l0 = pair.ledger0();
        assertEq(l0.totalSupplyShares, l0.reserveShares, "the borrowed side carries LP reserve shares only");
        uint256 grossDebt = uint256(ABSORBED_LOAN) * IUniPoolPair(address(pair)).getInterestMultiplier0() / RAY;
        assertGt(grossDebt, l0.pricingReserve, "the accrued debt no longer fits the raw reserve");
        assertLt(ABSORBED_LOAN, l0.pricingReserve, "the principal alone still fits");
    }

    function test_liquidate_settlesATickWhoseGrossDebtExceedsTheReserve() public {
        _seedDefaultedLoan();

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertEq(res.liquidatedTicks0, 1, "the settleable tick is liquidated");
        assertFalse(res.parked0, "a settleable tick must not park the side");
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, 0, "the defaulted loan is gone");
    }

    function test_liquidate_chargesTheReserveForPrincipalNotTheJuniorInterest() public {
        _seedDefaultedLoan();
        uint256 reserveBefore = pair.ledger0().pricingReserve;
        uint256 sharesBefore = pair.ledger0().reserveShares;

        pair.liquidate(type(uint256).max);

        Ledger memory l0 = pair.ledger0();
        assertEq(reserveBefore - l0.pricingReserve, ABSORBED_LOAN, "only the principal leaves the reserve");
        assertLt(l0.reserveShares, sharesBefore, "the junior book absorbs the dead interest in shares");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_isNotFencedByASettleableTick() public {
        _seedDefaultedLoan();

        uint256 balance = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        (uint256 amount0, uint256 amount1) = pair.burn(balance / 10, lp);

        assertGt(amount0 + amount1, 0, "the LP exit clears once the settleable tick is settled");
    }
}
