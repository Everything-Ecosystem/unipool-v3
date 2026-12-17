// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CUT_FRACTION_SCALE, PIPS } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as S } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

/// @title Fuzz + property tests for the V3 pure lending-ledger math (`UniPoolPairSupplyIndex`).
/// @notice Validates, across random reserve / rate / interaction sequences:
///  - the O(1) supply-index accrual credits the owed interest net of the cut within two index units and never
///    moves L on a forbidden input;
///  - the zero-supply guard;
///  - reset compatibility (M → RAY at totalBorrowed == 0 ⇒ scaledBorrow == 0 ⇒ accrual is a harmless no-op);
///  - the SOLVENCY identity `principal + interest == claim`, with the credited side never exceeding the claim
///    (round-down-on-credit asserted directionally, not just as a symmetric bound);
///  - `aggregateDebt == Σ per-loan scaledDebt·M/RAY` within bounded dust across borrow/repay sequences, with the
///    O(1) aggregate never EXCEEDING the cash a repay collects off the same scaled slice;
///  - L is MONOTONE UP-ONLY under any accrual sequence (a liquidation loss is a `reserveShares` write-down in
/// {UniPoolPairLiquidate}, never an `L` haircut).
contract SupplyIndexTest is Test {
    uint256 constant RAY = 1e27;
    uint256 constant BPS = 1e4;
    uint256 constant MAX_OPS = 24;
    uint256 constant CARRY_UNIT = RAY / CUT_FRACTION_SCALE;

    SupplyIndexWrapper wrapper;

    function setUp() public {
        wrapper = new SupplyIndexWrapper();
    }

    /* ───────────────────────── conversions
    ───────────────────────── */

    /// @notice At genesis (L == RAY) shares == underlying, round-trip exact.
    function test_genesisIdentity() public pure {
        uint256 amt = 1_234_567e18;
        assertEq(S._toShares(amt, RAY), amt, "shares == underlying at L=RAY");
        assertEq(S._toUnderlying(amt, RAY), amt, "underlying == shares at L=RAY");
    }

    /// @notice toUnderlying ∘ toShares ≤ identity (round-trip never credits more than deposited).
    function testFuzz_roundTripFavorsPool(uint128 amount, uint256 L) public pure {
        amount = uint128(bound(amount, 0, type(uint128).max));
        L = bound(L, RAY, 1e9 * RAY); // L ≥ RAY (monotone) up to a large horizon
        uint256 sh = S._toShares(amount, L);
        uint256 back = S._toUnderlying(sh, L);
        assertLe(back, amount, "round-trip never exceeds the original (favor pool)");
        // dust bound: at most one unit of L worth, i.e. < L/RAY + 1 underlying
        assertLe(amount - back, L / RAY + 1, "round-trip dust bounded");
    }

    /* ───────────────────────── accrual: O(1) == naive
    ───────────────────────── */

    function testFuzz_accrual_creditsAndBooksTheExactSharesWithinAnIndexUnitAndACarryUnit(
        uint256 L,
        uint256 mOld,
        uint256 deltaM,
        uint256 scaledBorrow,
        uint256 totalSupplyShares,
        uint24 feePips,
        uint256 carry
    ) public pure {
        L = bound(L, RAY, 1e6 * RAY);
        mOld = bound(mOld, RAY, 1e6 * RAY);
        deltaM = bound(deltaM, 0, 1e6 * RAY);
        scaledBorrow = bound(scaledBorrow, 0, 1e30);
        totalSupplyShares = bound(totalSupplyShares, 1, 1e36);
        feePips = uint24(bound(feePips, 0, PIPS));
        carry = bound(carry, 0, CUT_FRACTION_SCALE - 1);

        (uint256 newL, uint256 cut, uint256 carryOut) =
            S._accrueSupplyIndex(L, mOld, mOld + deltaM, scaledBorrow, totalSupplyShares, feePips, carry);

        assertGe(newL, L, "L non-decreasing under accrual");
        assertLt(carryOut, CUT_FRACTION_SCALE, "the carry stays under one raw unit");
        if (deltaM == 0 || scaledBorrow == 0) {
            assertEq(newL, L, "no debt growth moves no index");
            assertEq(cut, 0, "no debt growth takes no cut");
            assertEq(carryOut, carry, "no debt growth leaves the carry");
            return;
        }
        uint256 owedRay = scaledBorrow * deltaM;
        uint256 booked = cut * CUT_FRACTION_SCALE + carryOut - carry;
        assertLe(booked * CARRY_UNIT * PIPS, owedRay * feePips, "the protocol never books past its exact share");
        assertGt((booked + 1) * CARRY_UNIT * PIPS, owedRay * feePips, "the protocol books its share to a carry unit");
        uint256 creditRay = (newL - L) * totalSupplyShares;
        assertLe(creditRay * PIPS, owedRay * (PIPS - feePips), "the suppliers are never credited past their share");
        assertGt((creditRay + totalSupplyShares) * PIPS, owedRay * (PIPS - feePips), "credited to an index unit");
        assertLe(creditRay + booked * CARRY_UNIT, owedRay, "credited + booked never exceeds the owed interest");
        assertLt(
            owedRay - creditRay - booked * CARRY_UNIT,
            totalSupplyShares + CARRY_UNIT,
            "the step loses under an index unit and a carry unit"
        );
    }

    /// @notice Zero-supply guard: with no supply shares, L is untouched but the protocol still takes its slice.
    function testFuzz_zeroSupplyGuard(uint256 scaledBorrow, uint256 deltaM, uint24 feePips) public pure {
        scaledBorrow = bound(scaledBorrow, 1, 1e30);
        deltaM = bound(deltaM, 1, 1e6 * RAY);
        feePips = uint24(bound(feePips, 0, PIPS));
        uint256 L = 3 * RAY;
        (uint256 newL, uint256 cut, uint256 carry) =
            S._accrueSupplyIndex(L, RAY, RAY + deltaM, scaledBorrow, 0, feePips, 0);
        (, uint256 suppliedCut, uint256 suppliedCarry) =
            S._accrueSupplyIndex(L, RAY, RAY + deltaM, scaledBorrow, 1e24, feePips, 0);
        assertEq(newL, L, "L unchanged when totalSupplyShares == 0");
        assertEq(cut, suppliedCut, "the protocol books its share whether or not shares exist");
        assertEq(carry, suppliedCarry, "and carries the same remainder");
        uint256 booked = cut * CUT_FRACTION_SCALE + carry;
        assertLe(booked * CARRY_UNIT * PIPS, scaledBorrow * deltaM * feePips, "never past the exact share");
        assertGt((booked + 1) * CARRY_UNIT * PIPS, scaledBorrow * deltaM * feePips, "the exact share to a carry unit");
    }

    /// @notice Reset compatibility: at the borrow-multiplier reset (totalBorrowed == 0 ⇒ scaledBorrow == 0, M resets
    /// to RAY), the accrual is a harmless no-op regardless of how M jumps.
    function testFuzz_resetCompatibility(uint256 L, uint256 mOld, uint256 totalSupplyShares, uint24 feePips)
        public
        pure
    {
        L = bound(L, RAY, 1e6 * RAY);
        mOld = bound(mOld, RAY, 1e6 * RAY);
        totalSupplyShares = bound(totalSupplyShares, 0, 1e36);
        feePips = uint24(bound(feePips, 0, PIPS));
        // reset: M back to RAY (mNew may be < mOld but scaledBorrow == 0 so deltaM is never evaluated as a debt)
        (uint256 newL, uint256 cut, uint256 carry) =
            S._accrueSupplyIndex(L, mOld, mOld, 0, totalSupplyShares, feePips, 7919);
        assertEq(newL, L, "no index move with zero scaledBorrow");
        assertEq(cut, 0, "no protocol cut with zero scaledBorrow");
        assertEq(carry, 7919, "the carry waits for the next interest");
    }

    /// @notice A forbidden M decrease (with live debt) reverts rather than silently corrupting — the guard.
    /// @dev Routed through an external wrapper so the internal `mNew - mOld` underflow reverts at a lower call depth
    /// than the cheatcode (required by `vm.expectRevert`).
    function testFuzz_decreaseReverts(uint256 mOld, uint256 drop) public {
        mOld = bound(mOld, RAY + 1, 1e6 * RAY);
        drop = bound(drop, 1, mOld - 1);
        vm.expectRevert();
        wrapper.accrue(2 * RAY, mOld, mOld - drop, 1e24, 1e24, 100_000, 0);
    }

    function testFuzz_accrualConservesInterest(
        uint256 L,
        uint256 mOld,
        uint256 deltaM,
        uint256 scaledBorrow,
        uint256 totalSupplyShares,
        uint24 feePips
    ) public pure {
        L = bound(L, RAY, 1e6 * RAY);
        mOld = bound(mOld, RAY, 1e6 * RAY);
        deltaM = bound(deltaM, 0, 1e6 * RAY);
        uint256 mNew = mOld + deltaM;
        scaledBorrow = bound(scaledBorrow, 0, 1e30);
        totalSupplyShares = bound(totalSupplyShares, 1, 1e36);
        feePips = uint24(bound(feePips, 0, PIPS));

        uint256 backedBefore = mulDivDown(totalSupplyShares, L, RAY);
        (uint256 newL, uint256 protocolCut,) =
            S._accrueSupplyIndex(L, mOld, mNew, scaledBorrow, totalSupplyShares, feePips, 0);
        uint256 backedAfter = mulDivDown(totalSupplyShares, newL, RAY);

        assertGe(backedAfter, backedBefore, "backed underlying never decreases under accrual");
        uint256 credited = backedAfter - backedBefore + protocolCut;
        uint256 owedRay = scaledBorrow * deltaM;
        assertLt(credited * RAY, owedRay + RAY, "credited backing + cut never exceeds the owed interest rounded up");
        assertGt(
            (credited + 2) * RAY + 2 * totalSupplyShares,
            owedRay,
            "credited backing + cut falls short of the owed by two index units, the backing floor and the carry"
        );
    }

    /* ───────────────────────── domain-extreme overflow guards
    ───────────────────────── */

    /// @notice At a minimal index (L == 1, the arithmetic floor), accrual still produces a monotone, non-wrapping
    /// index: `newL ≥ L` with no silent overflow. The per-share credit is just added to L == 1; with a
    /// realistic step it neither reverts nor wraps below the floor. (`L` is
    /// up-only, so L == 1 is never reached in production — genesis is RAY — but the pure-math robustness at the
    /// arithmetic floor is still worth pinning.)
    function testFuzz_accrueAtMinIndexNoWrap(uint256 deltaM, uint256 scaledBorrow, uint256 totalSupplyShares)
        public
        pure
    {
        deltaM = bound(deltaM, 0, 1e6 * RAY);
        scaledBorrow = bound(scaledBorrow, 0, 1e30);
        totalSupplyShares = bound(totalSupplyShares, 1, 1e36);
        (uint256 newL,,) = S._accrueSupplyIndex(1, RAY, RAY + deltaM, scaledBorrow, totalSupplyShares, 100_000, 0);
        assertGe(newL, 1, "accrual at the L==1 arithmetic floor never wraps below the floor");
    }

    /// @notice A whale debt (1e24 principal entered at mNow == 1 ⇒ scaledBorrow == 1e51) accrued against a huge
    /// deltaM
    /// must REVERT cleanly with solady's FullMulDivFailed, not silently wrap and under-credit suppliers. The interest
    /// step `scaledBorrow · deltaM / RAY` overflows uint256 when scaledBorrow ≈ 1e51 and deltaM ≈ 1e54.
    function test_scaledBorrowExtremeAccrualRevertsCleanly() public {
        uint256 scaledBorrow = wrapper.scaledDebt(1e24, 1); // 1e24 · RAY / 1 == 1e51, fits uint256
        assertEq(scaledBorrow, 1e51, "scaledBorrow == 1e51 at the 1e24/m=1 extreme");
        // interestStep = 1e51 · deltaM / 1e27 = 1e24 · deltaM; overflows 2^256 (~1.16e77) for deltaM ≳ 1.16e53
        uint256 hugeDeltaM = 1e60;
        vm.expectRevert(); // solady FullMulDivFailed — clean revert, never a silent wrap
        wrapper.accrue(RAY, RAY, RAY + hugeDeltaM, scaledBorrow, 1e24, 100_000, 0);
    }

    /// @notice toShares at a minimal index (L == 1) with a whale amount reverts cleanly (FullMulDivFailed) instead of
    /// wrapping: `amount · RAY / 1 == amount · 1e27` overflows uint256 for amount ≳ 1.16e50.
    function test_toSharesAtMinIndexWhaleRevertsCleanly() public {
        vm.expectRevert(); // solady FullMulDivFailed — clean revert, never a silent wrap
        wrapper.toShares(1e60, 1);
    }

    /* ───────────────────────── solvency: claim decomposition
    ───────────────────────── */

    /// @notice principal + interest == claim, AND the credited sum never exceeds the claim (round-down on credit,
    /// asserted directionally). `interest` is the wedge, clamped ≥ 0.
    function testFuzz_claimSolvency(
        uint256 lp,
        uint256 totalSupply,
        uint256 reserveShares,
        uint256 L,
        uint256 pricingReserve
    ) public pure {
        totalSupply = bound(totalSupply, 1, 1e30);
        lp = bound(lp, 0, totalSupply);
        reserveShares = bound(reserveShares, 0, 1e30);
        L = bound(L, RAY, 1e9 * RAY);
        // wedge ≥ 0 by construction: reserveShares·L/RAY ≥ pricingReserve. Bound pricingReserve under the claim
        // base.
        uint256 reserveUnderlying = mulDivDown(reserveShares, L, RAY);
        pricingReserve = bound(pricingReserve, 0, reserveUnderlying);

        (uint256 claim_, uint256 principal_, uint256 interest_) =
            S._decomposeClaim(lp, reserveShares, L, pricingReserve, totalSupply);

        // identity: the two legs sum back to the claim (the interest clamp only triggers in the dust regime below)
        assertEq(principal_ + interest_, claim_, "principal + interest == claim");
        // SOLVENCY direction: never credit more than the claim
        assertLe(principal_ + interest_, claim_, "credited side never exceeds claim");
        // both legs are read DOWN: principal ≤ pro-rata pricing reserve, claim ≤ pro-rata reserve underlying
        assertLe(principal_, mulDivDown(pricingReserve, lp, totalSupply), "principal rounded down");
        assertLe(claim_, mulDivDown(reserveUnderlying, lp, totalSupply), "claim rounded down");
    }

    /// @notice When the pricing reserve exceeds the claim base (degenerate / pre-wedge ordering), the interest leg
    /// clamps to zero rather than going negative — the credited side still never exceeds the claim.
    function testFuzz_claimInterestClampsAtZero(
        uint256 lp,
        uint256 totalSupply,
        uint256 reserveShares,
        uint256 L,
        uint256 pricingReserve
    ) public pure {
        totalSupply = bound(totalSupply, 1, 1e30);
        lp = bound(lp, 0, totalSupply);
        reserveShares = bound(reserveShares, 0, 1e30);
        L = bound(L, RAY, 1e9 * RAY);
        pricingReserve = bound(pricingReserve, 0, type(uint128).max); // unconstrained vs claim base

        (uint256 claim_, uint256 principal_, uint256 interest_) =
            S._decomposeClaim(lp, reserveShares, L, pricingReserve, totalSupply);
        // The interest leg is the clamped wedge. It NEVER goes negative — the defining property of the clamp.
        if (principal_ >= claim_) {
            // out-of-contract input (pricingReserve > claim base, i.e. wedge < 0): interest must clamp to zero
            assertEq(interest_, 0, "interest clamps to zero when principal exceeds claim (no negative wedge)");
        } else {
            // valid (wedge ≥ 0) regime: the legs reconstruct the claim and never over-credit
            assertEq(principal_ + interest_, claim_, "principal + interest == claim in the valid wedge regime");
        }
    }

    /* ───────────────────────── scaled-debt accumulator
    ───────────────────────── */

    /// @notice aggregateDebt(O(1)) == Σ per-loan scaledDebt·M_now/RAY within bounded dust across random borrow/repay
    /// sequences, and the O(1) aggregate never EXCEEDS the naive sum — the accrual basis that mints supplier yield
    /// can never outrun the cash {UniPoolPairRepay._calcAmountToRepay} collects off the same slices.
    function testFuzz_aggregateDebtMatchesPerLoan(
        uint8[MAX_OPS] memory kind,
        uint120[MAX_OPS] memory pAmt,
        uint32[MAX_OPS] memory mStep
    ) public pure {
        uint256 scaledBorrow;
        uint256 M = RAY;

        uint256[MAX_OPS] memory loanPrincipal;
        uint256[MAX_OPS] memory loanEntryM;
        bool[MAX_OPS] memory live;
        uint256 n;

        for (uint256 i = 0; i < MAX_OPS; i++) {
            uint256 op = kind[i] % 3;

            if (op == 0) {
                // BORROW principal 1 .. 1e24 at the current M
                uint256 principal = (uint256(pAmt[i]) % 1e24) + 1;
                scaledBorrow += S._scaledDebt(principal, M);
                loanPrincipal[n] = principal;
                loanEntryM[n] = M;
                live[n] = true;
                n++;
            } else if (op == 1) {
                // TIME: M grows by 0 .. ~0.05% per step (non-decreasing)
                M += mulDivDown(M, uint256(mStep[i]) % 5, BPS);
            } else {
                // REPAY a live loan in full
                if (n == 0) continue;
                uint256 start = uint256(pAmt[i]) % n;
                uint256 idx = type(uint256).max;
                for (uint256 t = 0; t < n; t++) {
                    uint256 j = (start + t) % n;
                    if (live[j]) {
                        idx = j;
                        break;
                    }
                }
                if (idx == type(uint256).max) continue;
                scaledBorrow = _zeroFloorSub(scaledBorrow, S._scaledDebt(loanPrincipal[idx], loanEntryM[idx]));
                live[idx] = false;
            }

            // ── invariant: O(1) aggregate vs naive per-loan sum ──
            uint256 naive;
            uint256 cnt;
            for (uint256 j = 0; j < n; j++) {
                if (!live[j]) continue;
                // per-loan debt = scaledDebt · M_now / RAY (the repay formula); naive uses round-up too
                naive += mulDivUp(S._scaledDebt(loanPrincipal[j], loanEntryM[j]), M, RAY);
                cnt++;
            }
            uint256 agg = S._aggregateDebt(scaledBorrow, M);

            if (cnt == 0) {
                // all loans closed. Borrow adds each loan's exact scaled contribution and repay removes exactly that,
                // so a full unwind returns the accumulator to EXACTLY zero — no orphaned residual.
                assertEq(scaledBorrow, 0, "fully unwound: exact per-loan subtraction leaves zero scaled debt");
            } else {
                // SOLVENCY direction: the aggregate is the basis that MINTS supplier yield and caps fronting, while
                // `naive` is the cash a repay actually collects. It must never exceed it — an over-statement is
                // credited-but-uncollectible yield. Each loan's DOWN-rounded contribution guarantees this exactly.
                assertLe(agg, naive, "accrual basis never exceeds the cash a repay collects");
                // and it tracks it: the gap is only the per-loan floor dust, bounded by the live-loan count
                assertLe(naive - agg, scaleDust(n + 2, M), "accrual basis tracks the collectible sum within dust");
            }
        }
    }

    function test_scaledDebt_rawPrincipalBasisUnderCollectsAtAHighMultiplier() public pure {
        uint256 entryM = 1e40;
        uint256 nowM = 201 * entryM;
        uint256 scaled = S._scaledDebt(1, entryM);
        assertEq(scaled, 1, "a 1-wei principal rounds up to one whole scaled unit at M == 1e40");
        assertEq(S._aggregateDebt(scaled, nowM), 2.01e15, "the accumulator carries the whole unit valued at M");
        assertEq(
            FixedPointMathLib.fullMulDivUp(1, nowM, entryM),
            201,
            "the raw-principal basis would collect only the multiplier ratio, stranding the rest as phantom yield"
        );
    }

    function testFuzz_scaledDebt_accrualBasisNeverExceedsRepayCash(uint128 principal, uint256 entryM, uint256 growth)
        public
        pure
    {
        uint256 p = bound(principal, 1, type(uint128).max);
        entryM = bound(entryM, RAY, 1e18 * RAY);
        uint256 nowM = entryM + bound(growth, 0, 1e12 * RAY);
        uint256 scaled = S._scaledDebt(p, entryM);
        assertLe(
            S._aggregateDebt(scaled, nowM),
            _repayCash(scaled, nowM),
            "accrual basis never exceeds the cash a repay collects"
        );
    }

    function testFuzz_supplierUnpaidInterest_neverExceedsCollectedInterest(
        uint128 principal,
        uint256 entryM,
        uint256 growth
    ) public pure {
        uint256 p = bound(principal, 1, type(uint128).max);
        entryM = bound(entryM, RAY, 1e18 * RAY);
        uint256 nowM = entryM + bound(growth, 0, 1e12 * RAY);
        uint256 scaled = S._scaledDebt(p, entryM);
        uint256 principalMirror = FixedPointMathLib.min(p, _repayCash(scaled, nowM));
        assertLe(
            S._supplierUnpaidInterest(scaled, nowM, principalMirror, 0, 0),
            _repayCash(scaled, nowM) - principalMirror,
            "fronted receivable never exceeds the interest cash the repay delivers"
        );
    }

    function _repayCash(uint256 scaledDebtRemoved, uint256 currentMultiplier) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(scaledDebtRemoved, currentMultiplier, RAY);
    }

    function testFuzz_cashedInterestCut_boundedByCashAndTrackedCut(
        uint128 interestPaid,
        uint128 unrealizedCut,
        uint128 unpaidBefore
    ) public pure {
        uint256 cashed = S._cashedInterestCut(interestPaid, unrealizedCut, unpaidBefore);
        assertLe(cashed, interestPaid, "the pot's slice never exceeds the arriving cash");
        assertLe(cashed, unrealizedCut, "the pot's slice never exceeds the tracked cut");
        if (unpaidBefore == 0 || interestPaid == 0) {
            assertEq(cashed, 0, "nothing to apportion");
        }
    }

    function testFuzz_cashedInterestCut_clearingAllUnpaidRealizesTheWholeCut(uint128 unpaid, uint128 unrealizedCut)
        public
        pure
    {
        unpaid = uint128(bound(unpaid, 1, type(uint128).max));
        unrealizedCut = uint128(bound(unrealizedCut, 0, unpaid));
        assertEq(S._cashedInterestCut(unpaid, unrealizedCut, unpaid), unrealizedCut, "full clear realizes all");
    }

    function testFuzz_bookInterestCut_keepsTheRealizedReserve(uint128 pot, uint128 cut, uint256 protocolCut)
        public
        pure
    {
        cut = uint128(bound(cut, 0, pot));
        protocolCut = bound(protocolCut, 0, type(uint192).max);
        (uint256 potAfter, uint256 cutAfter) = S._bookInterestCut(pot, cut, protocolCut);
        assertEq(
            potAfter,
            FixedPointMathLib.min(uint256(pot) + protocolCut, type(uint128).max),
            "the pot saturates at uint128"
        );
        assertEq(cutAfter - cut, potAfter - pot, "the cut moves by the pot's own growth");
        assertLe(cutAfter, potAfter, "the cut never passes the pot");
        assertEq(S._realizedFeeReserve(potAfter, cutAfter), S._realizedFeeReserve(pot, cut), "the realized reserve");
    }

    function testFuzz_bookInterestCut_underTheCeiling_tracksTheWholeCut(uint128 pot, uint128 cut, uint128 protocolCut)
        public
        pure
    {
        cut = uint128(bound(cut, 0, pot));
        protocolCut = uint128(bound(protocolCut, 0, type(uint128).max - pot));
        (uint256 potAfter, uint256 cutAfter) = S._bookInterestCut(pot, cut, protocolCut);
        assertEq(potAfter, uint256(pot) + protocolCut, "the pot books the whole cut");
        assertEq(cutAfter, uint256(cut) + protocolCut, "the tracked cut books the whole cut");
    }

    function test_bookInterestCut_atTheCeiling_leavesTheRealizedFeesToTheProtocol() public pure {
        uint256 realized = 1500e18 + 7;
        uint256 cut = 3e30 + 11;
        (uint256 potAfter, uint256 cutAfter) = S._bookInterestCut(realized + cut, cut, type(uint128).max);
        assertEq(potAfter, type(uint128).max, "the pot saturates");
        assertEq(cutAfter, type(uint128).max - realized, "the cut takes only the room the pot had");
        assertEq(S._realizedFeeReserve(potAfter, cutAfter), realized, "the realized fees survive the saturation");
    }

    function testFuzz_survivingInterestCut_boundedAndMonotone(
        uint128 unrealizedCut,
        uint128 unpaidBefore,
        uint128 unpaidAfterA,
        uint128 unpaidAfterB
    ) public pure {
        unpaidBefore = uint128(bound(unpaidBefore, 1, type(uint128).max));
        unpaidAfterA = uint128(bound(unpaidAfterA, 0, unpaidBefore));
        unpaidAfterB = uint128(bound(unpaidAfterB, 0, unpaidAfterA));
        uint256 a = S._survivingInterestCut(unrealizedCut, unpaidBefore, unpaidAfterA);
        uint256 b = S._survivingInterestCut(unrealizedCut, unpaidBefore, unpaidAfterB);
        assertLe(a, unrealizedCut, "the surviving cut never exceeds the tracked cut");
        assertLe(b, a, "the surviving cut is monotone in the surviving unpaid interest");
        assertEq(S._survivingInterestCut(unrealizedCut, unpaidBefore, unpaidBefore), unrealizedCut, "no write-off");
        assertEq(S._survivingInterestCut(unrealizedCut, unpaidBefore, 0), 0, "nothing survives");
    }

    function testFuzz_survivingInterestCut_protocolKeepsAtMostItsExactShare_lessThanOneUnitUnderIt(
        uint128 unrealizedCut,
        uint128 unpaidBefore,
        uint128 unpaidAfter
    ) public pure {
        unpaidBefore = uint128(bound(unpaidBefore, 1, type(uint128).max));
        unrealizedCut = uint128(bound(unrealizedCut, 0, unpaidBefore));
        unpaidAfter = uint128(bound(unpaidAfter, 1, unpaidBefore));
        uint256 surviving = S._survivingInterestCut(unrealizedCut, unpaidBefore, unpaidAfter);
        uint256 exactTimesBefore = uint256(unrealizedCut) * unpaidAfter;
        assertLe(surviving * unpaidBefore, exactTimesBefore, "the protocol keeps at most its exact share");
        assertGt((surviving + 1) * unpaidBefore, exactTimesBefore, "the protocol keeps less than one unit under it");
    }

    /* ───────────────────────── monotonicity (L is UP-ONLY)
    ───────────────────────── */

    /// @notice L is MONOTONE UP-ONLY across ANY accrual sequence — the ONLY mutator of `L` in this library. The
    /// deletion of `badDebtNudge` means there is no longer any code path that can lower `L`; a liquidation loss is a
    /// `reserveShares` write-down in {UniPoolPairLiquidate}, exercised by the integration/liquidation suites. This
    /// fuzz drives an arbitrary sequence of accruals (including forbidden-input no-ops) and asserts `L` never drops.
    function testFuzz_lMonotoneUpOnly(uint64[MAX_OPS] memory mGrow, uint120 scaledBorrowSeed, uint120 supplySeed)
        public
        pure
    {
        uint256 L = RAY;
        uint256 M = RAY;
        uint256 carry;
        uint256 scaledBorrow = (uint256(scaledBorrowSeed) % 1e24) + 1;
        uint256 totalSupplyShares = (uint256(supplySeed) % 1e30) + 1e18;

        for (uint256 i = 0; i < MAX_OPS; i++) {
            uint256 prevL = L;
            // grow M by 0..~10% (a zero step is the harmless no-op branch) and accrue → L must never decrease
            uint256 dM = mulDivDown(M, uint256(mGrow[i]) % 1000, BPS);
            uint256 mNew = M + dM;
            uint256 newL;
            (newL,, carry) = S._accrueSupplyIndex(L, M, mNew, scaledBorrow, totalSupplyShares, 100_000, carry);
            M = mNew;
            L = newL;
            assertGe(L, prevL, "L monotone UP-ONLY under accrual (no down-nudge exists)");
        }
    }

    /* ───────────────────────── helpers
    ───────────────────────── */

    function mulDivDown(uint256 x, uint256 y, uint256 d) internal pure returns (uint256) {
        return x * y / d; // bounds keep products < 2^256 in these tests
    }

    function mulDivUp(uint256 x, uint256 y, uint256 d) internal pure returns (uint256) {
        uint256 p = x * y;
        return p == 0 ? 0 : (p - 1) / d + 1;
    }

    function _zeroFloorSub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    /// @dev A dust unit scaled into underlying by the M ratio (a per-loan scaled-debt unit is worth ~M/RAY).
    function scaleDust(uint256 units, uint256 M) internal pure returns (uint256) {
        return units * (M / RAY + 1);
    }
}

/// @notice External wrapper so `vm.expectRevert` can observe an internal-arithmetic revert at a lower call depth.
contract SupplyIndexWrapper {
    function accrue(
        uint256 L,
        uint256 mOld,
        uint256 mNew,
        uint256 scaledBorrow,
        uint256 totalSupplyShares,
        uint256 feePips,
        uint256 carry
    ) external pure returns (uint256, uint256, uint256) {
        return S._accrueSupplyIndex(L, mOld, mNew, scaledBorrow, totalSupplyShares, feePips, carry);
    }

    function scaledDebt(uint256 principal, uint256 mNow) external pure returns (uint256) {
        return S._scaledDebt(principal, mNow);
    }

    function toShares(uint256 amount, uint256 L) external pure returns (uint256) {
        return S._toShares(amount, L);
    }
}
