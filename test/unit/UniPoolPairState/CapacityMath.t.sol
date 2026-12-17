// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { InterestParams, LoanId, TickGrid } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS_TO_RAY, RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

/// @title Pure-math unit tests for the generic capacity fold (a side's capacity can exceed its pricing reserve via
/// lent buckets): {UniPoolPairAvailability._calcSideCap} (the cap-additive side capacity),
/// {UniPoolPairAvailability._calcEscrowAvailability} (the pro-rata attribution — the availability views the
/// execution-layer fill/cancel gates consume), and the interest-rate model's tolerance of usage > 100% (the
/// over-utilization state the
/// fold makes legitimate).
contract CapacityMathTest is Test {
    uint256 constant BPS = 1e4;

    uint256 constant RAY = 1e27;

    struct IdentityProbe {
        uint256 lendable;
        uint256 spill;
        uint256 availOrder;
        uint256 availCollat;
        uint256 availSupply;
        uint256 free;
        uint256 balances;
    }

    uint256 internal constant SLOTS_SCANNED = 64;

    uint128 internal constant CLOCK_AND_MASK = 0x22222222222222221111111111111111;

    /// @dev The default interest model used across these tests (the factory defaults: base 0, optimal 15% at 90%,
    /// +185% to the max — the protocol fee is unused by calcInterestRate).
    function _params() internal pure returns (InterestParams memory p) {
        p = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: 9000,
            interestRateBaseBps: 0,
            interestRateOptimalBps: 1500,
            interestRateAddBps: 18_500
        });
    }

    /* ───────────────────────────── calcSideCap
    ───────────────────────────── */

    /// @notice Arithmetic example, binary lend-factor form: reserve 1000 USDT + a
    /// LENT order pool of 250 USDT ⇒ sideCap 1250 at borrowLimit 100%. Cap-ADDITIVE: the admitted-lent order pool
    /// (`lentOrderTotal`) adds to the reserve cap directly, independent of `borrowLimitBps`.
    function test_calcSideCap_reserve1000_lentOrder250_cap1250() public pure {
        uint256 cap = _cap(1000e6, 10_000, 250e6, 0 * 0 / BPS, false);
        assertEq(cap, 1250e6, "cap == 1000 (reserve at 100% limit) + 250 (the lent order pool) == 1250");
    }

    /// @notice The lent terms are EXACT (added as-is, no rounding); only the reserve term rounds — FLOOR on the
    /// borrow-gate path (`roundUp == false`, capacity never overstated) and CEIL on the rate-denominator path
    /// (`roundUp == true`, rounding the rate DOWN — the pre-fold {_calcMaxBorrowable} doctrine).
    function test_calcSideCap_roundingPerTerm() public pure {
        // reserve 1001 at 50% → 500 down / 501 up; lent order 110 + lent collateral 7 are BOTH exact.
        assertEq(_cap(1001, 5000, 110, 7, false), 500 + 110 + 7, "reserve floors; lent terms exact");
        assertEq(_cap(1001, 5000, 110, 7, true), 501 + 110 + 7, "reserve ceils; lent terms exact");
    }

    /// @notice Degenerate: a zero lent order pool contributes nothing (the deploy state); the whole admitted-lent
    /// underlying joins the cap.
    function test_calcSideCap_degenerateOrderPool() public pure {
        uint256 reserveOnly = Availability._calcMaxBorrowable(2_000_000e18, 8500, false);
        assertEq(
            _cap(2_000_000e18, 8500, 0, 123e18 * 0 / BPS, false), reserveOnly, "zero lent order pool adds zero capacity"
        );
        assertEq(
            _cap(2_000_000e18, 8500, 600_000e18, 0 * 0 / BPS, false),
            reserveOnly + 600_000e18,
            "the whole lent order pool joins the cap"
        );
    }

    /// @notice The collateral term is symmetric MATH (exercised > 0 here even though the wired deploy default is 0 —
    /// the later collateral fold only flips the default).
    function test_calcSideCap_collateralTermMath() public pure {
        assertEq(
            _cap(1000e18, 10_000, 250e18, 400e18 * 2500 / BPS, false),
            1000e18 + 250e18 + 100e18,
            "cap == reserve + the lent order pool + 25% of collateral"
        );
    }

    /* ───────────────────────────── pro-rata availability
    ───────────────────────────── */

    /// @dev The pre-pro-rata reserve-first WATERFALL attribution, inlined as the equivalence oracle: orders absorb the
    /// spill FIRST (up to their lendable fraction), collateral takes only the overflow.
    function _oldWaterfall(
        uint256 totalBorrowed,
        uint256 pricingReserve,
        uint256 orderBalance,
        uint256 orderLendBps,
        uint256 collateralBalance,
        uint256 collatLendBps
    ) internal pure returns (uint256 availO, uint256 availC) {
        uint256 spill = totalBorrowed > pricingReserve ? totalBorrowed - pricingReserve : 0;
        uint256 lendO = orderBalance * orderLendBps / BPS;
        uint256 lendC = collateralBalance * collatLendBps / BPS;
        uint256 lentO = spill < lendO ? spill : lendO;
        uint256 rem = spill - lentO;
        uint256 lentC = rem < lendC ? rem : lendC;
        availO = orderBalance - lentO;
        availC = collateralBalance - lentC;
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : b - a;
    }

    function _cap(uint256 reserve, uint256 limit, uint256 lentO, uint256 lentC, bool roundUp)
        internal
        pure
        returns (uint256)
    {
        return Availability._calcSideCap(reserve, limit, BPS, type(uint64).max, lentO, lentC, 0, roundUp);
    }

    function _avail(uint256 tb, uint256 pr, uint256 ob, uint256 lo, uint256 cb, uint256 lc)
        internal
        pure
        returns (uint256 availO, uint256 availC)
    {
        (availO, availC,) = Availability._calcEscrowAvailability(ob, lo, cb, lc, 0, tb > pr ? tb - pr : 0);
    }

    function _attr(uint256 debt, uint256 pr, uint256 limitBps, uint256 lendBps, uint256 lentTotal, uint256 lendable)
        internal
        pure
        returns (uint256)
    {
        return Availability._calcEscrowAttribution(debt, pr, limitBps, lendBps, lentTotal, lendable);
    }

    function _free(uint256 pr, uint256 debt, uint256 spill) internal pure returns (uint256) {
        return FixedPointMathLib.zeroFloorSub(pr, debt - spill);
    }

    /// @notice No spill (tB <= pR): both escrow pools are fully available — the reserve absorbs ALL attribution
    /// first (reserve-first, then the pro-rata split of the spill; here there is none).
    function test_prorata_noSpill_fullAvailability() public pure {
        (uint256 availO, uint256 availC) = _avail(1000e18, 1000e18, 500e18, 250e18, 400e18, 400e18 * 0 / BPS);
        assertEq(availO, 500e18, "tB == pR is still spill-free (zeroFloorSub boundary)");
        assertEq(availC, 400e18, "collateral untouched");
    }

    /// @notice Spill split PRO-RATA across the lendable pools (both knobs > 0): the order leg takes the CEIL of its
    /// weight share, collateral the exact complement — NOT orders-first.
    function test_prorata_spillWithinLendablePools() public pure {
        // tB 1100 on pR 1000 ⇒ spill 100; weights lendO = 250 (50% of 500), lendC = 100 (25% of 400), E = 350.
        // spillOrder = ceil(100·250/350) = 71.428…e18 (UP) ⇒ availO = 428.571…; spillCollat = 100 − that =
        // 28.571…
        (uint256 availO, uint256 availC) = _avail(1100e18, 1000e18, 500e18, 250e18, 400e18, 400e18 * 2500 / BPS);
        assertEq(availO, 500e18 - 71_428_571_428_571_428_572, "order leg loses its CEIL pro-rata share of the spill");
        assertEq(availC, 400e18 - 28_571_428_571_428_571_428, "collateral leg loses the exact complement");
        assertEq((500e18 - availO) + (400e18 - availC), 100e18, "conservation: the two attributions sum to the spill");
    }

    /// @notice Spill beyond the order pool's weight still leaves collateral its complement — each leg min-clamps at
    /// its own lendable pool (never orders-first-then-cascade).
    function test_prorata_spillBeyondOrderWeight() public pure {
        // spill 300; lendO 250, lendC 100, E 350. spillOrder = min(250, ceil(300·250/350)=214.28…e18) ⇒ availO
        // 285.71…
        // spillCollat = min(100, 300 − that = 85.71…) ⇒ availC 314.28…
        (uint256 availO, uint256 availC) = _avail(1300e18, 1000e18, 500e18, 250e18, 400e18, 400e18 * 2500 / BPS);
        assertEq(
            availO, 500e18 - 214_285_714_285_714_285_715, "order leg's pro-rata (ceil) share, clamped by its weight"
        );
        assertEq(availC, 400e18 - 85_714_285_714_285_714_285, "collateral leg's exact complement");
        assertEq((500e18 - availO) + (400e18 - availC), 300e18, "conservation holds at the higher spill too");
    }

    /// @notice Spill beyond BOTH lendable pools (escrow left while the debt stayed — the over-utilization state):
    /// the availabilities hold at their dead-leg floors; nothing reverts, nothing goes negative.
    function test_prorata_spillBeyondBothPools_floorsHold() public pure {
        (uint256 availO, uint256 availC) = _avail(5000e18, 1000e18, 500e18, 250e18, 400e18, 400e18 * 2500 / BPS);
        assertEq(availO, 250e18, "non-lent order floor (oB - lentOrderTotal) holds under any spill");
        assertEq(availC, 300e18, "collateral floor (1 - f_c)*cB holds under any spill");
    }

    /// @notice The WIRED deploy state (`collatLendBps == 0`): collateral is NEVER attributed — TP fills keep their
    /// full delivery pool under any spill, and the split reduces BIT-FOR-BIT to the old waterfall.
    function test_prorata_collatLendZero_collateralAlwaysFull() public pure {
        (, uint256 availC) = _avail(type(uint96).max, 1, 500e18, 500e18, 400e18, 400e18 * 0 / BPS);
        assertEq(availC, 400e18, "f_c == 0 => availCollatEscrow == collateralBalance, always");
    }

    /// @notice O = C = 1000 both fully lendable, spill 1000 ⇒ the split is 500/500 —
    /// neither class starves the other. The old waterfall would give (availO 0, availC full 1000): the order class
    /// starved to zero while the collateral sits full is EXACTLY the mixed-wall mutual-block state. Pro-rata kills it
    /// at value scale (the wall then fills at r = 1/2 through the cross-netted budget).
    function test_prorata_1000_1000_splitEqual_M2Dead() public pure {
        (uint256 pO, uint256 pC) = _avail(2000e18, 1000e18, 1000e18, 1000e18, 1000e18, 1000e18 * 10_000 / BPS);
        assertEq(pO, 500e18, "order availability == r*O == 500 (NOT 0 as the waterfall would give)");
        assertEq(pC, 500e18, "collateral availability == r*C == 500 (NOT full 1000 as the waterfall would give)");
        (uint256 wO, uint256 wC) = _oldWaterfall(2000e18, 1000e18, 1000e18, 10_000, 1000e18, 10_000);
        assertEq(wO, 0, "the waterfall starves the order class to ZERO (the mutual-block state)");
        assertEq(wC, 1000e18, "while the collateral sits FULL - the asymmetric block pro-rata removes");
    }

    /// @notice PRODUCTION BYTE-NEUTRALITY: whenever EITHER knob is 0 — in particular the wired `collatLendBps == 0`
    /// deploy default — the pro-rata split is BIT-FOR-BIT the pre-pro-rata reserve-first waterfall. This is the proof
    /// the switch changes NOTHING in production (only diverges once BOTH pools lend).
    function testFuzz_prorataEqualsWaterfallWhenEitherKnobZero(
        uint128 totalBorrowed,
        uint128 pricingReserve,
        uint128 orderBalance,
        uint16 knob,
        uint128 collateralBalance,
        bool zeroCollat
    ) public pure {
        knob = uint16(bound(knob, 0, BPS));
        // force one knob to 0: collateral (the deploy default) or orders — either collapses pro-rata to the
        // waterfall.
        uint16 orderKnob = zeroCollat ? knob : 0;
        uint16 collatKnob = zeroCollat ? 0 : knob;
        uint256 lentOrder = uint256(orderBalance) * orderKnob / BPS;
        (uint256 pO, uint256 pC) = _avail(
            totalBorrowed,
            pricingReserve,
            orderBalance,
            lentOrder,
            collateralBalance,
            uint256(collateralBalance) * collatKnob / BPS
        );
        (uint256 wO, uint256 wC) =
            _oldWaterfall(totalBorrowed, pricingReserve, orderBalance, orderKnob, collateralBalance, collatKnob);
        assertEq(pO, wO, "pro-rata order availability == waterfall when a knob is 0");
        assertEq(pC, wC, "pro-rata collateral availability == waterfall when a knob is 0");
    }

    /// @notice Pro-rata invariants (the execution-layer fill/cancel consumption contract, now pro-rata): availabilities
    /// bounded by the pools, each leg never below its dead-leg floor, and the total attributed escrow is EXACTLY
    /// `min(spill, lendable order + lendable collateral)` (conservation) — over the FULL knob range.
    function testFuzz_prorataInvariants(
        uint128 totalBorrowed,
        uint128 pricingReserve,
        uint128 orderBalance,
        uint16 orderLendBps,
        uint128 collateralBalance,
        uint16 collatLendBps
    ) public pure {
        orderLendBps = uint16(bound(orderLendBps, 0, BPS));
        collatLendBps = uint16(bound(collatLendBps, 0, BPS));
        uint256 lentOrder = uint256(orderBalance) * orderLendBps / BPS;
        (uint256 availO, uint256 availC) = _avail(
            totalBorrowed,
            pricingReserve,
            orderBalance,
            lentOrder,
            collateralBalance,
            uint256(collateralBalance) * collatLendBps / BPS
        );
        assertLe(availO, orderBalance, "availOrder <= pool");
        assertLe(availC, collateralBalance, "availCollat <= pool");
        uint256 lendableO = uint256(orderBalance) * orderLendBps / BPS;
        uint256 lendableC = uint256(collateralBalance) * collatLendBps / BPS;
        assertGe(availO, orderBalance - lendableO, "availOrder >= the dead-leg floor (1 - f_o)*oB");
        assertGe(availC, collateralBalance - lendableC, "availCollat >= (1 - f_c)*cB");
        uint256 spill = totalBorrowed > pricingReserve ? totalBorrowed - pricingReserve : 0;
        uint256 attributed = (orderBalance - availO) + (collateralBalance - availC);
        assertEq(
            attributed,
            spill < lendableO + lendableC ? spill : lendableO + lendableC,
            "attributed escrow == min(spill, total lendable) - conservation holds under pro-rata"
        );
    }

    /// @notice Pro-rata EQUALIZED RATIOS: for a spill WITHIN the lendable total, each leg's attribution is
    /// within 1 wei of its proportional share `spill·lendable_x/E`, and the two sum EXACTLY to the spill — so no
    /// class is starved while the other sits full (the value-scale death of the mutual-block state). Knobs and pools
    /// are kept nonzero so the equalized regime is exercised.
    function testFuzz_prorataRatiosEqualized(
        uint128 orderBalance,
        uint16 orderLendBps,
        uint128 collateralBalance,
        uint16 collatLendBps,
        uint256 spillRaw
    ) public pure {
        orderBalance = uint128(bound(orderBalance, 1e6, type(uint128).max));
        collateralBalance = uint128(bound(collateralBalance, 1e6, type(uint128).max));
        orderLendBps = uint16(bound(orderLendBps, 1, BPS));
        collatLendBps = uint16(bound(collatLendBps, 1, BPS));
        uint256 lendO = uint256(orderBalance) * orderLendBps / BPS;
        uint256 lendC = uint256(collateralBalance) * collatLendBps / BPS;
        uint256 E = lendO + lendC;
        uint256 spill = bound(spillRaw, 0, E); // within the lendable total ⇒ the equalized regime (no min clamps)
        (uint256 availO, uint256 availC) = _avail(spill, 0, orderBalance, lendO, collateralBalance, lendC);
        uint256 spillO = orderBalance - availO;
        uint256 spillC = collateralBalance - availC;
        assertEq(spillO + spillC, spill, "conservation: the two attributions sum EXACTLY to the spill within E");
        assertLe(
            _absDiff(spillO, FixedPointMathLib.fullMulDiv(spill, lendO, E)), 1, "order share within 1 wei of pro-rata"
        );
        assertLe(
            _absDiff(spillC, FixedPointMathLib.fullMulDiv(spill, lendC, E)),
            1,
            "collateral share within 1 wei of pro-rata"
        );
    }

    /* ───────────────────────── two-bucket escrow attribution
    ───────────────────────── */

    function test_escrowAttribution_crowdedDebt_freesProRataReserveSlice() public pure {
        uint256 spill = _attr(3000e18, 1000e18, 8500, 9000, 5000e18, 5000e18);
        assertEq(spill, FixedPointMathLib.fullMulDiv(3000e18, 4500e18, 5350e18), "spill == debt*capL/capT floored");
        assertGt(_free(1000e18, 3000e18, spill), 0, "debt > R no longer zeroes the free reserve");
        assertEq(_free(1000e18, 3000e18, spill), 1000e18 - (3000e18 - spill), "free == R - reserve-attributed debt");
    }

    function test_escrowAttribution_atFullCap_bothHaircutFloorsExact() public pure {
        uint256 spill = _attr(5350e18, 1000e18, 8500, 9000, 5000e18, 5000e18);
        assertEq(spill, 4500e18, "at debt == sideCap the escrow carries exactly its haircut capacity");
        assertEq(_free(1000e18, 5350e18, spill), 150e18, "free == (1 - borrowLimit)*R, the reserve swap floor");
    }

    function test_escrowAttribution_lendableClampZeroesFreeAtZeroPhysical() public pure {
        uint256 spill = _attr(5350e18, 1000e18, 8500, 9000, 4350e18, 4350e18);
        assertEq(spill, 4350e18, "the pro-rata share (~4395e18) clamps at the absorbable lendable total");
        assertEq(_free(1000e18, 5350e18, spill), 0, "free is exactly zero when the physical balance is zero");
    }

    function test_escrowAttribution_lendBpsZero_reducesToReserveFirst() public pure {
        assertEq(_attr(3000e18, 1000e18, 8500, 0, 5000e18, 5000e18), 2000e18, "spill == debt - R (the old rule)");
        assertEq(_attr(600e18, 1000e18, 8500, 0, 5000e18, 5000e18), 0, "debt <= R spills nothing (the old rule)");
    }

    function test_escrowAttribution_zeroCap_failsClosedReserveFirst() public pure {
        uint256 spill = _attr(3000e18, 1000e18, 0, 0, 5000e18, 5000e18);
        assertEq(spill, 2000e18, "capT == 0 falls back to the reserve-first floor, no division");
        assertEq(_free(1000e18, 3000e18, spill), 0, "free stays zero under the fail-closed branch");
        assertEq(_attr(3000e18, 1000e18, 0, 0, 0, 0), 0, "nothing lendable attributes nothing");
    }

    function testFuzz_escrowAttribution_bounds(
        uint128 totalBorrowed,
        uint128 pricingReserve,
        uint96 lentTotal,
        uint16 limitBps,
        uint16 lendBps
    ) public pure {
        limitBps = uint16(bound(limitBps, 0, BPS));
        lendBps = uint16(bound(lendBps, 0, BPS));
        uint256 spill = _attr(totalBorrowed, pricingReserve, limitBps, lendBps, lentTotal, lentTotal);
        assertLe(spill, totalBorrowed, "attribution never exceeds the debt");
        assertLe(spill, lentTotal, "attribution never exceeds the lendable total");
        uint256 overflow = uint256(totalBorrowed) > pricingReserve ? totalBorrowed - pricingReserve : 0;
        assertGe(
            spill,
            FixedPointMathLib.min(lentTotal, overflow),
            "the escrow absorbs at least the reserve overflow (never less than reserve-first)"
        );
    }

    function testFuzz_escrowAttribution_conservesBackingIdentity(
        uint128 totalBorrowed,
        uint96 pricingReserve,
        uint96 orderBalance,
        uint96 collateralBalance,
        uint96 supplyBalance,
        uint16 lendBps
    ) public pure {
        lendBps = uint16(bound(lendBps, 0, BPS));
        IdentityProbe memory p;
        uint256 lentO = uint256(orderBalance) * lendBps / BPS;
        uint256 lentC = uint256(collateralBalance) * lendBps / BPS;
        p.lendable = lentO + lentC + supplyBalance;
        p.spill = _attr(totalBorrowed, pricingReserve, 8500, lendBps, p.lendable, p.lendable);
        (p.availOrder, p.availCollat, p.availSupply) =
            Availability._calcEscrowAvailability(orderBalance, lentO, collateralBalance, lentC, supplyBalance, p.spill);
        p.free = _free(pricingReserve, totalBorrowed, p.spill);
        p.balances = uint256(orderBalance) + collateralBalance + supplyBalance;
        if (uint256(totalBorrowed) <= uint256(pricingReserve) + p.lendable) {
            assertEq(
                p.free + p.availOrder + p.availCollat + p.availSupply,
                uint256(pricingReserve) + p.balances - totalBorrowed,
                "free + escrow availabilities == physical (reserve + escrow - debt), to the wei"
            );
        } else {
            assertEq(p.free, 0, "past full absorption the free reserve is zero");
            assertEq(
                p.balances - p.availOrder - p.availCollat - p.availSupply,
                p.lendable,
                "the escrow carries exactly its lendable total (the non-lent floors hold)"
            );
        }
    }

    /* ───────────────────────── rate model at usage > 100%
    ───────────────────────── */

    /// @notice Usage ABOVE 100% (tB > sideCap — escrow left while debt stayed) prices on the above-optimum branch
    /// WITHOUT underflow: the branch numerator `BPS·tB − maxB·optimal` is guaranteed positive by the branch
    /// condition, the rate strictly exceeds the 100%-usage rate, and the terminal clamp caps it at
    /// {UniPoolPairState.MAX_INTEREST_RATE_RAY}.
    function test_calcInterestRate_above100PercentUsage() public pure {
        InterestParams memory p = _params();
        uint256 rateAt100 = State._calcInterestRate(1000e18, 1000e18, p);
        // usage 125%: rate = optimal(15%) + add(185%)·(1.25 − 0.9)/(1 − 0.9) = 15% + 647.5% (RAY, exact).
        uint256 rateAt125 = State._calcInterestRate(1250e18, 1000e18, p);
        assertGt(rateAt125, rateAt100, "over-utilization prices strictly above the 100% rate");
        assertEq(
            rateAt125,
            1500 * 1e23 + uint256(18_500 * 1e23) * (12_500 - 9000) / (BPS - 9000),
            "the above-optimum branch is exact at 125% usage (no sign/underflow issue)"
        );
        // deep over-utilization clamps at the cap instead of reverting.
        assertEq(
            State._calcInterestRate(type(uint128).max, 1, p),
            State.MAX_INTEREST_RATE_RAY,
            "extreme usage clamps at MAX_INTEREST_RATE_RAY"
        );
        assertEq(
            State._calcInterestRate(1, 0, p), State.MAX_INTEREST_RATE_RAY, "zero capacity with live debt => the cap"
        );
    }

    /// @notice {_calcInterestMultiplier} tolerates usage > 100% end to end: the elapsed window accrues at the
    /// (capped) over-utilization rate, never reverting; the zero-debt reset and zero-elapsed passthrough are
    /// unchanged.
    function test_calcInterestMultiplier_above100PercentUsage() public pure {
        InterestParams memory p = _params();
        uint256 m = State._calcInterestMultiplier(365 days, 1250e18, 1250e18, 1000e18, p, RAY);
        // one year at the exact 125%-usage rate (662.5% APR): M = RAY·(1 + rate/RAY).
        uint256 rate = State._calcInterestRate(1250e18, 1000e18, p);
        assertEq(m, RAY + rate, "the window accrued at the over-utilization rate (no revert, no underflow)");
        assertEq(State._calcInterestMultiplier(365 days, 0, 0, 1000e18, p, 2 * RAY), RAY, "zero debt resets to RAY");
        assertEq(
            State._calcInterestMultiplier(0, 1250e18, 1250e18, 1000e18, p, 3 * RAY), 3 * RAY, "zero elapsed passthrough"
        );
    }

    function test_calcInterestMultiplier_roundsUpAgainstBorrower() public pure {
        InterestParams memory p = _params();
        uint256 elapsed = 7 days;
        uint256 mBase = RAY + 3;
        uint256 rate = State._calcInterestRate(1250e18, 1000e18, p);
        uint256 scaledRate = FixedPointMathLib.mulDivUp(rate, elapsed, 365 days);
        uint256 floored = FixedPointMathLib.fullMulDiv(mBase, RAY + scaledRate, RAY);
        uint256 ceiled = FixedPointMathLib.fullMulDivUp(mBase, RAY + scaledRate, RAY);
        assertGt(ceiled, floored, "the exact product is non-integer for this state");
        uint256 m = State._calcInterestMultiplier(elapsed, 1250e18, 1250e18, 1000e18, p, mBase);
        assertEq(m, ceiled, "the borrow multiplier stores the CEIL (rounds up against the borrower)");
        assertGe(m, floored, "the accrued interest is never understated versus the old floor");
    }

    function _rateParams(uint16 optimalPointBps, uint16 baseBps, uint16 optimalBps, uint16 addBps)
        internal
        pure
        returns (InterestParams memory p_)
    {
        p_ = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: optimalPointBps,
            interestRateBaseBps: baseBps,
            interestRateOptimalBps: optimalBps,
            interestRateAddBps: addBps
        });
    }

    function _defaults() internal pure returns (InterestParams memory p_) {
        p_ = _rateParams(9000, 0, 1500, 18_500);
    }

    function _assertCeilOfTheExactRate(uint256 gross, uint256 cap, InterestParams memory p, uint256 rate)
        internal
        pure
    {
        uint256 base = uint256(p.interestRateBaseBps) * BPS_TO_RAY;
        uint256 atOptimum = uint256(p.interestRateOptimalBps) * BPS_TO_RAY;
        uint256 o = p.optimalPointBps;
        if (BPS * gross > cap * o) {
            uint256 add = uint256(p.interestRateAddBps) * BPS_TO_RAY;
            uint256 numerator = add * (BPS * gross - cap * o);
            uint256 denominator = cap * (BPS - o);
            assertGe((rate - base - atOptimum) * denominator, numerator, "above the kink: never under the exact rate");
            if (rate > base + atOptimum) {
                assertLt((rate - base - atOptimum - 1) * denominator, numerator, "and under one unit above it");
            }
        } else {
            uint256 numerator = atOptimum * BPS * gross;
            uint256 denominator = o * cap;
            assertGe((rate - base) * denominator, numerator, "below the kink: never under the exact rate");
            if (rate > base) assertLt((rate - base - 1) * denominator, numerator, "and under one unit above it");
        }
    }

    function test_calcInterestRate_belowTheKinkRoundsUp() public pure {
        InterestParams memory p = _defaults();
        uint256 rate = State._calcInterestRate(1e18 + 7, 3e18 + 1, p);
        _assertCeilOfTheExactRate(1e18 + 7, 3e18 + 1, p, rate);
    }

    function test_calcInterestRate_aboveTheKinkRoundsUp() public pure {
        InterestParams memory p = _defaults();
        uint256 rate = State._calcInterestRate(95e17 + 7, 10e18 + 1, p);
        _assertCeilOfTheExactRate(95e17 + 7, 10e18 + 1, p, rate);
    }

    function test_calcInterestRate_usageJustPastTheKinkPricesAboveIt() public pure {
        InterestParams memory p = _defaults();
        uint256 cap = 1e22;
        uint256 atKink = State._calcInterestRate(cap * 9000 / BPS, cap, p);
        assertEq(atKink, uint256(p.interestRateOptimalBps) * BPS_TO_RAY, "exactly at the kink: the optimal rate");
        uint256 gross = cap * 90_005 / 100_000;
        uint256 justPast = State._calcInterestRate(gross, cap, p);
        _assertCeilOfTheExactRate(gross, cap, p, justPast);
        assertGt(
            justPast - atKink,
            uint256(p.interestRateAddBps) * BPS_TO_RAY * 5 / 10_000 / 2,
            "half a basis point past the kink prices on the steep slope, never the floored usage's flat one"
        );
    }

    function test_calcInterestRate_zeroCapacityWithDebtPricesAtTheMaximum() public pure {
        assertEq(State._calcInterestRate(1, 0, _defaults()), State.MAX_INTEREST_RATE_RAY);
    }

    function test_calcInterestMultiplier_dustReserveCapacityFloorsToZeroAndAccruesAtTheMaximum() public pure {
        uint256 cap = Availability._calcSideCap(1, 9500, BPS, BPS, 0, 0, 0, false);
        assertEq(cap, 0, "a one-unit reserve floors its capacity to zero");
        assertEq(Availability._calcSideCap(1, 9500, BPS, BPS, 0, 0, 0, true), 1, "the old ceiling read one unit");
        uint256 m = State._calcInterestMultiplier(1 days, 1, 1, cap, _defaults(), RAY);
        uint256 atMax = State._calcInterestMultiplier(1 days, 1, 1, 1, _rateParams(9000, 0, 1500, 18_500), RAY);
        assertGe(m, atMax, "the dust terminal accrues at least as fast as any priced capacity");
        assertEq(
            m,
            State._calcInterestMultiplier(1 days, 1, 1e30, 1, _defaults(), RAY),
            "a zero capacity prices exactly like a capped over-utilization"
        );
    }

    function test_calcInterestMultiplier_periodRateRoundsUp() public pure {
        InterestParams memory p = _defaults();
        uint256 rate = State._calcInterestRate(1250e18, 1000e18, p);
        uint256 m = State._calcInterestMultiplier(7 days + 1, 1250e18, 1250e18, 1000e18, p, RAY);
        assertGe((m - RAY) * 365 days, rate * (7 days + 1), "the multiplier never accrues under the exact rate");
    }

    function testFuzz_calcInterestRate_roundsAgainstTheBorrower(
        uint256 gross,
        uint256 cap,
        uint16 optimalPointBps,
        uint16 baseBps,
        uint16 optimalBps,
        uint16 addBps
    ) public pure {
        cap = bound(cap, 1, 1e30);
        gross = bound(gross, 0, 2e30);
        InterestParams memory p = _rateParams(
            uint16(bound(optimalPointBps, 1, BPS - 1)),
            uint16(bound(baseBps, 0, 1000)),
            uint16(bound(optimalBps, 0, 5000)),
            uint16(bound(addBps, 0, 50_000))
        );
        uint256 rate = State._calcInterestRate(gross, cap, p);
        if (rate == State.MAX_INTEREST_RATE_RAY) return;
        _assertCeilOfTheExactRate(gross, cap, p, rate);
    }

    function testFuzz_calcInterestRate_neverFallsAsUsageRises(uint256 gross, uint256 extra, uint256 cap) public pure {
        cap = bound(cap, 1, 1e30);
        gross = bound(gross, 0, 2e30);
        extra = bound(extra, 0, 1e30);
        InterestParams memory p = _defaults();
        assertGe(State._calcInterestRate(gross + extra, cap, p), State._calcInterestRate(gross, cap, p));
    }

    function testFuzz_calcInterestMultiplier_accruesAgainstTheBorrower(
        uint256 m,
        uint256 elapsed,
        uint256 gross,
        uint256 cap
    ) public pure {
        m = bound(m, RAY, 100 * RAY);
        elapsed = bound(elapsed, 1, 10 * 365 days);
        cap = bound(cap, 1, 1e30);
        gross = bound(gross, 1, 2e30);
        InterestParams memory p = _defaults();
        uint256 rate = State._calcInterestRate(gross, cap, p);
        uint256 next = State._calcInterestMultiplier(elapsed, 1, gross, cap, p, m);
        if (next == State.MAX_INTEREST_MULTIPLIER) return;
        assertGe(next * RAY * 365 days, m * (RAY * 365 days + rate * elapsed), "never under the exact compounding");
        assertLt(
            (next - 1) * RAY * 365 days,
            m * (RAY * 365 days + rate * elapsed + 365 days),
            "and under one unit of each rounding above it"
        );
    }

    function _clockSlot(IUniPoolPairCore.Storage storage s) internal returns (uint256 slot_) {
        s.lastUpdateTimestamp = 0x1111111111111111;
        s.pausedMask = 0x2222222222222222;
        uint256 base;
        assembly ("memory-safe") {
            base := s.slot
        }
        uint256 i;
        while (i < SLOTS_SCANNED && uint128(uint256(vm.load(address(this), bytes32(base + i)))) != CLOCK_AND_MASK) {
            ++i;
        }
        assertLt(i, SLOTS_SCANNED, "a Storage slot holds the clock and the pause mask");
        slot_ = base + i;
    }

    function test_tickGrid_sharesTheSlotOfTheClockAndThePauseMask() public {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.lastUpdateTimestamp = 0x1111111111111111;
        s.pausedMask = 0x2222222222222222;
        s.tickGrid = OnePercentGrid.GRID;
        s.nextLoanId = LoanId.wrap(type(uint256).max);
        uint256 slot = _clockSlot(s);
        uint256 word = uint256(vm.load(address(this), bytes32(slot)));
        assertEq(uint64(word), 0x1111111111111111, "lastUpdateTimestamp in bits 0-63");
        assertEq(uint64(word >> 64), 0x2222222222222222, "pausedMask in bits 64-127");
        assertEq(uint128(word >> 128), TickGrid.unwrap(OnePercentGrid.GRID), "tickGrid in bits 128-255");
        assertEq(
            uint256(vm.load(address(this), bytes32(slot + 1))), type(uint256).max, "nextLoanId starts the next slot"
        );
    }

    function test_withRangeSize_writesOnlyTheTopSixteenBitsOfTheSlot() public {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.lastUpdateTimestamp = 0x1111111111111111;
        s.pausedMask = 0x2222222222222222;
        s.tickGrid = OnePercentGrid.GRID;
        uint256 slot = _clockSlot(s);
        uint256 before = uint256(vm.load(address(this), bytes32(slot)));

        s.tickGrid = TickMath._withRangeSize(s.tickGrid, 77);

        uint256 word = uint256(vm.load(address(this), bytes32(slot)));
        assertEq(word & type(uint240).max, before & type(uint240).max, "bits 0-239 kept: clock, mask, lnBase, ticks");
        assertEq(word >> 240, 77, "the range size in bits 240-255");
        assertEq(before >> 240, DefaultPairConfig.TICK_RANGE_SIZE, "it held the default range size");
    }

    function test_tickGrid_survivesAClockWrite() public {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.tickGrid = OnePercentGrid.GRID;
        s.pausedMask = 3;
        s.lastUpdateTimestamp = uint64(vm.getBlockTimestamp());
        assertEq(TickGrid.unwrap(s.tickGrid), TickGrid.unwrap(OnePercentGrid.GRID), "grid kept");
        assertEq(s.pausedMask, 3, "mask kept");
    }

    function _capParams() internal pure returns (InterestParams memory) {
        return InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: 8000,
            interestRateBaseBps: 0,
            interestRateOptimalBps: 1500,
            interestRateAddBps: 18_500
        });
    }

    /// @notice The interest-multiplier domain cap. `calcInterestMultiplier` compounds the
    /// stored multiplier on every update; unbounded, sustained accrual would make its own `fullMulDiv` product exceed
    /// uint256 and REVERT — and because {UniPoolPairState.updateState} runs in every entry-point preamble (including
    /// `liquidate()`), that single overflow would brick the whole pair with no in-protocol recovery. The multiplier
    /// saturates at {State.MAX_INTEREST_MULTIPLIER} (RAY·RAY, a 1e27× debt multiple — beyond any economic recovery
    /// while keeping every downstream product inside uint256), the cap is idempotent, and the
    /// update is total: it never reverts on any reachable input.
    function test_calcInterestMultiplier_capsInsteadOfOverflowing() public pure {
        uint256 nearOverflow = type(uint256).max / 2;
        assertEq(
            State._calcInterestMultiplier(730 days, 1000e18, 1000e18, 1000e18, _capParams(), nearOverflow),
            State.MAX_INTEREST_MULTIPLIER,
            "a near-uint256 multiplier saturates instead of reverting the update"
        );
    }

    function test_calcInterestMultiplier_capIsIdempotent() public pure {
        assertEq(
            State._calcInterestMultiplier(
                365 days, 1000e18, 1000e18, 1000e18, _capParams(), State.MAX_INTEREST_MULTIPLIER
            ),
            State.MAX_INTEREST_MULTIPLIER,
            "further accrual at the cap stays at the cap"
        );
    }

    function test_calcInterestMultiplier_singleGiantStepLandsOnCap() public pure {
        assertEq(
            State._calcInterestMultiplier(3_650_000 days, 1000e18, 1000e18, 1000e18, _capParams(), 1e50),
            State.MAX_INTEREST_MULTIPLIER,
            "one giant elapsed step clamps to the cap instead of jumping past uint256"
        );
    }

    function test_calcInterestMultiplier_resetAndIdentityUnchanged() public pure {
        assertEq(
            State._calcInterestMultiplier(365 days, 0, 0, 1000e18, _capParams(), State.MAX_INTEREST_MULTIPLIER),
            RAY,
            "no active loan still resets to RAY, cap or not"
        );
        assertEq(
            State._calcInterestMultiplier(0, 1000e18, 1000e18, 1000e18, _capParams(), 42 * RAY),
            42 * RAY,
            "zero elapsed still returns the stored multiplier untouched"
        );
    }

    function testFuzz_calcInterestMultiplier_totalMonotoneAndBounded(
        uint256 elapsed,
        uint128 totalBorrowed,
        uint256 maxBorrowable,
        uint256 multiplier
    ) public pure {
        elapsed = bound(elapsed, 0, 1e10);
        totalBorrowed = uint128(bound(totalBorrowed, 1, type(uint128).max));
        maxBorrowable = bound(maxBorrowable, 0, type(uint128).max);
        multiplier = bound(multiplier, RAY, State.MAX_INTEREST_MULTIPLIER);
        uint256 updated = State._calcInterestMultiplier(
            elapsed, totalBorrowed, totalBorrowed, maxBorrowable, _capParams(), multiplier
        );
        assertGe(updated, multiplier, "the multiplier never decreases while debt is open");
        assertLe(updated, State.MAX_INTEREST_MULTIPLIER, "the multiplier never exceeds the domain cap");
    }
}
