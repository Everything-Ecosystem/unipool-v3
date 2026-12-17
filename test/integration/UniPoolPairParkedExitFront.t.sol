// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderPlacement,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairParkedExitFrontFixture is UniPoolPairFillFixture {
    address internal exiting = address(0x5A01);
    address internal staying = address(0x5A02);

    uint128 internal constant EXITING_SUPPLY = 30_000_000e18;
    uint128 internal constant STAYING_SUPPLY = 3_000_000e18;
    uint128 internal constant DEAD_LOAN = 70_000e18;
    uint256 internal constant DEAD_TICKS = 8;
    int16 internal constant DEAD_OFFSET = 109;
    uint256 internal constant PARKING_ACCRUAL = 120 days;
    uint256 internal constant LIVE_ACCRUAL = 20 days;
    uint128 internal constant LENT_WALL = 100_000e18;
    uint128 internal constant LENT_LOAN = 10_000e18;

    function setUp() public virtual override {
        super.setUp();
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
        factory.setLendFactor(170_000, tokens);
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _supply(address who, uint128 assets) internal {
        token0.mint(who, assets);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, assets, address(0));
        vm.stopPrank();
    }

    function _openToken0Loan(address who, uint128 amount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        token1.mint(who, 5_000_000e18);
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

    function _placeLent(address who, uint128 amount, int24 tick) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();
    }

    function _repayToken1(address who, LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m1);
        token1.mint(who, amountToRepay + 1e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _swapToken0In(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _fill(int24 tick, uint128 amountIn) internal returns (uint128 out_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (out_,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _seedSupplies() internal {
        _supply(exiting, EXITING_SUPPLY);
        _supply(staying, STAYING_SUPPLY);
    }

    function _seedDeadLoansAndSettle(uint256 accrual) internal {
        for (uint256 i; i < DEAD_TICKS; ++i) {
            _openToken0Loan(borrower, DEAD_LOAN, DEAD_OFFSET + int16(uint16(i)));
        }
        vm.warp(vm.getBlockTimestamp() + accrual);
        pair.updateState();
        pair.liquidate(type(uint256).max);
        pair.stabilize();
    }

    function _park() internal {
        _seedSupplies();
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");
        assertEq(pair.frontableCeilingOf(true), 0, "precondition: the parked side fronts nothing");
    }

    function _fencedDoorParked() internal returns (bool parked_) {
        uint256 snap = vm.snapshotState();
        token0.mint(staying, 1e18);
        vm.startPrank(staying);
        token0.approve(address(pair), type(uint256).max);
        try pair.lendAssets(true, 1e18, address(0)) {
            parked_ = false;
        } catch (bytes memory err) {
            parked_ = bytes4(err) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _loans0() internal view returns (uint256 loans0_) {
        (loans0_,) = LiveLoans.count(IUniPoolPair(address(pair)));
    }

    function _countLogs(bytes32 selector) internal returns (uint256 n_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == selector) n_++;
        }
    }

    function _countFrontWriteOffs() internal returns (uint256 n_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.FrontingUnwound.selector) continue;
            (,,, bool isLoss) = abi.decode(logs[i].data, (bool, uint128, int128, bool));
            if (isLoss) n_++;
        }
    }

    function _peakFrontAfter() internal returns (int256 peak_) {
        peak_ = type(int256).min;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.YieldFronted.selector) continue;
            (,,, int128 frontedYieldAfter) = abi.decode(logs[i].data, (bool, uint8, uint128, int128));
            if (frontedYieldAfter > peak_) peak_ = frontedYieldAfter;
        }
    }

    function _lpClaim() internal view returns (uint256 claim_) {
        Ledger memory l = pair.ledger0();
        claim_ = (uint256(l.reserveShares) * l.supplyIndex) / RAY + l.reserveDust;
    }

    function _heal() internal {
        _swapToken0In(3_000_000e18);
        vm.warp(vm.getBlockTimestamp() + IUniPoolPair(address(pair)).getPriceDecay());
        vm.roll(vm.getBlockNumber() + 1);
        while (pair.liquidate(type(uint256).max).liquidatedTicks0 != 0) { }
        assertEq(_loans0(), 0, "the healing inflow drains the backlog");
    }

    function _exitMax() internal returns (uint128 max_, uint256 cash_) {
        max_ = IUniPoolPair(address(pair)).getMaxUnlendShares(exiting, true);
        uint256 bal = token0.balanceOf(exiting);
        vm.prank(exiting);
        pair.unlendShares(true, max_, address(0));
        cash_ = token0.balanceOf(exiting) - bal;
    }
}

contract UniPoolPairParkedExitFrontTest is UniPoolPairParkedExitFrontFixture {
    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_frontableCeiling_readsTheVerdictOfTheTransactionsOwnPreamble() public {
        _seedSupplies();
        _openToken1Loan(borrower, LENT_LOAN, 50, false);
        for (uint256 i; i < DEAD_TICKS; ++i) {
            _openToken0Loan(borrower, DEAD_LOAN, DEAD_OFFSET + int16(uint16(i)));
        }
        vm.warp(vm.getBlockTimestamp() + PARKING_ACCRUAL);
        pair.updateState();
        LiquidationResult memory keeper = pair.liquidate(type(uint256).max);
        assertTrue(keeper.parked0, "the keeper pass parks");
        assertGt(pair.frontableCeilingOf(true), 0, "the keeper path records no verdict");

        pair.stabilize();

        assertTrue(_fencedDoorParked(), "the preamble parks");
        assertEq(pair.frontableCeilingOf(true), 0, "the preamble's verdict zeroes the receivable arm");
        assertGt(pair.frontableCeilingOf(false), 0, "the other side, drained, keeps its receivable");
    }

    function test_getMaxLendAssets_eitherSideParked_quotesZeroOnBothSidesAsTheFenceRefuses() public {
        _seedSupplies();
        assertGt(IUniPoolPair(address(pair)).getMaxLendAssets(true), 0, "headroom before the backlog");
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "the preamble walk parks token0");

        assertEq(IUniPoolPair(address(pair)).getMaxLendAssets(true), 0, "the parked side");
        assertEq(IUniPoolPair(address(pair)).getMaxLendAssets(false), 0, "the other side");
        (address supply0, address supply1) = IUniPoolPair(address(pair)).getSupplyTokens();
        assertEq(IERC4626(supply0).maxDeposit(staying), 0, "the parked side's vault deposit");
        assertEq(IERC4626(supply1).maxMint(staying), 0, "the other side's vault mint");

        token1.mint(staying, 1e18);
        vm.startPrank(staying);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.lendAssets(false, 1e18, address(0));
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_drainedSide_stillFrontsAgainstLiveInterest() public {
        _seedSupplies();
        _seedDeadLoansAndSettle(LIVE_ACCRUAL);
        assertEq(_loans0(), DEAD_TICKS, "the loans are still live");
        assertFalse(_fencedDoorParked(), "the preamble drains");
        assertGt(pair.frontableCeilingOf(true), 0, "a drained side keeps its receivable");

        vm.recordLogs();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(exiting, true);
        vm.prank(exiting);
        pair.unlendShares(true, held, address(0));

        assertEq(_countLogs(IUniPoolPairCore.YieldFronted.selector), 1, "the live receivable still fronts");
        assertGt(pair.ledger0().frontedYield, 0, "the ledger books the advance");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_lentWallParkedSide_booksNoFront() public {
        _seedSupplies();
        uint256 orderId = _placeLent(maker, LENT_WALL, _spotTick() - 20);
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");

        vm.recordLogs();
        uint256 bal = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));

        assertGt(token0.balanceOf(maker) - bal, LENT_WALL, "the growth the base covers is paid");
        assertLe(_peakFrontAfter(), 0, "no advance on a parked side");
        assertEq(pair.ledger0().frontedYield, 0, "the ledger books no front");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_parkedCollateralSide_booksNoFront() public {
        _seedSupplies();
        (LoanId loanId,) = _openToken1Loan(borrower, LENT_LOAN, 50, true);
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");

        vm.recordLogs();
        vm.prank(borrower);
        pair.unlendCollateral(loanId);

        assertLe(_peakFrontAfter(), 0, "no advance on a parked side");
        assertEq(pair.ledger0().frontedYield, 0, "the ledger books no front");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_lentCollateralParkedSide_booksNoFront() public {
        _seedSupplies();
        (LoanId loanId,) = _openToken1Loan(borrower, LENT_LOAN, 50, true);
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");

        vm.recordLogs();
        uint256 bal = token0.balanceOf(borrower);
        _repayToken1(borrower, loanId);

        assertGt(token0.balanceOf(borrower) - bal, 0, "the collateral the base covers is returned");
        assertLe(_peakFrontAfter(), 0, "no advance on a parked side");
        assertEq(pair.ledger0().frontedYield, 0, "the ledger books no front");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_lentWallParkedSide_booksNoFront() public {
        _seedSupplies();
        int24 wallTick = _spotTick() - 20;
        _placeLent(maker, LENT_WALL, wallTick);
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");

        vm.recordLogs();
        uint128 out = _fill(wallTick, 50_000e18);

        assertGt(out, 0, "the wall fills what the surplus funds");
        assertLe(_peakFrontAfter(), 0, "no advance on a parked side");
        assertEq(pair.ledger0().frontedYield, 0, "the ledger books no front");
    }

    function test_swap_lentWallParkedSideOutRevertsAndBooksNoFront() public {
        _seedSupplies();
        _placeLent(maker, LENT_WALL, _spotTick() - 20);
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");

        token1.mint(taker, 300_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.swap(SwapParams({ amountIn: 300_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertEq(pair.ledger0().frontedYield, 0, "the ledger books no front");
    }

    function _entry(bool isToken0, int24 tick, bool isLent) internal pure returns (OrderPlacement memory e_) {
        e_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: isLent,
            tick: tick,
            inputAmount: LENT_LOAN,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_placeOrders_parkedFirstPreamble_aLaterLentEntryRefusesLikeItsSingle() public {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setLendFactor(170_000, tokens);
        _park();
        int24 st = _spotTick();
        token0.mint(maker, 2 * LENT_LOAN);
        token1.mint(maker, 2 * LENT_LOAN);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _entry(true, st - 20, false);
        entries[1] = _entry(false, st + 20, true);

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        pair.placeOrderTracked(true, st - 20, LENT_LOAN, false, address(0));
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.placeOrderTracked(false, st + 20, LENT_LOAN, true, address(0));
        vm.revertToState(snap);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.placeOrdersTracked(entries, address(0));

        entries[1] = _entry(false, st + 20, false);
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        assertEq(token0.balanceOf(maker), LENT_LOAN, "the plain token0 entry lands on the parked side");
        assertEq(token1.balanceOf(maker), LENT_LOAN, "the plain token1 entry lands beside it");
    }

    /// @dev A batch opening on a lent entry is fenced by the batch's own preamble, as the single placement is.
    function test_placeOrders_parkedWalk_aFirstLentEntryRefusesLikeItsSingle() public {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setLendFactor(170_000, tokens);
        _seedSupplies();
        _seedDeadLoansAndSettle(PARKING_ACCRUAL);
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");
        int24 st = _spotTick();
        token1.mint(maker, LENT_LOAN);
        vm.prank(maker);
        token1.approve(address(pair), type(uint256).max);
        OrderPlacement[] memory entries = new OrderPlacement[](1);
        entries[0] = _entry(false, st + 20, true);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.placeOrdersTracked(entries, address(0));
    }
}

contract UniPoolPairParkedExitFrontLoansOpenedEarlierTest is UniPoolPairParkedExitFrontFixture {
    function setUp() public override {
        super.setUp();
        _seedSupplies();
        for (uint256 i; i < DEAD_TICKS; ++i) {
            _openToken0Loan(borrower, DEAD_LOAN, DEAD_OFFSET + int16(uint16(i)));
        }
        vm.warp(vm.getBlockTimestamp() + PARKING_ACCRUAL);
    }

    function _parkTheLoansOpenedEarlier() internal {
        pair.updateState();
        pair.liquidate(type(uint256).max);
        pair.stabilize();
        assertTrue(_fencedDoorParked(), "precondition: the preamble walk parks token0");
        assertEq(pair.frontableCeilingOf(true), 0, "precondition: the parked side fronts nothing");
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_unlendShares_parkedSide_sizerShrinksTheExitAndNoFrontIsBooked() public {
        _parkTheLoansOpenedEarlier();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(exiting, true);
        uint128 max = IUniPoolPair(address(pair)).getMaxUnlendShares(exiting, true);
        assertLt(max, held, "the parked receivable is not sized in");

        vm.prank(exiting);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, max + 1, address(0));

        vm.recordLogs();
        vm.prank(exiting);
        pair.unlendShares(true, max, address(0));

        assertLe(_peakFrontAfter(), 0, "no advance on a parked side");
        assertEq(pair.ledger0().frontedYield, 0, "the ledger books no front");
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_unlendShares_parkedSide_exitOrderingNeverLeavesTheJuniorBookPoorer() public {
        _parkTheLoansOpenedEarlier();
        uint256 snap = vm.snapshotState();

        (uint128 sharesA, uint256 cashA) = _exitMax();
        uint256 indexA = pair.ledger0().supplyIndex;
        vm.recordLogs();
        _heal();
        assertEq(_countFrontWriteOffs(), 0, "nothing was advanced, nothing is written off");
        uint256 claimA = _lpClaim();
        vm.revertToState(snap);

        _heal();
        uint256 bal = token0.balanceOf(exiting);
        vm.prank(exiting);
        pair.unlendShares(true, sharesA, address(0));
        uint256 cashB = token0.balanceOf(exiting) - bal;
        uint256 indexB = pair.ledger0().supplyIndex;
        uint256 claimB = _lpClaim();

        assertApproxEqAbs(cashA * indexB / indexA, cashB, 2, "the exiter is paid the same shares' worth either way");
        assertGe(claimA, claimB, "exiting before the drain never costs the junior book");
    }
}
