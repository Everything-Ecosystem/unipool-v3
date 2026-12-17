// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationRealizedFeeIdentityTest is UniPoolPairFillFixture {
    address internal survivor = address(0xDEEB);

    uint256 internal constant DUE_TICKS = 6;
    uint128 internal constant DUE_LOAN = 10_000e18;
    int16 internal constant DUE_OFFSET = 2;
    uint128 internal constant SURVIVOR_LOAN = 50_000e18;
    int16 internal constant SURVIVOR_OFFSET = 200;
    uint128 internal constant FEE_SWAP = 20_000e18;
    uint256 internal constant ACCRUAL = 10 days;

    function test_liquidate_eachOneTickPassBesideASurvivorKeepsTheRealizedFeeReserveExactly() public {
        _seedDueLadderBesideASurvivor();
        Ledger memory pre = pair.ledger0();
        uint256 realized = IUniPoolPair(address(pair)).getRealizedFeeReserve(true);

        uint256 writtenOff;
        for (uint256 i; i < DUE_TICKS; ++i) {
            uint256 potBefore = pair.ledger0().protocolFeesAccumulated;
            vm.recordLogs();
            LiquidationResult memory res = pair.liquidate(1);
            uint256 tickWriteOffs = _tickWriteOffs(vm.getRecordedLogs());

            assertEq(res.liquidatedTicks0, 1, "one tick per pass");
            assertEq(
                IUniPoolPair(address(pair)).getRealizedFeeReserve(true),
                realized,
                "the pass leaves the realized fee reserve where it was"
            );
            assertEq(
                potBefore - pair.ledger0().protocolFeesAccumulated,
                tickWriteOffs,
                "the pot falls by the pass's tick write-offs"
            );
            writtenOff += tickWriteOffs;
        }

        assertEq(pair.liquidate(1).liquidatedTicks0, 0, "the ladder drained");
        _assertSurvivorBook(pre, realized, writtenOff);
    }

    function test_liquidate_oneMultiTickPassBesideASurvivorKeepsTheRealizedFeeReserveExactly() public {
        _seedDueLadderBesideASurvivor();
        Ledger memory pre = pair.ledger0();
        uint256 realized = IUniPoolPair(address(pair)).getRealizedFeeReserve(true);

        vm.recordLogs();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        uint256 writtenOff = _tickWriteOffs(vm.getRecordedLogs());

        assertEq(res.liquidatedTicks0, DUE_TICKS, "the pass settles the whole ladder");
        assertEq(
            pre.protocolFeesAccumulated - pair.ledger0().protocolFeesAccumulated,
            writtenOff,
            "the pot falls by the pass's tick write-offs"
        );
        _assertSurvivorBook(pre, realized, writtenOff);
    }

    function _assertSurvivorBook(Ledger memory pre, uint256 realized, uint256 writtenOff) internal view {
        Ledger memory post = pair.ledger0();
        assertGt(realized, 0, "the pot holds realized fees");
        assertGt(pre.unrealizedInterestCut, 0, "the pot holds a tracked cut");
        assertEq(post.totalBorrowed, SURVIVOR_LOAN, "the survivor stays open");
        assertGt(post.unrealizedInterestCut, 0, "the survivor's cut stays tracked");
        assertGt(writtenOff, 0, "the passes write off the dead cut");
        assertEq(
            IUniPoolPair(address(pair)).getRealizedFeeReserve(true), realized, "the realized fee reserve is unchanged"
        );
        assertEq(
            pre.protocolFeesAccumulated - post.protocolFeesAccumulated,
            writtenOff,
            "the pot falls by the sum of the tick write-offs"
        );
        assertEq(
            pre.unrealizedInterestCut - post.unrealizedInterestCut,
            writtenOff,
            "the tracked cut falls by what the pot wrote off"
        );
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _seedDueLadderBesideASurvivor() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        _openToken0Loan(survivor, SURVIVOR_LOAN, SURVIVOR_OFFSET);
        for (uint256 i; i < DUE_TICKS; ++i) {
            _openToken0Loan(borrower, DUE_LOAN, DUE_OFFSET + int16(uint16(i)));
        }
        token0.mint(taker, FEE_SWAP);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: FEE_SWAP, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        pair.updateState();
        (uint256 previewed,) = IUniPoolPair(address(pair)).previewReserves();
        assertLt(previewed, pair.ledger0().pricingReserve, "the ladder is due");
    }

    function _openToken0Loan(address who, uint128 amount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        token1.mint(who, 100_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _tickWriteOffs(Vm.Log[] memory logs) internal view returns (uint256 sum_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.LiquidatedTick.selector) {
                continue;
            }
            (bool isToken0,,,,,,, uint128 protocolFeeWriteOff) =
                abi.decode(logs[i].data, (bool, uint256, uint128, uint128, uint128, uint128, uint256, uint128));
            assertTrue(isToken0, "only the token0 ladder settles");
            sum_ += protocolFeeWriteOff;
        }
    }
}
