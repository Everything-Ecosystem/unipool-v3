// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

/// @title Collateral refund is REAL-OR-CLAIM (never bricks when collateral is physically lent out).
/// @dev The withdrawal-side precondition for a productive `lentCollatTotal > 0`: a repay/refund of a collateral that
/// has been physically lent to the opposite side's borrows can no longer revert on the `safeTransfer` — the absent
/// slice defers into a SENIOR shortfall claim, redeemable 1:1 as repayments free liquidity. At the deployed default
/// `lentCollatTotal == 0` the behavior is byte-identical to the pre-fold direct transfer (pinned below).
contract UniPoolPairCollatRealOrClaimTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    address internal constant BOB = address(0xB0B);

    LoanId[] internal _bobLoans;

    address internal supplier = address(0x5099);

    uint128 internal constant S = 250e18;

    uint256 internal constant LIMIT_BPS = 8000;

    function _widenTickCap() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        // the protocol max per-tick / per-range (borrows stay bounded by the side capacity)
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
    }

    /// @dev Borrow token0 (posts token1 collateral) as the fixture `borrower`, DIRECT (visible revert).
    function _borrowT0(uint128 amount, int16 margin) internal returns (LoanId id) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lp =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lp, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (id,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Borrow token1 (posts token0 collateral) as BOB, via an EXTERNAL self-call so the ladder can try/catch
    /// per-tick cap misses.
    function extBorrowT1(uint128 amount, int16 margin) external returns (LoanId id) {
        require(msg.sender == address(this), "self");
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lp =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: false, loanParams: lp, owner: BOB, to: BOB, callbackData: "" });
        token0.mint(BOB, 100_000_000e18);
        vm.startPrank(BOB);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Full-repay a token0 loan as `who`; returns the token1 collateral PHYSICALLY received.
    function _repayT0Full(LoanId id, address who) internal returns (uint128 realCollatBack) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(who, amountToRepay + 1e18);
        uint256 balBefore = token1.balanceOf(who);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(_repayParams(id, loan.amount));
        vm.stopPrank();
        realCollatBack = uint128(token1.balanceOf(who) - balBefore);
    }

    /// @dev Full-repay Alice's CURRENT last token0 loan via an EXTERNAL
    /// self-call so the ladder can try/catch the block-and-retry collateral revert; returns the token1 collateral
    /// PHYSICALLY received. Reverts through to the caller when the collateral is borrowed out.
    function extRepayLastT0() external returns (uint128 realCollatBack) {
        require(msg.sender == address(this), "self");
        LoanId[] memory owned = OwnedLoans.ids(IUniPoolPair(address(pair)), borrower);
        LoanId id = owned[owned.length - 1];
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        uint256 balBefore = token1.balanceOf(borrower);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(_repayParams(id, loan.amount));
        vm.stopPrank();
        realCollatBack = uint128(token1.balanceOf(borrower) - balBefore);
    }

    function _repayParams(LoanId id, uint128 amount) internal view returns (RepayParams memory) {
        return RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    /// @dev Alice borrows token0 to cap0 via the fixture's proven small-chunk ladder (≤30e18 chunks, margins 6+j/2),
    /// accumulating token1 collateral.
    function _aliceLadder() internal {
        uint256 cap0 = IUniPoolPair(address(pair)).getSideCap(true);
        for (uint256 j = 0; j < 90; j++) {
            uint256 remaining = cap0 - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            // binary lend-factor opt-in: Alice opts her token1 collateral INTO lending, so it joins the token1 side's
            // borrow budget (inflating cap1) and is physically lendable to Bob's token1 borrows.
            _tryBorrowToken0(uint128(remaining < 30e18 ? remaining : 30e18), int16(int256(6 + j / 2)), true);
        }
    }

    /// @dev Bob borrows token1 to cap1 (same proven geometry) — past the bare reserve, spilling into the collateral
    /// escrow and physically lending Alice's token1 collateral out.
    function _bobLadder() internal returns (uint256 borrowed) {
        for (uint256 j = 0; j < 90; j++) {
            uint256 remaining = IUniPoolPair(address(pair)).getSideCap(false) - pair.ledger1().totalBorrowed;
            if (remaining == 0) break;
            uint256 chunk = remaining < 30e18 ? remaining : 30e18;
            try this.extBorrowT1(uint128(chunk), int16(int256(6 + j / 2))) returns (LoanId id) {
                _bobLoans.push(id);
                borrowed += chunk;
            } catch { }
        }
    }

    function _repayAllBob() internal {
        for (uint256 j = _bobLoans.length; j > 0; j--) {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(_bobLoans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
            uint256 amt = Repay._calcAmountToRepay(loan.scaledDebt, m1);
            token1.mint(BOB, amt + 1e18);
            vm.startPrank(BOB);
            token1.approve(address(pair), type(uint256).max);
            pair.repay(_repayParams(_bobLoans[j - 1], loan.amount));
            vm.stopPrank();
        }
    }

    /// @custom:scenario Alice opts her token1 collateral INTO lending (binary lend-factor opt-in), so it is physically
    /// LENT OUT by Bob's token1 borrows (against the collateral-inflated capacity). A repay is NEVER blocked: within
    /// the collateral side's capacity a pop pays the collateral real; past the cap the released collateral RE-HOMES
    /// into Alice's supply position instead (no cash needed), so the whole ladder closes while Bob holds the
    /// liquidity. Real payouts plus the re-homed principal cover the FULL collateral; after Bob repays, the position
    /// unlends its grown value real. This is the exact state that would BRICK the pre-fold direct `safeTransfer`.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_collatRealOrClaim_repayNeverBlocks_paysRealOrRehomes() public {
        _widenTickCap();

        _aliceLadder();
        require(loans.length >= 3, "alice built a token0 ladder");
        uint256 collat1 = pair.ledger1().collateralBalance;
        uint256 cap1 = IUniPoolPair(address(pair)).getSideCap(false);
        assertGt(cap1, 500e18, "collateral inflated cap1 above the bare reserve (500)");

        // Bob borrows token1 hard -> spills into token1 escrow -> lends Alice's collateral out.
        uint256 bobBorrowed = _bobLadder();
        assertGt(bobBorrowed, 500e18, "Bob borrowed past the token1 reserve (spilled into escrow)");
        assertGt(pair.ledger1().totalBorrowed, pair.ledger1().pricingReserve, "token1 over-utilized (spill > 0)");
        assertLt(
            token1.balanceOf(address(pair)),
            uint256(pair.ledger1().pricingReserve) + collat1,
            "token1 physically lent below ledger (Alice's collateral partly absent)"
        );

        uint256 totalReal;
        while (OwnedLoans.ids(IUniPoolPair(address(pair)), borrower).length > 0) {
            totalReal += this.extRepayLastT0();
        }

        assertEq(pair.ledger0().totalBorrowed, 0, "every Alice debt killed while Bob holds the liquidity");
        assertEq(pair.ledger1().collateralBalance, 0, "all collateral custody unwound");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertGt(posRaw, 0, "at least one pop re-homed past the collateral side's cap");
        assertGt(posShares, 0, "the re-homed slices carry their owned shares");
        assertEq(totalReal + posRaw, collat1, "real payouts + re-homed principal cover the FULL collateral");

        // Bob fully repays -> token1 liquidity and capacity return -> the re-homed position exits real.
        _repayAllBob();
        uint256 balBefore = token1.balanceOf(borrower);
        vm.prank(borrower);
        (uint256 withdrawn,) = pair.unlendShares(false, posShares, address(0));
        assertGe(withdrawn, posRaw, "the re-homed position pays at least its principal once liquidity returned");
        assertEq(token1.balanceOf(borrower) - balBefore, withdrawn, "paid real");
        _assertWedgeBoth();
    }

    /// @custom:scenario BYTE-NEUTRAL at the wired default `lentCollatTotal == 0`: collateral is never lent, so a repay
    /// returns 100% real collateral and records ZERO claim — identical to the pre-fold direct transfer.
    function test_collatRealOrClaim_byteNeutralAtZeroLend() public {
        _widenTickCap(); // lentCollatTotal stays 0 (deploy default)
        LoanId aliceLoan = _borrowT0(80e18, 8);
        uint128 owedCollat = IUniPoolPair(address(pair)).getLoan(aliceLoan).collateral;
        uint128 realBack = _repayT0Full(aliceLoan, borrower);
        assertEq(realBack, owedCollat, "full collateral returned real (no deferral at lentCollatTotal==0)");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_rehomesWhenLentCollateralBorrowedOut() public {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        _widenTickCap();

        LoanId aliceLoan = _borrowT0Lent(60e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(aliceLoan);
        assertGt(pair.ledger1().lentCollatTotal, 0, "Alice's token1 collateral opted into lending");

        uint256 bobBorrowed = _bobLadder();
        assertEq(
            bobBorrowed,
            uint256(IUniPoolPair(address(pair)).getSideCap(false)),
            "Bob borrowed the collateral-inflated cap1 (100% reserve limit + 90% lent collateral)"
        );
        assertGt(pair.ledger1().totalBorrowed, pair.ledger1().pricingReserve, "token1 spill > 0 (collateral lent out)");

        uint256 reserve1Before = pair.ledger1().pricingReserve;
        uint256 frontedBefore = pair.ledger1().frontedYield;
        uint256 cap1Before = IUniPoolPair(address(pair)).getSideCap(false);
        uint256 aliceT1Before = token1.balanceOf(borrower);

        token0.mint(borrower, uint256(loan.amount) * 2);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool success,) = pair.repay(_repayParams(aliceLoan, loan.amount));
        vm.stopPrank();

        assertTrue(success, "the close succeeds with the collateral physically borrowed out");
        assertEq(IUniPoolPair(address(pair)).getLoan(aliceLoan).owner, address(0), "the loan record is deleted");
        assertEq(token1.balanceOf(borrower), aliceT1Before, "no collateral cash leaves (none is physically present)");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, loan.collateral, "the released principal re-homes as supply raw");
        assertEq(posShares, loan.collateralShares, "the loan's owned shares move to the position");
        assertEq(pair.ledger1().pricingReserve, reserve1Before, "the re-home left the reserve untouched");
        assertEq(pair.ledger1().frontedYield, frontedBefore, "no front booked for a re-home");
        assertEq(pair.ledger1().lentCollatTotal, 0, "the lent-collateral budget occupancy fully released");
        assertEq(IUniPoolPair(address(pair)).getSideCap(false), cap1Before, "the re-home is cap-neutral");

        // the re-homed position stays under the normal lent-exit discipline: physically absent ⇒ the exit's front
        // fails the zero envelope FIRST (the pin-2 gate order — {UniPoolPairInsufficientLiquidity} before the
        // capacity gate's {UniPoolPairLentCapacityExceeded})
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(false, posShares, address(0));

        _repayAllBob();

        uint256 balBefore = token1.balanceOf(borrower);
        vm.prank(borrower);
        (uint256 withdrawn,) = pair.unlendShares(false, posShares, address(0));
        assertGe(withdrawn, posRaw, "the re-homed position pays its grown value once liquidity returned");
        assertEq(token1.balanceOf(borrower) - balBefore, withdrawn, "paid real");
        _assertWedgeBoth();
    }

    function test_repay_succeedsWhenLentCollateralPresent() public {
        _widenTickCap();
        LoanId aliceLoan = _borrowT0Lent(60e18, 8);
        assertGt(pair.ledger1().lentCollatTotal, 0, "Alice's collateral opted into lending");

        uint128 realBack = _repayT0Full(aliceLoan, borrower);

        assertEq(IUniPoolPair(address(pair)).getLoan(aliceLoan).amount, 0, "loan fully repaid");
        assertGt(realBack, 0, "the collateral was returned real");
        assertEq(pair.ledger1().lentCollatTotal, 0, "the lent-collateral budget occupancy released on full repay");
        _assertWedgeBoth();
    }

    /// @dev Borrow token0, then OPT the token1 collateral INTO lending. Two calls: `borrow` admits pure custody
    /// and {IUniPoolPairCore.lendCollateral} does the asset->share conversion. Both are DIRECT (visible revert) --
    /// a budget refusal here must fail the test, not silently produce a custody-only loan.
    function _borrowT0Lent(uint128 amount, int16 margin) internal returns (LoanId id) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lp =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lp, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (id,) = pair.borrowTracked(bp);
        pair.lendCollateral(id);
        vm.stopPrank();
    }

    function _lend0(address who, uint128 amount) internal returns (uint128 shares) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (shares,) = pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _openRegimeAtLimit(uint256 limitBps) internal {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(uint16(limitBps));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
    }

    function _borrowToCap() internal {
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        for (uint256 j = 0; j < 160; j++) {
            uint256 remaining = cap - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 25e18 ? remaining : 25e18), int16(int256(6 + j / 2)));
        }
        assertEq(pair.ledger0().totalBorrowed, cap, "borrowed exactly to the lend-extended cap");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_newBorrowsGatedAtLimit_cashBackedUnlendGatedAtCap_partialToFitAfterRepay() public {
        _openRegimeAtLimit(LIMIT_BPS);

        uint256 reserve = pair.ledger0().pricingReserve;
        _lend0(supplier, S);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);

        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(
            cap,
            reserve * LIMIT_BPS / 10_000 + uint256(S) * DefaultPairConfig.LEND_BORROW_BPS / 10_000,
            "sideCap == borrowLimit*reserve + lendBorrow*lent supply (two-bucket)"
        );

        _borrowToCap();
        assertGe(
            pair.ledger0().totalBorrowed,
            IUniPoolPair(address(pair)).getSideCap(true),
            "at the cap: new-borrow room is zero (gated)"
        );

        uint256 availSupply = IUniPoolPair(address(pair)).getAvailableSupplyEscrow(true);
        assertEq(
            availSupply,
            uint256(S) - uint256(S) * DefaultPairConfig.LEND_BORROW_BPS / 10_000,
            "at the cap the supplier keeps exactly its haircut floor (1 - lendBorrow)*S"
        );
        assertEq(
            token0.balanceOf(address(pair)),
            (reserve - reserve * LIMIT_BPS / 10_000) + availSupply,
            "the physical balance == the reserve swap floor + the supplier's cash-backed floor"
        );
        assertEq(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "at the cap the lent-exit capacity is zero");

        uint128 availShares = _sharesForPrincipal(supplier, true, availSupply);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, availShares, address(0));
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, 1, address(0));
        assertEq(pair.ledger0().supplyBalance, S, "the gated cash-backed exits left the position untouched");
        assertEq(pair.ledger0().frontedYield, 0, "nothing fronted");

        LoanInfo memory last = IUniPoolPair(address(pair)).getLoan(loans[loans.length - 1]);
        token0.mint(borrower, uint256(last.amount) * 2);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loans[loans.length - 1],
                amount: last.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        uint256 exitable = IUniPoolPair(address(pair)).getLentExitCapacity(true);
        assertGt(exitable, 0, "the repaid chunk re-opened lent-exit headroom");
        assertEq(
            exitable,
            (cap - pair.ledger0().totalBorrowed) * 10_000 / DefaultPairConfig.LEND_BORROW_BPS,
            "exitable == headroom scaled back through the lent haircut"
        );
        uint128 overShares = _sharesForPrincipal(supplier, true, exitable + 1e18);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, overShares, address(0));

        uint256 balBefore = token0.balanceOf(supplier);
        uint128 exitShares = _sharesForPrincipal(supplier, true, exitable);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, exitShares, address(0));
        assertGe(withdrawn, exitable, "the partial-to-fit unlend pays at least its raw principal");
        assertGe(token0.balanceOf(supplier) - balBefore, exitable, "paid real");
        _assertIdentity0();
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fullySpilledUnlendBlocks_thenHealsOnRepay() public {
        _openRegimeAtLimit(LIMIT_BPS);

        _lend0(supplier, S);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        _borrowToCap();

        uint256 availSupply = IUniPoolPair(address(pair)).getAvailableSupplyEscrow(true);
        assertGt(availSupply, 0, "cash-backed room exists on the ledger");
        uint128 availShares = _sharesForPrincipal(supplier, true, availSupply);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, availShares, address(0));
        assertEq(pair.ledger0().supplyBalance, S, "the blocked unlend left the position untouched (block-and-retry)");
        assertEq(pair.ledger0().frontedYield, 0, "nothing was advanced for a gated exit");

        _repayAll();
        uint256 balBefore = token0.balanceOf(supplier);
        uint128 allShares = _sharesForPrincipal(supplier, true, S);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, allShares, address(0));
        assertGe(withdrawn, S, "once the repays free the capacity, the whole principal withdraws (plus yield)");
        assertGe(token0.balanceOf(supplier) - balBefore, S, "paid real (self-healed on inflow)");
        _assertIdentity0();
        _assertWedgeBoth();
    }
}
