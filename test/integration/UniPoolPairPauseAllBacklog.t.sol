// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { BorrowParams, LiquidationResult, LoanId, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { logsHash } from "../utils/StateDiff.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairPauseAllBacklogTest is UniPoolPairFillFixture {
    uint64 internal constant LIQUIDATION_BITS = 0x300000;
    uint64 internal constant EXIT_BITS = 0x668ff800;
    uint64 internal constant ENTRY_BITS = 0x190007ff;
    uint64 internal constant EVERY_BIT = 0xffffffffffffffff;
    uint128 internal constant LOAN = 5000e18;
    uint256 internal constant DONATION = 1000e18;
    uint256 internal constant WAIT = 1 days;

    address internal recipient = address(0x5C1A);

    IUniPoolPair internal views;
    LoanId[] internal loans;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        _open(4);
        _open(6);
        _open(8);
        _crashToken0In(2_800_000e18);
    }

    function _open(int16 offset) internal {
        (LoanId id,) = _openToken1Loan(borrower, LOAN, offset);
        loans.push(id);
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _expectPaused(uint64 flag) internal {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag));
    }

    function _distinctLoanTicks() internal view returns (uint256 count_) {
        int24[] memory seen = new int24[](loans.length);
        for (uint256 i; i < loans.length; ++i) {
            int24 tick = views.getLoan(loans[i]).tick;
            bool known;
            for (uint256 j; j < count_; ++j) {
                known = known || seen[j] == tick;
            }
            if (!known) seen[count_++] = tick;
        }
    }

    function _activeLoans() internal view returns (uint256 active_) {
        for (uint256 i; i < loans.length; ++i) {
            if (views.getIsLoanActive(loans[i])) ++active_;
        }
    }

    function _state() internal view returns (bytes memory encoded_) {
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        (, bytes memory curve) = address(pair).staticcall(abi.encodeCall(IUniPoolPairViews.getCurveParams, ()));
        (, bytes memory oracle) = address(pair).staticcall(abi.encodeCall(IUniPoolPairViews.getOracleState, ()));
        encoded_ = abi.encode(
            pair.ledger0(),
            pair.ledger1(),
            priceBuy,
            priceSell,
            curve,
            oracle,
            views.getLastUpdateTimestamp(),
            lpOf(address(pair)).totalSupply(),
            token0.balanceOf(address(pair)),
            token1.balanceOf(address(pair))
        );
    }

    function _count(Vm.Log[] memory logs, bytes32 topic) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == topic) ++count_;
        }
    }

    function _forceRepegAt(uint256 timestamp) internal returns (bool committed_, Vm.Log[] memory logs_) {
        vm.warp(timestamp);
        vm.recordLogs();
        committed_ = factory.forceRepeg(_pairs())[0];
        logs_ = vm.getRecordedLogs();
    }

    function _skimAt(uint256 timestamp) internal returns (uint256 skimmed_, Vm.Log[] memory logs_) {
        vm.warp(timestamp);
        vm.recordLogs();
        skimmed_ = factory.skimSurplus(views, true, recipient, type(uint256).max);
        logs_ = vm.getRecordedLogs();
    }

    function _assertForceRepegSettlesTheBacklogUnder(uint64 mask) internal {
        uint256 dueTicks = _distinctLoanTicks();
        uint256 settleAt = vm.getBlockTimestamp() + WAIT;
        (uint256 scaleBefore,) = _priceScaleAndD();
        uint256 start = vm.snapshotState();

        (bool openCommitted, Vm.Log[] memory openLogs) = _forceRepegAt(settleAt);
        bytes32 openHash = logsHash(openLogs);
        bytes memory openState = _state();

        vm.revertToState(start);
        factory.pause(mask, _pairs());
        (bool committed, Vm.Log[] memory logs) = _forceRepegAt(settleAt);

        assertEq(_count(logs, IUniPoolPairCore.LiquidatedTick.selector), dueTicks, "every due tick is settled");
        assertEq(_activeLoans(), 0, "no loan is left active");
        assertTrue(committed, "the step is committed");
        assertEq(_count(logs, IUniPoolPairCore.RepegForced.selector), 1, "the step is announced once");
        (uint256 scaleAfter,) = _priceScaleAndD();
        assertTrue(scaleAfter != scaleBefore, "the price scale moved");
        assertEq(views.getPausedMask(), mask, "the mask is untouched");
        assertEq(committed, openCommitted, "the same verdict as on an open pair");
        assertEq(logsHash(logs), openHash, "the same logs as on an open pair");
        assertEq(_state(), openState, "the same ledgers, curve and balances as on an open pair");
    }

    function _assertSkimSettlesTheBacklogUnder(uint64 mask) internal {
        uint256 dueTicks = _distinctLoanTicks();
        uint256 settleAt = vm.getBlockTimestamp() + WAIT;
        token0.mint(address(pair), DONATION);
        uint256 start = vm.snapshotState();

        (uint256 openSkimmed, Vm.Log[] memory openLogs) = _skimAt(settleAt);
        bytes32 openHash = logsHash(openLogs);
        bytes memory openState = _state();
        assertGt(openSkimmed, 0, "the open pair pays its surplus");

        vm.revertToState(start);
        factory.pause(mask, _pairs());
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.SurplusSkimmed(true, recipient, openSkimmed);
        (uint256 skimmed, Vm.Log[] memory logs) = _skimAt(settleAt);

        assertEq(_count(logs, IUniPoolPairCore.LiquidatedTick.selector), dueTicks, "every due tick is settled");
        assertEq(_activeLoans(), 0, "no loan is left active");
        assertEq(skimmed, openSkimmed, "the same surplus as on an open pair");
        assertEq(token0.balanceOf(recipient), skimmed, "the surplus left the paused pair");
        assertEq(views.getPausedMask(), mask, "the mask is untouched");
        assertEq(logsHash(logs), openHash, "the same logs as on an open pair");
        assertEq(_state(), openState, "the same ledgers, curve and balances as on an open pair");
    }

    function _priceScaleAndD() internal view returns (uint256 priceScale_, uint256 d_) {
        (,, priceScale_, d_,,) = views.getCurveParams();
    }

    function _swapParams() internal view returns (SwapParams memory params_) {
        params_ = SwapParams({ amountIn: 100e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" });
    }

    function _repayParams(LoanId id) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: id,
            amount: LOAN,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    function _pauseAllAndLetTheBandReachTheSpot() internal {
        factory.pause(Constants.PAUSE_ALL, _pairs());
        vm.warp(vm.getBlockTimestamp() + WAIT);
        pair.updateState();
    }

    function test_pausePresets_theNumbersTheRunbookPrintsAreThePairsConstants() public pure {
        assertEq(uint64(0x1), Constants.PAUSE_SWAP, "PAUSE_SWAP");
        assertEq(uint64(0x10000003), Constants.PAUSE_TRADE_GROUP, "PAUSE_TRADE_GROUP");
        assertEq(ENTRY_BITS, Constants.PAUSE_ENTRY, "PAUSE_ENTRY");
        assertEq(EXIT_BITS, Constants.PAUSE_EXIT, "PAUSE_EXIT");
        assertEq(uint64(0x7f8fffff), Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT, "PAUSE_ENTRY | PAUSE_EXIT");
        assertEq(uint64(0x80000), Constants.PAUSE_EXECUTE_FOR, "PAUSE_EXECUTE_FOR");
        assertEq(LIQUIDATION_BITS, Constants.PAUSE_LIQUIDATION_GROUP, "PAUSE_LIQUIDATION_GROUP");
        assertEq(uint64(0x400000), Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, "PAUSE_DISTRIBUTE_PROTOCOL_FEES");
        assertEq(uint64(0x1000000), Constants.PAUSE_PLACE_ORDERS, "PAUSE_PLACE_ORDERS");
        assertEq(uint64(0x2000000), Constants.PAUSE_EXIT_ORDERS, "PAUSE_EXIT_ORDERS");
        assertEq(uint64(0x4000000), Constants.PAUSE_MOVE_LOAN_UP, "PAUSE_MOVE_LOAN_UP");
        assertEq(uint64(0x8000000), Constants.PAUSE_MOVE_LOAN_DOWN, "PAUSE_MOVE_LOAN_DOWN");
        assertEq(uint64(0x10000000), Constants.PAUSE_REPEG_DONATE, "PAUSE_REPEG_DONATE");
        assertEq(uint64(0x20000000), Constants.PAUSE_TRANSFER_LIQUIDITY, "PAUSE_TRANSFER_LIQUIDITY");
        assertEq(uint64(0x40000000), Constants.PAUSE_TRANSFER_ORDER, "PAUSE_TRANSFER_ORDER");
        assertEq(EVERY_BIT, Constants.PAUSE_ALL, "PAUSE_ALL");
        assertEq(
            uint64(0xffffffffffcfffff),
            Constants.PAUSE_ALL & ~Constants.PAUSE_LIQUIDATION_GROUP,
            "the mask after step 1"
        );
        assertEq(
            uint64(0xffffffff994007ff),
            Constants.PAUSE_ALL & ~(Constants.PAUSE_LIQUIDATION_GROUP | Constants.PAUSE_EXIT),
            "the mask after step 3"
        );
        assertEq(
            uint64(0xffffffff80400000),
            Constants.PAUSE_ALL & ~(Constants.PAUSE_LIQUIDATION_GROUP | Constants.PAUSE_EXIT | Constants.PAUSE_ENTRY),
            "the mask after step 4"
        );
    }

    function test_pauseAll_updateStateKeepsAccruingAndMovingTheBandWhileLiquidationIsShut() public {
        uint256 multiplierBefore = views.getInterestMultiplier1();
        (uint256 buyBefore, uint256 sellBefore) = views.getPriceBand();

        _pauseAllAndLetTheBandReachTheSpot();

        (uint256 buyAfter, uint256 sellAfter) = views.getPriceBand();
        assertEq(views.getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the accrual clock advanced");
        assertGt(views.getInterestMultiplier1(), multiplierBefore, "interest accrued under the pause");
        assertTrue(buyAfter != buyBefore || sellAfter != sellBefore, "the band moved toward the spot");

        _expectPaused(Constants.PAUSE_LIQUIDATE);
        pair.liquidate();
        _expectPaused(Constants.PAUSE_LIQUIDATE);
        pair.liquidate(64);
        _expectPaused(Constants.PAUSE_STABILIZE);
        pair.stabilize();

        assertEq(_activeLoans(), loans.length, "every loan waits, none was settled");
        assertEq(views.getPausedMask(), Constants.PAUSE_ALL, "the mask");
    }

    function test_recoverFromPauseAll_step1ReopensLiquidationAloneAndStep2DrainsTheBacklog() public {
        uint256 dueTicks = _distinctLoanTicks();
        _pauseAllAndLetTheBandReachTheSpot();

        factory.unpause(LIQUIDATION_BITS, _pairs());
        assertEq(views.getPausedMask(), 0xffffffffffcfffff, "the mask after step 1");

        BorrowParams memory borrowParams = _token1BorrowParams(borrower, LOAN, 20);
        vm.startPrank(taker);
        _expectPaused(Constants.PAUSE_SWAP);
        pair.swap(_swapParams());
        vm.stopPrank();
        vm.startPrank(lp);
        _expectPaused(Constants.PAUSE_BURN);
        pair.burn(1e18, lp);
        vm.stopPrank();
        vm.startPrank(borrower);
        _expectPaused(Constants.PAUSE_REPAY);
        pair.repay(_repayParams(loans[0]), LoanBook.batchOf(address(pair), loans[0]));
        _expectPaused(Constants.PAUSE_BORROW);
        pair.borrow(borrowParams);
        vm.stopPrank();
        assertEq(_activeLoans(), loans.length, "the refused doors settled nothing");

        LiquidationResult memory result = pair.liquidate(64);

        assertEq(result.liquidatedTicks0 + result.liquidatedTicks1, dueTicks, "every due tick is settled");
        assertEq(result.totalPositions0 + result.totalPositions1, loans.length, "every waiting loan is settled");
        assertFalse(result.parked0, "token0 parked");
        assertFalse(result.parked1, "token1 parked");
        assertEq(_activeLoans(), 0, "no loan is left active");

        LiquidationResult memory again = pair.liquidate(64);
        assertEq(again.liquidatedTicks0 + again.liquidatedTicks1, 0, "a second pass finds nothing");
        assertFalse(again.parked0 || again.parked1, "a second pass reads the backlog drained");
        assertEq(views.getPausedMask(), 0xffffffffffcfffff, "liquidating leaves the mask");
    }

    function test_recoverFromPauseAll_steps3To5ReopenExitsThenEntriesThenTheFeePayout() public {
        _pauseAllAndLetTheBandReachTheSpot();
        factory.unpause(LIQUIDATION_BITS, _pairs());
        pair.liquidate(64);
        token1.mint(taker, 1000e18);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);

        factory.unpause(EXIT_BITS, _pairs());
        assertEq(views.getPausedMask(), 0xffffffff994007ff, "the mask after step 3");

        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;
        vm.prank(lp);
        (uint128 burned0, uint128 burned1) = pair.burn(lpAmount, lp);
        assertGt(burned0, 0, "the burn pays token0");
        assertGt(burned1, 0, "the burn pays token1");
        vm.prank(borrower);
        (bool repaid,) = pair.repay(_repayParams(loans[0]));
        assertFalse(repaid, "the repay door is open and reports the liquidation");
        vm.startPrank(taker);
        _expectPaused(Constants.PAUSE_SWAP);
        pair.swap(_swapParams());
        vm.stopPrank();

        factory.unpause(ENTRY_BITS, _pairs());
        assertEq(views.getPausedMask(), 0xffffffff80400000, "the mask after step 4");

        uint256 token0Before = token0.balanceOf(taker);
        vm.prank(taker);
        pair.swap(_swapParams());
        assertGt(token0.balanceOf(taker), token0Before, "the swap pays out");
        _expectPaused(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);
        pair.distributeProtocolFees();

        factory.unpause(EVERY_BIT, _pairs());
        assertEq(views.getPausedMask(), 0, "the mask after step 5");
        pair.distributeProtocolFees();
    }

    function test_recoverFromPauseAll_drainedPairEqualsOneThatWasNeverPaused() public {
        uint256 settleAt = vm.getBlockTimestamp() + WAIT;
        uint256 start = vm.snapshotState();

        _pauseAllAndLetTheBandReachTheSpot();
        assertEq(vm.getBlockTimestamp(), settleAt, "the paused pair settles at the twin's timestamp");
        factory.unpause(LIQUIDATION_BITS, _pairs());
        LiquidationResult memory paused = pair.liquidate(64);
        factory.unpause(EVERY_BIT, _pairs());
        bytes memory pausedState = _state();
        assertGt(paused.liquidatedTicks0 + paused.liquidatedTicks1, 0, "the backlog was settled");

        vm.revertToState(start);
        vm.warp(settleAt);
        pair.updateState();
        LiquidationResult memory open = pair.liquidate(64);

        assertEq(abi.encode(paused), abi.encode(open), "the same liquidation, tick for tick");
        assertEq(pausedState, _state(), "the same ledgers, band, LP supply and balances");
    }

    function test_forceRepeg_underPauseAllSettlesTheBacklogAndCommitsItsStepAsOnAnOpenPair() public {
        _assertForceRepegSettlesTheBacklogUnder(Constants.PAUSE_ALL);
    }

    function test_forceRepeg_underPausedEntriesAndExitsSettlesTheBacklogAndCommitsItsStep() public {
        _assertForceRepegSettlesTheBacklogUnder(Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT);
    }

    function test_skimSurplus_underPauseAllSettlesTheBacklogAndPaysTheSurplusAsOnAnOpenPair() public {
        _assertSkimSettlesTheBacklogUnder(Constants.PAUSE_ALL);
    }

    function test_skimSurplus_underPausedEntriesAndExitsSettlesTheBacklogAndPaysTheSurplus() public {
        _assertSkimSettlesTheBacklogUnder(Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT);
    }
}
