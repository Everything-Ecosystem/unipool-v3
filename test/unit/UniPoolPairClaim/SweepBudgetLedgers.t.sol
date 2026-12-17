// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import {
    SweepBudgetLedgersHarness,
    deploySweepBudgetLedgersHarness
} from "../../harness/SweepBudgetLedgersHarness.t.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../../utils/LPToken.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../../utils/SupplyTokenBeacon.sol";
import { BudgetSeed } from "./SweepBudgets.t.sol";

contract SweepBudgetLedgersTest is Test {
    uint256 internal constant RAY = 1e27;
    uint16 internal constant LEND_BORROW_BPS = 5000;
    uint16 internal constant BORROW_LIMIT_BPS = 5000;
    uint32 internal constant LEND_FACTOR_BPS = 10_000;

    SweepBudgetLedgersHarness internal pair;
    MockERC20 internal token0;

    struct Budgets {
        uint256 dead;
        uint256 lent;
        uint256 surplus;
        uint256 frontable;
        uint256 headroom;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deploySweepBudgetLedgersHarness()), address(this));
        UniPoolFactory factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        token0 = t0;
        t0.mint(address(this), 1000e18);
        t1.mint(address(this), 1000e18);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(t0), address(t1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = SweepBudgetLedgersHarness(address(p));
        pair.setRates(LEND_BORROW_BPS, BORROW_LIMIT_BPS, LEND_FACTOR_BPS);
    }

    function test_sweepBudgets_aSurplusBoundLedgerPaysTheSurplusThenTheDebitedPrincipal() public {
        _set(_borrowedLedger(320e18, 50e18), 1180e18);

        Budgets memory got = _budgets();
        assertEq(got.surplus, 30e18, "surplus: backing plus debt less every claim");
        assertEq(got.lent, 1030e18, "lent budget: backing less the non-lent floor and the senior claims");
        assertEq(got.dead, 100e18, "dead budget: the whole non-lent floor");
        assertEq(got.frontable, 20e18, "front: the supplier receivable binds");
        assertEq(got.headroom, 350e18, "headroom: the side cap less the gross debt");

        assertEq(pair.escrowExitBase(), 30e18, "the pre-debit exit base is min(surplus, lent budget)");
        assertEq(pair.escrowExitBaseAfterDebit(100e18), 130e18, "after 100 of lent principal: min(surplus + 100, lent)");
        assertEq(
            pair.escrowExitBaseAfterDebit(300e18), 330e18, "after all the lent principal: min(surplus + 300, lent)"
        );

        (uint256 escrowBase, uint256 frontable) = pair.separateBudgets();
        assertEq(escrowBase, 330_769_230_769_230_769_231, "order escrow base: its available floor");
        assertEq(got.dead, _min(escrowBase, 100e18), "the dead budget is min(order escrow base, non-lent floor)");
        assertEq(got.frontable, frontable, "the sweep's front is the frontable ceiling");
        assertEq(got.headroom, pair.sideCap() - 300e18, "the sweep's headroom is the side cap less the gross debt");
        assertEq(pair.sweepReceivableRoom(), 20e18, "receivable room: the supplier-net receivable");
        assertTrue(pair.nonLentCancelAdmits(got.dead), "a non-lent cancel takes what the dead budget delivers");
    }

    function test_sweepBudgets_aLedgerShortOfItsClaimsHasNoSurplusAndADeadBudgetUnderItsFloor() public {
        _set(_borrowedLedger(320e18, 50e18), 1140e18);

        Budgets memory got = _budgets();
        assertEq(got.surplus, 0, "no surplus: the claims exceed the assets by 10");
        assertEq(got.lent, 990e18, "lent budget: backing less the non-lent floor and the senior claims");
        assertEq(got.dead, 90e18, "dead budget: the floor less the 10 the side is short");
        assertEq(got.frontable, 20e18, "front: the supplier receivable binds");
        assertEq(got.headroom, 350e18, "headroom: the side cap less the gross debt");

        assertEq(pair.escrowExitBase(), 0, "the exit base is min(surplus, lent budget) = 0");
        (uint256 escrowBase, uint256 frontable) = pair.separateBudgets();
        assertEq(escrowBase, 320_769_230_769_230_769_231, "order escrow base: its available floor less the shortfall");
        assertLt(got.dead, _min(escrowBase, 100e18), "without a surplus the dead budget stays under the order base");
        assertEq(got.frontable, frontable, "the sweep's front is the frontable ceiling");
        assertTrue(pair.nonLentCancelAdmits(got.dead), "a non-lent cancel takes what the dead budget delivers");
    }

    function test_sweepBudgets_pastTheCapTheFloorReservationBindsTheLentBudget() public {
        BudgetSeed memory st;
        st.pricingReserve = 100e18;
        st.totalBorrowed = 200e18;
        st.scaledBorrow = 200e18;
        st.interestMultiplier = uint128(RAY);
        st.protocolFeesAccumulated = 3e18;
        st.fillClaimsOwed = 5e18;
        st.orderBalance = 60e18;
        st.lentOrderTotal = 50e18;
        st.collateralBalance = 20e18;
        _set(st, 100e18);
        assertFalse(pair.capacityGateAdmitsExtraDebt(0), "arrangement: the side is past its cap");

        Budgets memory got = _budgets();
        assertEq(got.surplus, 112e18, "surplus: backing plus debt less every claim");
        assertEq(got.lent, 62e18, "lent budget: the 100 backing less 10 non-lent, 20 collateral, 5 claims, 3 fees");
        assertEq(got.dead, 10e18, "dead budget: the whole non-lent floor");
        assertEq(got.frontable, 0, "no front past the cap");
        assertEq(got.headroom, 0, "no headroom past the cap");

        assertEq(pair.escrowExitBase(), 62e18, "the exit base is min(surplus, lent budget): the lent budget binds");
        assertEq(pair.escrowExitBaseAfterDebit(20e18), 62e18, "after 20 of lent principal: min(surplus + 20, lent)");
        (uint256 escrowBase,) = pair.separateBudgets();
        assertEq(escrowBase, 22e18, "order escrow base: its available floor plus what the other classes leave");
        assertEq(got.dead, _min(escrowBase, 10e18), "the dead budget is min(order escrow base, non-lent floor)");
    }

    function test_sweepBudgets_theFrontStopsAtTheCollectiveWhenTheCollectiveBinds() public {
        _set(_borrowedLedger(400e18, 0), 150e18);

        Budgets memory got = _budgets();
        assertEq(got.lent, 50e18, "lent budget: the 150 backing less the 100 non-lent floor");
        assertEq(got.surplus, 0, "no surplus");
        assertEq(got.dead, 0, "no dead budget without a dead cover");
        assertEq(pair.sweepReceivableRoom(), 100e18, "receivable room: the supplier-net receivable");
        assertEq(got.headroom, 350e18, "headroom: the side cap less the gross debt");
        assertEq(got.frontable, 50e18, "front: the collective binds under the receivable and the headroom");
        (, uint256 frontable) = pair.separateBudgets();
        assertEq(got.frontable, frontable, "the sweep's front is the frontable ceiling");
    }

    function test_freeReserveAfterFills_zeroLegsReproduceTheStoredFreeReserve() public {
        _set(_borrowedLedger(320e18, 50e18), 1180e18);
        assertEq(pair.freeReserve(), 769_230_769_230_769_230_769, "arrangement: the stored free reserve");
        assertEq(pair.freeReserveAfterFills(0, 0, 0), pair.freeReserve(), "borrowed ledger: zero legs project nothing");

        BudgetSeed memory st;
        st.pricingReserve = 100e18;
        st.totalBorrowed = 200e18;
        st.scaledBorrow = 200e18;
        st.interestMultiplier = uint128(RAY);
        st.orderBalance = 60e18;
        st.lentOrderTotal = 50e18;
        _set(st, 100e18);
        assertEq(pair.freeReserveAfterFills(0, 0, 0), 0, "past the cap: no free reserve projected");
        assertEq(pair.freeReserve(), 0, "past the cap: no free reserve stored");

        st.totalBorrowed = 0;
        st.scaledBorrow = 0;
        st.frontedYield = -7e18;
        _set(st, 160e18);
        assertEq(pair.freeReserve(), 100e18, "no debt: the whole reserve is free");
        assertEq(pair.freeReserveAfterFills(0, 0, 0), 100e18, "a credit front projects the stored free reserve");
    }

    function test_freeReserveAfterFills_aLegPastTheFrontCeilingProjectsTheClampedFront() public {
        _set(_borrowedLedger(320e18, 50e18), 1180e18);

        uint256 projected = pair.freeReserveAfterFills(1000e18, 0, 0);
        assertEq(projected, 753_846_153_846_153_846_153, "the front rises to the 20 receivable, not by the 1000 leg");
        assertEq(projected, pair.freeReserveAfterFills(20e18, 0, 0), "any leg past the ceiling projects the ceiling");
        assertLt(projected, pair.freeReserve(), "the projected front is debt the reserve carries");

        (uint256 applied, int256 frontedAfter) = pair.applyFillsThenReadFreeReserve(1000e18, 0, 0);
        assertEq(frontedAfter, 20e18, "the booking clamps at the receivable");
        assertEq(projected, applied, "the projection is the free reserve the booked fills leave");
    }

    function test_freeReserveAfterFills_aLentFillsDebitMovesTheEscrowAttribution() public {
        _set(_borrowedLedger(320e18, 50e18), 1180e18);

        uint256 projected = pair.freeReserveAfterFills(0, 100e18, 100e18);
        assertEq(projected, 750e18, "100 of lent principal filled: the escrow carries 50 of the 300 debt");
        assertLt(projected, pair.freeReserve(), "a smaller lent pool attributes less debt to the escrow");
        assertEq(
            pair.freeReserveAfterFills(0, 50e18, 0), pair.freeReserve(), "non-lent custody alone leaves the attribution"
        );

        (uint256 applied,) = pair.applyFillsThenReadFreeReserve(0, 100e18, 100e18);
        assertEq(projected, applied, "the projection is the free reserve the booked fills leave");
    }

    function testFuzz_freeReserveAfterFills_isTheFreeReserveTheFillsLeave(
        BudgetSeed memory st,
        uint256 balance,
        uint256 growth,
        uint256 custodyDebit,
        uint256 lentPrincipalFilled
    ) public {
        _set(st, bound(balance, 0, type(uint128).max));
        growth = bound(growth, 0, type(uint128).max);
        custodyDebit = bound(custodyDebit, 0, st.orderBalance);
        lentPrincipalFilled = bound(lentPrincipalFilled, 0, st.lentOrderTotal);
        assertEq(pair.freeReserveAfterFills(0, 0, 0), pair.freeReserve(), "zero legs reproduce the stored reader");
        uint256 projected = pair.freeReserveAfterFills(growth, custodyDebit, lentPrincipalFilled);
        (uint256 applied,) = pair.applyFillsThenReadFreeReserve(growth, custodyDebit, lentPrincipalFilled);
        assertEq(projected, applied, "the projection is the free reserve the booked fills leave");
    }

    function _borrowedLedger(uint128 scaledBorrow, uint128 fillClaimsOwed)
        internal
        pure
        returns (BudgetSeed memory st_)
    {
        st_.pricingReserve = 1000e18;
        st_.totalBorrowed = 300e18;
        st_.scaledBorrow = scaledBorrow;
        st_.interestMultiplier = uint128(RAY);
        st_.fillClaimsOwed = fillClaimsOwed;
        st_.orderBalance = 400e18;
        st_.lentOrderTotal = 300e18;
    }

    function _set(BudgetSeed memory st, uint256 balance) internal {
        pair.seed(st);
        deal(address(token0), address(pair), balance);
    }

    function _budgets() internal view returns (Budgets memory b_) {
        (b_.dead, b_.lent, b_.surplus, b_.frontable, b_.headroom) = pair.sweepBudgets();
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256 min_) {
        min_ = a < b ? a : b;
    }
}
