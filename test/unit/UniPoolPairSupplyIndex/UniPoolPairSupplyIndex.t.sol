// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { BPS, CUT_FRACTION_SCALE, PIPS, RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import {
    UniPoolPairSupplyIndex as S,
    UniPoolPairSupplyIndex as SupplyIndex
} from "../../../src/libraries/UniPoolPairSupplyIndex.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

contract UniPoolPairSupplyIndexTest is Test {
    uint256 internal constant RAY = 1e27;

    uint256 internal constant MAX_STEPS = 48;

    struct Reserve {
        uint256 shares;
        uint256 dust;
        uint256 fraction;
    }

    using FixedPointMathLib for uint256;

    struct Run {
        uint256 L;
        uint256 cut;
        uint256 carry;
        uint256 steps;
    }

    uint256 internal constant HOUR = 3600;

    uint256 internal constant USDC_DEBT = 1_000_000_007;

    uint256 internal constant USDC_SUPPLY = 2_400_000_000_013;

    uint256 internal constant SEASONED_L = 1_073_118_219_337_190_457_003_127_581;

    uint256 internal constant SEASONED_M = 1_012_345_678_901_234_567_890_123_457;

    uint256 internal constant SEASONED_CARRY = 731_904_118_276_003_519_441;

    uint256 internal constant FIVE_PERCENT_PER_SECOND = 1_587_301_587_301_587_301;

    uint256 internal constant CARRY_UNIT = RAY / CUT_FRACTION_SCALE;

    uint256 internal constant RESERVE_SHARES = 1000e18;

    uint256 internal constant LENT_SHARES = 1_000_000e18;

    uint256 internal constant TOTAL_SHARES = RESERVE_SHARES + LENT_SHARES;

    uint256 internal constant LENT_TOTAL = 1_000_000e18;

    uint256 internal constant INTEREST = 100e18;

    function _valueRay(Reserve memory r, uint256 index) internal pure returns (uint256 valueRay_) {
        (uint256 basis, uint256 fraction) = S._reserveValue(r.shares, index, r.dust, r.fraction);
        valueRay_ = basis * RAY + fraction;
    }

    function _basis(Reserve memory r, uint256 index) internal pure returns (uint256 basis_) {
        basis_ = S._lpPricingBasis(r.shares, index, r.dust, r.fraction);
    }

    function _inflow(Reserve memory r, uint256 amount, uint256 addedFraction, uint256 index) internal pure {
        (uint256 minted, uint256 dust, uint256 fraction) =
            S._foldReserveInflow(amount, addedFraction, r.dust, r.fraction, index);
        r.shares += minted;
        r.dust = dust;
        r.fraction = fraction;
    }

    function _outflow(Reserve memory r, uint256 amount, uint256 index) internal pure {
        (uint256 burned, uint256 dust, uint256 fraction) =
            S._foldReserveOutflow(amount, r.shares, r.dust, r.fraction, index);
        r.shares -= burned;
        r.dust = dust;
        r.fraction = fraction;
    }

    function foldInflow(uint256 amount, uint256 addedFraction, uint256 dust, uint256 fraction, uint256 index)
        external
        pure
        returns (uint256 shares_, uint256 dust_, uint256 fraction_)
    {
        (shares_, dust_, fraction_) = S._foldReserveInflow(amount, addedFraction, dust, fraction, index);
    }

    function _canonical(uint128 shares, uint256 remainderSeed, uint256 index)
        internal
        pure
        returns (Reserve memory r_)
    {
        uint256 remainder = bound(remainderSeed, 0, index - 1);
        r_ = Reserve({ shares: shares, dust: remainder / RAY, fraction: remainder % RAY });
    }

    function _assertCanonicalRemainder(Reserve memory r, uint256 index) internal pure {
        assertLt(r.fraction, RAY, "the banked fraction stays under one raw unit");
        assertLt(r.dust * RAY + r.fraction, index, "the banked remainder stays under one share");
    }

    function test_foldReserveInflow_genesisMintsOneSharePerUnit() public pure {
        Reserve memory r;
        _inflow(r, 1234e18, 0, RAY);
        assertEq(r.shares, 1234e18);
        assertEq(r.dust, 0);
        assertEq(r.fraction, 0);
    }

    function test_foldReserveInflow_subShareInflowBanksTheWholeInflow() public pure {
        Reserve memory r;
        _inflow(r, 99, 0, 100 * RAY);
        assertEq(r.shares, 0);
        assertEq(r.dust, 99);
        assertEq(_basis(r, 100 * RAY), 99);
    }

    function test_foldReserveInflow_carriesTheFractionTheSplitLeaves() public pure {
        Reserve memory r;
        uint256 index = 11 * RAY / 10;
        _inflow(r, 3, 0, index);
        assertEq(r.shares, 2);
        assertEq(r.dust, 0);
        assertEq(r.fraction, 8 * RAY / 10);
        assertEq(_basis(r, index), 3);
    }

    function test_foldReserveInflow_repeatedInflowsMoveTheBasisByExactlyTheirSum() public pure {
        Reserve memory r;
        uint256 index = 11 * RAY / 10;
        for (uint256 i; i < 4; ++i) {
            _inflow(r, 3, 0, index);
            assertEq(_basis(r, index), 3 * (i + 1));
        }
        assertEq(r.shares, 10);
        assertEq(r.dust, 1);
        assertEq(r.fraction, 0);
    }

    function test_foldReserveInflow_aSeededFractionCarriesIntoTheBasis() public pure {
        Reserve memory r = Reserve({ shares: 3, dust: 0, fraction: 0 });
        uint256 index = 11 * RAY / 10;
        _inflow(r, 0, 7 * RAY / 10, index);
        assertEq(_basis(r, index), 4);
        assertEq(_valueRay(r, index), 4 * RAY);
    }

    function testFuzz_foldReserveInflow_valueRisesByExactlyTheInflow(
        uint128 shares,
        uint256 remainderSeed,
        uint128 amount,
        uint256 addedFraction,
        uint256 index
    ) public pure {
        index = bound(index, RAY, 1e9 * RAY);
        Reserve memory r = _canonical(shares, remainderSeed, index);
        addedFraction = bound(addedFraction, 0, RAY - 1);
        uint256 basisBefore = _basis(r, index);
        uint256 valueBefore = _valueRay(r, index);
        uint256 sharesBefore = r.shares;

        _inflow(r, amount, addedFraction, index);

        assertGe(r.shares, sharesBefore, "an inflow never burns");
        assertEq(_valueRay(r, index), valueBefore + uint256(amount) * RAY + addedFraction, "value moves exactly");
        if (addedFraction == 0) assertEq(_basis(r, index), basisBefore + amount, "the basis moves exactly");
        assertLe(S._toUnderlying(r.shares, index), _basis(r, index), "the shares never value above the basis");
        _assertCanonicalRemainder(r, index);
    }

    function test_foldReserveOutflow_genesisBurnsOneSharePerUnit() public pure {
        Reserve memory r = Reserve({ shares: 5000e18, dust: 0, fraction: 0 });
        _outflow(r, 1234e18, RAY);
        assertEq(r.shares, 5000e18 - 1234e18);
        assertEq(r.dust, 0);
        assertEq(r.fraction, 0);
    }

    function test_foldReserveOutflow_dustCoversTheOutflowWithoutABurn() public pure {
        Reserve memory r = Reserve({ shares: 100, dust: 5, fraction: 0 });
        _outflow(r, 3, 2 * RAY);
        assertEq(r.shares, 100);
        assertEq(r.dust, 2);
        assertEq(_basis(r, 2 * RAY), 202);
    }

    function test_foldReserveOutflow_subShareOutflowBurnsAWholeShareAndBanksTheRest() public pure {
        Reserve memory r = Reserve({ shares: 500_000e18, dust: 0, fraction: 0 });
        _outflow(r, 1, 2 * RAY);
        assertEq(r.shares, 500_000e18 - 1);
        assertEq(r.dust, 1);
        assertEq(_basis(r, 2 * RAY), 1_000_000e18 - 1);
    }

    function test_foldReserveOutflow_aboveTheBasisBurnsEveryShareAndClearsTheRemainder() public pure {
        Reserve memory r = Reserve({ shares: 10, dust: 4, fraction: RAY / 3 });
        _outflow(r, 100, 2 * RAY);
        assertEq(r.shares, 0);
        assertEq(r.dust, 0);
        assertEq(r.fraction, 0);
    }

    function test_foldReserveOutflow_anUnboundedLossDepletesWithoutOverflow() public pure {
        Reserve memory r = Reserve({ shares: 10, dust: 4, fraction: RAY / 3 });
        _outflow(r, type(uint256).max, 2 * RAY);
        assertEq(r.shares, 0);
        assertEq(r.dust, 0);
        assertEq(r.fraction, 0);
    }

    function test_foldReserveOutflow_aFractionThatFillsAShareSavesItsBurn() public pure {
        Reserve memory r = Reserve({ shares: 10, dust: 0, fraction: 6 * RAY / 10 });
        uint256 index = 15 * RAY / 10;
        _outflow(r, 2, index);
        assertEq(r.shares, 9);
        assertEq(r.dust, 0);
        assertEq(r.fraction, RAY / 10);
        assertEq(_valueRay(r, index), 15 * RAY + 6 * RAY / 10 - 2 * RAY);
    }

    function test_foldReserveOutflow_aLossPastUint128StaysValueExact() public pure {
        Reserve memory r = Reserve({ shares: 1 << 140, dust: 3, fraction: RAY / 7 });
        uint256 index = 3 * RAY / 2 + 1;
        uint256 amount = (1 << 130) + 12_345;
        uint256 valueBefore = _valueRay(r, index);
        _outflow(r, amount, index);
        assertEq(_valueRay(r, index), valueBefore - amount * RAY);
        _assertCanonicalRemainder(r, index);
    }

    function test_foldReserveInflow_aTermPastUint128Reverts() public {
        vm.expectRevert(SafeCastLib.Overflow.selector);
        this.foldInflow(1 << 128, 0, 0, 0, RAY);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        this.foldInflow(1, 0, 1 << 128, 0, RAY);
    }

    function test_foldReserveOutflow_ofTheWholeBasisKeepsOnlyTheSubUnitValue() public pure {
        Reserve memory r = Reserve({ shares: 3, dust: 0, fraction: 0 });
        uint256 index = 11 * RAY / 10;
        _outflow(r, 3, index);
        assertEq(r.shares, 0);
        assertEq(r.dust, 0);
        assertEq(r.fraction, 3 * RAY / 10);
        assertEq(_basis(r, index), 0);
    }

    function test_foldReserveOutflow_aRemainderAboveOneSharePaysBeforeAnyBurn() public pure {
        Reserve memory r = Reserve({ shares: 7, dust: 50, fraction: RAY / 4 });
        uint256 index = 3 * RAY;
        _outflow(r, 20, index);
        assertEq(r.shares, 7);
        assertEq(r.dust, 30);
        assertEq(r.fraction, RAY / 4);
    }

    function testFuzz_foldReserveOutflow_valueDropsByExactlyTheOutflow(
        uint128 shares,
        uint256 remainderSeed,
        uint128 amount,
        uint256 index
    ) public pure {
        index = bound(index, RAY, 1e9 * RAY);
        Reserve memory r = _canonical(shares, remainderSeed, index);
        uint256 basisBefore = _basis(r, index);
        uint256 valueBefore = _valueRay(r, index);
        uint256 sharesBefore = r.shares;

        _outflow(r, amount, index);

        assertLe(r.shares, sharesBefore, "an outflow never mints");
        if (amount <= basisBefore) {
            assertEq(_valueRay(r, index), valueBefore - uint256(amount) * RAY, "value moves exactly");
            assertEq(_basis(r, index), basisBefore - amount, "the basis moves exactly");
            _assertCanonicalRemainder(r, index);
        } else {
            assertEq(r.shares, 0, "a depleting outflow burns every share");
            assertEq(r.dust + r.fraction, 0, "and leaves nothing banked");
        }
        assertLe(S._toUnderlying(r.shares, index), _basis(r, index), "the shares never value above the basis");
    }

    function testFuzz_foldReserve_aRemainderBankedAboveOneShareStaysValueExact(
        uint128 shares,
        uint128 dust,
        uint256 fraction,
        uint128 inflow,
        uint256 outflow,
        uint256 index
    ) public pure {
        index = bound(index, RAY, 1e9 * RAY);
        Reserve memory r = Reserve({ shares: shares, dust: dust, fraction: bound(fraction, 0, RAY - 1) });
        Reserve memory drained = Reserve({ shares: r.shares, dust: r.dust, fraction: r.fraction });
        uint256 valueBefore = _valueRay(r, index);

        outflow = bound(outflow, 0, _basis(drained, index));
        _outflow(drained, outflow, index);
        assertEq(_valueRay(drained, index), valueBefore - outflow * RAY, "an outflow moves the value exactly");
        assertLe(drained.shares, r.shares, "an outflow never mints");

        _inflow(r, inflow, 0, index);
        assertEq(_valueRay(r, index), valueBefore + uint256(inflow) * RAY, "an inflow moves the value exactly");
        _assertCanonicalRemainder(r, index);
    }

    function testFuzz_foldSequence_basisTracksTheFlowsAndTheCreditedInterestExactly(
        uint256 seed,
        uint256 indexSeed,
        uint256 steps
    ) public pure {
        uint256 index = bound(indexSeed, RAY + 1, 50 * RAY);
        steps = bound(steps, 1, MAX_STEPS);
        Reserve memory r;
        uint256 expectedRay;
        _inflow(r, 1e24 + seed % 1e21, 0, index);
        expectedRay = (1e24 + seed % 1e21) * RAY;
        for (uint256 i; i < steps; ++i) {
            uint256 draw = uint256(keccak256(abi.encode(seed, i)));
            uint256 op = draw % 3;
            uint256 amount = (draw >> 8) % 1e20 + 1;
            if (op == 0) {
                uint256 step = (draw >> 128) % (RAY / 1e6) + 1;
                expectedRay += r.shares * step;
                index += step;
            } else if (op == 1) {
                _inflow(r, amount, 0, index);
                expectedRay += amount * RAY;
            } else {
                uint256 basis = _basis(r, index);
                amount = amount % (basis + 1);
                _outflow(r, amount, index);
                expectedRay -= amount * RAY;
            }
            assertEq(_valueRay(r, index), expectedRay, "the reserve value is exactly flows plus credited interest");
            assertLe(_basis(r, index) * RAY, expectedRay, "the basis never reads above the value it was credited");
            _assertCanonicalRemainder(r, index);
        }
    }

    function test_unrepresented_isZeroWhenTheImageCoversThePrincipal() public pure {
        (uint256 whole, uint256 fraction) = S._unrepresented(3, 3, 11 * RAY / 10);
        assertEq(whole, 0);
        assertEq(fraction, 0);
    }

    function test_unrepresented_carriesTheImageFraction() public pure {
        (uint256 whole, uint256 fraction) = S._unrepresented(5, 3, 11 * RAY / 10);
        assertEq(whole, 1);
        assertEq(fraction, 7 * RAY / 10);
    }

    function testFuzz_unrepresented_isExactlyThePrincipalAboveTheImage(
        uint128 lentPrincipal,
        uint128 shares,
        uint256 index
    ) public pure {
        index = bound(index, RAY, 1e9 * RAY);
        (uint256 whole, uint256 fraction) = S._unrepresented(lentPrincipal, shares, index);
        (uint256 image, uint256 imageFraction) = S._reserveValue(shares, index, 0, 0);
        uint256 imageRay = image * RAY + imageFraction;
        uint256 principalRay = uint256(lentPrincipal) * RAY;
        assertEq(whole * RAY + fraction, principalRay > imageRay ? principalRay - imageRay : 0);
        assertLt(fraction, RAY);
    }

    function testFuzz_lpMintBasis_isTheValueRoundedUp(uint128 shares, uint256 remainderSeed, uint256 index)
        public
        pure
    {
        index = bound(index, RAY, 1e9 * RAY);
        Reserve memory r = _canonical(shares, remainderSeed, index);
        uint256 mintBasis = S._lpMintBasis(r.shares, index, r.dust, r.fraction);
        uint256 valueRay = _valueRay(r, index);
        assertGe(mintBasis * RAY, valueRay);
        assertLt(mintBasis * RAY, valueRay + RAY);
        assertGe(mintBasis, _basis(r, index));
    }

    function test_accrue_oneSecondCadenceOverAnHourBooksTheProtocolItsExactShare() public pure {
        Run memory perSecond = _runCadence(1, 150_000);
        Run memory once = _runCadence(HOUR, 150_000);
        uint256 owedRay = _owedRay();

        assertGt(owedRay / RAY, 5000, "an hour of interest on 1,000 USDC at 5% is over 5,000 raw");
        assertLt(owedRay / RAY / HOUR, 2, "each one-second step owes under two raw units");
        _assertSplit(perSecond, owedRay, 150_000, "per-second cadence");
        _assertSplit(once, owedRay, 150_000, "single update");
        assertGt(perSecond.cut, 700, "the protocol books its 15% though no single step owes it a whole unit");
        assertApproxEqAbs(perSecond.cut, once.cut, 1, "the cadence moves the protocol's whole units by one at most");
        assertApproxEqAbs(
            (perSecond.L - SEASONED_L) * USDC_SUPPLY,
            (once.L - SEASONED_L) * USDC_SUPPLY,
            (HOUR + 1) * USDC_SUPPLY,
            "the cadence moves the suppliers' credit by the step dust only"
        );
    }

    function test_accrue_everyCadenceAndFeeBooksTheProtocolItsExactShare() public view {
        uint256[3] memory fees = [uint256(0), 150_000, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS];
        uint256[4] memory steps = [uint256(1), 12, 60, HOUR];
        uint256 owedRay = _owedRay();
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 4; ++j) {
                Run memory r = _runCadence(steps[j], fees[i]);
                string memory label = string.concat("fee ", vm.toString(fees[i]), " pips, step ", vm.toString(steps[j]));
                _assertSplit(r, owedRay, fees[i], label);
                if (fees[i] == 0) {
                    assertEq(r.cut, 0, string.concat(label, ": a zero fee books nothing"));
                    assertEq(r.carry, SEASONED_CARRY, string.concat(label, ": a zero fee leaves the carry"));
                }
            }
        }
    }

    function test_accrue_feeAtTheCapLeavesTheSuppliersTheirExactShare() public pure {
        uint256 cap = FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS;
        Run memory perSecond = _runCadence(1, cap);
        Run memory once = _runCadence(HOUR, cap);
        uint256 owedRay = _owedRay();

        _assertSplit(perSecond, owedRay, cap, "per-second cadence at the cap");
        _assertSplit(once, owedRay, cap, "single update at the cap");
        assertApproxEqAbs(perSecond.cut, once.cut, 1, "the cap is booked whole at one-second cadence too");
        assertApproxEqAbs(perSecond.L, once.L, HOUR + 1, "and the suppliers keep the same tenth");
    }

    function test_accrue_wholeFeeBooksEveryOwedUnitToTheProtocol() public pure {
        uint256 mNew = SEASONED_M + 3 * FIVE_PERCENT_PER_SECOND + 11;
        (uint256 newL, uint256 cut, uint256 carry) =
            SupplyIndex._accrueSupplyIndex(SEASONED_L, SEASONED_M, mNew, USDC_DEBT, USDC_SUPPLY, PIPS, SEASONED_CARRY);
        uint256 owedRay = USDC_DEBT * (mNew - SEASONED_M);
        uint256 booked = cut * CUT_FRACTION_SCALE + carry - SEASONED_CARRY;

        assertEq(newL, SEASONED_L, "a whole fee leaves the suppliers nothing");
        assertLe(booked * CARRY_UNIT, owedRay, "the protocol never books past the owed interest");
        assertGt((booked + 1) * CARRY_UNIT, owedRay, "the protocol books every owed unit to a carry unit");
    }

    function test_accrue_aCarryOneUnitShortTurnsASubUnitShareIntoAWholeUnit() public pure {
        uint256 deltaM = 5e17 + 13;
        (uint256 newL, uint256 cut, uint256 carry) = SupplyIndex._accrueSupplyIndex(
            SEASONED_L, SEASONED_M, SEASONED_M + deltaM, USDC_DEBT, USDC_SUPPLY, 150_000, CUT_FRACTION_SCALE - 1
        );
        uint256 owedRay = USDC_DEBT * deltaM;
        uint256 booked = cut * CUT_FRACTION_SCALE + carry - (CUT_FRACTION_SCALE - 1);

        assertLt(owedRay, RAY, "the step owes under one raw unit");
        assertEq(cut, 1, "the carried remainder completes a whole unit");
        assertLt(carry, CUT_FRACTION_SCALE, "the rest is carried");
        assertLe(booked * CARRY_UNIT * PIPS, owedRay * 150_000, "the step books no more than its share");
        assertGt((booked + 1) * CARRY_UNIT * PIPS, owedRay * 150_000, "the step books its share to a carry unit");
        assertGt(newL, SEASONED_L, "the suppliers are credited their share of the sub-unit step");
    }

    function testFuzz_accrue_splittingAMultiplierMoveBooksTheProtocolTheSameShare(
        uint256 seed,
        uint256 scaledBorrow,
        uint256 tss,
        uint256 totalMove,
        uint24 feePips,
        uint256 carry
    ) public pure {
        scaledBorrow = bound(scaledBorrow, 1, 1e30);
        tss = bound(tss, 1, 1e36);
        totalMove = bound(totalMove, 1, 1e33);
        feePips = uint24(bound(feePips, 0, PIPS));
        carry = bound(carry, 0, CUT_FRACTION_SCALE - 1);
        uint256 k = 1 + seed % 48;

        Run memory once = Run({ L: SEASONED_L, cut: 0, carry: 0, steps: 1 });
        (once.L, once.cut, once.carry) = SupplyIndex._accrueSupplyIndex(
            SEASONED_L, SEASONED_M, SEASONED_M + totalMove, scaledBorrow, tss, feePips, carry
        );
        Run memory split = Run({ L: SEASONED_L, cut: 0, carry: carry, steps: k });
        uint256 m = SEASONED_M;
        for (uint256 i; i < k; ++i) {
            uint256 mNext = i + 1 == k
                ? SEASONED_M + totalMove
                : m + (SEASONED_M + totalMove - m).fullMulDiv(uint256(keccak256(abi.encode(seed, i))) % BPS, BPS * 2);
            uint256 stepCut;
            (split.L, stepCut, split.carry) =
                SupplyIndex._accrueSupplyIndex(split.L, m, mNext, scaledBorrow, tss, feePips, split.carry);
            split.cut += stepCut;
            m = mNext;
        }
        uint256 owedRay = scaledBorrow * totalMove;
        uint256 bookedOnce = once.cut * CUT_FRACTION_SCALE + once.carry - carry;
        uint256 bookedSplit = split.cut * CUT_FRACTION_SCALE + split.carry - carry;

        assertLe(bookedOnce * CARRY_UNIT * PIPS, owedRay * feePips, "once: never past the protocol's exact share");
        assertLe(bookedSplit, bookedOnce, "split: never past what one step books");
        assertLt(bookedOnce - bookedSplit, k, "split: under one carry unit short per step");
        assertApproxEqAbs(split.cut, once.cut, 1, "the split books the same whole units, to one");
        assertLe(split.L, once.L, "split: never credits past one step");
        assertLt(once.L - split.L, k, "split: under one index unit short per step");
        assertLe((split.L - SEASONED_L) * tss + bookedSplit * CARRY_UNIT, owedRay, "split: never past the owed");
        if (feePips == 0) {
            assertEq(split.cut + once.cut, 0, "zero fee: nothing booked");
            assertEq(split.carry, carry, "zero fee: the carry waits");
        }
    }

    function testFuzz_accrue_productionExtremesNeverWrapAndStayInsideTheExactShares(
        uint256 L,
        uint256 deltaM,
        uint256 scaledBorrow,
        uint256 tss,
        uint24 feePips,
        uint256 carry
    ) public pure {
        scaledBorrow = bound(scaledBorrow, 1, type(uint128).max);
        deltaM = bound(deltaM, 1, State.MAX_INTEREST_MULTIPLIER - RAY);
        uint256 minTss = scaledBorrow.fullMulDiv(deltaM, 1 << 230) + 1;
        tss = bound(tss, minTss, FixedPointMathLib.max(minTss, type(uint128).max));
        L = bound(L, RAY, 1 << 250);
        feePips = uint24(bound(feePips, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS));
        carry = bound(carry, 0, CUT_FRACTION_SCALE - 1);

        (uint256 newL, uint256 cut, uint256 carryOut) =
            SupplyIndex._accrueSupplyIndex(L, RAY, RAY + deltaM, scaledBorrow, tss, feePips, carry);

        uint256 wholeShare = scaledBorrow.fullMulDiv(deltaM * feePips, RAY * PIPS);
        assertGe(newL, L, "the index never wraps below where it was");
        assertLt(carryOut, CUT_FRACTION_SCALE, "the carry stays under one raw unit");
        assertLe(newL - L, scaledBorrow.fullMulDiv(deltaM, tss), "the per-share credit never exceeds the owed");
        assertGe(cut, wholeShare, "the protocol books at least the whole units of its share");
        assertLe(cut, wholeShare + 1, "and at most the one unit its carry completes");
    }

    function testFuzz_accrue_tinyShareSupplyIsCreditedItsExactShare(
        uint256 scaledBorrow,
        uint256 deltaM,
        uint8 tssSeed,
        uint24 feePips
    ) public pure {
        scaledBorrow = bound(scaledBorrow, 1, 1e24);
        deltaM = bound(deltaM, 1, 1e24);
        uint256 tss = 1 + uint256(tssSeed) % 7;
        feePips = uint24(bound(feePips, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS));

        (uint256 newL,,) = SupplyIndex._accrueSupplyIndex(
            SEASONED_L, SEASONED_M, SEASONED_M + deltaM, scaledBorrow, tss, feePips, SEASONED_CARRY
        );

        uint256 supplierRay = scaledBorrow * deltaM * (PIPS - feePips);
        uint256 creditRay = (newL - SEASONED_L) * tss;
        assertLe(creditRay * PIPS, supplierRay, "a tiny supply is never credited past its share");
        assertGt((creditRay + tss) * PIPS, supplierRay, "a tiny supply loses under one index unit");
    }

    function test_accrue_zeroShareSupplyMovesNoIndexAndStillBooksTheProtocolShare() public pure {
        uint256 mNew = SEASONED_M + 977 * FIVE_PERCENT_PER_SECOND + 3;
        (uint256 newL, uint256 cut, uint256 carry) =
            SupplyIndex._accrueSupplyIndex(SEASONED_L, SEASONED_M, mNew, USDC_DEBT, 0, 150_000, SEASONED_CARRY);
        (uint256 suppliedL, uint256 suppliedCut, uint256 suppliedCarry) = SupplyIndex._accrueSupplyIndex(
            SEASONED_L, SEASONED_M, mNew, USDC_DEBT, USDC_SUPPLY, 150_000, SEASONED_CARRY
        );

        assertEq(newL, SEASONED_L, "no share holder: the index stays");
        assertGt(cut, 0, "the protocol still books its share");
        assertEq(cut, suppliedCut, "the booked units do not depend on the share supply");
        assertEq(carry, suppliedCarry, "nor does the carry");
        assertGt(suppliedL, SEASONED_L, "with share holders the same step moves the index");
    }

    function testFuzz_supplierUnpaidInterest_neverDropsAcrossAnAccrualStep(
        uint256 scaledBorrow,
        uint256 m,
        uint256 deltaM,
        uint256 totalBorrowed,
        uint256 unrealizedCut,
        uint256 carry,
        uint24 feePips
    ) public pure {
        scaledBorrow = bound(scaledBorrow, 1, 1e30);
        m = bound(m, RAY, 1e6 * RAY);
        deltaM = bound(deltaM, 0, 1e3 * RAY);
        totalBorrowed = bound(totalBorrowed, 0, scaledBorrow.fullMulDiv(m, RAY));
        unrealizedCut = bound(unrealizedCut, 0, 1e30);
        carry = bound(carry, 0, CUT_FRACTION_SCALE - 1);
        feePips = uint24(bound(feePips, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS));

        uint256 before = SupplyIndex._supplierUnpaidInterest(scaledBorrow, m, totalBorrowed, unrealizedCut, carry);
        (, uint256 cut, uint256 carryOut) =
            SupplyIndex._accrueSupplyIndex(SEASONED_L, m, m + deltaM, scaledBorrow, USDC_SUPPLY, feePips, carry);
        uint256 afterStep = SupplyIndex._supplierUnpaidInterest(
            scaledBorrow, m + deltaM, totalBorrowed, unrealizedCut + cut, carryOut
        );

        assertGe(afterStep, before, "an accrual step never lowers the supplier receivable");
    }

    function testFuzz_supplierUnpaidInterest_isTheUnpaidInterestNetOfTheProtocolsWholeAndCarriedShare(
        uint256 scaledBorrow,
        uint256 m,
        uint256 totalBorrowed,
        uint256 unrealizedCut,
        uint256 carry
    ) public pure {
        scaledBorrow = bound(scaledBorrow, 0, 1e30);
        m = bound(m, RAY, 1e6 * RAY);
        totalBorrowed = bound(totalBorrowed, 0, 1e36);
        unrealizedCut = bound(unrealizedCut, 0, 1e30);
        carry = bound(carry, 0, CUT_FRACTION_SCALE - 1);

        uint256 receivable = SupplyIndex._supplierUnpaidInterest(scaledBorrow, m, totalBorrowed, unrealizedCut, carry);

        uint256 owedRay = scaledBorrow * m;
        uint256 claimedRay = (totalBorrowed + unrealizedCut) * RAY + carry * CARRY_UNIT;
        if (receivable > 0) {
            assertLe(receivable * RAY + claimedRay, owedRay, "the receivable never counts the protocol's share");
        }
        assertGt((receivable + 1) * RAY + claimedRay, owedRay, "the receivable is short by under one raw unit");
    }

    function test_supplierUnpaidInterest_aCarryCompletingAUnitLeavesTheReceivableWhole() public pure {
        uint256 debt = 1_000_000_011;
        uint256 deltaM = 1e17;
        uint256 unrealizedCut = 1_000_003;
        uint256 carry = CUT_FRACTION_SCALE - 1;

        uint256 before = SupplyIndex._supplierUnpaidInterest(debt, SEASONED_M, debt, unrealizedCut, carry);
        (, uint256 cut, uint256 carryOut) = SupplyIndex._accrueSupplyIndex(
            SEASONED_L, SEASONED_M, SEASONED_M + deltaM, debt, USDC_SUPPLY, 150_000, carry
        );
        uint256 afterStep =
            SupplyIndex._supplierUnpaidInterest(debt, SEASONED_M + deltaM, debt, unrealizedCut + cut, carryOut);

        assertEq(
            debt.fullMulDiv(SEASONED_M + deltaM, RAY),
            debt.fullMulDiv(SEASONED_M, RAY),
            "setup: the gross unpaid interest gains no whole unit"
        );
        assertEq(cut, 1, "setup: while the protocol books one");
        assertGt(before, 0, "setup: a live receivable");
        assertGe(afterStep, before, "the receivable had already netted that unit out of the carry");
    }

    function _runCadence(uint256 step, uint256 feePips) internal pure returns (Run memory r_) {
        r_.L = SEASONED_L;
        r_.carry = SEASONED_CARRY;
        uint256 m = SEASONED_M;
        for (uint256 t = step; t <= HOUR; t += step) {
            uint256 mNext = _multiplierAt(t);
            uint256 stepCut;
            (r_.L, stepCut, r_.carry) =
                SupplyIndex._accrueSupplyIndex(r_.L, m, mNext, USDC_DEBT, USDC_SUPPLY, feePips, r_.carry);
            r_.cut += stepCut;
            m = mNext;
            ++r_.steps;
        }
    }

    function _multiplierAt(uint256 t) internal pure returns (uint256 m_) {
        m_ = SEASONED_M + t * FIVE_PERCENT_PER_SECOND + (t * t * 7919) % 1_000_003;
    }

    function _owedRay() internal pure returns (uint256 owedRay_) {
        owedRay_ = USDC_DEBT * (_multiplierAt(HOUR) - SEASONED_M);
    }

    function _assertSplit(Run memory r, uint256 owedRay, uint256 feePips, string memory label) internal pure {
        uint256 booked = r.cut * CUT_FRACTION_SCALE + r.carry - SEASONED_CARRY;
        uint256 creditRay = (r.L - SEASONED_L) * USDC_SUPPLY;
        assertLe(
            booked * CARRY_UNIT * PIPS,
            owedRay * feePips,
            string.concat(label, ": the protocol never books past its exact share")
        );
        assertGt(
            (booked + r.steps) * CARRY_UNIT * PIPS,
            owedRay * feePips,
            string.concat(label, ": the protocol is short by under one carry unit per step")
        );
        assertApproxEqAbs(
            r.cut,
            owedRay * feePips / (RAY * PIPS),
            1,
            string.concat(label, ": the protocol books the whole units of its exact share, to one")
        );
        assertLe(
            creditRay * PIPS,
            owedRay * (PIPS - feePips),
            string.concat(label, ": the suppliers are never credited past their exact share")
        );
        assertGt(
            (creditRay + r.steps * USDC_SUPPLY) * PIPS,
            owedRay * (PIPS - feePips),
            string.concat(label, ": the suppliers are short by under one index unit per step")
        );
        assertLe(
            creditRay + booked * CARRY_UNIT,
            owedRay,
            string.concat(label, ": credited + booked never exceeds the owed interest")
        );
    }

    function _step() internal pure returns (uint256) {
        return INTEREST.fullMulDiv(RAY, TOTAL_SHARES);
    }

    function _paid(uint256 lentStep, uint256 credit) internal pure returns (uint256 reservePaid, uint256 lentPaid) {
        reservePaid = RESERVE_SHARES.fullMulDiv(lentStep, RAY) + credit;
        lentPaid = LENT_SHARES.fullMulDiv(lentStep, RAY);
    }

    function test_capLentAccrual_keepsTheStepWhileTheLentFitsTheBudget() public pure {
        (uint256 lentStep, uint256 credit, uint256 fraction) =
            S._capLentAccrual(_step(), RESERVE_SHARES, TOTAL_SHARES, LENT_TOTAL, LENT_TOTAL);
        assertEq(lentStep, _step());
        assertEq(credit, 0);
        assertEq(fraction, 0);
    }

    function test_capLentAccrual_sharesTheStepBetweenTheReserveAndTheBudgetedLentShares() public pure {
        (uint256 lentStep, uint256 credit,) =
            S._capLentAccrual(_step(), RESERVE_SHARES, TOTAL_SHARES, 1000e18, LENT_TOTAL);
        (uint256 reservePaid, uint256 lentPaid) = _paid(lentStep, credit);
        assertApproxEqAbs(reservePaid, 50e18, 1e6, "the reserve takes half");
        assertApproxEqAbs(lentPaid, 50e18, 1e6, "the lent shares take the budget's half");
        assertLe(reservePaid + lentPaid, INTEREST, "never more than the step");
        assertEq(lentStep, _step().fullMulDiv(TOTAL_SHARES, 2000e18) / 1000, "the lent step");
    }

    function test_capLentAccrual_weighsTheLentSharesByTheBudgetOverTheLentTotal() public pure {
        (uint256 lentStep, uint256 credit,) =
            S._capLentAccrual(_step(), RESERVE_SHARES, TOTAL_SHARES, 3000e18, LENT_TOTAL);
        (uint256 reservePaid, uint256 lentPaid) = _paid(lentStep, credit);
        assertApproxEqAbs(reservePaid, 25e18, 1e6, "1000 of 4000 counted shares");
        assertApproxEqAbs(lentPaid, 75e18, 1e6, "3000 of 4000 counted shares");
    }

    function test_capLentAccrual_zeroBudgetCreditsTheWholeStepToTheReserve() public pure {
        (uint256 lentStep, uint256 credit,) = S._capLentAccrual(_step(), RESERVE_SHARES, TOTAL_SHARES, 0, LENT_TOTAL);
        assertEq(lentStep, 0, "the index stays");
        assertApproxEqAbs(credit, INTEREST, 1e6, "the reserve takes the step");
        assertLe(credit, INTEREST);
    }

    function test_capLentAccrual_keepsTheStepWithoutAReserveShare() public pure {
        (uint256 lentStep, uint256 credit, uint256 fraction) =
            S._capLentAccrual(_step(), 0, LENT_SHARES, 1000e18, LENT_TOTAL);
        assertEq(lentStep, _step());
        assertEq(credit, 0);
        assertEq(fraction, 0);
    }

    function testFuzz_capLentAccrual_neverPaysMoreThanTheStepNorALentShareMoreThanUncapped(
        uint128 totalSupplyShares,
        uint128 reserveShares,
        uint128 interest,
        uint128 lentTotal,
        uint128 lendBudget
    ) public pure {
        totalSupplyShares = uint128(bound(totalSupplyShares, 1, type(uint128).max));
        reserveShares = uint128(bound(reserveShares, 0, totalSupplyShares));
        lentTotal = uint128(bound(lentTotal, 1, type(uint128).max));
        uint256 step = uint256(interest).fullMulDiv(RAY, totalSupplyShares);
        (uint256 lentStep, uint256 credit, uint256 fraction) =
            S._capLentAccrual(step, reserveShares, totalSupplyShares, lendBudget, lentTotal);
        assertLe(lentStep, step, "a lent share never takes more than its uncapped step");
        assertLt(fraction, RAY);
        assertLe(
            uint256(totalSupplyShares).fullMulDiv(lentStep, RAY) + credit,
            uint256(totalSupplyShares).fullMulDivUp(step, RAY),
            "the index step and the reserve credit never top the step"
        );
        if (lentTotal <= lendBudget) {
            assertEq(lentStep, step, "the step is kept within the budget");
            assertEq(credit, 0);
        }
    }
}
