// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FrontReason,
    InterestParams,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairBudgetStopSwapNoRepegTest is UniPoolPairFillFixture {
    address internal survivor = address(0xDEEB);

    uint256 internal constant BUDGET = UniPoolPairConstants.PREAMBLE_LIQUIDATION_ITER;
    uint128 internal constant DUE_LOAN = 2e15;
    uint128 internal constant SURVIVOR_LOAN = 15_000e18;
    int16 internal constant SURVIVOR_OFFSET = 200;
    uint128 internal constant LENT_WALL = 50_000e18;
    uint256 internal constant ROUND_TRIPS = 4;
    uint128 internal constant ROUND_TRIP_IN = 200_000e18;
    uint128 internal constant PUSH_IN = 200_000e18;
    uint128 internal constant SWAP_IN = 300_000e18;
    uint128 internal constant PROBE_IN = 1000e18;
    uint256 internal constant ACCRUAL = 50 days;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_admittedPastABudgetStopCommitsNoRepegAndAdvancesNoFront() public {
        _seed(BUDGET);
        uint256 scaleBefore = _priceScale();
        int256 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertEq(frontBefore, 0, "no front ledger before the pass");
        _assertAKeeperDrainedSwapRepegsAndFronts(scaleBefore);

        vm.recordLogs();
        _swapToken0Out(SWAP_IN);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_loans0(), 1, "the preamble spends the budget on the ladder and the survivor stays");
        assertTrue(_has(logs, IUniPoolPairCore.OrderFilled.selector), "the admitted swap fills the lent wall");
        assertFalse(_has(logs, IUniPoolPairCore.RepegCommitted.selector), "the parked verdict commits no repeg");
        assertEq(_priceScale(), scaleBefore, "the price scale stays");
        (uint256 bookings, uint128 consumed, int128 ledgerAfter) = _fillBooking(logs);
        assertEq(bookings, 1, "one fill booking");
        assertEq(consumed, _heldReserveCredit(logs), "the fill consumes only the credit the pass kept");
        assertEq(ledgerAfter, 0, "and advances nothing past it");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), frontBefore, "the front ledger ends where it began");

        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.recordLogs();
        _swapToken0In(PROBE_IN);

        assertTrue(_has(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), "the next swap repegs");
        assertNotEq(_priceScale(), scaleBefore, "the next swap moves the scale");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_backlogOneUnderTheBudgetSettlesUnparkedAndTheSwapRepegsAndFronts() public {
        _seed(BUDGET - 1);
        uint256 scaleBefore = _priceScale();

        vm.recordLogs();
        _swapToken0Out(SWAP_IN);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_loans0(), 1, "the preamble settles the ladder and the survivor stays");
        assertTrue(_has(logs, IUniPoolPairCore.RepegCommitted.selector), "a settled preamble leaves the repeg open");
        assertTrue(_has(logs, IUniPoolPairCore.YieldFronted.selector), "a settled preamble leaves the front open");
        assertNotEq(_priceScale(), scaleBefore, "the swap moves the scale");
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the fill advances a front");
    }

    function _assertAKeeperDrainedSwapRepegsAndFronts(uint256 scaleBefore) internal {
        uint256 snap = vm.snapshotState();
        assertEq(pair.liquidate(type(uint256).max).liquidatedTicks0, BUDGET, "a keeper drains the whole ladder");
        vm.recordLogs();
        _swapToken0Out(SWAP_IN);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_has(logs, IUniPoolPairCore.RepegCommitted.selector), "after a keeper drain the swap repegs");
        assertTrue(_has(logs, IUniPoolPairCore.YieldFronted.selector), "after a keeper drain the swap fronts");
        assertNotEq(_priceScale(), scaleBefore, "after a keeper drain the scale moves");
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "after a keeper drain the fill advances a front");
        vm.revertToState(snap);
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _seed(uint256 dueTicks) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        for (uint256 i; i < ROUND_TRIPS; ++i) {
            _swapToken0Out(uint128(_swapToken0In(ROUND_TRIP_IN)));
        }
        _swapToken0In(PUSH_IN);
        (uint256 oracle,,,,) = IUniPoolPair(address(pair)).getOracleState();
        assertEq(oracle, _priceScale(), "no oracle move inside the seeding block");
        vm.warp(vm.getBlockTimestamp() + IUniPoolPair(address(pair)).getPriceDecay());
        pair.updateState();
        token0.mint(maker, LENT_WALL);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, _spotTick() - 1, LENT_WALL, true, address(0));
        vm.stopPrank();
        _openToken0Loan(survivor, SURVIVOR_LOAN, SURVIVOR_OFFSET);
        for (uint256 i; i < dueTicks; ++i) {
            _openToken0Loan(borrower, DUE_LOAN, int16(int256(i + 1)));
        }
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        pair.updateState();
        assertEq(_loans0(), dueTicks + 1, "nothing settled while seeding");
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
        uint256 price = FixedPointMathLib.fullMulDivUp(WAD, WAD, pair.spotWadUp());
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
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

    function _heldReserveCredit(Vm.Log[] memory logs) internal view returns (uint128 credit_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.FrontingUnwound.selector) {
                continue;
            }
            (bool isToken0, uint128 unwound,, bool isLoss) = abi.decode(logs[i].data, (bool, uint128, int128, bool));
            assertTrue(isToken0 && !isLoss, "the pass keeps reserve as a token0 credit");
            credit_ = unwound;
            ++n;
        }
        assertEq(n, 1, "one held-reserve credit");
        assertGt(credit_, 0, "the pass keeps reserve for the seniors");
    }

    function _fillBooking(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 count_, uint128 fronted_, int128 ledgerAfter_)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.YieldFronted.selector) {
                continue;
            }
            (bool isToken0, FrontReason reason, uint128 fronted, int128 ledgerAfter) =
                abi.decode(logs[i].data, (bool, FrontReason, uint128, int128));
            assertTrue(isToken0, "the wall's input side books");
            assertEq(uint8(reason), uint8(FrontReason.FILL), "a fill booking");
            (fronted_, ledgerAfter_) = (fronted, ledgerAfter);
            ++count_;
        }
    }

    function _has(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) found_ = true;
        }
    }
}
