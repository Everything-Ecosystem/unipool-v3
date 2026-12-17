// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { CapacityContextSpy } from "../utils/CapacityContextSpy.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairLendBorrowCapFixture is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    address internal supplier = address(0x5099);

    address internal victim = address(0x51C71);

    address internal bob = address(0xB0B2);

    uint256 internal constant BPS_D = 10_000;

    uint256 internal constant LB = 9000;

    LoanId[] internal t1Loans;

    function _openRegime() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);
    }

    function _lend0(address who, uint128 amount) internal returns (uint128 shares) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (shares,) = pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _ladderT0To(uint256 target) internal {
        for (uint256 j = 0; j < 250; j++) {
            uint256 remaining = target - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 20e18 ? remaining : 20e18), int16(int256(6 + j)));
        }
        assertEq(pair.ledger0().totalBorrowed, target, "ladder reached the target borrow exactly");
    }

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
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: false, loanParams: lpar, owner: bob, to: bob, callbackData: "" });
        token0.mint(bob, 100_000_000e18);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _ladderT1To(uint256 target) internal {
        for (uint256 j = 0; j < 120; j++) {
            uint256 remaining = target - pair.ledger1().totalBorrowed;
            if (remaining == 0) break;
            uint128 chunk = uint128(remaining < 25e18 ? remaining : 25e18);
            try this.extBorrowT1(chunk, int16(int256(6 + j / 2))) returns (LoanId id) {
                t1Loans.push(id);
            } catch { }
        }
        assertEq(pair.ledger1().totalBorrowed, target, "token1 ladder reached the target borrow exactly");
    }

    function _ladderT1Toward(uint256 target) internal {
        for (uint256 j = 0; j < 200; j++) {
            uint256 have = pair.ledger1().totalBorrowed;
            if (have >= target) break;
            uint256 remaining = target - have;
            uint128 chunk = uint128(remaining < 25e18 ? remaining : 25e18);
            try this.extBorrowT1(chunk, int16(int256(6 + j / 2))) { } catch { }
        }
    }

    function _agedLentCollateralLoan() internal returns (LoanInfo memory loan, uint256 growth) {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertGt(loan.collateralShares, 0, "the loan owns collateral shares");
        _ladderT1Toward((IUniPoolPair(address(pair)).getSideCap(false) * 70) / 100);
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        growth = (uint256(loan.collateralShares) * pair.ledger1().supplyIndex) / RAY - loan.collateral;
        assertGt(growth, 0, "the lent collateral accrued yield");
    }

    function _ladderToPostDebitEnvelope(LoanInfo memory loan, uint256 envelopeWanted) internal {
        uint256 debitedCap = (uint256(loan.collateral) * LB) / BPS_D;
        uint256 capNow = IUniPoolPair(address(pair)).getSideCap(false);
        _ladderT1Toward(capNow - debitedCap - envelopeWanted);
    }

    function _repayAllT1() internal {
        for (uint256 j = t1Loans.length; j > 0; j--) {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(t1Loans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
            uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m1);
            token1.mint(bob, amountToRepay + 1e18);
            vm.startPrank(bob);
            token1.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: t1Loans[j - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
    }

    function _referenceState() internal returns (uint256 reserve, uint256 cap) {
        _openRegime();
        _lend0(supplier, 2000e18);
        reserve = pair.ledger0().pricingReserve;
        cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(
            cap,
            reserve * DefaultPairConfig.BORROW_LIMIT_BPS / BPS_D + uint256(2000e18) * LB / BPS_D,
            "two-bucket cap == 0.85*reserve + 0.9*lent"
        );
        _ladderT0To(2600e18);
    }

    function _repayFullExpectingCollateralSharesSync(LoanInfo memory loan, uint64 count) internal {
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 10e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.expectEmit(true, false, false, false, address(pair), count);
        emit IUniPoolPairCore.SharesSync(false, 0, 0, 0);
        (bool success,) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(success, "the full repay closes");
    }

    /* ───────────────────────────── behaviour pins
    (committed regression tests)
    ───────────────────────────── */

    /// @dev LIFO partial repay of the first `n` token0 ladder loans from the top (the `_repayAll` body, bounded) —
    /// frees `~n·chunk` of capacity headroom AND delivers the loans' interest cash (which realizes lent yield).
    function _repayLastN(uint256 n) internal {
        for (uint256 j = 0; j < n; j++) {
            uint256 i = loans.length - 1 - j;
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[i]);
            if (loan.owner == address(0)) continue;
            uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
            uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
            token0.mint(borrower, amountToRepay + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: loans[i],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
    }

    /// @dev The burn's fee-net two-leg valuation ({UniPoolPairSupplyIndex._decomposeClaim}, wei-exact mirror):
    /// `principal = floor(pR*num/den)`, `interest = floor(floor(rs*L/RAY)*num/den).zfs(principal)`.
    function _burnClaimLegs(Ledger memory l, uint256 lpAmount, uint256 ts, uint24 burnFeePips)
        internal
        pure
        returns (uint256 principal_, uint256 interest_)
    {
        uint256 num = lpAmount * (PIPS - burnFeePips);
        uint256 den = ts * PIPS;
        principal_ = uint256(l.pricingReserve).fullMulDiv(num, den);
        interest_ =
            uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY).fullMulDiv(num, den).zeroFloorSub(principal_);
    }

    /// @dev The PASS-probe derivation in its own frame (stack budget): backs the lp off the frontier by 3x the
    /// frontier burn's interest leg (in principal units) and asserts the pass-region witness — the post-burn
    /// two-bucket envelope covers the burn's OWN interest front.
    function _derivePassBurn(Ledger memory l, uint256 escrowLendable, uint256 lpFrontier, uint256 ts, uint24 burnFee)
        internal
        pure
        returns (uint256 lpPass_, uint256 expectedPayout_)
    {
        (, uint256 interestFrontier) = _burnClaimLegs(l, lpFrontier, ts, burnFee);
        assertGt(interestFrontier, 0, "the frontier burn carries a real unrealized interest leg");
        lpPass_ =
            lpFrontier - (interestFrontier * 3).fullMulDivUp(ts * PIPS, uint256(l.pricingReserve) * (PIPS - burnFee));
        (uint256 principalPass, uint256 interestPass) = _burnClaimLegs(l, lpPass_, ts, burnFee);
        expectedPayout_ = principalPass + interestPass;
        // pass-region witness: the post-burn envelope covers the interest front
        assertGe(
            (uint256(l.pricingReserve) - principalPass) * DefaultPairConfig.BORROW_LIMIT_BPS / BPS_D + escrowLendable,
            uint256(l.totalBorrowed) + l.frontedYield + interestPass + 4,
            "the backed-off burn leaves headroom for its own interest front"
        );
    }

    /* ───────────────────────────── two-bucket
    lend/borrow-cap spec conformity pins
    (hard capacity-gate variant)
    ───────────────────────────── */

    /// @dev Wide-margin token0 ladder: 50e18 chunks, one per EVEN margin step (20 + 2j). For tests that accrue a
    /// large M: the interest clock shifts the liquidation tick by `log1.01(M)` (the State.sol mass-liquidation
    /// found in pin 1), so every loan must rest ABOVE the accrued shift; the 2-tick spacing halves the per-range
    /// density (a 50e18/tick 1-spaced ladder saturates the 100000-bps range cap).
    /// @dev Lands the book AT OR JUST UNDER `target`. It cannot demand exactness: `minTokenAmount0` is also the
    /// BORROW-principal floor ({UniPoolPairBorrow}), so a target whose distance from a 50e18 multiple is under
    /// that floor is unreachable — a fuzzed `1e20 + 1` leaves a final 1-wei rung the pair rightly refuses. The
    /// old `assertEq(totalBorrowed, target)` asserted the fuzzer had picked a reachable number, which is not a
    /// property of the code under test; every caller only needs a book of that size. Returns what it reached.
    function _ladderT0WideTo(uint256 target) internal returns (uint256 reached_) {
        (uint256 floorMin,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        for (uint256 j = 0; j < 60; j++) {
            uint256 remaining = target - pair.ledger0().totalBorrowed;
            // a final rung below the borrow floor cannot be placed — stop rather than burn a rung on a revert
            if (remaining < floorMin) break;
            _tryBorrowToken0(uint128(remaining < 50e18 ? remaining : 50e18), int16(int256(20 + 2 * j)));
        }
        reached_ = pair.ledger0().totalBorrowed;
        assertLe(reached_, target, "the ladder never overshoots its target");
        assertGe(reached_, target.zeroFloorSub(floorMin), "and lands within ONE borrow floor of it");
    }

    /// @dev SUPPLIER-NET receivable mirror ({UniPoolPairSupplyIndex._supplierUnpaidInterest}:
    /// aggregate-debt base DOWN, protocol cut UP), net of the outstanding front: {frontableCeiling}'s middle term.
    function _receivableNetRecon(Ledger memory l) internal pure returns (uint256 receivable_) {
        uint256 unpaid = l.scaledBorrow.fullMulDiv(l.interestMultiplier, RAY).zeroFloorSub(l.totalBorrowed);
        receivable_ = (unpaid - unpaid.fullMulDivUp(l.protocolInterestFeePips, PIPS)).zeroFloorSub(l.frontedYield);
    }

    /// @dev Physical-collective mirror ({UniPoolPairClaim._physicalCollective}): `balanceOf` minus the NON-LENT
    /// set-aside floors and the fixed senior claims — the collective advance may draw everything else.
    function _physicalCollectiveRecon(Ledger memory l, uint256 bal) internal view returns (uint256 ceiling_) {
        uint256 floors = uint256(l.orderBalance).zeroFloorSub(l.lentOrderTotal)
            + uint256(l.collateralBalance).zeroFloorSub(l.lentCollatTotal) + l.fillClaimsOwed
            + IUniPoolPair(address(pair)).getRealizedFeeReserve(true);
        ceiling_ = bal.zeroFloorSub(floors);
    }

    /// @dev One burn candidate's interest-front DEMAND and its own post-debit ENVELOPE, mirrored wei-exact for the
    /// frontable-140 state (no orders/collateral/fill claims on token0 — asserted by the caller). The demand is the
    /// full interest leg net of {_escrowExitPayoutBase} (read at `pR − P`, pre-transfer) minus the principal
    /// ({UniPoolPairBurn._frontBurnInterest}'s netting); in this state the base nets to exactly the escaping
    /// principal, so the demand is the interest leg itself.
    function _burnFrontProbe(Ledger memory l, uint256 bal, uint256 lpAmount, uint256 ts, uint24 burnFee)
        internal
        view
        returns (uint256 demand_, uint256 envPost_)
    {
        (uint256 principal, uint256 interest) = _burnClaimLegs(l, lpAmount, ts, burnFee);
        demand_ = interest.zeroFloorSub(_burnExitBaseNet(l, bal, principal));
        envPost_ = ((uint256(l.pricingReserve) - principal) * DefaultPairConfig.BORROW_LIMIT_BPS / BPS_D
                + uint256(l.supplyBalance) * LB / BPS_D)
        .zeroFloorSub(uint256(l.totalBorrowed) + l.frontedYield);
    }

    /// @dev {_escrowExitPayoutBase} mirrored at the shrunk reserve `pR − principal` (pre-transfer balance), then
    /// principal-netted the way {UniPoolPairBurn._frontBurnInterest} nets it: reserve tranche + realized fee + the
    /// (spill-netted) supply availability; order/collateral/fill terms are zero in this state (caller-asserted).
    function _burnExitBaseNet(Ledger memory l, uint256 bal, uint256 principal) internal view returns (uint256 base_) {
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 pRPost = uint256(l.pricingReserve) - principal;
        uint256 reserved = pRPost.zeroFloorSub(gross) + IUniPoolPair(address(pair)).getRealizedFeeReserve(true)
            + uint256(l.supplyBalance) - FixedPointMathLib.min(l.supplyBalance, gross.zeroFloorSub(pRPost));
        base_ = bal.zeroFloorSub(reserved).zeroFloorSub(principal);
    }

    /// @dev Bisects the LARGEST lp whose burn-interest front still fits the collective-front ceiling (its own
    /// post-debit envelope; receivable/physical asserted slack by the caller). Monotone: the demand grows and the
    /// envelope shrinks with lp. Returns the boundary pair and the passing side's exact demand.
    function _bisectBurnFrontBoundary(Ledger memory l, uint256 bal, uint256 ts, uint24 burnFee)
        internal
        view
        returns (uint256 lpPass_, uint256 lpFlip_, uint256 demandPass_)
    {
        lpPass_ = 1e18; // deep in the pass region (dust demand vs ~140 of envelope)
        // deep in the fail region yet still INSIDE the pin-4 capacity-gate frontier (P ~ 160 < ~164.7), so the
        // flip probe's revert can only be the FRONT admission
        lpFlip_ = uint256(160e18).fullMulDivUp(ts * PIPS, uint256(l.pricingReserve) * (PIPS - burnFee));
        assertTrue(_burnFrontFits(l, bal, lpPass_, ts, burnFee), "bisection lower bound passes");
        assertFalse(_burnFrontFits(l, bal, lpFlip_, ts, burnFee), "bisection upper bound fails");
        while (lpFlip_ - lpPass_ > 1) {
            uint256 mid = (lpPass_ + lpFlip_) / 2;
            if (_burnFrontFits(l, bal, mid, ts, burnFee)) lpPass_ = mid;
            else lpFlip_ = mid;
        }
        (demandPass_,) = _burnFrontProbe(l, bal, lpPass_, ts, burnFee);
    }

    /// @dev The bisection predicate in its own frame (stack budget): the candidate's front demand fits its
    /// post-debit envelope.
    function _burnFrontFits(Ledger memory l, uint256 bal, uint256 lpAmount, uint256 ts, uint24 burnFee)
        internal
        view
        returns (bool fits_)
    {
        (uint256 demand, uint256 envPost) = _burnFrontProbe(l, bal, lpAmount, ts, burnFee);
        fits_ = demand <= envPost;
    }

    /// @dev Over-probe for the fuzz: the exit past the sized capacity must revert with ONE of the two
    /// capacity-family selectors (the pin-2 gate order: a front-carrying exit fails inside {frontableCeiling}'s
    /// envelope — {UniPoolPairInsufficientLiquidity} — BEFORE {_requireLentExitCapacity}'s
    /// {UniPoolPairLentCapacityExceeded} is ever reached; a front-free exit fails on the capacity gate itself).
    function _expectLentExitBlocked(uint128 amount) internal {
        uint128 blockedShares = _sharesForPrincipal(supplier, true, amount);
        vm.prank(supplier);
        try pair.unlendShares(true, blockedShares, address(0)) returns (uint256, uint128) {
            assertTrue(false, "an exit past the sized capacity must revert");
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "typed capacity-family revert"
            );
        }
    }
}

contract UniPoolPairLendBorrowCapTest is UniPoolPairLendBorrowCapFixture {
    using FixedPointMathLib for uint256;

    struct Step {
        Ledger before;
        Ledger post;
        uint256 reserveGain;
        uint256 lentGain;
        uint256 owedToSuppliers;
    }

    using SafeCastLib for uint256;

    int16 internal constant MARGIN = 5;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_sideCap_twoBucketFormula_headroomAndGetter() public {
        (, uint256 cap) = _referenceState();
        assertEq(cap - pair.ledger0().totalBorrowed, 50e18, "headroom == 2650 - 2600 == 50");
        assertEq(
            IUniPoolPair(address(pair)).getLentExitCapacity(true),
            uint256(50e18) * BPS_D / LB,
            "exit capacity == 50/0.9 == 55.555..5 raw principal"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lendWithdraw_partialToFit_referenceScenario2() public {
        _referenceState();
        uint256 exitable = IUniPoolPair(address(pair)).getLentExitCapacity(true);
        assertEq(exitable, 55_555_555_555_555_555_555, "the reference 55.56");

        uint128 overShares = _sharesForPrincipal(supplier, true, exitable + 1);
        uint128 allShares = _sharesForPrincipal(supplier, true, 2000e18);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, overShares, address(0));

        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, allShares, address(0));

        uint256 balBefore = token0.balanceOf(supplier);
        uint128 exitShares = _sharesForPrincipal(supplier, true, exitable);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, exitShares, address(0));
        assertEq(withdrawn, exitable, "the exact partial-to-fit amount withdraws (no yield accrued: paid raw)");
        assertEq(token0.balanceOf(supplier) - balBefore, exitable, "paid real");
        assertLe(IUniPoolPair(address(pair)).getLentExitCapacity(true), 1, "the getter is wei-tight");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lpWithdraw_gatedAtBucketRate_referenceScenario1() public {
        (uint256 reserve,) = _referenceState();
        uint256 attributed = 2600e18 - uint256(2000e18) * LB / BPS_D;
        uint256 maxPrincipal = reserve - (attributed * BPS_D + DefaultPairConfig.BORROW_LIMIT_BPS - 1)
            / DefaultPairConfig.BORROW_LIMIT_BPS;
        assertApproxEqAbs(maxPrincipal, 58.82e18, 0.01e18, "the reference 58.82");

        uint256 totalSupply = lpOf(address(pair)).totalSupply();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();

        uint256 snap = vm.snapshotState();
        uint256 lpFail = (maxPrincipal + 1e18) * totalSupply * PIPS / (reserve * (PIPS - burnFeePips));
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpFail, lp);
        vm.stopPrank();
        vm.revertToState(snap);

        uint256 lpPass = (maxPrincipal - 1e18) * totalSupply * PIPS / (reserve * (PIPS - burnFeePips));
        vm.startPrank(lp);
        pair.burn(lpPass, lp);
        vm.stopPrank();
    }

    function test_borrowGate_sharedEnvelope_referenceFrontingNumbers() public {
        _openRegime();
        _lend0(supplier, 100e18);
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(cap, uint256(850e18) + 90e18, "envelope == 0.85*1000 + 0.9*100 == 940");
        _ladderT0To(cap);

        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 6;
        LoanParams memory lpar =
            LoanParams({ amountOut: 1e18, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(bp);
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_gatedAtCap_healsAfterRepay() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        assertGt(pair.ledger1().lentCollatTotal, 0, "the loan's collateral is lent on the token1 side");

        uint256 cap1 = IUniPoolPair(address(pair)).getSideCap(false);
        _ladderT1To(cap1);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendCollateral(loans[0]);

        _repayAllT1();
        vm.prank(borrower);
        pair.unlendCollateral(loans[0]);
        assertEq(pair.ledger1().lentCollatTotal, 0, "the collateral left the lent bucket once capacity freed");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repayLentCollateral_atCap_rehomeMintsOnTheSatelliteWithoutAnErc4626Deposit() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        _ladderT1To(IUniPoolPair(address(pair)).getSideCap(false));
        (, address supply1) = IUniPoolPair(address(pair)).getSupplyTokens();

        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(borrower, Repay._calcAmountToRepay(loan.scaledDebt, m0) + 10e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 mints;
        uint256 deposits;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != supply1) continue;
            if (logs[i].topics[0] == IERC20.Transfer.selector) ++mints;
            if (logs[i].topics[0] == IERC4626.Deposit.selector) ++deposits;
        }
        (, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posShares, loan.collateralShares, "the collateral re-homed");
        assertEq(mints, 1, "the re-home mints on the satellite");
        assertEq(deposits, 0, "no asset entered, so no Deposit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repayLentCollateral_atCap_rehomesCollateralToSupply() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertGt(loan.collateralShares, 0, "the loan owns collateral shares");

        uint256 cap1 = IUniPoolPair(address(pair)).getSideCap(false);
        _ladderT1To(cap1);

        Ledger memory pre = pair.ledger1();
        uint256 balBefore = token1.balanceOf(borrower);

        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 10e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.expectEmit(true, false, false, true, address(pair));
        emit IUniPoolPairCore.Supplied(borrower, false, loan.collateral, loan.collateralShares);
        (bool success,) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        assertTrue(success, "the full repay closes past the collateral side's cap");
        assertEq(IUniPoolPair(address(pair)).getLoan(loans[0]).owner, address(0), "the loan record is deleted");
        assertEq(token1.balanceOf(borrower), balBefore, "no collateral cash leaves the pair");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, loan.collateral, "the released principal re-homes as supply raw");
        assertEq(posShares, loan.collateralShares, "the loan's owned shares move to the position");
        Ledger memory post = pair.ledger1();
        assertEq(post.lentCollatTotal, pre.lentCollatTotal - loan.collateral, "the lent-collateral bucket shed it");
        assertEq(post.supplyBalance, pre.supplyBalance + loan.collateral, "the supply bucket gained it");
        assertEq(post.totalSupplyShares, pre.totalSupplyShares, "no share burn: the claim moved, not the cash");
        assertEq(post.frontedYield, pre.frontedYield, "nothing fronted");
        assertEq(IUniPoolPair(address(pair)).getSideCap(false), cap1, "the re-home is cap-neutral");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(false, posShares, address(0));

        _repayAllT1();
        uint256 t1Before = token1.balanceOf(borrower);
        vm.prank(borrower);
        (uint256 withdrawn,) = pair.unlendShares(false, posShares, address(0));
        assertGe(withdrawn, posRaw, "the re-homed position exits at its grown value once capacity frees");
        assertEq(token1.balanceOf(borrower) - t1Before, withdrawn, "paid real");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repayLentCollateral_partialAtCap_rehomesProRataSlice() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);

        uint256 cap1 = IUniPoolPair(address(pair)).getSideCap(false);
        _ladderT1To(cap1);

        Ledger memory pre = pair.ledger1();
        uint256 balBefore = token1.balanceOf(borrower);

        token0.mint(borrower, uint256(loan.amount));
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool success, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount / 2,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        assertTrue(success, "the partial repay closes its slice past the cap");
        assertEq(remaining, loan.amount - loan.amount / 2, "half the principal stays open");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertGt(posRaw, 0, "the released slice re-homes as supply raw");
        Ledger memory post = pair.ledger1();
        assertEq(pre.lentCollatTotal - post.lentCollatTotal, posRaw, "the lent-collateral bucket shed the slice");
        assertEq(post.supplyBalance - pre.supplyBalance, posRaw, "the supply bucket gained the same slice");
        assertEq(post.totalSupplyShares, pre.totalSupplyShares, "no share burn on the re-homed slice");
        assertEq(IUniPoolPair(address(pair)).getSideCap(false), cap1, "the re-home is cap-neutral");
        assertEq(token1.balanceOf(borrower), balBefore, "no collateral cash leaves the pair");
        LoanInfo memory survivor = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertEq(survivor.collateral, loan.collateral - posRaw, "the survivor keeps the un-released collateral");
        assertEq(survivor.collateralShares, loan.collateralShares - posShares, "the survivor keeps its shares");
    }

    function test_repayLentCollateral_underCap_paysGrownValueRealNoRehome() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);

        uint256 balBefore = token1.balanceOf(borrower);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 10e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool success,) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        assertTrue(success, "the under-cap repay closes");
        assertGe(token1.balanceOf(borrower) - balBefore, loan.collateral, "the collateral pays out real");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posRaw, 0, "no re-home under the cap");
        assertEq(posShares, 0, "no shares moved under the cap");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repayLentCollateral_atCap_rehomeEmitsNoCollateralSharesSync() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        _ladderT1To(IUniPoolPair(address(pair)).getSideCap(false));
        Ledger memory pre = pair.ledger1();

        _repayFullExpectingCollateralSharesSync(loan, 0);

        (, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(borrower, false);
        assertEq(posShares, loan.collateralShares, "the whole share stack re-homed");
        Ledger memory post = pair.ledger1();
        assertEq(post.totalSupplyShares, pre.totalSupplyShares, "no share burn");
        assertEq(post.reserveShares, pre.reserveShares, "reserve shares untouched");
        assertEq(post.reserveDust, pre.reserveDust, "reserve dust untouched");
    }

    function test_repayLentCollateral_underCap_cashExitEmitsCollateralSharesSync() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        uint256 sharesBefore = pair.ledger1().totalSupplyShares;

        _repayFullExpectingCollateralSharesSync(loan, 1);

        assertEq(
            pair.ledger1().totalSupplyShares, sharesBefore - loan.collateralShares, "the cash exit burned the stack"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_lentWallClampedAtCap_healsAfterRepay() public {
        _openRegime();
        int24 wallTick = _spotTick() - 4;
        _place(maker, true, 100e18, wallTick, true);
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        _ladderT0To(cap);
        assertEq(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "no lent headroom at the cap");

        token1.mint(taker, 1000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: wallTick, amountIn: 50e18, amountOut: 0, to: taker }));
        vm.stopPrank();
        assertEq(pair.ledger0().lentOrderTotal, 100e18, "no lent principal left the bucket (capacity-clamped to 0)");

        _repayAll();
        vm.startPrank(taker);
        (uint128 outHealed,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: wallTick, amountIn: 50e18, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        assertGt(outHealed, 0, "the wall fills once the repays free the capacity");
    }

    function test_setLendBorrowBps_factoryBoundsAndEvent() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setLendBorrowBps(10_001, pairs);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LendBorrowBpsUpdated(8000);
        factory.setLendBorrowBps(8000, pairs);
        assertEq(IUniPoolPair(address(pair)).getLendBorrowBps(), 8000, "the batch setter applied the new fraction");
    }

    function test_lendBorrowBpsZero_capacityNeutralExits_unclampedFills() public {
        _openRegime();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setLendBorrowBps(0, pairs);

        int24 wallTick = _spotTick() - 4;
        _place(maker, true, 100e18, wallTick, true);
        _lend0(supplier, 2000e18);
        uint256 reserve = pair.ledger0().pricingReserve;
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(cap, reserve * DefaultPairConfig.BORROW_LIMIT_BPS / BPS_D, "the lent buckets add NO capacity");

        _ladderT0To(cap);
        assertEq(
            IUniPoolPair(address(pair)).getLentExitCapacity(true),
            type(uint256).max,
            "capacity-neutral exits are unbounded even at the cap"
        );

        uint128 halfShares = _sharesForPrincipal(supplier, true, 1000e18);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, halfShares, address(0));
        assertEq(withdrawn, 1000e18, "a cash-backed unlend passes at the cap (zero capacity charge)");

        token1.mint(taker, 1000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 filled,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: wallTick, amountIn: 50e18, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        assertGt(filled, 0, "the lent wall fills at the cap (the capacity clamp lifts at lendBorrowBps == 0)");
        assertLt(pair.ledger0().lentOrderTotal, 100e18, "lent principal left the bucket through the fill");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_sizedWithUnrealizedYield_passes() public {
        _referenceState();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        uint256 exitable = IUniPoolPair(address(pair)).getLentExitCapacity(true);
        assertGt(exitable, 0, "headroom exists");
        assertLt(exitable, 55_555_555_555_555_555_555, "the worst-case yield front shrinks the sizer below 50/0.9");

        uint128 sizedShares = _sharesForPrincipal(supplier, true, exitable);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, sizedShares, address(0));
        assertGe(withdrawn, exitable, "the sized exit pays at least its raw principal (yield on top)");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapFloorsPhysicallyPresentAtMaxBorrow_nonLentFree_lentGated() public {
        _openRegime();
        uint256 vOrderId = _place(victim, true, 250e18, _spotTick() - 4, false);
        _lend0(supplier, 250e18);
        uint256 reserve = pair.ledger0().pricingReserve;
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        _ladderT0To(cap);

        uint256 reserveFloor = reserve - reserve * DefaultPairConfig.BORROW_LIMIT_BPS / BPS_D;
        uint256 lentFloor = uint256(250e18) - uint256(250e18) * LB / BPS_D;
        assertEq(
            token0.balanceOf(address(pair)),
            uint256(250e18) + reserveFloor + lentFloor,
            "at max borrow the pair holds the non-lent escrow + BOTH swap floors (15% reserve + 10% lent)"
        );

        uint128 wholeShares = _sharesForPrincipal(supplier, true, 250e18);
        uint128 partShares = _sharesForPrincipal(supplier, true, 100e18);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, wholeShares, address(0));
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, partShares, address(0));

        uint256 vBefore = token0.balanceOf(victim);
        vm.prank(victim);
        uint256 cancelled = pair.cancelOrder(vOrderId, 0, false, address(0));
        assertEq(cancelled, 250e18, "the NON-LENT order exits in full at max borrow");
        assertEq(token0.balanceOf(victim) - vBefore, 250e18, "paid real");
    }

    /// @notice pin 1 — LIQUIDATION BYPASSES the two-bucket capacity gate. A lent-collateral loan in a regime
    /// VIOLATED by governance (`setBorrowLimitBps` 85% → 1% re-prices cap0 10 under the standing 50 of debt — never
    /// gated) still liquidates: voluntary paths block-and-retry, the involuntary path always executes. The default
    /// is driven by the violated regime ITSELF: at 500% utilization
    /// the (uncapped-region) rate is 7600%/yr, so one day of accrual shifts the liquidation clock ~19 ticks
    /// (`tick(price*M)`) past the loan's +12 — no price move needed.
    function test_liquidateLentCollatLoan_bypassesViolatedRegime() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        assertEq(loans.length, 1, "the lent-collateral loan opened");
        assertGt(pair.ledger1().lentCollatTotal, 0, "its collateral is admitted-lent on the token1 side");

        // governance re-prices the cap UNDER the debt: cap0 == 1%*1000 == 10 < tb == 50 (util > 100% by knob)
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(100, pairs);
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), 10e18, "cap0 == 0.01*1000 (no token0 lent bucket)");
        assertLt(IUniPoolPair(address(pair)).getSideCap(true), pair.ledger0().totalBorrowed, "utilization > 100%");

        // the violated regime gates every VOLUNTARY capacity consumer: zero remaining borrow headroom...
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 6;
        token1.mint(borrower, 1000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 1e18, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();

        // the violated regime's over-utilization rate saturates at MAX_INTEREST_RATE_BPS (1'000%/yr), so eight days
        // accrue M to ~1.21, moving the liquidation clock ~19 ticks past the loan's +12 — then the liquidation
        // PASSES: no capacity gate on the involuntary path, even while the side is deep past its re-priced cap
        vm.warp(vm.getBlockTimestamp() + 8 days);
        pair.liquidate();

        assertEq(pair.ledger0().totalBorrowed, 0, "the violated-side debt fully written off by the pass");
        assertEq(pair.ledger1().lentCollatTotal, 0, "the LENT collateral was seized (bucket zeroed, shares re-homed)");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 0, "the loan is gone");
    }

    /// @notice pin 2 — the DOUBLE capacity charge of a lent cancel with unrealized yield at EXACTLY-cap, and the
    /// HONEST gate order. A lent exit charges the headroom twice: `lendBorrowBps/BPS` per exiting principal unit
    /// (the bucket shrink) PLUS its unrealized yield fronted 1:1 — and both charges land in the FRONT admission's
    /// envelope ({UniPoolPairClaim.frontableCeiling}, read post-principal-debit) BEFORE
    /// {UniPoolPairClaim._requireLentExitCapacity} is ever reached. So at zero headroom:
    ///   (a) yield needing a front  ⇒ {UniPoolPairInsufficientLiquidity} (the envelope IS the capacity headroom);
    ///   (b) cash-covered (donation ⇒ front == 0) ⇒ the capacity gate itself: {UniPoolPairLentCapacityExceeded}
    ///       (whenever a front IS admitted, `envelope ≥ fronted ⇔ tb + fa' ≤ cap` — the gate can only fire
    /// front-free);
    ///   (c) freed headroom (LIFO repays: capacity back + interest cash realizes the yield) ⇒ cancel PASSES at the
    ///       grown value `floor(principal·L/RAY)`, real, invariant restored.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelLentAtExactCapWithYield_doubleCharge_gateOrder_thenPass() public {
        _openRegime();
        int24 wallTick = _spotTick() - 4;
        uint256 lentId = _place(maker, true, 100e18, wallTick, true);
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(cap, 850e18 + 90e18, "cap == 0.85*1000 + 0.9*100 (the lent order IS the second bucket)");
        _ladderT0To(cap);

        // 12 days at the 100%-utilization rate (200%/yr): real yield (~4.7% on L) while the liquidation-clock
        // shift (~6.6% of M ⇒ ~6.6 ticks) stays under the shallowest ladder margin (+10) — nothing liquidatable,
        // so the probes below run on the EXACT at-cap state (guard-pinned via previewReserves)
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        {
            (uint256 pr0, uint256 pr1) = IUniPoolPair(address(pair)).previewReserves();
            assertEq(pr0, pair.ledger0().pricingReserve, "no pending liquidation distorts the at-cap state (t0)");
            assertEq(pr1, pair.ledger1().pricingReserve, "no pending liquidation distorts the at-cap state (t1)");
        }
        uint256 grown = uint256(100e18).fullMulDiv(pair.ledger0().supplyIndex, RAY);
        assertGt(grown, 100e18, "unrealized yield accrued on the lent order (L > RAY)");
        assertEq(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "zero lent-exit headroom at the cap");

        // (a) at exactly-cap the yield front's envelope (== the capacity headroom, post-debit) is 0: the FRONT
        // admission reverts before the capacity gate is reached — the physical/envelope gate bites FIRST
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(lentId, 0, true, address(0));

        // (b) an unattributed donation makes the payout base cover the FULL grown value (front == 0) — now the
        // pure capacity gate fires: a voluntary lent exit may never push utilization past 100%, cash in hand or not
        uint256 snap = vm.snapshotState();
        token0.mint(address(this), 200e18);
        token0.transfer(address(pair), 200e18);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.cancelOrder(lentId, 0, true, address(0));
        vm.revertToState(snap);

        // (c) free real headroom: 6 LIFO repays return 120 of capacity + their interest cash (which realizes the
        // yield the front would otherwise advance) — the same cancel now pays the grown value in full, real
        _repayLastN(6);
        assertGt(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "the sizer re-opens with the headroom");
        uint256 grownAtCancel = uint256(100e18).fullMulDiv(pair.ledger0().supplyIndex, RAY);
        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 0, false, address(0));
        assertEq(cancelled, grownAtCancel, "the cancel pays exactly floor(principal*L/RAY): principal + yield");
        assertEq(token0.balanceOf(maker) - balBefore, cancelled, "paid real");
        Ledger memory l0 = pair.ledger0();
        assertEq(l0.lentOrderTotal, 0, "the lent bucket fully released");
        assertLe(
            uint256(l0.totalBorrowed) + l0.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(true),
            "two-bucket invariant restored after the exit"
        );
    }

    /// @notice pin 4 — the LP burn at the EXACT two-bucket frontier with a LIVE front (`frontedYield != 0`).
    /// The gate ({UniPoolPairAvailability._withinSideCap} on the post-burn ledger) inverts to
    /// max principal == `pR − ceil(attributed·BPS/borrowLimitBps)` with
    /// `attributed == (tb + fa).zfs(floor(lent·lendBorrowBps/BPS))`. Pinned to the wei, WITH the honest gate order:
    ///   - one lp-wei past the frontier ⇒ {UniPoolPairStateBorrowedExceedsMax} (the capacity gate runs FIRST);
    ///   - AT the frontier the capacity gate passes but the burn's INTEREST leg (the LP's wedge share, unrealized
    ///     cash) must be fronted from the SAME headroom the frontier burn just zeroed ⇒
    ///     {UniPoolPairInsufficientLiquidity} — a grown-value burn's true bound sits BELOW the principal frontier;
    ///   - backed off so the residual headroom covers the interest front ⇒ PASSES at exactly principal + interest,
    ///     the front grows by the advanced interest leg, and the invariant holds.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burnAtExactTwoBucketFrontier_withLiveFront_gateOrderPinned() public {
        _openRegime();
        _lend0(supplier, 2000e18);
        _ladderT0To(2200e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        // a live front: a PARTIAL sized lent exit fronts its unrealized yield against the headroom. Only a third of
        // the sizer's max — the full-sized exit lands the state EXACTLY on the two-bucket frontier (that is the
        // sizer's design), which would leave a zero burn frontier to pin
        uint256 exitable = IUniPoolPair(address(pair)).getLentExitCapacity(true);
        uint128 thirdShares = _sharesForPrincipal(supplier, true, exitable / 3);
        vm.prank(supplier);
        pair.unlendShares(true, thirdShares, address(0));
        Ledger memory l0 = pair.ledger0();
        assertGt(l0.frontedYield, 0, "the partial sized exit booked a live front (fa != 0)");
        assertLe(
            uint256(l0.totalBorrowed) + l0.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(true),
            "the sized exit kept the invariant"
        );

        // the burn frontier, from the raw ledgers (the side-cap check inverted, wei-exact)
        uint256 pR = l0.pricingReserve;
        uint256 escrowLendable = (uint256(l0.lentOrderTotal) + l0.lentCollatTotal + l0.supplyBalance) * LB / BPS_D;
        uint256 attributed = (uint256(l0.totalBorrowed) + l0.frontedYield).zeroFloorSub(escrowLendable);
        uint256 maxPrincipal = pR - attributed.fullMulDivUp(BPS_D, DefaultPairConfig.BORROW_LIMIT_BPS);
        assertGt(maxPrincipal, 100e18, "a REAL burnable frontier exists (~353: the exit consumed a third of it)");

        uint256 ts = lpOf(address(pair)).totalSupply();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        // minimal lp whose fee-net principal reaches maxPrincipal + 1 (each lp wei moves the floored principal by
        // >= 1 wei here since pR*(PIPS-fee) > ts*PIPS), so lpFail-1 is the largest lp AT or under the frontier
        uint256 lpFail = (maxPrincipal + 1).fullMulDivUp(ts * PIPS, pR * (PIPS - burnFeePips));
        uint256 lpFrontier = lpFail - 1;

        // +1 principal wei past the frontier: the capacity gate — which runs before ANY payout leg — reverts typed
        uint256 snap = vm.snapshotState();
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpFail, lp);
        vm.stopPrank();
        vm.revertToState(snap);

        // AT the frontier: the capacity gate passes, but the interest leg's front finds the envelope zeroed
        snap = vm.snapshotState();
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.burn(lpFrontier, lp);
        vm.stopPrank();
        vm.revertToState(snap);

        // back off by 3x the frontier interest leg (in principal units): the leftover headroom now covers the
        // interest front — the burn passes at exactly principal + interest
        (uint256 lpPass, uint256 expectedPayout) = _derivePassBurn(l0, escrowLendable, lpFrontier, ts, burnFeePips);
        uint128 faBefore = l0.frontedYield;
        vm.startPrank(lp);
        (uint128 amount0,) = pair.burn(lpPass, lp);
        vm.stopPrank();
        assertEq(amount0, expectedPayout, "the burn pays exactly principal + interest on the token0 side");
        Ledger memory l0After = pair.ledger0();
        assertGe(l0After.frontedYield, faBefore, "the interest leg's advance joined the live front");
        assertLe(
            uint256(l0After.totalBorrowed) + l0After.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(true),
            "the two-bucket invariant holds after the burn"
        );
    }

    /// @notice pin 5 — COLLECT after a capacity-CLAMPED partial fill. With 9 of headroom, the lent wall fills
    /// exactly 9 (the sweep clamps a lent fill's DELIVERY 1:1 at `capacityBudget = sideCap − gross`, charging the
    /// headroom `lendBorrowBps` per principal unit), the quote twin agrees to the wei (quote/exec parity), and the
    /// maker's {collectOrder} then pays EXACTLY the partial fill's reserved output — real, never capacity-gated
    /// (fill-backed).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_collectAfterCapacityClampedPartialFill_paysExactPartialOutput() public {
        _openRegime();
        int24 wallTick = _spotTick() - 4;
        uint256 orderId = _place(maker, true, 100e18, wallTick, true);
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(cap, 850e18 + 90e18, "cap == 0.85*1000 + 0.9*100");
        _ladderT0To(cap - 9e18);
        assertEq(cap - pair.ledger0().totalBorrowed, 9e18, "9 of two-bucket headroom left");
        assertEq(
            IUniPoolPair(address(pair)).getLentExitCapacity(true),
            10e18,
            "exit sizer == 9/0.9 == 10 raw principal (no yield accrued)"
        );

        // quote/exec parity one-liner: the view twin predicts the clamped partial to the wei
        (uint128 qOut, uint128 qUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, wallTick, 50e18);

        token1.mint(taker, 1000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: wallTick, amountIn: 50e18, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        assertEq(out, qOut, "quote/exec parity: output");
        assertEq(used, qUsed, "quote/exec parity: charged input");
        assertLe(out, 10e18, "the fill never passes the exit sizer (9/0.9 == 10)");
        assertApproxEqAbs(out, 10e18, 3, "the fill takes what a lent cancel admits: 9/0.9 == 10, less the rounding");
        assertLt(used, 50e18, "partial: only the clamped fraction's gross is charged");

        Ledger memory l0 = pair.ledger0();
        assertEq(l0.lentOrderTotal, 100e18 - out, "only the filled principal left the lent bucket");
        assertLe(
            IUniPoolPair(address(pair)).getSideCap(true) - l0.totalBorrowed,
            3,
            "the fill spent the whole headroom: 0.9 per unit of principal"
        );

        // the maker's collect: exactly the partial fill's reserved output pot, real, fillClaimsOwed released in full
        uint256 owed = pair.getExecBucket0AtVersion(wallTick, 0).outputOwed;
        assertGt(owed, 0, "the partial fill reserved a real output pot");
        assertEq(pair.ledger1().fillClaimsOwed, owed, "fillClaimsOwed mirrors the bucket pot");
        uint256 balBefore = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(claimed, 0, "fill-backed payout is never deferred");
        assertEq(collected, owed, "collect pays EXACTLY the capacity-clamped partial fill's output");
        assertEq(token1.balanceOf(maker) - balBefore, collected, "paid real");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation released exactly");
    }

    /// @notice pin 6 — `setLendBorrowBps` MID-LIFE on a loaded pair. The knob drop (90% → 50%) re-prices the
    /// cap
    /// under the standing gross (entering the violated regime: borrow gated, lent exits gated, sizer 0) and the
    /// unconditional accrual preamble settles the pending accrual window at the OLD capacity first — the committed
    /// multiplier equals the pre-flip preview to the wei, and the NEXT window prices at the shrunken cap (strictly
    /// higher rate, larger growth over the same elapsed).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_setLendBorrowBps_midLife_entersViolation_accrualSettledAtOldCap() public {
        _referenceState(); // tb == 2600, cap == 2650 == 0.85*1000 + 0.9*2000
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));

        // 1-day windows: at these rates (165%/yr pre-flip, 950%/yr post-flip) the liquidation-clock shift stays
        // ~3 ticks, under the shallowest ladder margin (+10) — longer windows mass-liquidate the ladder in every
        // entry preamble and destroy the loaded state being pinned
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 rateOld = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        uint256 mOldCap = IUniPoolPair(address(pair)).previewInterestMultiplier0(vm.getBlockTimestamp());
        assertGt(mOldCap, RAY, "a pending 1-day window is waiting to settle");

        factory.setLendBorrowBps(5000, pairs);

        // the accrual preamble settled the pending window at the OLD capacity, to the wei
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            mOldCap,
            "the pre-flip accrual window settled at the OLD capacity"
        );

        // the new knob re-prices the cap UNDER the standing gross: violated regime
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), 850e18 + 1000e18, "cap == 0.85*1000 + 0.5*2000");
        assertGt(pair.ledger0().totalBorrowed, IUniPoolPair(address(pair)).getSideCap(true), "utilization > 100%");
        assertEq(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "the exit sizer discloses 0");

        // the NEXT window prices at the shrunken cap: strictly higher rate, larger growth over the same elapsed
        uint256 rateNew = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        assertGt(rateNew, rateOld, "the over-utilization rate is strictly higher under the new knob");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 mAfterSecondWindow = IUniPoolPair(address(pair)).previewInterestMultiplier0(vm.getBlockTimestamp());
        assertGt(
            mAfterSecondWindow.fullMulDiv(RAY, mOldCap),
            mOldCap,
            "same-elapsed growth is strictly larger at the shrunken capacity"
        );

        // violated-regime gating: no new borrow...
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 6;
        token1.mint(borrower, 1000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 1e18, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();

        // ...and every lent-exit size blocks. With accrued yield the exit's front admission fires first (its
        // envelope IS the — now negative — capacity headroom): the honest violated-regime selector
        uint128 weiShares = _sharesForPrincipal(supplier, true, 1e18);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, weiShares, address(0));
    }

    /// @notice spec pin A — the SPEC REFERENCE SCENARIO "frontable 140": reserve 1000, lent 100 (single-asset
    /// supply), borrow 800 ⇒ cap == 0.85*1000 + 0.9*100 == 940 and the two-bucket fronting ENVELOPE == 140.
    /// Interest accrues until the SUPPLIER-NET receivable (base DOWN, cut UP) clears 140, so the
    /// envelope is the BINDING term of {frontableCeiling} — pinned structurally (`min(140, receivable, physical)
    /// == 140`, mirrors asserted slack) AND behaviourally at the exact boundary. Every voluntary exit re-prices
    /// the envelope post-debit (a burn's principal costs 0.85/unit of it), so the behavioural probe is the
    /// bisected largest burn whose interest front fits `140 − 0.85·principal`: it PASSES booking EXACTLY its
    /// mirrored demand into `frontedYield`; one lp-wei past it the front admission reverts
    /// {UniPoolPairInsufficientLiquidity} — the envelope term (the principal stays under the pin-4 capacity-gate
    /// frontier, and receivable/physical are asserted slack at the boundary).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_frontable140ReferenceScenario_envelopeBindsCollectiveFront() public {
        _openRegime();
        _lend0(supplier, 100e18);
        _ladderT0WideTo(800e18);
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), 940e18, "cap == 0.85*1000 + 0.9*100 == 940 (spec)");
        assertEq(940e18 - pair.ledger0().totalBorrowed, 140e18, "the spec's frontable envelope == 140");

        // accrue ~185 of unpaid interest (supplier-net ~157 > 140) in ONE linear multiplier step
        // (M − RAY == rate·elapsed/365d): the ~23% M-shift moves the liquidation clock ~21 ticks, under the wide
        // ladder's +24 floor
        uint256 rate = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        vm.warp(vm.getBlockTimestamp() + uint256(RAY).fullMulDiv(23_125, 100_000).fullMulDiv(365 days, rate) + 1);
        pair.updateState();
        {
            (uint256 pr0,) = IUniPoolPair(address(pair)).previewReserves();
            assertEq(pr0, pair.ledger0().pricingReserve, "no pending liquidation (clock under the wide margins)");
        }

        Ledger memory l0 = pair.ledger0();
        uint256 bal = token0.balanceOf(address(pair));
        // mirror preconditions: token0 carries no order/collateral/fill classes, and the side's physical cash is
        // exactly deposits − borrows (the loan fee books on the COLLATERAL side, never here)
        assertEq(bal, 300e18, "balanceOf == 1000 + 100 - 800 (no token0 fee cash)");
        assertEq(uint256(l0.orderBalance) + l0.collateralBalance + l0.fillClaimsOwed, 0, "no other escrow classes");
        {
            uint256 receivable = _receivableNetRecon(l0);
            uint256 physical = _physicalCollectiveRecon(l0, bal);
            assertGt(receivable, 141e18, "the supplier-net receivable cleared the envelope");
            assertGt(physical, 141e18, "the collective physical cleared the envelope");
            // THE SPEC PIN: the at-rest frontableCeiling min-picks the envelope, exactly 140
            assertEq(
                FixedPointMathLib.min(940e18 - uint256(l0.totalBorrowed), FixedPointMathLib.min(receivable, physical)),
                140e18,
                "frontableCeiling == min(envelope, receivable, physical) == the spec's 140"
            );
        }

        uint256 ts = lpOf(address(pair)).totalSupply();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        (uint256 lpPass, uint256 lpFlip, uint256 demandPass) = _bisectBurnFrontBoundary(l0, bal, ts, burnFeePips);
        assertGt(demandPass, 10e18, "a REAL front (~20) rides the boundary");
        {
            // the flip probe's principal stays inside the pin-4 capacity-gate frontier, and its demand is far
            // under the receivable/physical terms: the ONLY failing check is the front's envelope
            (uint256 pFlip,) = _burnClaimLegs(l0, lpFlip, ts, burnFeePips);
            uint256 gateFrontier = uint256(l0.pricingReserve)
                - (uint256(l0.totalBorrowed) + l0.frontedYield).zeroFloorSub(uint256(l0.supplyBalance) * LB / BPS_D)
                    .fullMulDivUp(BPS_D, DefaultPairConfig.BORROW_LIMIT_BPS);
            assertLt(pFlip, gateFrontier, "the flip probe is INSIDE the capacity gate (front-envelope revert only)");
            (uint256 dFlip,) = _burnFrontProbe(l0, bal, lpFlip, ts, burnFeePips);
            assertLt(dFlip, _receivableNetRecon(l0), "receivable slack at the boundary");
            assertLt(dFlip, _physicalCollectiveRecon(l0, bal), "physical slack at the boundary");
        }

        // one lp-wei past the boundary: the interest front exceeds the post-debit envelope — typed revert
        uint256 snap = vm.snapshotState();
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.burn(lpFlip, lp);
        vm.stopPrank();
        vm.revertToState(snap);

        // AT the boundary: the burn passes and books EXACTLY the mirrored demand as the collective advance
        vm.startPrank(lp);
        pair.burn(lpPass, lp);
        vm.stopPrank();
        assertEq(pair.ledger0().frontedYield, demandPass, "the admitted front == the mirrored demand, wei-exact");
        Ledger memory l0After = pair.ledger0();
        assertLe(
            uint256(l0After.totalBorrowed) + l0After.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(true),
            "the boundary burn leaves the two-bucket invariant intact"
        );
    }

    /// @notice spec pin B — COLLECTIVE fronting: (a) the lenders advance BEYOND the LP reserve — with the
    /// reserve tranche's cash fully borrowed out (`zfs(pR, tb) == 0`, the earlier LP-only ceiling would be 0), a
    /// yield-carrying supply exit still pays its grown value by drawing the physically-present LENT escrow cash,
    /// booking exactly the mirrored shortfall into `frontedYield`; (b) the front NEVER eats a non-lent floor —
    /// after pushing more fronting through, `balanceOf` still covers the non-lent order floor + fixed senior
    /// claims, and the non-lent maker's FULL cancel pays real. Also pins the ceiling's term ordering: the
    /// SUPPLIER-NET receivable is the live bound of further fronting (strictly under envelope and physical), and
    /// physical ≥ envelope structurally in every swap-untouched state (the floors are EXCLUDED from physical
    /// while the envelope's 15%/10% retenues are physically present) — so a ±1-wei physical-bound probe requires
    /// swap-consumed floors, out of scope here (documented deviation).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_collectiveFront_lendersAdvanceBeyondLPReserve_neverEatsNonLentFloors() public {
        _openRegime();
        uint256 vOrderId = _place(victim, true, 300e18, _spotTick() - 4, false);
        _lend0(supplier, 2000e18);
        _ladderT0To(1100e18); // PAST the 1000 reserve: the escrow-extended cap (2650) admits it
        vm.warp(vm.getBlockTimestamp() + 60 days); // 41.5% util => ~1.1% of M: the clock stays ~1 tick, nothing
        // liquidates
        pair.updateState();
        {
            (uint256 pr0,) = IUniPoolPair(address(pair)).previewReserves();
            assertEq(pr0, pair.ledger0().pricingReserve, "no pending liquidation");
        }

        Ledger memory pre = pair.ledger0();
        uint256 balPre = token0.balanceOf(address(pair));
        // the LP reserve tranche holds ZERO deliverable cash: the earlier reserve-only ceiling would refuse ANY front
        assertEq(
            uint256(pre.pricingReserve).zeroFloorSub(uint256(pre.totalBorrowed) + pre.frontedYield),
            0,
            "zfs(pR, gross) == 0: the LP-only tranche is empty (the old ceiling's counterfactual)"
        );
        // every deliverable token beyond the set-aside order floor is LENT-escrow cash: availSupply == 1900 exactly
        assertEq(
            balPre - 300e18,
            uint256(pre.supplyBalance) - (uint256(pre.totalBorrowed) - pre.pricingReserve),
            "all non-floor cash is the lent escrow's (deposits 2000 minus the 100 borrowed past the reserve)"
        );

        // (a) the yield-carrying exit passes, PAID FROM THE LENT CASH, and books exactly the mirrored front
        uint256 owed = uint256(500e18).fullMulDiv(pre.supplyIndex, RAY);
        assertGt(owed, 500e18, "the exit carries real unrealized yield");
        uint256 expectedFront;
        {
            // {_escrowExitPayoutBase} mirror post-debit: reserve tranche 0; order floor 300 reserved; the supply
            // availability drops by the exit's own principal (spill 100 unchanged); realized fee == 0 (no repays)
            uint256 availSupply =
                (uint256(pre.supplyBalance) - 500e18) - (uint256(pre.totalBorrowed) - pre.pricingReserve);
            uint256 base =
                balPre.zeroFloorSub(IUniPoolPair(address(pair)).getRealizedFeeReserve(true) + 300e18 + availSupply);
            expectedFront = owed.zeroFloorSub(base);
            assertGt(expectedFront, 0, "the grown value exceeds the exit's own cash slice: a front is needed");
        }
        uint256 supplierBalBefore = token0.balanceOf(supplier);
        uint128 slice = _sharesForPrincipal(supplier, true, 500e18);
        vm.prank(supplier);
        (uint256 paid, uint128 debited) = pair.unlendShares(true, slice, address(0));
        assertEq(paid, owed, "the exit pays its full grown value");
        assertEq(debited, 500e18, "the share slice's principal image is exact where shares == raw");
        assertEq(token0.balanceOf(supplier) - supplierBalBefore, owed, "paid real, drawn from the lent cash");
        assertEq(pair.ledger0().frontedYield, expectedFront, "the lenders' collective advance, wei-exact");

        // (b) push more fronting through, then the non-lent floor survives untouched
        uint128 slice2 = _sharesForPrincipal(supplier, true, 400e18);
        vm.prank(supplier);
        pair.unlendShares(true, slice2, address(0));
        Ledger memory lb = pair.ledger0();
        assertGt(lb.frontedYield, expectedFront, "the second exit grew the outstanding front");
        uint256 balAfter = token0.balanceOf(address(pair));
        assertGe(
            balAfter,
            uint256(lb.orderBalance).zeroFloorSub(lb.lentOrderTotal)
                + uint256(lb.collateralBalance).zeroFloorSub(lb.lentCollatTotal) + lb.fillClaimsOwed
                + IUniPoolPair(address(pair)).getRealizedFeeReserve(true),
            "the collective front NEVER ate a non-lent floor: every floor stays fully cash-backed"
        );
        {
            // term ordering: the supplier-net receivable binds further fronting; physical >= envelope
            // structurally (floors excluded from physical, the 15/10% retenues physically present)
            uint256 envelope =
                IUniPoolPair(address(pair)).getSideCap(true).zeroFloorSub(uint256(lb.totalBorrowed) + lb.frontedYield);
            uint256 receivable = _receivableNetRecon(lb);
            uint256 physical = _physicalCollectiveRecon(lb, balAfter);
            assertLt(receivable, envelope, "the supplier-net receivable is the live bound");
            assertLt(receivable, physical, "receivable < physical too");
            assertGe(physical, envelope, "floors excluded => physical >= envelope while swaps left them intact");
        }
        uint256 victimBalBefore = token0.balanceOf(victim);
        vm.prank(victim);
        assertEq(
            pair.cancelOrder(vOrderId, 0, false, address(0)),
            300e18,
            "the non-lent maker still exits IN FULL after max fronting"
        );
        assertEq(token0.balanceOf(victim) - victimBalBefore, 300e18, "paid real off its set-aside floor");
    }

    /// @notice spec pin C — FUZZ TIGHTNESS of {getLentExitCapacity}: on the reference state (2000
    /// supply-lent, fuzzed borrow up to the full 2650 cap, fuzzed accrual up to 30 days on wide margins so the
    /// interest clock never liquidates the ladder), the sizer's S always PASSES the exit gates and preserves the
    /// invariant, and the first amount past it reverts TYPED (both capacity-family selectors accepted, see
    /// {_expectLentExitBlocked}). Bound sharpness: exact +1 at L == RAY (the pure ceil boundary); at L > RAY the
    /// sizer's 2-wei anti-ceil shave ({UniPoolPairGetters.getLentExitCapacity}) PLUS one floor-rounding in each
    /// charge term leave up to ~4 wei of headroom under-reported (fuzz-caught: in the worst case the
    /// double charge of S lands at exactly headroom − 3 and S + 3 STILL charges == headroom), so the first
    /// PROVABLY failing step at the >= 0.9-per-wei charge rate is S + 6 — the committed over-probe. When S is
    /// clamped by the live principal (not by capacity) the whole position exits instead.
    /// forge-config: default.fuzz.runs = 64
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_getLentExitCapacityTightness(uint96 borrowSeed, uint32 warpSeed) public {
        uint256 target = bound(uint256(borrowSeed), 1e18, 2650e18);
        uint256 warpBy = bound(uint256(warpSeed), 0, 30 days);
        _openRegime();
        _lend0(supplier, 2000e18);
        _ladderT0WideTo(target);
        if (warpBy != 0) {
            vm.warp(vm.getBlockTimestamp() + warpBy);
            pair.updateState();
        }
        {
            (uint256 pr0,) = IUniPoolPair(address(pair)).previewReserves();
            assertEq(pr0, pair.ledger0().pricingReserve, "the interest clock stays under the wide margins");
        }
        Ledger memory l0 = pair.ledger0();
        uint256 sized = IUniPoolPair(address(pair)).getLentExitCapacity(true);
        // the shave-aware over-step: exact +1 at L == RAY; at L > RAY, +6 clears the sizer's 2-wei shave plus
        // both per-term floor-roundings (<= ~4 wei of under-reported charge) at the >= 0.9-per-wei charge rate
        uint256 overStep = l0.supplyIndex == RAY ? 1 : 6;
        if (sized == 0) {
            _expectLentExitBlocked(uint128(overStep));
            return;
        }
        if (sized >= l0.supplyBalance) {
            // clamped by the live principal, not by capacity: the whole position exits (no boundary to probe)
            uint128 clampedShares = _sharesForPrincipal(supplier, true, sized);
            vm.prank(supplier);
            (uint256 clampedPaid,) = pair.unlendShares(true, clampedShares, address(0));
            assertGe(clampedPaid, sized, "the principal-clamped full exit pays at least raw");
            return;
        }
        uint256 snap = vm.snapshotState();
        uint128 sizedShares = _sharesForPrincipal(supplier, true, sized);
        vm.prank(supplier);
        (uint256 sizedPaid,) = pair.unlendShares(true, sizedShares, address(0));
        assertGe(sizedPaid, sized, "the sized exit ALWAYS passes, paid at least its raw");
        Ledger memory after0 = pair.ledger0();
        assertLe(
            uint256(after0.totalBorrowed) + after0.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(true),
            "the sized exit preserves the two-bucket invariant"
        );
        vm.revertToState(snap);
        if (sized + overStep <= l0.supplyBalance) {
            _expectLentExitBlocked(uint128(sized + overStep));
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_lastLentExitsByRehomeAtTheCap_stayCapNeutralAndLeaveNoCustody() public {
        _openRegime();
        int24 tick = _spotTick() - 4;
        uint256 idA = _place(maker, true, 100e18 + 7, tick, true);
        uint256 idB = _place(maker2, true, 70e18 + 13, tick, true);
        token1.mint(taker, 1e24);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 53e18 + 3, amountOut: 0, to: taker }));
        vm.stopPrank();
        vm.prank(maker);
        pair.cancelOrder(idA, 11e18 + 5, false, address(0));
        vm.prank(maker2);
        pair.cancelOrder(idB, 7e18 + 1, false, address(0));
        _ladderT0To(IUniPoolPair(address(pair)).getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        uint256 custody = pair.ledger0().lentOrderTotal;
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 cashA = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(idA, 0, false, address(0));
        uint256 cashB = token0.balanceOf(maker2);
        vm.prank(maker2);
        pair.cancelOrder(idB, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - cashA + token0.balanceOf(maker2) - cashB, 0, "an exit paid cash");
        assertEq(pair.ledger0().orderBalance, 0, "custody survives the last exit");
        assertEq(pair.ledger0().lentOrderTotal, 0, "lent occupancy survives the last exit");
        assertEq(pair.ledger0().supplyBalance, custody, "the positions hold other than what the orders shed");
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), cap, "the re-homes moved the side cap");
        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).filledYieldValue, 0, "the mirror survives");
    }

    function _openTicks() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
    }

    function _spyOn(int24 captureTick) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setCapacityModel(address(new CapacityContextSpy(captureTick)), pairs);
    }

    function _lend0Supplier(uint128 amount) internal {
        token0.mint(supplier, amount);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _ladderT0ToCap(uint256 target) internal {
        for (uint256 j = 0; j < 250; j++) {
            uint256 remaining = target - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 20e18 ? remaining : 20e18), int16(int256(6 + j)));
        }
        assertEq(pair.ledger0().totalBorrowed, target, "the ladder reached the target");
    }

    function _liqTick0(int16 margin) internal returns (int24 tick) {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.getReserves();
        tick = p.calcTickAtPrice((r1 * WAD) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            + p.getTickBuffer() + margin;
    }

    function _borrowParams0(uint128 amount, int16 margin) internal returns (BorrowParams memory bp) {
        token1.mint(borrower, 100_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
        bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: _liqTick0(margin), maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _lentTotal0() internal view returns (uint256) {
        Ledger memory l0 = pair.ledger0();
        return uint256(l0.lentOrderTotal) + l0.lentCollatTotal + l0.supplyBalance;
    }

    function _sideCap0(uint256 reserve) internal view returns (uint256) {
        Ledger memory l0 = pair.ledger0();
        return Availability._calcSideCap(
            reserve,
            DefaultPairConfig.BORROW_LIMIT_BPS,
            DefaultPairConfig.LEND_BORROW_BPS,
            IUniPoolPair(address(pair)).getLendFactor(true),
            l0.lentOrderTotal,
            l0.lentCollatTotal,
            l0.supplyBalance,
            false
        );
    }

    function _capOnTheWholeLentTotal0(uint256 reserve) internal view returns (uint256) {
        return reserve.fullMulDiv(DefaultPairConfig.BORROW_LIMIT_BPS, BPS)
            + _lentTotal0().fullMulDiv(DefaultPairConfig.LEND_BORROW_BPS, BPS);
    }

    function _halveTheReserve() internal {
        vm.startPrank(lp);
        pair.burn(lpOf(address(pair)).balanceOf(lp) / 2, lp);
        vm.stopPrank();
    }

    function _principalFor(uint256 lpAmount) internal view returns (uint256) {
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        return uint256(pair.ledger0().pricingReserve)
            .fullMulDiv(lpAmount * (PIPS - burnFeePips), lpOf(address(pair)).totalSupply() * PIPS);
    }

    function _lpFor(uint256 principal) internal view returns (uint256) {
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        return principal.fullMulDiv(
            lpOf(address(pair)).totalSupply() * PIPS, uint256(pair.ledger0().pricingReserve) * (PIPS - burnFeePips)
        );
    }

    function _interestParams() internal pure returns (InterestParams memory params) {
        params = InterestParams({
            protocolInterestFeePips: DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
            optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
            interestRateBaseBps: DefaultPairConfig.INTEREST_RATE_BASE_BPS,
            interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
            interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS
        });
    }

    function _captured(bytes memory ret) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        assertEq(bytes4(ret), CapacityContextSpy.CapturedBorrow.selector, "the spy captured the borrow query");
        bytes memory tail = new bytes(ret.length - 4);
        for (uint256 i; i < tail.length; ++i) {
            tail[i] = ret[i + 4];
        }
        ctx = abi.decode(tail, (ICapacityModel.BorrowCapacityContext));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhenTheShrunkLendBudgetNoLongerCarriesTheDebt() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _ladderT0ToCap(1000e18);
        uint256 lpHalf = lpOf(address(pair)).balanceOf(lp) / 2;
        uint256 reserveAfter = pair.ledger0().pricingReserve - _principalFor(lpHalf);
        assertApproxEqAbs(_capOnTheWholeLentTotal0(reserveAfter), 1325e18, 1e18, "0.85 x 500 + 0.90 x 1000");
        assertApproxEqAbs(_sideCap0(reserveAfter), 875e18, 1e18, "0.85 x 500 + 0.90 x min(500, 1000)");

        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpHalf, lp);
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_gatedAtTheFrontierTheLendBudgetSets() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _ladderT0ToCap(800e18);
        uint256 reserve = pair.ledger0().pricingReserve;
        uint256 minReserve =
            uint256(800e18 * BPS).divUp(DefaultPairConfig.BORROW_LIMIT_BPS + DefaultPairConfig.LEND_BORROW_BPS);
        uint256 maxPrincipal = reserve - minReserve;
        assertApproxEqAbs(maxPrincipal, 542.86e18, 0.01e18, "1000 - 800 / 1.75");
        assertGe(
            _capOnTheWholeLentTotal0(minReserve - 1e18), 800e18, "past the frontier the whole lent total still covers"
        );

        uint256 snap = vm.snapshotState();
        uint256 lpFail = _lpFor(maxPrincipal + 1e18);
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpFail, lp);
        vm.stopPrank();
        vm.revertToState(snap);

        uint256 lpPass = _lpFor(maxPrincipal - 1e18);
        vm.startPrank(lp);
        pair.burn(lpPass, lp);
        vm.stopPrank();
        assertLe(pair.ledger0().totalBorrowed, _sideCap0(pair.ledger0().pricingReserve), "within the cap");
    }

    function test_burn_debtFreePassesWithTheLentLeftPastTheShrunkBudget() public {
        _lend0Supplier(1000e18);
        vm.startPrank(lp);
        pair.burn(lpOf(address(pair)).balanceOf(lp) / 2, lp);
        vm.stopPrank();
        assertGt(_lentTotal0(), pair.ledger0().pricingReserve, "lent past the 1x budget the burn shrank");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrow_countsTheLentOnlyUpToTheBudgetADebtFreeBurnLeft() public {
        _openTicks();
        _lend0Supplier(1000e18);
        vm.startPrank(lp);
        pair.burn(lpOf(address(pair)).balanceOf(lp) / 2, lp);
        vm.stopPrank();
        uint256 cap = _sideCap0(pair.ledger0().pricingReserve);
        assertApproxEqAbs(cap, 875e18, 1e18, "0.85 x 500 + 0.90 x min(500, 1000)");
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), cap, "the side cap view is the gate's");

        BorrowParams memory over = _borrowParams0(uint128(cap + 1), 6);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(over);

        _ladderT0ToCap(cap);
        int24 tick = _liqTick0(60);
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, true);
        assertEq(onTick, 0, "no headroom left on the tick");
        assertEq(inRange, 0, "no headroom left in the range");
        BorrowParams memory oneMore = _borrowParams0(1e18, 60);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(oneMore);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_capacityModel_readsTheSideCapInThePreviewAndTheDoor() public {
        _lend0Supplier(1000e18);
        vm.startPrank(lp);
        pair.burn(lpOf(address(pair)).balanceOf(lp) / 2, lp);
        vm.stopPrank();
        uint256 cap = _sideCap0(pair.ledger0().pricingReserve);
        BorrowParams memory bp = _borrowParams0(1e18, 6);
        _spyOn(bp.loanParams.liquidationTick);

        try IUniPoolPair(address(pair)).getAvailableBorrow(bp.loanParams.liquidationTick, true) {
            assertTrue(false, "the preview reached the spy");
        } catch (bytes memory ret) {
            assertEq(_captured(ret).sideCap, cap, "the preview hands the model the side cap");
        }
        vm.prank(borrower);
        try pair.borrow(bp) {
            assertTrue(false, "the door reached the spy");
        } catch (bytes memory ret) {
            assertEq(_captured(ret).sideCap, cap, "the door hands the model the side cap");
        }
        assertLt(cap, _capOnTheWholeLentTotal0(pair.ledger0().pricingReserve), "not the whole lent total");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_setLendFactor_cutRefusesBorrowsLowerMovesAndBurns() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _ladderT0ToCap(1000e18);
        vm.prank(address(factory));
        pair.setLendFactor(true, 0);
        uint256 reserve = pair.ledger0().pricingReserve;
        assertEq(
            _sideCap0(reserve),
            reserve.fullMulDiv(DefaultPairConfig.BORROW_LIMIT_BPS, BPS),
            "only the reserve bucket is left"
        );
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), _sideCap0(reserve), "the side cap view follows");

        BorrowParams memory bp = _borrowParams0(1e18, 6);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(bp);

        LoanId id = loans[loans.length - 1];
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        MoveLoanTickParams memory move = MoveLoanTickParams({
            loanId: id, tick: loan.tick - 10, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.moveLoanTick(move, batch);

        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(1e18, lp);
        vm.stopPrank();
    }

    function test_interestRate_pricesAndAccruesFullUsageOfTheSideCap() public {
        _openTicks();
        _lend0Supplier(1000e18);
        vm.startPrank(lp);
        pair.burn(lpOf(address(pair)).balanceOf(lp) / 2, lp);
        vm.stopPrank();
        uint256 cap = _sideCap0(pair.ledger0().pricingReserve);
        _ladderT0ToCap(cap);
        IUniPoolPair p = IUniPoolPair(address(pair));
        uint256 rate = p.calcVariableInterestRate0();
        assertEq(rate, State._calcInterestRate(cap, cap, _interestParams()), "full usage of the side cap");
        assertGt(
            rate,
            State._calcInterestRate(cap, _capOnTheWholeLentTotal0(pair.ledger0().pricingReserve), _interestParams()),
            "above the rate the whole lent total would price"
        );

        uint256 multiplier = p.getInterestMultiplier0();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 expected = State._calcInterestMultiplier(30 days, uint128(cap), cap, cap, _interestParams(), multiplier);
        assertEq(p.previewInterestMultiplier0(vm.getBlockTimestamp()), expected, "the preview accrues at that rate");
        pair.updateState();
        assertEq(p.getInterestMultiplier0(), expected, "and so does the committed accrual");
    }

    function test_setLendFactor_cutSettlesTheWindowAtTheOldFactorThenRaisesTheRate() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _ladderT0ToCap(800e18);
        IUniPoolPair p = IUniPoolPair(address(pair));
        uint256 rateBefore = p.calcVariableInterestRate0();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 settled = p.previewInterestMultiplier0(vm.getBlockTimestamp());

        vm.prank(address(factory));
        pair.setLendFactor(true, 5000);
        assertEq(p.getInterestMultiplier0(), settled, "the pending window settled at the old factor");
        uint256 rateAfter = p.calcVariableInterestRate0();
        assertEq(
            rateAfter,
            State._calcInterestRate(800e18, _sideCap0(pair.ledger0().pricingReserve), _interestParams()),
            "priced on the cut budget"
        );
        assertGt(rateAfter, rateBefore, "the cut raises the rate");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_atAFullSideCapTakesTheLentPastTheBudgetAndNoMore() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _halveTheReserve();
        uint256 reserve = pair.ledger0().pricingReserve;
        _ladderT0ToCap(_sideCap0(reserve));
        uint256 pastBudget = _lentTotal0() - reserve - 1e9;

        uint128 shares = _sharesForPrincipal(supplier, true, pastBudget);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, shares, address(0));
        assertEq(withdrawn, pastBudget, "the lent total past the budget leaves a full side cap");
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true), pair.ledger0().totalBorrowed, "and the side cap did not move"
        );

        shares = _sharesForPrincipal(supplier, true, 1e18);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, shares, address(0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_revertsWhileTheDebtIsOverTheSideCap() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _ladderT0ToCap(900e18);
        vm.prank(address(factory));
        pair.setLendFactor(true, 0);
        IUniPoolPair p = IUniPoolPair(address(pair));
        assertLt(p.getSideCap(true), pair.ledger0().totalBorrowed, "the cut left the debt over the side cap");
        assertEq(p.getLentExitCapacity(true), 0, "the exit sizer reads no room");

        uint128 shares = _sharesForPrincipal(supplier, true, 1e18);
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, shares, address(0));
    }

    function test_getFreeReserve_attributesTheDebtOnTheLentTotalUpToTheBudget() public {
        _openTicks();
        _lend0Supplier(1000e18);
        _halveTheReserve();
        uint256 reserve = pair.ledger0().pricingReserve;
        _ladderT0ToCap(_sideCap0(reserve));
        IUniPoolPair p = IUniPoolPair(address(pair));
        assertApproxEqAbs(
            p.getFreeReserve(true),
            reserve - reserve.fullMulDiv(DefaultPairConfig.BORROW_LIMIT_BPS, BPS),
            2,
            "at a full side cap the reserve keeps its haircut"
        );
        assertApproxEqAbs(
            p.getAvailableSupplyEscrow(true),
            _lentTotal0() - reserve.fullMulDiv(DefaultPairConfig.LEND_BORROW_BPS, BPS),
            2,
            "and the supply carries its counted part alone"
        );
    }

    function testFuzz_calcSideCap_countsTheLentTotalUpToTheLendBudget(
        uint128 reserve,
        uint256 borrowLimitBps,
        uint256 lendBorrowBps,
        uint256 lendFactorBps,
        uint96 lentOrderTotal,
        uint96 lentCollatTotal,
        uint96 supplyBalance
    ) public pure {
        borrowLimitBps = bound(borrowLimitBps, 0, BPS);
        lendBorrowBps = bound(lendBorrowBps, 0, BPS);
        lendFactorBps = bound(lendFactorBps, 0, PairConstants.MAX_LEND_FACTOR_BPS);
        uint256 lentTotal = uint256(lentOrderTotal) + lentCollatTotal + supplyBalance;
        uint256 budget = lendFactorBps.fullMulDiv(reserve, BPS);
        uint256 reserveCap = uint256(reserve).fullMulDiv(borrowLimitBps, BPS);
        uint256 cap = Availability._calcSideCap(
            reserve, borrowLimitBps, lendBorrowBps, lendFactorBps, lentOrderTotal, lentCollatTotal, supplyBalance, false
        );
        assertEq(
            Availability._calcCountedLent(reserve, lendFactorBps, lentTotal), FixedPointMathLib.min(lentTotal, budget)
        );
        assertEq(cap, reserveCap + FixedPointMathLib.min(lentTotal, budget).fullMulDiv(lendBorrowBps, BPS));
        assertLe(cap, reserveCap + lentTotal.fullMulDiv(lendBorrowBps, BPS), "never above the whole lent total's cap");
        if (lentTotal <= budget) {
            assertEq(
                cap, reserveCap + lentTotal.fullMulDiv(lendBorrowBps, BPS), "the whole lent total within the budget"
            );
        }
    }

    /// @notice The availability-gated-execution proof suite on the shared fixture (see the file-level natspec above).
    /* ───────────── THE SCENARIO — the EXECUTION branch (availability-gated fills)
    ───────────── */

    /// @notice THE BLOCKED-EXECUTION SCENARIO, execution branch. At full spill (tB == 1250 > pR == 1000):
    ///  (i) any swap needing CURVE residual reverts TYPED (the pre-existing utilization gate — the AMM leg's
    /// available
    ///      liquidity is zeroFloorSub(pR, tB) == 0);
    ///  (ii) a swap the stale wall FULLY absorbs SUCCEEDS via the residualOut == 0 escape, delivers at exactly B
    ///      with ZERO curve movement, and is capped by the availability — the fill draws down the 250 that are
    ///      physically there (the dead leg 250 stays available BY CONSTRUCTION);
    ///  (iii) the LENT fraction cannot be delivered: once the available 250 are (almost) consumed, any further
    ///      swap reverts — the remaining ~250 of the wall (the lent fraction) STAYS RESTING, no revert ever
    ///      touched it, stale-priority seniority intact;
    ///  (iv) after the repays free the liquidity, the SAME wall fills at its exact B FIRST (stale seniority).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_blockedExecutionScenario_availabilityGatedExecution() public {
        (, int24 gapTick, uint256 b) = _scenarioSetup();

        // (i) curve residual needed ⇒ typed revert (flow at B far exceeds the wall's 250 availability).
        token1.mint(taker, 300e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: 300e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();

        // (ii) the absorbed swap: sized so the taker-limited flow at B eats ~96% of the 250 availability. The
        // whole net budget lands on the stale wall ⇒ residualOut == 0 ⇒ the escape lets it pass; NO curve movement.
        (uint24 lpFee, uint24 protocolFee,) = IUniPoolPair(address(pair)).getFeesPips();
        uint128 amountIn = uint128(uint256(240e18).fullMulDiv(WAD, b) * PIPS / (PIPS - (uint256(lpFee) + protocolFee)));
        uint128 reserveBefore = pair.ledger0().pricingReserve;
        vm.recordLogs();
        uint256 out = _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "the stale wall filled (absorbed swap succeeds at full spill)");
        assertEq(fills[0].tick, gapTick, "at the wall's tick");
        assertEq(fills[0].priceB, b, "at exactly B (off-curve stale fill)");
        assertEq(out, fills[0].filledInput, "taker out == the wall fill only (no curve leg)");
        assertApproxEqAbs(fills[0].filledInput, 240e18, 1e18, "the fill drew ~240 of the 250 available");
        assertLe(fills[0].filledInput, 250e18, "the fill NEVER exceeds the availability");
        assertEq(pair.ledger0().pricingReserve, reserveBefore, "ZERO curve movement (residualOut == 0)");
        assertEq(
            token0.balanceOf(address(pair)),
            250e18 - fills[0].filledInput,
            "the delivery came out of the physically-available 250, wei-exact"
        );
        _assertIdentity0();

        // (iii) the LENT fraction cannot be delivered: the leftover flow of any further meaningful swap needs the
        // curve ⇒ typed revert; the wall's remainder (the lent ~250 + the fill leftover) STAYS RESTING.
        token1.mint(taker, 50e18);
        vm.startPrank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: 50e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true),
            0,
            "the wall stays RESTING (never consumed, never reverted)"
        );
        assertGt(
            IUniPoolPair(address(pair)).getExecBucket(gapTick, true).count, 0, "the order is still live in the bucket"
        );
        assertApproxEqAbs(
            uint256(pair.ledger0().orderBalance),
            500e18 - fills[0].filledInput,
            2,
            "the lent fraction (+- the growth-funding dust) is still booked as resting escrow"
        );

        // (iv) repay frees the liquidity ⇒ the SAME wall fills at its exact B, FIRST (stale-priority seniority).
        _repayAll();
        assertEq(pair.ledger0().totalBorrowed, 0, "ladder fully repaid");
        vm.recordLogs();
        _swap(300e18, true);
        Fill[] memory fills2 = _decodeFills();
        assertGt(fills2.length, 0, "the freed wall filled");
        assertEq(fills2[0].tick, gapTick, "the SAME wall, first in line (stale seniority)");
        assertEq(fills2[0].priceB, b, "at its exact B");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true),
            1,
            "the wall fully consumed once liquidity freed"
        );
        _assertIdentity0();
        _assertWedgeBoth();
    }

    /* ───────────── THE SCENARIO — the CANCEL branch (full / zero / full
    ladder) ───────────── */

    /// @notice THE SCENARIO, cancel branch (BLOCK-AND-RETRY), binary lend-factor form: the maker's 500 escrow
    /// is a 250-LENT + 250-NON-LENT pair sharing 250 of physical availability at full spill. Cancelling the LENT order
    /// pays the available 250 REAL and prunes (its value 250 == the available 250, so it fully clears — NO claim).
    /// The
    /// NON-LENT order then finds the shared physical DRAINED by the first cancel ⇒ its cancel REVERTS
    /// {UniPoolPairInsufficientLiquidity} (the escrow is currently borrowed out — block-and-retry, no partial, no
    /// no-op, no claim); after the repays free the liquidity the maker RETRIES and it cancels full and prunes.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_blockedExecutionScenario_availabilityGatedCancel() public {
        (uint256 lentId,,) = _scenarioSetup();
        uint256 deadId = lentId + 1; // the non-lent order (placed second)

        // the LENT order's principal is spilled (borrowed out) and the reserve is exhausted, so nothing can front it:
        // its cancel BLOCKS (block-and-retry, like an LP). It must NEVER draw the co-resident non-lent 250 floor.
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(lentId, 0, true, address(0));
        assertEq(
            IUniPoolPair(address(pair)).getOrder(lentId).owner, maker, "the lent order survives its blocked cancel"
        );
        assertEq(token0.balanceOf(address(pair)), 250e18, "the non-lent floor is untouched by the blocked lent cancel");

        // the NON-LENT order's 250 is set aside (pure custody) and DOES pay in full, immediately — a non-lent maker
        // must ALWAYS be able to exit, even while the lent leg is spilled and the reserve is fully borrowed.
        uint256 makerBal = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelledDead = pair.cancelOrder(deadId, 0, false, address(0));
        assertEq(cancelledDead, 250e18, "the NON-LENT order always exits in full (its floor is set aside), real");
        assertEq(token0.balanceOf(maker) - makerBal, 250e18, "paid real");
        assertEq(
            IUniPoolPair(address(pair)).getOrder(deadId).owner, address(0), "the non-lent order pruned (full cancel)"
        );
        assertEq(pair.ledger0().orderBalance, 250e18, "custody debited by the paid part (the lent 250 remains booked)");
        assertEq(token0.balanceOf(address(pair)), 0, "the side's physical balance is now fully attributed");
        _assertIdentity0();

        // repays free the spill ⇒ the maker RETRIES and the LENT order cancels in full and prunes.
        _repayAll();
        uint256 makerBal2 = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelledLent = pair.cancelOrder(lentId, 0, false, address(0));
        assertEq(cancelledLent, 250e18, "the lent order cancels in full once the repays free the escrow");
        assertEq(token0.balanceOf(maker) - makerBal2, 250e18, "paid real");
        assertEq(IUniPoolPair(address(pair)).getOrder(lentId).owner, address(0), "order pruned (full cancel)");
        assertEq(pair.ledger0().orderBalance, 0, "escrow custody fully unwound");
        _assertIdentity0();
        _assertWedgeBoth();
    }

    /* ───────────── the residualOut == 0 escape, focused
    ───────────── */

    /// @notice At tB >= pR (full spill) a swap EXACTLY absorbed by a resting wall SUCCEEDS (its output is wall
    /// delivery, gated by the escrow availability — not by the reserve guard), while any swap needing curve
    /// residual reverts typed. This is the dedicated pin of the `residualOut == 0` escape at
    /// {UniPoolPairSwap._applyFeesAndResidual}.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_residualOutZeroEscapeAtFullSpill() public {
        (, int24 gapTick, uint256 b) = _scenarioSetup();

        // fully-absorbed: a small swap whose entire net flow lands on the stale wall (well under the 250 avail).
        uint128 reserveBefore = pair.ledger0().pricingReserve;
        vm.recordLogs();
        uint256 out = _swap(50e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "wall-absorbed swap succeeded at tB >= pR");
        assertEq(fills[0].tick, gapTick, "filled the resting wall");
        assertEq(fills[0].priceB, b, "at exactly B");
        assertEq(out, fills[0].filledInput, "output == the wall delivery (no AMM leg)");
        assertEq(pair.ledger0().pricingReserve, reserveBefore, "the curve never moved (residualOut == 0)");

        // curve-needing: reverts typed (zeroFloorSub(pR, tB) == 0 blocks any nonzero residual delivery).
        token1.mint(taker, 400e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: 400e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    /* ───────────── fill → cap drop → utilization > 100% → ALL OPS LIVE
    ───────────── */

    /// @notice non-lent-first: an availability-capped FILL lands on the NON-LENT order and leaves the cap
    /// UNTOUCHED (non-lent escrow is not capacity). CANCELLING the LENT order is what shrinks the capacity (its
    /// admitted-lent escrow leaves the budget while the debt stays): utilization goes PAST 100% and every user op
    /// stays LIVE — updateState/accrual (rate capped), the maker's collect (fill-backed, paid real from the healthy
    /// output side), repay, liquidate, and the swap-with-escape ladder; the burn's typed
    /// utilization gate is the PRE-EXISTING borrow-limit revert (not a new class), asserted as exactly that.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_capDropOverUtilizationAllOpsLive() public {
        (uint256 orderId, int24 gapTick,) = _scenarioSetup();
        uint256 b = TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID);
        uint256 deadId = orderId + 1; // the non-lent order (placed second)

        // (0) an availability-capped fill of ~240 lands on the NON-LENT order (non-lent-first): the lent leg is
        //     spilled at full spill, so it never fills, and the cap stays at 100% (non-lent escrow is not capacity).
        (uint24 lpFee, uint24 protocolFee,) = IUniPoolPair(address(pair)).getFeesPips();
        uint128 amountIn = uint128(uint256(240e18).fullMulDiv(WAD, b) * PIPS / (PIPS - (uint256(lpFee) + protocolFee)));
        _swap(amountIn, true);
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true),
            pair.ledger0().totalBorrowed,
            "a non-lent fill leaves the cap at 100% (not capacity)"
        );

        // BLOCK-AND-RETRY: the falling fill above DRAINED the shared physical token0, so the LENT order's escrow is now
        // borrowed out ⇒ its cancel REVERTS (the capacity-shrink self-cancel cannot execute while the escrow is
        // lent).
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(orderId, 0, true, address(0));

        // an UNATTRIBUTED inflow (donation) re-supplies the side's physical token0 — but the two-bucket capacity gate
        // STILL blocks the lent cancel: at the borrowed-to-cap state its capacity-shrink would push utilization past
        // 100%,
        // and a VOLUNTARY lent exit may never do that (cash in hand or not) — partial-to-fit or wait for repays.
        token0.mint(address(this), 500e18);
        token0.transfer(address(pair), 500e18);
        assertEq(IUniPoolPair(address(pair)).getLentExitCapacity(true), 0, "no lent-exit headroom at the cap");
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.cancelOrder(orderId, 0, true, address(0));

        // over-utilization now enters through GOVERNANCE (a borrow-limit drop re-prices the cap under the standing
        // debt — never gated), putting the side in the same utilization > 100% regime the battery below exercises.
        vm.prank(address(factory));
        pair.setBorrowLimitBps(8000);
        Ledger memory l0 = pair.ledger0();
        assertGt(
            l0.totalBorrowed,
            IUniPoolPair(address(pair)).getSideCap(true),
            "utilization > 100% (the cap drop re-priced the capacity under the debt)"
        );
        _assertIdentity0();

        // (1) accrual lives; the over-utilization rate is finite (capped inside calcInterestRate).
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        assertGt(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            RAY,
            "interest accrues at the capped over-utilization rate"
        );

        // (2) the maker's fill-backed collect (the NON-LENT order's fill) pays REAL from the healthy token1 side, even
        //     at token0 over-utilization. The lent order still rests at index 0 (its cancel is gated), deadId at 1.
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(deadId, address(0));
        assertGt(collected, 0, "collect pays the reserved fill output");
        assertEq(claimed, 0, "fill-backed payout never deferred");

        // (4) repay lives (never utilization-gated) and shrinks the debt.
        uint256 tbBefore = pair.ledger0().totalBorrowed;
        {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[loans.length - 1]);
            uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
            uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
            token0.mint(borrower, amountToRepay + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: loans[loans.length - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
        assertLt(pair.ledger0().totalBorrowed, tbBefore, "repay reduced the debt at over-utilization");

        // (5) liquidate lives (no revert; the clamped forms hold the identity).
        pair.liquidate();
        _assertIdentity0();

        // (6) burn: BLOCK-AND-RETRY — this state is beyond even the escrow-extended region (the fill drained
        // escrow while the debt stayed: utilization > 100% of the sideCap; and the earlier liquidate() cannot have
        // healed it — one day at the capped rate leaves every loan above water, so it liquidated NOTHING). At
        // over-utilization the burn's PRINCIPAL leg cannot leave the pricing reserve (the side is already past its
        // two-bucket cap), so the burn's post-shrink side-cap check reverts
        // {UniPoolPairStateBorrowedExceedsMax} — the capacity gate runs BEFORE the post-shrink interest front (the
        // interest front, which would also fail its 0 envelope/reserve ceilings, is never reached). The LP keeps its
        // shares. Burns INSIDE the escrow-extended region (tB ≤ sideCap) are LIVE — pinned by the Capacity suite's
        // test_burnGateEscrowExtendedRegionBothSides.
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpAmount, lp);
        vm.stopPrank();

        // (7) the swap-with-escape ladder still holds: absorbed succeeds (dust wall remainder), curve-needing
        // reverts typed while the spill lasts.
        token1.mint(taker, 200e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: 200e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        _assertWedgeBoth();
    }

    /* ───────────── partial fill to available, remainder rests, later filled
    ───────────── */

    /// @notice The availability-capped PARTIAL fill leaves the remainder RESTING with its stale seniority intact:
    /// a first absorbed swap eats part of the availability, a second absorbed swap eats (within) the rest at the
    /// SAME exact B (no re-pricing, no priority loss), and after the repays the leftover fills on the curve path —
    /// three fills, one wall, one price.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_partialFillToAvailableRemainderRestsThenFills() public {
        (, int24 gapTick, uint256 b) = _scenarioSetup();

        // first absorbed bite: ~112 of the 250 available (60 token1 in, ~57 net, doubled by B ~ 1.96).
        vm.recordLogs();
        uint256 out1 = _swap(60e18, true);
        Fill[] memory f1 = _decodeFills();
        assertEq(f1.length, 1, "first partial fill");
        assertEq(f1[0].priceB, b, "at exactly B");
        assertEq(out1, f1[0].filledInput, "absorbed (no curve leg)");

        // second absorbed bite (~65 more) at the SAME price — the remainder kept best-price-first seniority.
        vm.recordLogs();
        uint256 out2 = _swap(35e18, true);
        Fill[] memory f2 = _decodeFills();
        assertEq(f2.length, 1, "second partial fill of the SAME wall");
        assertEq(f2[0].tick, gapTick, "same tick");
        assertEq(f2[0].priceB, b, "same exact B (no re-pricing across partial fills)");
        assertEq(out2, f2[0].filledInput, "absorbed again");
        assertLe(f1[0].filledInput + f2[0].filledInput, 250e18, "cumulative fills never exceed the availability");

        // repay ⇒ the leftover (lent fraction + unfilled dust) fills; the wall consumes fully at B.
        _repayAll();
        vm.recordLogs();
        _swap(300e18, true);
        Fill[] memory f3 = _decodeFills();
        assertGt(f3.length, 0, "the leftover filled after the repays");
        assertEq(f3[0].tick, gapTick, "the SAME wall first (stale seniority)");
        assertEq(f3[0].priceB, b, "still at its exact B");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true), 1, "wall fully consumed");
        _assertIdentity0();
        _assertWedgeBoth();
    }

    /* ───────────── fill-claim collect at OVER-SPILL pays 100% real
    (adversarial fold) ───────────── */

    /// @notice fill-claim-collect-at-over-spill regression, on the reference fixture: at
    /// full spill a RISING swap
    /// fills maker2's token1-sell wall — its ~100 token0 maker output physically arrives as FILL BACKING on the
    /// SPILLED token0 side — then the SAME-SIDE maker cancels the available part of the token0 wall, driving the
    /// state to OVER-SPILL (the escrow left while the debt stayed: `spill > f_o·orderBalance`), and THEN the filled
    /// maker collects: the collect must pay 100% REAL — no fill → shortfall reclassification — because the
    /// backing
    /// tokens sat in the pair the whole time. Had {UniPoolPairClaim._fillPayoutBase} reserved the ledger-optimistic
    /// `availOrderEscrow` (dead-leg re-floored — strictly above the physical `zeroFloorSub(orderBalance, spill)` at
    /// over-spill), this exact collect would pay 0 real + reclassify; attacker-forcible against any filled maker via
    /// borrow-to-spill + self-cancel.
    function test_h1FillCollectPaysRealAfterSameSideCancelAtOverSpill() public {
        (uint256 orderId,,) = _scenarioSetup();

        // (1) the fill claim ON THE SPILLED SIDE: maker2's token1-sell wall just above spot, sized so its FULL
        // fill's token0 output ≈ 100; a rising swap fills it whole (the token1 delivery side is healthy).
        int24 wallTick = _spotTick() + 1;
        uint256 b1 = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        uint128 wallIn = uint128(uint256(100e18).fullMulDiv(WAD, b1));
        uint256 wallId = _place(maker2, false, wallIn, wallTick);
        _swap(160e18, false);
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(wallTick, false), 1, "the token1 wall fully filled (rising)"
        );
        uint256 reserved = pair.getExecBucket1AtVersion(wallTick, 0).outputOwed;
        assertApproxEqAbs(reserved, 100e18, 2e18, "~100 token0 reserved fill-backed on the spilled side");
        assertEq(pair.ledger0().fillClaimsOwed, reserved, "fillClaimsOwed == bucket outputOwed");
        {
            // not yet over-spill: the CANCEL below is what forces it (the self-cancel vector).
            Ledger memory pre = pair.ledger0();
            assertLe(
                uint256(pre.totalBorrowed) - pre.pricingReserve,
                pre.lentOrderTotal,
                "spill still within the lendable escrow before the cancel"
            );
        }
        _assertIdentity0();

        // (2) the SAME-SIDE LENT cancel: its principal is spilled and the reserve is fully borrowed, so it cannot
        // draw the fill backing OR the non-lent floor — it BLOCKS (block-and-retry). The senior fill claim is intact.
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(orderId, 0, true, address(0));
        assertEq(
            IUniPoolPair(address(pair)).getOrder(orderId).owner, maker, "the lent order survives its blocked cancel"
        );
        assertEq(pair.ledger0().fillClaimsOwed, reserved, "fill backing untouched by the blocked cancel");
        _assertIdentity0();

        // (3) THE KEY LINE: the fill is senior-most, so its collect pays the reserved slice real, minus at most the
        // one-wei floor residue the last claimant's settle releases as surplus — never reclassified to a
        // shortfall, even with the escrow spilled and a cancel blocked against it.
        uint256 balBefore = token0.balanceOf(maker2);
        vm.prank(maker2);
        (uint256 collected, uint256 claimed) = pair.collectOrder(wallId, address(0));
        assertEq(claimed, 0, "100% REAL - no fill->shortfall reclassification");
        assertLe(reserved - collected, 1, "the reserved slice minus at most one wei of floor residue");
        assertEq(token0.balanceOf(maker2) - balBefore, collected, "paid real");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "reservation released exactly, the residue with it");
        _assertIdentity0();
        _assertWedgeBoth();
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory) {
        return isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _lend(bool isToken0, uint128 amount) internal {
        MockERC20 asset = isToken0 ? token0 : token1;
        asset.mint(supplier, amount);
        vm.startPrank(supplier);
        asset.approve(address(pair), type(uint256).max);
        pair.lendAssets(isToken0, amount, address(0));
        vm.stopPrank();
    }

    function _burnLp(uint256 bps) internal returns (uint128 amount0, uint128 amount1) {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) * bps / BPS;
        vm.prank(lp);
        (amount0, amount1) = pair.burn(lpAmount, lp);
    }

    function _setLendFactor(bool isToken0, uint32 factorBps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(isToken0, factorBps);
    }

    function _borrow(bool isToken0, uint128 amount) internal {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.getReserves();
        int24 tick = isToken0
            ? p.calcTickAtPrice((r1 * WAD) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            : p.calcTickAtPrice((r0 * WAD) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true);
        tick = tick + p.getTickBuffer() + 12;
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _reserveValue(Ledger memory l) internal pure returns (uint256) {
        return uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY) + l.reserveDust;
    }

    function _lentShares(Ledger memory l) internal pure returns (uint256) {
        return l.totalSupplyShares - l.reserveShares;
    }

    function _lentTotal(Ledger memory l) internal pure returns (uint256) {
        return uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
    }

    function _lendBudget(bool isToken0, Ledger memory l) internal view returns (uint256) {
        return uint256(IUniPoolPair(address(pair)).getLendFactor(isToken0)).fullMulDiv(l.pricingReserve, BPS);
    }

    function _countedLentShares(bool isToken0, Ledger memory l) internal view returns (uint256) {
        return _lentShares(l).fullMulDivUp(_lendBudget(isToken0, l), _lentTotal(l));
    }

    function _accrue(bool isToken0) internal returns (Step memory step) {
        step.before = _ledger(isToken0);
        pair.updateState();
        step.post = _ledger(isToken0);
        step.reserveGain = _reserveValue(step.post) - _reserveValue(step.before);
        step.lentGain = _lentShares(step.before).fullMulDiv(step.post.supplyIndex, RAY)
            - _lentShares(step.before).fullMulDiv(step.before.supplyIndex, RAY);
        step.owedToSuppliers = step.before.scaledBorrow
            .fullMulDiv(
                (step.post.interestMultiplier - step.before.interestMultiplier)
                    * (PIPS - step.before.protocolInterestFeePips),
                RAY * PIPS
            );
    }

    function _sharesSynced(Vm.Log[] memory logs, bool isToken0) internal pure returns (bool synced) {
        bytes32 side = bytes32(uint256(isToken0 ? 1 : 0));
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IUniPoolPairCore.SharesSync.selector && logs[i].topics[1] == side) synced = true;
        }
    }

    function _assertPaysTheReserveAsTheCountedLentShares(bool isToken0, Step memory step) internal view {
        assertGt(step.post.reserveShares, step.before.reserveShares, "the reserve took the credit");
        assertApproxEqRel(
            step.reserveGain * _countedLentShares(isToken0, step.before),
            step.lentGain * step.before.reserveShares,
            1e12,
            "a reserve share earns as a counted lent share"
        );
        assertLe(step.reserveGain + step.lentGain, step.owedToSuppliers + 3, "never more than the interest owed");
        assertGe(step.reserveGain + step.lentGain + 16, step.owedToSuppliers, "and all of it");
    }

    function test_accrual_withinTheBudgetKeepsTheReserveSharesAndPaysEveryShareAlike() public {
        _openTicks();
        _lend(true, 1000e18);
        _ladderT0ToCap(1000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.recordLogs();
        Step memory step = _accrue(true);
        assertGt(step.post.supplyIndex, step.before.supplyIndex, "interest accrued");
        assertEq(step.post.reserveShares, step.before.reserveShares, "no reserve credit");
        assertEq(step.post.reserveDust, step.before.reserveDust);
        assertEq(step.post.totalSupplyShares, step.before.totalSupplyShares);
        assertFalse(_sharesSynced(vm.getRecordedLogs(), true), "the share ledger did not move");
        assertApproxEqAbs(
            step.reserveGain * _lentShares(step.before),
            step.lentGain * step.before.reserveShares,
            uint256(step.before.totalSupplyShares) * 2,
            "the reserve and the lent shares earn per share alike"
        );
    }

    function test_accrual_pastTheBudgetPaysTheReserveAsTheBudgetedLentShares() public {
        _openTicks();
        _lend(true, 1000e18);
        _burnLp(5000);
        _ladderT0ToCap(IUniPoolPair(address(pair)).getSideCap(true));
        IUniPoolPair p = IUniPoolPair(address(pair));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (uint256 previewedBasis,) = p.previewMintBasis();
        uint256 previewedIndex = p.previewYieldAccumulator(false);

        vm.recordLogs();
        Step memory step = _accrue(true);
        assertTrue(_sharesSynced(vm.getRecordedLogs(), true), "the accrual republishes the share ledger");
        _assertPaysTheReserveAsTheCountedLentShares(true, step);
        assertApproxEqRel(step.reserveGain, step.lentGain, 1e9, "a 1x budget counts as many lent shares as the reserve");
        assertGt(
            step.reserveGain * step.before.totalSupplyShares,
            (step.reserveGain + step.lentGain) * step.before.reserveShares,
            "more than the reserve's part of every share"
        );
        assertEq(step.post.supplyIndex, previewedIndex, "the index preview is the accrual's");
        (uint256 basis,) = p.getMintBasis();
        assertEq(basis, previewedBasis, "the mint basis preview is the accrual's");
    }

    function test_accrual_capsTheToken1SideAlike() public {
        _openTicks();
        _lend(false, 500e18);
        _burnLp(5000);
        _borrow(false, 40e18);
        IUniPoolPair p = IUniPoolPair(address(pair));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (, uint256 previewedBasis) = p.previewMintBasis();
        uint256 previewedIndex = p.previewYieldAccumulator(true);

        vm.recordLogs();
        Step memory step = _accrue(false);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_sharesSynced(logs, false), "the accrual republishes the token1 share ledger");
        assertFalse(_sharesSynced(logs, true), "and leaves the token0 one");
        _assertPaysTheReserveAsTheCountedLentShares(false, step);
        assertApproxEqRel(step.reserveGain, step.lentGain, 1e9, "a 1x budget counts as many lent shares as the reserve");
        assertEq(step.post.supplyIndex, previewedIndex, "the index preview is the accrual's");
        (, uint256 basis) = p.getMintBasis();
        assertEq(basis, previewedBasis, "the mint basis preview is the accrual's");
    }

    function test_accrual_zeroLendFactorPaysTheWholeStepToTheReserve() public {
        _openTicks();
        _lend(true, 1000e18);
        _borrow(true, 100e18);
        _setLendFactor(true, 0);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        Step memory step = _accrue(true);
        assertEq(step.post.supplyIndex, step.before.supplyIndex, "the lent shares earn nothing");
        assertEq(step.lentGain, 0);
        assertGt(step.reserveGain, 0, "the reserve takes the step");
        assertLe(step.reserveGain, step.owedToSuppliers + 3, "never more than the interest owed");
        assertGe(step.reserveGain + 16, step.owedToSuppliers, "and all of it");
    }

    function test_accrual_capsLentOrdersAfterALendFactorCut() public {
        _openTicks();
        int24 tick = _spotTick() - 2;
        (uint256 placeable,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 orderIn = uint128(FixedPointMathLib.min(placeable, 200e18));
        assertGt(orderIn, 10e18, "the tick takes a lent order");
        _place(maker, true, orderIn, tick);
        _borrow(true, 50e18);
        Ledger memory l0 = pair.ledger0();
        assertEq(_lentTotal(l0), l0.lentOrderTotal, "the lent total is the order's");
        _setLendFactor(true, uint32(uint256(orderIn) * BPS / (2 * uint256(l0.pricingReserve))));
        assertLt(_lendBudget(true, l0), _lentTotal(l0), "the cut left the order past the budget");

        vm.warp(vm.getBlockTimestamp() + 30 days);
        Step memory step = _accrue(true);
        _assertPaysTheReserveAsTheCountedLentShares(true, step);
    }

    function test_accrual_capsAfterASwapDrainsTheReserveBelowTheLentTotal() public {
        _openTicks();
        _lend(true, 1000e18);
        _swap(100e18, true);
        Ledger memory l0 = pair.ledger0();
        assertLt(_lendBudget(true, l0), _lentTotal(l0), "the swap left the supply past the budget");
        _borrow(true, 50e18);

        vm.warp(vm.getBlockTimestamp() + 30 days);
        Step memory step = _accrue(true);
        _assertPaysTheReserveAsTheCountedLentShares(true, step);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_pastTheBudgetPaysTheLpItsPartOfTheCreditedReserve() public {
        _openTicks();
        _lend(true, 1000e18);
        _burnLp(5000);
        _borrow(true, 80e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        Step memory step = _accrue(true);
        _assertPaysTheReserveAsTheCountedLentShares(true, step);

        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 10;
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 numerator = lpAmount * (PIPS - burnFeePips);
        uint256 denominator = lpOf(address(pair)).totalSupply() * PIPS;
        uint256 principal = uint256(step.post.pricingReserve).fullMulDiv(numerator, denominator);
        uint256 claim =
            uint256(step.post.reserveShares).fullMulDiv(step.post.supplyIndex, RAY).fullMulDiv(numerator, denominator);
        uint256 balanceBefore = token0.balanceOf(lp);
        vm.prank(lp);
        (uint128 amount0,) = pair.burn(lpAmount, lp);
        assertEq(amount0, claim, "the burn pays its part of the reserve's value");
        assertEq(token0.balanceOf(lp) - balanceBefore, amount0, "in cash");
        assertApproxEqAbs(
            amount0 - principal,
            step.reserveGain.fullMulDiv(numerator, denominator),
            2,
            "its interest leg is its part of the reserve's gain, the credit included"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_pastTheBudgetPaysTheSharesAtTheCappedIndex() public {
        _openTicks();
        _lend(true, 1000e18);
        _burnLp(5000);
        _borrow(true, 80e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        Step memory step = _accrue(true);
        assertLt(
            step.post.supplyIndex,
            step.before.supplyIndex + step.owedToSuppliers.fullMulDiv(RAY, step.before.totalSupplyShares),
            "the index moved less than every share's step"
        );

        uint128 shares = _sharesForPrincipal(supplier, true, 100e18);
        uint256 balanceBefore = token0.balanceOf(supplier);
        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, shares, address(0));
        assertEq(withdrawn, SupplyIndex._toUnderlying(shares, step.post.supplyIndex), "shares at the capped index");
        assertEq(token0.balanceOf(supplier) - balanceBefore, withdrawn, "in cash");
    }

    function test_previewMintBasis_matchesTheStabilizedBasisWhenALiquidationIsDuePastTheBudget() public {
        _openTicks();
        _lend(true, 1000e18);
        _burnLp(5000);
        _ladderT0ToCap(IUniPoolPair(address(pair)).getSideCap(true));
        uint256 debtBefore = pair.ledger0().totalBorrowed;
        IUniPoolPair p = IUniPoolPair(address(pair));
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (uint256 previewed0, uint256 previewed1) = p.previewMintBasis();

        pair.stabilize();
        assertLt(pair.ledger0().totalBorrowed, debtBefore, "the preamble liquidated");
        (uint256 basis0, uint256 basis1) = p.getMintBasis();
        assertEq(basis0, previewed0, "the token0 preview is the preamble's");
        assertEq(basis1, previewed1, "the token1 preview is the preamble's");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_accrual_paysOutTheSuppliersInterestAndMatchesItsPreviews(
        uint256 burnBps,
        uint256 lendFactorBps,
        uint256 debt,
        uint256 elapsed
    ) public {
        _openTicks();
        _lend(true, 1000e18);
        burnBps = bound(burnBps, 0, 9000);
        if (burnBps != 0) _burnLp(burnBps);
        _setLendFactor(true, uint32(bound(lendFactorBps, 0, 30_000)));
        _tryBorrowToken0(uint128(bound(debt, 1e18, 25e18)), 12);
        vm.assume(pair.ledger0().totalBorrowed != 0);
        IUniPoolPair p = IUniPoolPair(address(pair));
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1 hours, 20 days));
        (uint256 previewedBasis,) = p.previewMintBasis();
        uint256 previewedIndex = p.previewYieldAccumulator(false);

        Step memory step = _accrue(true);
        assertEq(step.post.supplyIndex, previewedIndex, "the index preview is the accrual's");
        (uint256 basis,) = p.getMintBasis();
        assertEq(basis, previewedBasis, "the mint basis preview is the accrual's");
        assertLe(step.reserveGain + step.lentGain, step.owedToSuppliers + 3, "never more than the interest owed");
        assertGe(step.reserveGain + step.lentGain + 16, step.owedToSuppliers, "and all of it");
        if (_lentTotal(step.before) <= _lendBudget(true, step.before)) {
            assertEq(step.post.reserveShares, step.before.reserveShares, "no reserve credit within the budget");
        } else if (step.lentGain > 1e12) {
            assertApproxEqRel(
                step.reserveGain * _countedLentShares(true, step.before),
                step.lentGain * step.before.reserveShares,
                1e12,
                "a reserve share earns as a counted lent share"
            );
        }
    }

    function _liqTick(bool isToken0) internal returns (int24 tick) {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.getReserves();
        tick = isToken0
            ? p.calcTickAtPrice((r1 * WAD) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            : p.calcTickAtPrice((r0 * WAD) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true);
        tick = tick + p.getTickBuffer() + MARGIN;
    }

    function _scale(bool isToken0) internal view returns (uint256 sideCap, uint256 reserveCap) {
        Ledger memory ledger = isToken0 ? pair.ledger0() : pair.ledger1();
        reserveCap = uint256(ledger.pricingReserve).fullMulDiv(DefaultPairConfig.BORROW_LIMIT_BPS, BPS);
        sideCap = IUniPoolPair(address(pair)).getSideCap(isToken0);
    }

    function _scaled(uint256 cap, bool isToken0) internal view returns (uint256) {
        (uint256 sideCap, uint256 reserveCap) = _scale(isToken0);
        return cap.fullMulDiv(sideCap, reserveCap);
    }

    function _available(int24 tick, bool isToken0) internal view returns (uint256 onTick, uint256 inRange) {
        (onTick, inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, isToken0);
    }

    function _borrowParams(bool isToken0, uint128 amount, int24 tick) internal view returns (BorrowParams memory) {
        return BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _fundBorrower(bool isToken0) internal {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
    }

    function _borrowAt(bool isToken0, uint128 amount, int24 tick) internal returns (LoanId id) {
        _fundBorrower(isToken0);
        vm.prank(borrower);
        (id,,) = pair.borrow(_borrowParams(isToken0, amount, tick));
    }

    function _assertScaledByLentSupply(bool isToken0, uint128 lent) internal {
        int24 tick = _liqTick(isToken0);
        (uint256 onTickBefore, uint256 inRangeBefore) = _available(tick, isToken0);
        assertGt(onTickBefore, 0);
        assertGt(inRangeBefore, 0);
        (uint256 sideCap, uint256 reserveCap) = _scale(isToken0);
        assertEq(sideCap, reserveCap);
        _lend(isToken0, lent);
        (sideCap, reserveCap) = _scale(isToken0);
        assertGt(sideCap, reserveCap);
        (uint256 onTickAfter, uint256 inRangeAfter) = _available(tick, isToken0);
        assertEq(onTickAfter, onTickBefore.fullMulDiv(sideCap, reserveCap));
        assertEq(inRangeAfter, inRangeBefore.fullMulDiv(sideCap, reserveCap));
    }

    function test_getAvailableBorrow_scalesBothLegsBySideCapOverReserveBucket_token0() public {
        _assertScaledByLentSupply(true, 500e18);
    }

    function test_getAvailableBorrow_scalesBothLegsBySideCapOverReserveBucket_token1() public {
        _assertScaledByLentSupply(false, 250e18);
    }

    function test_getAvailableBorrow_scalesWithALentOrderToo() public {
        int24 tick = _liqTick(true);
        (uint256 onTickBefore,) = _available(tick, true);
        int24 orderTick = _spotTick() - 2;
        (uint256 room,) = IUniPoolPair(address(pair)).getAvailableLentOrder(orderTick, true);
        assertGt(room, 0);
        _place(maker, true, (room / 2).toUint128(), orderTick, true);
        assertGt(pair.ledger0().lentOrderTotal, 0);
        (uint256 sideCap, uint256 reserveCap) = _scale(true);
        assertGt(sideCap, reserveCap);
        (uint256 onTickAfter,) = _available(tick, true);
        assertEq(onTickAfter, onTickBefore.fullMulDiv(sideCap, reserveCap));
    }

    function test_borrow_admitsTheScaledCapAndRefusesOneWeiMore() public {
        _lend(true, 500e18);
        int24 tick = _liqTick(true);
        (uint256 onTick, uint256 inRange) = _available(tick, true);
        uint128 max = FixedPointMathLib.min(onTick, inRange).toUint128();
        assertGt(max, 0);
        _fundBorrower(true);
        vm.prank(borrower);
        vm.expectPartialRevert(IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector);
        pair.borrow(_borrowParams(true, max + 1, tick));
        _borrowAt(true, max, tick);
        (uint256 onTickAfter, uint256 inRangeAfter) = _available(tick, true);
        assertEq(FixedPointMathLib.min(onTickAfter, inRangeAfter), 0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrow_unlendAfterTheBorrowKeepsTheLoanTheEscrowSized() public {
        int24 tick = _liqTick(true);
        (uint256 curveOnTick, uint256 curveInRange) = _available(tick, true);
        uint256 curveOnly = FixedPointMathLib.min(curveOnTick, curveInRange);
        _lend(true, 500e18);
        (uint256 onTick, uint256 inRange) = _available(tick, true);
        uint128 amount = FixedPointMathLib.min(onTick, inRange).toUint128();
        assertGt(amount, curveOnly);
        _borrowAt(true, amount, tick);
        uint128 shares = IUniPoolPair(address(pair)).getMaxUnlendShares(supplier, true);
        assertGt(shares, 0);
        vm.prank(supplier);
        pair.unlendShares(true, shares, address(0));
        assertLt(pair.ledger0().supplyBalance, 50e18);
        (uint256 onTickAfter,) = _available(tick, true);
        assertEq(onTickAfter, 0);
        assertGt(amount, _scaled(curveOnly, true));
    }

    function testFuzz_getAvailableBorrow_scaleTracksTheLentEscrow(uint128 lent) public {
        lent = bound(lent, 1e18, 999e18).toUint128();
        _assertScaledByLentSupply(true, lent);
    }
}
