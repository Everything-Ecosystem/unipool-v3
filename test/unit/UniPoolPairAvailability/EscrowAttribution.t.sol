// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairAvailability as Availability } from "../../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";

struct AttributionSeed {
    uint128 totalBorrowed;
    int128 frontedYield;
    uint128 pricingReserve;
    uint128 lentOrderTotal;
    uint128 orderBalance;
    uint128 lentCollatTotal;
    uint128 collateralBalance;
    uint128 supplyBalance;
    uint16 borrowLimitBps;
    uint16 lendBorrowBps;
    uint32 lendFactorBps;
}

contract EscrowAttributionHarness {
    function seed(AttributionSeed memory st) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.borrowLimitBps = st.borrowLimitBps;
        s.lendBorrowBps = st.lendBorrowBps;
        TokenStorage storage t = s.token0;
        t.totalBorrowed = st.totalBorrowed;
        t.frontedYield = st.frontedYield;
        t.pricingReserve = st.pricingReserve;
        t.lentOrderTotal = st.lentOrderTotal;
        t.orderBalance = st.orderBalance;
        t.lentCollatTotal = st.lentCollatTotal;
        t.collateralBalance = st.collateralBalance;
        t.supplyBalance = st.supplyBalance;
        t.lendFactorBps = st.lendFactorBps;
    }

    function escrowAttribution() external view returns (uint256 spill_) {
        spill_ = Availability._escrowAttribution(Utils._getMainStorage().token0);
    }

    function fullFormula() external view returns (uint256 spill_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = s.token0;
        uint256 lentOrderTotal = token.lentOrderTotal;
        uint256 lentCollatTotal = token.lentCollatTotal;
        uint256 supplyBalance = token.supplyBalance;
        spill_ = Availability._calcEscrowAttribution(
            uint256(token.totalBorrowed) + Availability._posFront(token),
            token.pricingReserve,
            s.borrowLimitBps,
            s.lendBorrowBps,
            Availability._calcCountedLent(
                token.pricingReserve, token.lendFactorBps, lentOrderTotal + lentCollatTotal + supplyBalance
            ),
            FixedPointMathLib.min(lentOrderTotal, token.orderBalance)
                + FixedPointMathLib.min(lentCollatTotal, token.collateralBalance) + supplyBalance
        );
    }
}

contract EscrowAttributionTest is Test {
    EscrowAttributionHarness internal harness;

    function setUp() public {
        harness = new EscrowAttributionHarness();
    }

    function _lentSide() internal pure returns (AttributionSeed memory st_) {
        st_.lentOrderTotal = 50e18;
        st_.orderBalance = 50e18;
        st_.lentCollatTotal = 20e18;
        st_.collateralBalance = 30e18;
        st_.supplyBalance = 30e18;
        st_.borrowLimitBps = 8000;
        st_.lendBorrowBps = 9000;
        st_.lendFactorBps = 10_000;
    }

    function test_escrowAttribution_isZeroWithoutDebt() public {
        AttributionSeed memory st = _lentSide();
        harness.seed(st);
        assertEq(harness.escrowAttribution(), 0, "no front");
        st.frontedYield = -5e18;
        harness.seed(st);
        assertEq(harness.escrowAttribution(), 0, "negative front");
        assertEq(harness.fullFormula(), 0, "full formula");
    }

    function test_escrowAttribution_attributesAFrontOnlyDebt() public {
        AttributionSeed memory st = _lentSide();
        st.pricingReserve = 100e18;
        st.frontedYield = 10e18;
        harness.seed(st);
        uint256 spill = harness.escrowAttribution();
        assertEq(spill, harness.fullFormula(), "full formula");
        assertEq(spill, uint256(10e18) * 90e18 / 170e18, "pro-rata share of the front");
    }

    function test_escrowAttribution_weighsTheLentTotalUpToTheLendBudget() public {
        AttributionSeed memory st = _lentSide();
        st.pricingReserve = 100e18;
        st.frontedYield = 10e18;
        st.lendFactorBps = 5000;
        harness.seed(st);
        assertEq(harness.escrowAttribution(), uint256(10e18) * 45e18 / 125e18, "the budget's half of the lent total");
    }

    function testFuzz_escrowAttribution_matchesTheFullFormula(AttributionSeed memory st) public {
        harness.seed(st);
        assertEq(harness.escrowAttribution(), harness.fullFormula());
    }

    function testFuzz_escrowAttribution_matchesTheFullFormulaWithNothingBorrowed(AttributionSeed memory st) public {
        st.totalBorrowed = 0;
        harness.seed(st);
        assertEq(harness.escrowAttribution(), harness.fullFormula());
    }
}
