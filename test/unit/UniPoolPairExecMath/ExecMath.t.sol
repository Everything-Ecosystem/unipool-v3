// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ACC_SCALE, RAY } from "../../../src/libraries/UniPoolConstants.sol";
import {
    UniPoolPairExecMath as M,
    UniPoolPairExecMath as ExecMath
} from "../../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";
import { RatioBasisModel } from "../../utils/RatioBasisModel.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

/// @title Fuzz + property tests for the execution-tick fill accumulator (the "I1" primitive).
/// @notice Validates that orders/TPs in one bucket fill pro-rata in O(1) via a single `remainingFactor`, and — the
/// property that actually matters for fund safety — that the per-object resting amounts can NEVER collectively
/// exceed the bucket aggregate (insolvency), across interleaved place / fill / cancel sequences.
contract ExecMathTest is Test {
    uint256 constant RAY = 1e27;

    uint256 constant MAX_OPS = 24;

    uint256 internal constant MAX_NORM = uint256(type(uint128).max) * (RAY / M.MIN_ENTRY_FACTOR);

    using FixedPointMathLib for uint256;

    uint256 internal constant MIN_ORDER_NORM = 1e3;

    /* ───────────────────────── property tests
    ───────────────────────── */

    /// @notice An order that joins a fresh bucket and is never filled rests at exactly its input.
    function test_freshOrderFullyResting() public pure {
        uint256 f = M._fullFactor();
        uint256 s = 1000e18;
        uint256 norm = M._normalize(s, f);
        assertEq(M._bucketResting(norm, f), s, "fresh bucket resting == input");
        assertEq(M._memberResting(s, f, 0, f), s, "fresh order resting == input");
    }

    /// @notice Two orders at the SAME entry factor fill pro-rata to their sizes.
    function test_proRataSameEntry() public pure {
        uint256 f = M._fullFactor();
        uint256 a = 100e18;
        uint256 b = 300e18;
        uint256 norm = M._normalize(a, f) + M._normalize(b, f);
        uint256 resting = M._bucketResting(norm, f); // 400e18

        uint256 consume = resting * 40 / 100;
        (uint256 nf, bool full) = M._applyFill(f, resting, consume);
        assertFalse(full);

        uint256 ra = M._memberResting(a, f, 0, nf);
        uint256 rb = M._memberResting(b, f, 0, nf);
        assertApproxEqAbs(ra, a * 60 / 100, 2, "A retains 60%");
        assertApproxEqAbs(rb, b * 60 / 100, 2, "B retains 60%");
        assertApproxEqAbs(rb, ra * 3, 4, "B:A == 3:1");
    }

    /// @notice An order joining AFTER a fill is immune to that prior fill.
    function test_lateJoinerImmuneToPriorFills() public pure {
        uint256 f = M._fullFactor();
        uint256 a = 100e18;
        uint256 norm = M._normalize(a, f);

        uint256 resting = M._bucketResting(norm, f);
        (uint256 f1,) = M._applyFill(f, resting, resting / 2);

        uint256 c = 200e18;
        uint256 entryC = f1;
        norm += M._normalize(c, entryC);

        uint256 resting2 = M._bucketResting(norm, f1);
        (uint256 f2,) = M._applyFill(f1, resting2, resting2 / 2);

        assertApproxEqRel(M._memberResting(a, f, 0, f2), a / 4, 1e12, "A ~25%");
        assertApproxEqRel(M._memberResting(c, entryC, 0, f2), c / 2, 1e12, "C ~50%");
    }

    /// @notice A full consume empties the bucket; the caller resets to a fresh factor.
    function test_fullConsumeResets() public pure {
        uint256 f = M._fullFactor();
        uint256 norm = M._normalize(500e18, f);
        uint256 resting = M._bucketResting(norm, f);
        (uint256 nf, bool full) = M._applyFill(f, resting, resting);
        assertTrue(full, "fully consumed");
        assertEq(nf, 0, "factor zero on full consume");
    }

    function testFuzz_factorKeep_flooredFactorNeverBelowMin(uint256 factor, uint256 resting, uint256 consume)
        public
        pure
    {
        factor = bound(factor, M.MIN_ENTRY_FACTOR, RAY);
        resting = bound(resting, 1, 2 ** 127);
        uint256 keep = M._residualKeep(M.MIN_ENTRY_FACTOR, factor, resting);
        vm.assume(keep <= resting);
        consume = bound(consume, 0, resting - keep);
        (uint256 nf,) = M._applyFill(factor, resting, consume);
        assertTrue(nf == 0 || nf >= M.MIN_ENTRY_FACTOR, "keep-respecting fill landed the factor in (0, MIN)");
        assertEq(
            M._residualKeep(M.MIN_ENTRY_FACTOR, M.MIN_ENTRY_FACTOR, resting),
            resting,
            "at the entry floor the bucket is all-or-nothing"
        );
    }

    /* ───────────────────────── stateful bounded fuzz
    ───────────────────────── */

    /// @notice Drive a random sequence of ADD / FILL / CANCEL ops and assert at every step:
    /// (S) SOLVENCY — the sum of per-object resting NEVER exceeds the bucket aggregate beyond per-object floor dust
    ///     (objects can never collectively over-claim); this is the fund-safety property.
    /// (R) RECONCILIATION — bucket and sum agree within bounded dust (the normalization is correct).
    /// (M) MONOTONE — resting ≤ input, and the factor never increases within an epoch.
    function testFuzz_conservation(uint8[MAX_OPS] memory kind, uint120[MAX_OPS] memory param) public pure {
        uint256 normShares;
        uint256 f = M._fullFactor();

        uint256[MAX_OPS] memory inS;
        uint256[MAX_OPS] memory eF;
        bool[MAX_OPS] memory live;
        uint256 n;
        // cancels executed in the CURRENT epoch: each cancel's double floor (objectResting then denormalize)
        // under-decrements `normShares` by < 2 wei of resting, leaving un-owned SOLVENT residue in the bucket that
        // persists until the next full-consume version bump (which zeroes normShares). The reconciliation bound must
        // therefore scale with epoch cancels, not only with live objects (found by fuzz: cnt==0 with 4 wei residue).
        uint256 cancels;

        for (uint256 i = 0; i < MAX_OPS; i++) {
            uint256 op = kind[i] % 3;
            if (op == 0) {
                // ADD an order of 1 .. 1e24 shares at the current factor
                uint256 s = (uint256(param[i]) % 1e24) + 1;
                normShares += M._normalize(s, f);
                inS[n] = s;
                eF[n] = f;
                live[n] = true;
                n++;
            } else if (op == 1) {
                // FILL 0..100% of the current bucket resting
                uint256 resting = M._bucketResting(normShares, f);
                if (resting == 0) continue;
                uint256 consume = resting * (uint256(param[i]) % 10_001) / 10_000;
                uint256 fPrev = f;
                (uint256 nf, bool full) = M._applyFill(f, resting, consume);
                if (full) {
                    for (uint256 j = 0; j < n; j++) {
                        live[j] = false; // version bump: every current object is fully filled
                    }
                    normShares = 0;
                    f = M._fullFactor();
                    cancels = 0; // mass-close zeroes normShares: the accumulated cancel residue is cleared with it
                } else {
                    assertLe(nf, fPrev, "factor monotone non-increasing within epoch");
                    f = nf;
                }
            } else {
                // CANCEL a live object: remove the registered norm it added at its join (production's basis: a
                // difference of registered norms, never a reconstruction at the live factor)
                if (n == 0) continue;
                uint256 start = uint256(param[i]) % n;
                uint256 idx = type(uint256).max;
                for (uint256 t = 0; t < n; t++) {
                    uint256 j = (start + t) % n;
                    if (live[j]) {
                        idx = j;
                        break;
                    }
                }
                if (idx == type(uint256).max) continue;
                uint256 dec = M._normalize(inS[idx], eF[idx]);
                normShares = normShares > dec ? normShares - dec : 0; // integration must clamp identically
                live[idx] = false;
                cancels++;
            }

            // ── invariants ──
            uint256 sum;
            uint256 cnt;
            for (uint256 j = 0; j < n; j++) {
                if (!live[j]) continue;
                uint256 r = M._memberResting(inS[j], eF[j], 0, f);
                assertLe(r, inS[j], "resting <= input");
                sum += r;
                cnt++;
            }
            uint256 br = M._bucketResting(normShares, f);
            // (S) the only direction that is a solvency risk: objects collectively claiming more than the bucket
            // holds. Each member floors its OWN registered norm and the bucket floors their sum, so it never happens
            assertLe(sum, br, "INSOLVENT: objects over-claim vs bucket aggregate");
            // (R) full reconciliation within bounded dust: 3 wei per LIVE object (normalize/objectResting floors)
            // + 2 wei per EPOCH CANCEL (the registered norm leaves whole while the object's resting floored on its
            // own, leaving bounded un-owned residue until the mass-close) + 3 constant slack. Ops-scaled,
            // value-independent.
            uint256 diff = br > sum ? br - sum : sum - br;
            assertLe(diff, 3 * cnt + 2 * cancels + 3, "bucket reconciles with sum of objects (bounded dust)");
        }
    }

    /// @notice Cancellation removes exactly an object's registered norm from the bucket aggregate.
    function testFuzz_cancelRemovesResting(uint120 sa, uint120 sb, uint16 fillBps) public pure {
        uint256 f = M._fullFactor();
        uint256 a = (uint256(sa) % 1e24) + 1;
        uint256 b = (uint256(sb) % 1e24) + 1;
        uint256 norm = M._normalize(a, f) + M._normalize(b, f);

        uint256 resting = M._bucketResting(norm, f);
        uint256 consume = resting * (uint256(fillBps) % 9999) / 10_000; // < 100%
        (uint256 nf,) = M._applyFill(f, resting, consume);

        norm -= M._normalize(a, f);

        uint256 rb = M._memberResting(b, f, 0, nf);
        uint256 br = M._bucketResting(norm, nf);
        // solvency direction after cancel: B must not over-claim vs the bucket
        assertLe(rb, br, "post-cancel: B does not over-claim");
        uint256 diff = br > rb ? br - rb : rb - br;
        assertLe(diff, 4, "after cancel, bucket == B resting (bounded dust)");
    }

    function untranslate(uint256 norm, uint256 lag) external pure returns (uint256) {
        return M._untranslate(norm, lag);
    }

    function test_constants_oneStepLiftsEveryPartialFillOverTheFloor() public pure {
        assertEq(M.RESCALE_FLOOR * M.SCALE_STEP, RAY, "the floor times the step is RAY");
        assertGe(M.MIN_ENTRY_FACTOR * M.SCALE_STEP, M.RESCALE_FLOOR, "one step lifts the entry floor over the floor");
        assertEq(MAX_NORM / M.SCALE_STEP ** M.MAX_SCALE_LAG, 0, "every registered norm vanishes at the lag bound");
        assertGt(MAX_NORM / M.SCALE_STEP ** (M.MAX_SCALE_LAG - 1), 0, "the lag bound is the first one that clears all");
    }

    function testFuzz_translate_floorsOncePerStepAndVanishesFromTheLagBound(uint256 norm, uint256 lag) public pure {
        norm = bound(norm, 0, MAX_NORM);
        lag = bound(lag, 0, uint256(1) << 32);
        uint256 translated = M._translate(norm, lag);
        if (lag >= M.MAX_SCALE_LAG) assertEq(translated, 0, "a norm survived the lag bound");
        else assertEq(translated, norm / M.SCALE_STEP ** lag, "the translation is not the floored quotient");
    }

    function testFuzz_translate_isAFloorOfFloors(uint256 norm, uint256 lag) public pure {
        norm = bound(norm, 0, MAX_NORM);
        lag = bound(lag, 0, M.MAX_SCALE_LAG);
        assertEq(
            M._translate(M._translate(norm, lag), 1), M._translate(norm, lag + 1), "stepping one scale at a time drifts"
        );
    }

    function testFuzz_translate_neverExceedsTheSumOfItsParts(uint256 a, uint256 b, uint256 lag) public pure {
        a = bound(a, 0, MAX_NORM);
        b = bound(b, 0, MAX_NORM);
        lag = bound(lag, 0, M.MAX_SCALE_LAG);
        assertLe(
            M._translate(a, lag) + M._translate(b, lag),
            M._translate(a + b, lag),
            "members translated apart outweigh their translated aggregate"
        );
    }

    function test_translate_aFourBillionLagCostsAConstant() public view {
        uint256 gasBefore = gasleft();
        uint256 translated = M._translate(MAX_NORM, uint256(1) << 32);
        assertLt(gasBefore - gasleft(), 5000, "the translation loops with the lag");
        assertEq(translated, 0, "a norm survived a four-billion lag");
    }

    function testFuzz_untranslate_restoresTheRegisteredUnitsOnTheTranslatedLattice(uint256 norm, uint256 lag)
        public
        pure
    {
        norm = bound(norm, 0, MAX_NORM);
        lag = bound(lag, 0, M.MAX_SCALE_LAG - 1);
        uint256 back = M._untranslate(M._translate(norm, lag), lag);
        assertLe(back, norm, "the round trip grew the norm");
        assertLt(norm - back, M.SCALE_STEP ** lag, "the round trip lost more than one translated unit");
    }

    function testFuzz_untranslate_isBoundedForAnyLag(uint256 lag) public {
        lag = bound(lag, 13, uint256(1) << 32);
        assertEq(this.untranslate(0, lag), 0, "a zero norm stays zero");
        vm.expectRevert();
        this.untranslate(1, lag);
    }

    function _placement(uint128 offer, uint256 L) internal pure returns (uint256 shares, uint256 amount) {
        shares = SupplyIndex._toShares(offer, L);
        amount = SupplyIndex._toUnderlying(shares, L);
    }

    function test_ratioScaledAnchor_isInertAtTwoRay() public pure {
        uint256 L = 2 * RAY;
        (uint256 s, uint256 a) = _placement(5000e18, L);
        assertEq(a, 5000e18, "placement is share-exact");
        assertLt(s, a, "L > RAY makes the share anchor strictly smaller than the amount anchor");

        uint256 a2 = a - 1;
        uint256 s2 = s.fullMulDivUp(a2, a);
        assertEq(s2, s, "ratio-scaled anchor is unmoved by a 1 wei cancel");
        assertEq(a - a2, 1, "principal is debited 1");
        assertEq(SupplyIndex._toUnderlying(s, L) - SupplyIndex._toUnderlying(s2, L), 0, "while the payout is 0 wei");

        uint256 rs = RatioBasisModel._objectResting(s, RAY, RAY);
        uint256 sharesOut = SupplyIndex._sharesToBurnFor(1, L);
        uint256 newShares = (rs - sharesOut).fullMulDivUp(RAY, RAY);
        assertEq(newShares, s - 1, "the resultant construction moves the anchor by exactly one share");
        assertEq(
            SupplyIndex._toUnderlying(s, L) - SupplyIndex._toUnderlying(newShares, L),
            2,
            "and pays the whole share price"
        );
    }

    function test_ratioScaledAnchor_isInertBelowOneSharePrice() public pure {
        uint256 L = 1000 * RAY;
        (uint256 s, uint256 a) = _placement(5000e18, L);
        for (uint256 k = 1; k < 1000; ++k) {
            assertEq(s.fullMulDivUp(a - k, a), s, "inert for every cancel below one share price");
        }
        assertEq(s.fullMulDivUp(a - 1000, a), s - 1, "the ratio only moves at a whole share price");
    }

    function testFuzz_ratioScaledAnchor_isInertWheneverTheCancelIsSubShare(
        uint256 offerSeed,
        uint256 indexSeed,
        uint256 kSeed
    ) public {
        uint256 L = bound(indexSeed, 2 * RAY, 1_000_000 * RAY);
        (uint256 s, uint256 a) = _placement(uint128(bound(offerSeed, 1e15, type(uint128).max)), L);
        if (s == 0 || a / s < 2) return;
        uint256 k = bound(kSeed, 1, a / s - 1);
        assertLt(k * s, a, "the cancel is strictly sub-share-price");
        assertEq(s.fullMulDivUp(a - k, a), s, "a sub-share-price cancel never moves the ratio-scaled anchor");
    }

    function test_newAmountCeil_neverLeavesTheResidualUnderItsShares_floorOftenDoes() public pure {
        uint256 floorBreaks;
        uint256 ceilBreaks;
        uint256 samples;
        for (uint256 i; i < 400; ++i) {
            uint256 seed = uint256(keccak256(abi.encode("775", i)));
            uint256 L = RAY + (seed % (1000 * RAY));
            uint128 offer = uint128(1e15 + ((seed >> 128) % 1e24));
            (uint256 s, uint256 a) = _placement(offer, L);
            if (s < 2) continue;
            uint256 newShares = 1 + (((seed >> 64) % (s - 1)));
            uint256 owed = SupplyIndex._toUnderlying(newShares, L);
            if (a.fullMulDiv(newShares, s) < owed) floorBreaks++;
            if (a.fullMulDivUp(newShares, s) < owed) ceilBreaks++;
            samples++;
        }
        console2.log("samples", samples, "floorBreaks", floorBreaks);
        console2.log("ceilBreaks", ceilBreaks);
        assertEq(ceilBreaks, 0, "CEIL never lands the residual principal under its residual shares' value");
        assertGt(floorBreaks, samples / 10, "floor does, on a large fraction of the domain");
    }

    function testFuzz_theResultantIsExact(uint256 sharesSeed, uint256 efSeed, uint256 rfSeed, uint256 outSeed) public {
        uint256 ef = bound(efSeed, ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 rf = bound(rfSeed, 1, ef);
        uint256 shares = bound(sharesSeed, 1, type(uint128).max);
        uint256 rs = RatioBasisModel._objectResting(shares, ef, rf);
        if (rs == 0) return;
        uint256 sharesOut = bound(outSeed, 1, rs);
        uint256 newShares = (rs - sharesOut).fullMulDivUp(ef, rf);
        assertLe(newShares, shares, "the new anchor never exceeds the old one");
        assertEq(
            RatioBasisModel._objectResting(newShares, ef, rf),
            rs - sharesOut,
            "inverting the resultant back to the anchor is exact in the resultant domain"
        );
    }

    function test_advance_ofAUint128AmountOverANormOf1e3_fits() public pure {
        uint256 advance = uint256(type(uint128).max).fullMulDiv(ACC_SCALE, MIN_ORDER_NORM);
        assertLt(advance, type(uint256).max / 300);
    }

    function test_draw_ofTheWholeNormOnAUint128Advance_returnsTheAmountToTheUnit() public pure {
        uint256 norm = ExecMath._normalize(type(uint128).max, ExecMath.MIN_ENTRY_FACTOR);
        uint256 advance = uint256(type(uint128).max).fullMulDiv(ACC_SCALE, norm);
        uint256 drawn = ExecMath._memberAccrual(type(uint128).max, ExecMath.MIN_ENTRY_FACTOR, 0, advance);
        assertLe(drawn, type(uint128).max);
        assertGe(drawn + 1, type(uint128).max);
    }

    function testFuzz_memberDraws_telescopeUnderTheAdvance(
        uint128 amount,
        uint128 qtyA,
        uint128 qtyB,
        uint64 factorSeed
    ) public pure {
        vm.assume(qtyA >= MIN_ORDER_NORM && qtyB >= MIN_ORDER_NORM);
        uint256 entryFactor = bound(uint256(factorSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 normA = ExecMath._normalize(qtyA, entryFactor);
        uint256 normB = ExecMath._normalize(qtyB, entryFactor);
        uint256 advance = uint256(amount).fullMulDiv(ACC_SCALE, normA + normB);
        uint256 drawA = ExecMath._memberAccrual(qtyA, entryFactor, 0, advance);
        uint256 drawB = ExecMath._memberAccrual(qtyB, entryFactor, 0, advance);
        assertLe(drawA + drawB, amount);
        assertLe(amount - (drawA + drawB), 2 + (normA + normB) / ACC_SCALE);
    }

    function testFuzz_quantum_isUnderOneUnitForEveryAdmissibleOrder(uint128 qty, uint64 factorSeed) public pure {
        vm.assume(qty >= MIN_ORDER_NORM);
        uint256 entryFactor = bound(uint256(factorSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 norm = ExecMath._normalize(qty, entryFactor);
        assertLe(norm / ACC_SCALE, uint256(type(uint128).max) * 1e9 / ACC_SCALE);
        if (qty < 1e30) assertEq(norm / ACC_SCALE, 0);
    }
}
