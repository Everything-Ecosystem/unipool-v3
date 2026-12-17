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
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationRepegFreezeTest is UniPoolPairFillFixture {
    uint256 internal constant DUE_TICKS = 4;
    uint128 internal constant DUE_LOAN = 10_000e18;
    int16 internal constant DUE_OFFSET = 2;
    uint256 internal constant ROUND_TRIPS = 4;
    uint128 internal constant ROUND_TRIP_IN = 200_000e18;
    uint128 internal constant PUSH_IN = 200_000e18;
    uint128 internal constant PROBE_IN = 1000e18;
    uint256 internal constant ACCRUAL = 7 days;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_settlingTicksLeavesThePriceScaleAndCommitsNoRepeg() public {
        _seedProfitDivergenceAndDueLadder();
        uint256 scaleBefore = _priceScale();
        uint256 repegScale = _scaleASwapCommitsHere();

        vm.recordLogs();
        LiquidationResult memory res = pair.liquidate();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(res.liquidatedTicks0, DUE_TICKS, "the pass settles the whole ladder");
        _assertSettledWithoutRepeg(logs, scaleBefore);
        _assertTheNextSwapRepegsTo(repegScale, scaleBefore);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_stabilize_preambleSettlingTicksLeavesThePriceScaleAndCommitsNoRepeg() public {
        _seedProfitDivergenceAndDueLadder();
        uint256 scaleBefore = _priceScale();
        uint256 repegScale = _scaleASwapCommitsHere();

        vm.recordLogs();
        pair.stabilize();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertSettledWithoutRepeg(logs, scaleBefore);
        _assertTheNextSwapRepegsTo(repegScale, scaleBefore);
    }

    function _scaleASwapCommitsHere() internal returns (uint256 scale_) {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        _swapToken0In(PROBE_IN);
        assertTrue(_has(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), "a swap here repegs");
        assertEq(_loans0(), 0, "the swap's preamble settles the ladder first");
        scale_ = _priceScale();
        vm.revertToState(snap);
        assertEq(_loans0(), DUE_TICKS, "the ladder is back");
    }

    function _assertSettledWithoutRepeg(Vm.Log[] memory logs, uint256 scaleBefore) internal view {
        assertEq(_loans0(), 0, "the ladder settled");
        assertTrue(
            _has(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector), "the commit re-baselines the checkpoint"
        );
        assertFalse(_has(logs, IUniPoolPairCore.RepegCommitted.selector), "the liquidation commits no repeg");
        assertFalse(_has(logs, IUniPoolPairCore.RepegForced.selector), "the liquidation forces no repeg");
        assertEq(_priceScale(), scaleBefore, "the price scale stays frozen");
    }

    function _assertTheNextSwapRepegsTo(uint256 repegScale, uint256 scaleBefore) internal {
        vm.recordLogs();
        _swapToken0In(PROBE_IN);
        assertTrue(_has(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), "the next swap repegs");
        assertNotEq(_priceScale(), scaleBefore, "the next swap moves the scale");
        assertEq(_priceScale(), repegScale, "to the scale the swap would have committed over the settle");
    }

    function _seedProfitDivergenceAndDueLadder() internal {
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
        for (uint256 i; i < DUE_TICKS; ++i) {
            _openToken0Loan(borrower, DUE_LOAN, DUE_OFFSET + int16(uint16(i)));
        }
        for (uint256 i; i < ROUND_TRIPS; ++i) {
            _swapToken0Out(uint128(_swapToken0In(ROUND_TRIP_IN)));
        }
        _swapToken0In(PUSH_IN);
        (uint256 oracle, uint256 lastPrices,,,) = IUniPoolPair(address(pair)).getOracleState();
        assertEq(oracle, _priceScale(), "no oracle move inside the seeding block");
        assertNotEq(lastPrices, oracle, "the push leaves the spot off the oracle");
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        pair.updateState();
        assertEq(_loans0(), DUE_TICKS, "nothing settled while seeding");
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _priceScale() internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = IUniPoolPair(address(pair)).getCurveParams();
    }

    function _loans0() internal view returns (uint256 loans0_) {
        (loans0_,) = LiveLoans.count(IUniPoolPair(address(pair)));
    }

    function _swapToken0In(uint128 amountIn) internal returns (uint256 out_) {
        token0.mint(taker, amountIn);
        uint256 before = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        out_ = token1.balanceOf(taker) - before;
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

    function _has(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) found_ = true;
        }
    }
}
