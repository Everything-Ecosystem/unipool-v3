// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { ScaledDebtUnwindHarness, deployScaledDebtUnwindHarness } from "../harness/ScaledDebtUnwindHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { Ledger, MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for ScaledDebtUnwindHarness;

/// @title Regression coverage for the exact scaled-debt unwind: borrow adds a loan's scaled debt rounded UP; if repay
/// removed it rounded DOWN, a loan opened at `M > RAY` left an orphan scaled unit (globally and in its tick's slot)
/// that later inflated the `totalBorrowed == 0` reset write-off and erased real protocol fees. Each loan's exact
/// scaled contribution is stored and removed as-is on repay, so add and remove cancel.
contract UniPoolPairScaledDebtUnwindTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant PROTOCOL_INTEREST_FEE_PIPS = 150_000;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    ScaledDebtUnwindHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        ScaledDebtUnwindHarness impl = deployScaledDebtUnwindHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 100_000e18, 100_000e18, lp);
        pair = ScaledDebtUnwindHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, tolOff);

        token0.mint(borrower, 1_000_000e18);
        token1.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    /// @notice A full repay of a dust loan opened at `M > RAY` must remove the loan's EXACT scaled contribution,
    /// leaving the global `scaledBorrow` at exactly the surviving loan's entry-scaled debt — no orphan.
    function test_repay_dustFullRepayLeavesNoOrphanScaledBorrow() public {
        (, LoanInfo memory survivor) = _open(500e18, 4);
        assertEq(
            survivor.scaledDebt, SupplyIndex._scaledDebt(survivor.amount, RAY), "survivor entered at genesis multiplier"
        );

        pair.forceInterestMultiplier(true, RAY + 1);

        uint128 dust = uint128(1e18 + 1);
        (LoanId dustId, LoanInfo memory dustLoan) = _open(dust, 40);
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            RAY + 1,
            "dust loan entered at the seasoned multiplier"
        );
        assertTrue(dustLoan.tick != survivor.tick, "dust loan on a distinct tick");

        _repayFull(dustId, dust);

        Ledger memory l = pair.ledger0();
        assertGt(l.totalBorrowed, 0, "the survivor keeps totalBorrowed positive, so the reset guard cannot fire");
        assertEq(l.scaledBorrow, survivor.amount, "orphan scaled unit left in scaledBorrow after dust repay");
    }

    /// @notice For ANY survivor and dust size, a full repay of a dust loan opened at `M > RAY` leaves `scaledBorrow`
    /// at exactly the survivor's entry-scaled debt — no orphan for any size.
    function testFuzz_repay_fullRepayLeavesNoOrphanScaledBorrow(uint128 survivorAmt, uint128 dustAmt) public {
        survivorAmt = uint128(bound(survivorAmt, 100e18, 800e18));
        dustAmt = uint128(bound(dustAmt, 1e16, 10e18));

        (, LoanInfo memory survivor) = _open(survivorAmt, 4);
        pair.forceInterestMultiplier(true, RAY + 1);
        (LoanId dustId,) = _open(dustAmt, 40);

        _repayFull(dustId, dustAmt);

        Ledger memory l = pair.ledger0();
        assertGt(l.totalBorrowed, 0, "the survivor keeps totalBorrowed positive, so the reset guard cannot fire");
        assertEq(l.scaledBorrow, survivor.amount, "no orphaned scaled debt after a dust full repay, any size");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_repay_tinyLoanFullRepayBesideASurvivorAtAHighMultiplierLeavesNoOrphan(
        uint128 survivorAmt,
        uint128 tinyAmt,
        uint256 m
    ) public {
        _assertTinyRoundTripLeavesNoOrphan(
            uint128(bound(survivorAmt, 100e18, 800e18)),
            uint128(bound(tinyAmt, _minBorrow0(), 1e18)),
            bound(m, RAY + 1, 1e9 * RAY)
        );
    }

    function test_repay_minimumLoanFullRepayBesideASurvivorAtAMillionfoldMultiplierLeavesNoOrphan() public {
        _assertTinyRoundTripLeavesNoOrphan(500e18, _minBorrow0() + 1, 1e6 * RAY + 7);
    }

    function _assertTinyRoundTripLeavesNoOrphan(uint128 survivorAmt, uint128 tinyAmt, uint256 m) internal {
        _open(_minBorrow0(), 4);
        pair.forceInterestMultiplier(true, m);
        (LoanId survivorId, LoanInfo memory survivor) = _open(survivorAmt, 4);
        assertEq(IUniPoolPair(address(pair)).getInterestMultiplier0(), m, "the survivor entered at the high multiplier");
        uint256 scaledBefore = pair.ledger0().scaledBorrow;
        uint256 survivorSlotBefore = pair.tickScaledDebt(true, survivor.tick);

        (LoanId tinyId, LoanInfo memory tiny) = _open(tinyAmt, 40);
        assertTrue(tiny.tick != survivor.tick, "the tiny loan rests on a tick of its own");
        assertEq(pair.ledger0().scaledBorrow, scaledBefore + tiny.scaledDebt, "the tiny loan adds its exact slice");
        _repayFull(tinyId, tinyAmt);

        Ledger memory l = pair.ledger0();
        assertGt(l.totalBorrowed, 0, "the survivor keeps totalBorrowed positive, so the reset guard cannot fire");
        assertEq(l.scaledBorrow, scaledBefore, "a tiny loan's full repay at a high multiplier orphans scaled debt");
        assertEq(pair.tickLoans(true, tiny.tick), 0, "the tiny loan's tick is empty after the full repay");
        assertEq(pair.tickScaledDebt(true, tiny.tick), 0, "stale scaledDebt left in the tiny loan's tick slot");
        assertEq(pair.tickScaledDebt(true, survivor.tick), survivorSlotBefore, "the survivor's slot keeps its slice");
        assertTrue(IUniPoolPair(address(pair)).getIsLoanActive(survivorId), "the survivor is still open");
    }

    function _minBorrow0() internal view returns (uint128 min0_) {
        (min0_,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
    }

    /// @notice A full repay that empties a tick must leave that tick's `scaledDebt` slot at zero, so a later loan
    /// reusing the slot starts clean.
    function test_repay_emptyingTickClearsScaledDebtSlot() public {
        _open(500e18, 4);

        pair.forceInterestMultiplier(true, RAY + 1);

        uint128 dust = uint128(1e18 + 1);
        (LoanId dustId, LoanInfo memory dustLoan) = _open(dust, 40);
        int24 emptiedTick = dustLoan.tick;

        assertEq(pair.tickLoans(true, emptiedTick), 1, "the dust loan is the only loan on its tick");
        assertGt(pair.tickScaledDebt(true, emptiedTick), 0, "the tick carries the dust loan's scaled debt");

        _repayFull(dustId, dust);

        assertEq(pair.tickLoans(true, emptiedTick), 0, "the tick is empty after the full repay");
        assertEq(pair.tickScaledDebt(true, emptiedTick), 0, "stale scaledDebt left in an empty tick slot");
    }

    /// @notice For ANY dust size and light seasoning, an emptying full repay leaves the tick's `scaledDebt` slot at
    /// exactly zero.
    function testFuzz_repay_emptyingTickClearsScaledDebtSlot(uint128 dustAmt, uint256 mDelta) public {
        dustAmt = uint128(bound(dustAmt, 1e16, 10e18));
        uint256 m = RAY + bound(mDelta, 1, RAY / 1000);

        _open(500e18, 120);
        pair.forceInterestMultiplier(true, m);
        (LoanId dustId, LoanInfo memory dustLoan) = _open(dustAmt, 2);

        _repayFull(dustId, dustAmt);

        assertEq(pair.tickLoans(true, dustLoan.tick), 0, "the tick is empty after the full repay");
        assertEq(pair.tickScaledDebt(true, dustLoan.tick), 0, "no stale scaledDebt for any dust size");
    }

    /// @notice The `totalBorrowed == 0` reset zeroes the global `scaledBorrow`; every emptied tick's live-version slot
    /// must already be zero, or the reset itself breaks `scaledBorrow == Σ tick.scaledDebt`.
    function test_updateState_resetKeepsScaledBorrowEqualToTickScaledDebtSum() public {
        (LoanId survivorId, LoanInfo memory survivor) = _open(500e18, 120);

        pair.forceInterestMultiplier(true, RAY + 1);
        uint128 dust = uint128(1e18 + 1);
        (LoanId dustId, LoanInfo memory dustLoan) = _open(dust, 2);

        _repayFull(dustId, dust);
        _repayFull(survivorId, 500e18);

        skip(1);
        pair.updateState();

        Ledger memory l = pair.ledger0();
        assertEq(l.totalBorrowed, 0, "no live debt after the full unwind");
        assertEq(l.scaledBorrow, 0, "the reset wiped the global residual");
        assertEq(pair.tickScaledDebt(true, survivor.tick), 0, "the survivor's emptied slot is clean");
        assertEq(
            pair.tickScaledDebt(true, dustLoan.tick),
            0,
            "stale tick scaledDebt survives the reset, scaledBorrow != sum of tick scaledDebt"
        );
    }

    /// @notice The weaponized path: after the reset, a new loan reuses the stale slot (same tick number, version never
    /// bumped) and liquidating it subtracts the contaminated `tickData.scaledDebt` from `scaledBorrow`, driving the
    /// global below the surviving victim loan's recorded debt.
    function test_liquidate_reusedTickSlotDoesNotOverSubtractScaledBorrow() public {
        (LoanId survivorId,) = _open(500e18, 120);
        pair.forceInterestMultiplier(true, RAY + 1);
        uint128 dust = uint128(1e18 + 1);
        (LoanId dustId, LoanInfo memory dustLoan) = _open(dust, 2);
        _repayFull(dustId, dust);
        _repayFull(survivorId, 500e18);
        skip(1);
        pair.updateState();

        (, LoanInfo memory victim) = _open(100e18, 120);
        (, LoanInfo memory attacker) = _openAtTick(200e18, dustLoan.tick);
        assertEq(attacker.tick, dustLoan.tick, "the attacker loan reuses the emptied dust tick");
        assertLt(attacker.tick, victim.tick, "the attacker rests on the lower tick, so liquidate(1) sweeps it");
        assertEq(
            victim.scaledDebt,
            SupplyIndex._scaledDebt(victim.amount, RAY),
            "victim entered at the post-reset genesis multiplier"
        );

        pair.forceInterestMultiplier(true, 2 * RAY);
        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        pair.liquidate(1);
        (uint256 loansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loansAfter, loansBefore - 1, "exactly the attacker loan was liquidated");

        Ledger memory l = pair.ledger0();
        assertEq(l.totalBorrowed, victim.amount, "the victim loan survives");
        assertEq(pair.tickScaledDebt(true, victim.tick), 100e18, "the victim tick carries its exact scaled debt");
        assertEq(l.scaledBorrow, 100e18, "reused stale slot over-subtracted scaledBorrow below the surviving debt");
    }

    /// @notice The `totalBorrowed == 0` reset write-off must not erase realized protocol fees. Valuing a residual's
    /// phantom interest at the pre-reset multiplier `mOld` (here 50·RAY) inflated the write-off ~50× and consumed
    /// unrelated real fees; capping it at the residual's face value keeps the realized fees intact.
    function test_updateState_resetWriteOffPreservesRealizedFees() public {
        uint256 realFees = 1000e18;
        uint256 residual = 1000e18;
        uint256 bookedCut = residual.fullMulDivUp(PROTOCOL_INTEREST_FEE_PIPS, PIPS);

        pair.forceProtocolFee(true, uint128(realFees));
        pair.forceUnrealizedCut(true, uint128(bookedCut));
        pair.forceScaledBorrow(true, residual);
        pair.forceTotalBorrowed(true, 0);
        pair.forceInterestMultiplier(true, 50 * RAY);

        pair.updateState();

        Ledger memory l = pair.ledger0();
        assertEq(l.scaledBorrow, 0, "reset wiped the residual scaled debt");
        assertEq(pair.unrealizedCut(true), 0, "reset wiped the tracked cut");
        assertEq(
            l.protocolFeesAccumulated,
            realFees - bookedCut,
            "reset write-off erased real protocol fees beyond the residual's booked cut"
        );
        assertEq(pair.realizedFeeReserve(true), realFees - bookedCut, "realized fee reserve preserved across the reset");
    }

    /// @notice For ANY residual, seasoning multiplier, and protocol fee pot, the reset write-off is exactly the
    /// tracked cut (never re-priced off the residual at any multiplier), and the post-reset realized reserve reads
    /// back exactly the netted pool.
    function testFuzz_updateState_resetWriteOffIsTheTrackedCut(
        uint128 realFees,
        uint128 residual,
        uint128 bookedCut,
        uint256 m
    ) public {
        residual = uint128(bound(residual, 1, type(uint128).max));
        bookedCut = uint128(bound(bookedCut, 0, realFees));
        m = bound(m, RAY + 1, RAY * RAY);

        pair.forceProtocolFee(true, realFees);
        pair.forceUnrealizedCut(true, bookedCut);
        pair.forceScaledBorrow(true, residual);
        pair.forceTotalBorrowed(true, 0);
        pair.forceInterestMultiplier(true, m);

        uint256 realizedBefore = pair.realizedFeeReserve(true);
        pair.updateState();

        Ledger memory l = pair.ledger0();
        assertEq(l.scaledBorrow, 0, "reset wiped the residual scaled debt");
        assertEq(pair.unrealizedCut(true), 0, "reset wiped the tracked cut");
        assertEq(l.protocolFeesAccumulated, uint256(realFees) - bookedCut, "write-off is exactly the tracked cut");
        assertEq(pair.realizedFeeReserve(true), realizedBefore, "realized fee reserve invariant across the reset");
    }

    /// @dev Opens an `isToken0 == true` loan of `amount` at `currentTick + buffer + extraTicks` for `borrower`.
    function _open(uint128 amount, int16 extraTicks) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        return _openAtTick(amount, currentTick + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks);
    }

    /// @dev Opens an `isToken0 == true` loan of `amount` at an explicit absolute liquidation tick for `borrower`.
    function _openAtTick(uint128 amount, int24 liqTick) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        pair.updateState();
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _repayFull(LoanId loanId, uint128 amount) internal {
        vm.prank(borrower);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
    }
}
