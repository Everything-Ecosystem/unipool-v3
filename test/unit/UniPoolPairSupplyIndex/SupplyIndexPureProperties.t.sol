// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/StdError.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPairSupplyIndex as S } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";

contract SupplyIndexPurePropertiesCaller {
    function accrue(uint256 L, uint256 mOld, uint256 mNew, uint256 scaledBorrow)
        external
        pure
        returns (uint256 newL_, uint256 cut_, uint256 carry_)
    {
        (newL_, cut_, carry_) = S._accrueSupplyIndex(L, mOld, mNew, scaledBorrow, 1e24, 150_000, 7919);
    }

    function scaledDebt(uint256 principal, uint256 mNow) external pure returns (uint256 scaledDebt_) {
        scaledDebt_ = S._scaledDebt(principal, mNow);
    }

    function toShares(uint256 amount, uint256 L) external pure returns (uint256 shares_) {
        shares_ = S._toShares(amount, L);
    }
}

contract SupplyIndexPurePropertiesTest is Test {
    uint256 internal constant RAY = 1e27;

    struct Reserve {
        uint256 shares;
        uint256 dust;
        uint256 fraction;
    }

    SupplyIndexPurePropertiesCaller internal caller;

    function setUp() public {
        caller = new SupplyIndexPurePropertiesCaller();
    }

    function _valueRay(Reserve memory r, uint256 index) internal pure returns (uint256 valueRay_) {
        (uint256 basis, uint256 fraction) = S._reserveValue(r.shares, index, r.dust, r.fraction);
        valueRay_ = basis * RAY + fraction;
    }

    function _inflow(Reserve memory r, uint256 amount, uint256 index) internal pure {
        (uint256 minted, uint256 dust, uint256 fraction) = S._foldReserveInflow(amount, 0, r.dust, r.fraction, index);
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

    function _assertExact(Reserve memory r, uint256 index, uint256 expectedRay) internal pure {
        assertEq(_valueRay(r, index), expectedRay, "the reserve value is exactly the flows plus the credited interest");
        assertLe(
            S._lpPricingBasis(r.shares, index, r.dust, r.fraction) * RAY,
            expectedRay,
            "the basis never reads above the value"
        );
        assertLt(r.fraction, RAY, "the banked fraction stays under one raw unit");
        assertLt(r.dust * RAY + r.fraction, index, "the banked remainder stays under one share");
    }

    function test_accrueSupplyIndex_multiplierDecreaseRevertsWithAnArithmeticPanic() public {
        vm.expectRevert(stdError.arithmeticError);
        caller.accrue(2 * RAY, RAY + 5, RAY + 4, 1e24);
    }

    function test_accrueSupplyIndex_multiplierDecreaseRevertsEvenWithoutScaledDebt() public {
        vm.expectRevert(stdError.arithmeticError);
        caller.accrue(2 * RAY, 3 * RAY, RAY, 0);
    }

    function test_accrueSupplyIndex_unmovedMultiplierReturnsTheIndexAndTheCarryUntouched() public pure {
        (uint256 newL, uint256 cut, uint256 carry) =
            S._accrueSupplyIndex(3 * RAY + 7, 2 * RAY, 2 * RAY, 1e24, 1e24, 150_000, 7919);
        assertEq(newL, 3 * RAY + 7, "the index does not move");
        assertEq(cut, 0, "the protocol books nothing");
        assertEq(carry, 7919, "the carry waits for the next interest");
    }

    function test_accrueSupplyIndex_noScaledDebtReturnsTheIndexAndTheCarryUntouched() public pure {
        (uint256 newL, uint256 cut, uint256 carry) =
            S._accrueSupplyIndex(3 * RAY + 7, RAY, 2 * RAY, 0, 1e24, 150_000, 7919);
        assertEq(newL, 3 * RAY + 7, "the index does not move");
        assertEq(cut, 0, "the protocol books nothing");
        assertEq(carry, 7919, "the carry waits for the next interest");

        (newL, cut, carry) = S._accrueSupplyIndex(3 * RAY + 7, RAY, 2 * RAY, 0, 0, 150_000, 7919);
        assertEq(newL, 3 * RAY + 7, "nor without supply shares");
        assertEq(cut, 0);
        assertEq(carry, 7919);
    }

    function test_decomposeClaim_pricingReserveAboveTheShareClaimPaysThePrincipalAndNoInterest() public pure {
        (uint256 claim, uint256 principal, uint256 interest) = S._decomposeClaim(1, 10, RAY, 13, 2);
        assertEq(claim, 5, "the share claim");
        assertEq(principal, 6, "the pricing-reserve slice tops it");
        assertEq(interest, 0, "the interest leg clamps at zero");
        assertEq(principal + interest, principal, "the burn pays the principal, the larger of the two");
    }

    function test_decomposeClaim_bothLegsRoundDown() public pure {
        (uint256 claim, uint256 principal, uint256 interest) = S._decomposeClaim(2, 7, 11 * RAY / 10, 5, 3);
        assertEq(claim, 4, "7 shares at 1.1 are 7.7, floored to 7, and two thirds of it are 4.67, floored to 4");
        assertEq(principal, 3, "two thirds of 5 are 3.33, floored to 3");
        assertEq(interest, 1, "the wedge");
        assertEq(principal + interest, claim, "the legs sum to the claim");
    }

    function test_decomposeClaim_zeroLpClaimsNothing() public pure {
        (uint256 claim, uint256 principal, uint256 interest) = S._decomposeClaim(0, 7, 11 * RAY / 10, 5, 3);
        assertEq(claim, 0);
        assertEq(principal, 0);
        assertEq(interest, 0);
    }

    function test_foldReserve_sequenceWithIndexGrowthKeepsTheValueExactlyTheFlowsPlusTheCreditedInterest() public pure {
        Reserve memory r;
        uint256 index = RAY + RAY / 7;
        uint256 expectedRay;

        _inflow(r, 1e24 + 13, index);
        expectedRay += (1e24 + 13) * RAY;
        _assertExact(r, index, expectedRay);

        expectedRay += r.shares * 123_456_789_012_345_678_901;
        index += 123_456_789_012_345_678_901;
        _assertExact(r, index, expectedRay);

        _inflow(r, 1e20 + 3, index);
        expectedRay += (1e20 + 3) * RAY;
        _assertExact(r, index, expectedRay);

        _outflow(r, 5e19 + 11, index);
        expectedRay -= (5e19 + 11) * RAY;
        _assertExact(r, index, expectedRay);

        expectedRay += r.shares * (RAY / 3 + 1);
        index += RAY / 3 + 1;
        _assertExact(r, index, expectedRay);

        _inflow(r, 7, index);
        expectedRay += 7 * RAY;
        _assertExact(r, index, expectedRay);

        _outflow(r, 1, index);
        expectedRay -= RAY;
        _assertExact(r, index, expectedRay);

        expectedRay += r.shares;
        index += 1;
        _assertExact(r, index, expectedRay);

        uint256 basis = S._lpPricingBasis(r.shares, index, r.dust, r.fraction);
        _outflow(r, basis, index);
        expectedRay -= basis * RAY;
        _assertExact(r, index, expectedRay);
        assertLt(expectedRay, RAY, "the whole basis out leaves only its sub-unit value");

        _inflow(r, 2e18 + 1, index);
        expectedRay += (2e18 + 1) * RAY;
        _assertExact(r, index, expectedRay);
    }

    function test_toShares_roundTripAtALargeIndexNeverCreditsMoreThanTheAmount() public pure {
        uint256 index = 1e9 * RAY + 123_456_789;
        uint256[5] memory amounts = [uint256(999_999_999), 1e9, 1e9 + 1, 1e30 + 7, uint256(type(uint128).max)];
        for (uint256 i; i < amounts.length; ++i) {
            uint256 shares = S._toShares(amounts[i], index);
            uint256 back = S._toUnderlying(shares, index);
            assertLe(S._priceOfShares(shares, index), amounts[i], "the minted shares cost no more than the amount");
            assertGt(S._priceOfShares(shares + 1, index), amounts[i], "one more share would cost more: the floor");
            assertLe(back, amounts[i], "the round trip never credits more than the amount");
            assertLe(amounts[i] - back, index / RAY + 1, "and forfeits at most one share");
        }
        assertEq(S._toShares(1e9, index), 0, "an amount under one share's value mints nothing");
    }

    function test_aggregateDebt_noScaledDebtIsNoDebtAtAnyMultiplier() public pure {
        assertEq(S._aggregateDebt(0, RAY), 0, "at the reset multiplier");
        assertEq(S._aggregateDebt(0, 1e6 * RAY), 0, "at a grown multiplier");
        assertEq(S._aggregateDebt(0, RAY * RAY), 0, "at the multiplier cap");
    }

    function test_aggregateDebt_nonIntegerProductRoundsUp() public pure {
        assertEq(S._aggregateDebt(7, 11 * RAY / 10), 8, "7.7 owed is 8");
        assertEq(S._aggregateDebt(3, RAY + 1), 4, "a hair above 3 owed is 4");
        assertEq(S._aggregateDebt(10, 11 * RAY / 10), 11, "an integer product is not rounded further");
    }

    function test_scaledDebt_zeroMultiplierRevertsCleanly() public {
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        caller.scaledDebt(1, 0);
    }

    function test_toShares_zeroIndexRevertsCleanly() public {
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        caller.toShares(1, 0);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        caller.toShares(0, 0);
    }
}
