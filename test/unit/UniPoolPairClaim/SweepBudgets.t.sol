// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { BudgetSeed, SweepBudgetsHarness, deploySweepBudgetsHarness } from "../../harness/SweepBudgetsHarness.t.sol";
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

contract SweepBudgetsTest is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant INT128_MAX = uint256(uint128(type(int128).max));

    SweepBudgetsHarness internal pair;
    MockERC20 internal token0;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deploySweepBudgetsHarness()), address(this));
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
        pair = SweepBudgetsHarness(address(p));
    }

    function _set(BudgetSeed memory st, uint256 balance) internal {
        pair.seed(st);
        deal(address(token0), address(pair), balance);
    }

    function _fundTheSide(BudgetSeed memory st, uint256 balance, bool toASurplus) internal {
        uint256 room = _roomAtAFullBalance(st, toASurplus);
        while (room == 0) {
            _halveTheSide(st);
            room = _roomAtAFullBalance(st, toASurplus);
        }
        uint256 least = FixedPointMathLib.zeroFloorSub(uint256(type(uint128).max) + 1, room);
        deal(address(token0), address(pair), bound(balance, least, type(uint128).max));
    }

    function _roomAtAFullBalance(BudgetSeed memory st, bool toASurplus) internal returns (uint256 room_) {
        _set(st, type(uint128).max);
        (, uint256 lent, uint256 surplus,,) = pair.sweepBudgets();
        room_ = toASurplus ? surplus : lent;
    }

    function _halveTheSide(BudgetSeed memory st) internal pure {
        st.pricingReserve >>= 1;
        st.totalBorrowed >>= 1;
        st.frontedYield >>= 1;
        st.scaledBorrow >>= 1;
        st.unrealizedInterestCut >>= 1;
        st.protocolFeesAccumulated >>= 1;
        st.fillClaimsOwed >>= 1;
        st.orderBalance >>= 1;
        st.lentOrderTotal >>= 1;
        st.collateralBalance >>= 1;
        st.lentCollatTotal >>= 1;
        st.supplyBalance >>= 1;
    }

    function test_sweepBudgets_returnsNoFrontWithoutACollective() public {
        BudgetSeed memory st;
        st.totalBorrowed = 100e18;
        st.scaledBorrow = 101e18;
        st.interestMultiplier = uint128(RAY);
        st.orderBalance = 1000e18;
        _set(st, 1000e18);
        (, uint256 front) = pair.separateBudgets();
        assertEq(front, 0, "the non-lent floor holds the whole balance");
        (uint256 dead, uint256 lent,, uint256 sweepFront, uint256 headroom) = pair.sweepBudgets();
        assertEq(dead, 1000e18, "dead budget");
        assertEq(lent, 0, "lent budget");
        assertEq(sweepFront, 0, "front ceiling");
        assertEq(headroom, 0, "no headroom read without a collective");
    }

    function _lentCancelPasses(uint256 principal, uint256 owed) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        try pair.lentCashCancel(uint128(principal), owed) {
            ok_ = true;
        } catch { }
        vm.revertToState(snap);
    }

    function _assertLentCancelPaysTheFillCashCover(uint256 principal) internal {
        (, uint256 lent, uint256 surplus,,) = pair.sweepBudgets();
        uint256 cover = FixedPointMathLib.min(lent, principal + surplus);
        if (cover < principal) return;
        assertTrue(_lentCancelPasses(principal, cover), "the lent cash cancel refuses what the fill's budgets pay");
        if (pair.frontCeilingAfterDebit(uint128(principal)) != 0) return;
        assertFalse(
            _lentCancelPasses(principal, cover + 1), "the lent cash cancel pays past the fill's cash cover unfronted"
        );
    }

    function testFuzz_sweepBudgets_frontAndHeadroomAreTheExitGates(BudgetSeed memory st, uint256 balance) public {
        _set(st, bound(balance, 0, type(uint128).max));
        (, uint256 front) = pair.separateBudgets();
        (, uint256 lent,, uint256 sweepFront, uint256 headroom) = pair.sweepBudgets();
        assertEq(sweepFront, lent == 0 ? 0 : front, "front ceiling");
        assertLe(sweepFront, lent, "the front never exceeds the collective");
        if (lent == 0 || !pair.capacityGateAdmitsExtraDebt(0)) {
            assertEq(headroom, 0, "no headroom without a collective or past the cap");
            return;
        }
        if (uint256(st.totalBorrowed) + headroom >= type(uint128).max) return;
        assertTrue(pair.capacityGateAdmitsExtraDebt(uint128(headroom)), "the capacity gate refuses the headroom");
        assertFalse(
            pair.capacityGateAdmitsExtraDebt(uint128(headroom + 1)), "the capacity gate admits debt past the headroom"
        );
    }

    function testFuzz_sweepBudgets_receivableRoomIsWhereTheFillBookingClamps(BudgetSeed memory st, uint256 balance)
        public
    {
        _set(st, bound(balance, 0, type(uint128).max));
        (, uint256 lent,, uint256 sweepFront, uint256 headroom) = pair.sweepBudgets();
        uint256 room = pair.sweepReceivableRoom();
        if (lent == 0) {
            assertEq(room, 0, "no receivable room read without a collective");
            return;
        }
        uint256 rise = room < headroom ? room : headroom;
        assertEq(sweepFront, rise < lent ? rise : lent, "the front ceiling is the least of the three rooms");
        uint256 ledger = st.frontedYield < 0 ? uint256(-int256(st.frontedYield)) : uint256(int256(st.frontedYield));
        uint256 domainRoom = FixedPointMathLib.zeroFloorSub(INT128_MAX, ledger);
        assertEq(
            pair.projectedRise(type(uint128).max),
            rise < domainRoom ? rise : domainRoom,
            "a booking rises by the receivable and headroom rooms up to the ledger domain edge"
        );
    }

    function test_sweepBudgets_aBookingPastALargePrepaidCreditStopsAtTheLedgerDomainEdge() public {
        BudgetSeed memory st = _largePrepaidCreditSide();
        _assertTheBookingStopsAtTheLedgerDomainEdge(st);
        st.orderBalance = st.lentOrderTotal;
        _assertTheBookingStopsAtTheLedgerDomainEdge(st);
    }

    function _largePrepaidCreditSide() internal pure returns (BudgetSeed memory st_) {
        st_ = BudgetSeed({
            pricingReserve: 54_811_745_092_246_804_241_507_997_240_062_322_441,
            totalBorrowed: 1_807_055_318_808_344_273_702_105_036_359,
            frontedYield: -134_903_009_547_028_136_110_960_861_616_087_823_945,
            scaledBorrow: 340_282_346_938_209_271_497_462_185_126_863_161_499,
            interestMultiplier: 21_353_897_569_140_025_974_535_352_735_287,
            interestCutFraction: 4_722_305_921_294_103_103_235,
            unrealizedInterestCut: 4_611_686_293_994_618_039_568,
            protocolFeesAccumulated: 1_071_284_818_442_749_668_355_500_864_951,
            fillClaimsOwed: 45_419,
            orderBalance: 12_795_694_153_563_633_614_853_802_212,
            lentOrderTotal: 297_171_052_787_833_590_921_512_153_571_954_747,
            collateralBalance: 6_260_621,
            lentCollatTotal: 130_256,
            supplyBalance: 1
        });
    }

    function _assertTheBookingStopsAtTheLedgerDomainEdge(BudgetSeed memory st) internal {
        _set(st, type(uint128).max);
        (, uint256 lent, uint256 surplus,, uint256 headroom) = pair.sweepBudgets();
        uint256 credit = uint256(-int256(st.frontedYield));
        assertGe(surplus, credit, "the side is short of its prepaid credit");
        assertGt(lent, 0, "the side holds no lent collective");
        uint256 room = pair.sweepReceivableRoom();
        uint256 rise = room < headroom ? room : headroom;
        uint256 edge = INT128_MAX - credit;
        assertGt(rise, edge, "the rooms stop the booking before the ledger domain edge");
        assertEq(
            pair.projectedRise(type(uint128).max), edge, "a booking past a large credit stops at the ledger domain edge"
        );
        assertEq(pair.projectedRise(INT128_MAX), edge, "a leg past int128.max books as int128.max");
        assertEq(pair.projectedRise(INT128_MAX - 1), edge - 1, "below the edge the booking follows the leg to the wei");
    }

    function testFuzz_sweepBudgets_passBookingIsTheLedgerBookingAfterThePrincipalLeaves(
        BudgetSeed memory st,
        uint256 balance,
        uint256 principalSeed,
        uint256 growth
    ) public {
        _fundTheSide(st, balance, false);
        (, uint256 lent,,,) = pair.sweepBudgets();
        assertGt(lent, 0, "the funded side holds no lent collective");
        uint256 principal =
            bound(principalSeed, 0, st.lentOrderTotal < st.orderBalance ? st.lentOrderTotal : st.orderBalance);
        uint256 pos = st.frontedYield > 0 ? uint256(uint128(st.frontedYield)) : 0;
        growth = bound(growth, 0, INT128_MAX - pos);
        (uint256 booked, uint256 rise, int256 ledgerBooked, uint256 ledgerRise) =
            pair.passBookingAfter(uint128(principal), growth);
        assertEq(int256(booked), ledgerBooked, "the pass books what the ledger books after the principal leaves");
        assertEq(rise, ledgerRise, "the pass raises the positive front as the ledger does");
    }

    function testFuzz_sweepBudgets_deadBudgetIsTheNonLentFloorTheOrderBaseCovers(BudgetSeed memory st, uint256 balance)
        public
    {
        _set(st, bound(balance, 0, type(uint128).max));
        (uint256 dead,, uint256 surplus,,) = pair.sweepBudgets();
        uint256 book = st.orderBalance > st.lentOrderTotal ? uint256(st.orderBalance) - st.lentOrderTotal : 0;
        assertLe(dead, book, "the dead budget delivers past the non-lent book");
        assertTrue(pair.nonLentCancelAdmits(dead), "the non-lent cancel refuses what the dead budget delivers");
        if (surplus > 0 && dead < book) {
            assertFalse(pair.nonLentCancelAdmits(dead + 1), "the non-lent cancel pays past the dead budget");
        }
    }

    function testFuzz_sweepBudgets_exitBaseIsTheSmallerOfSurplusAndCollective(BudgetSeed memory st, uint256 balance)
        public
    {
        _set(st, bound(balance, 0, type(uint128).max));
        _assertLentCancelPaysTheFillCashCover(0);
    }

    function testFuzz_sweepBudgets_lentFillGetsTheLentCancelPostDebitBase(
        BudgetSeed memory st,
        uint256 balance,
        uint256 principal
    ) public {
        _fundTheSide(st, balance, true);
        (,, uint256 surplus,,) = pair.sweepBudgets();
        assertGt(surplus, 0, "the funded side is short");
        uint256 lendable = st.lentOrderTotal < st.orderBalance ? st.lentOrderTotal : st.orderBalance;
        principal = bound(principal, 0, lendable);
        _assertLentCancelPaysTheFillCashCover(principal);
    }

    function _setRates(uint256 seed) internal {
        uint16[6] memory rates = [uint16(1), 7, 3333, 9000, 9999, 10_000];
        pair.setRates(rates[seed % 6], uint16(bound(seed >> 8, 0, 10_000)), uint32(bound(seed >> 24, 0, 40_000)));
    }

    function testFuzz_sweepBudgets_passHeadroomAfterAnExitIsTheSideCapsToTheWei(
        BudgetSeed memory st,
        uint256 balance,
        uint256 rateSeed,
        uint256 principalSeed
    ) public {
        _set(st, bound(balance, 0, type(uint128).max));
        _setRates(rateSeed);
        uint256 principal = bound(principalSeed, 0, st.lentOrderTotal);
        (uint256 pass, uint256 cap) = pair.passHeadroomAfter(uint128(principal));
        assertEq(pass, cap, "the pass's headroom after an exit is not the side cap's");
    }

    function testFuzz_sweepBudgets_passExitRoomIsTheLargestCountedPrincipalTheGateAdmits(
        BudgetSeed memory st,
        uint256 balance,
        uint256 rateSeed
    ) public {
        _set(st, bound(balance, 0, type(uint128).max));
        _setRates(rateSeed);
        _boundDebtUnderTheCap(st);
        assertTrue(pair.capacityGateAdmitsExtraDebt(0), "the bounded side sits past its cap");
        (uint256 room, uint256 counted, uint256 uncounted) = pair.passExitRoom();
        assertLe(room, counted, "the room passes the counted lent");
        assertTrue(pair.withinCapAfter(room + uncounted), "the exit gate refuses the room");
        if (room < counted) {
            assertFalse(pair.withinCapAfter(room + uncounted + 1), "the exit gate admits past the room");
        }
    }

    function _boundDebtUnderTheCap(BudgetSeed memory st) internal {
        uint256 cap = pair.sideCap();
        int256 frontCeiling = int256(FixedPointMathLib.min(cap, INT128_MAX));
        st.frontedYield = int128(bound(int256(st.frontedYield), type(int128).min, frontCeiling));
        uint256 pos = st.frontedYield > 0 ? uint256(uint128(st.frontedYield)) : 0;
        st.totalBorrowed = uint128(bound(st.totalBorrowed, 0, FixedPointMathLib.min(cap - pos, type(uint128).max)));
        pair.seed(st);
    }
}
