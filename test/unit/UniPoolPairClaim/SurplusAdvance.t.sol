// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { LiquidationResult, TickGrid, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLiquidateCommit as LiquidateCommit } from "../../../src/libraries/UniPoolPairLiquidateCommit.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import {
    AdvanceSeed,
    SurplusAdvanceUnitHarness,
    deploySurplusAdvanceUnitHarness
} from "../../harness/SurplusAdvanceUnitHarness.t.sol";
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

contract SurplusAdvanceWriteDownHarness {
    function seed(TickGrid grid, AdvanceSeed memory st) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.tickGrid = grid;
        for (uint256 i; i < 2; ++i) {
            TokenStorage storage t = i == 0 ? s.token0 : s.token1;
            t.pricingReserve = 1000e18;
            t.reserveShares = 1000e18;
            t.totalSupplyShares = 1000e18;
            t.supplyIndex = 1e27;
            t.interestMultiplier = uint184(1e27);
        }
        s.token0.frontedYield = st.frontedYield;
        s.token0.totalBorrowed = st.totalBorrowed;
        s.token0.scaledBorrow = st.scaledBorrow;
        s.surplusAdvance0 = st.advance;
        s.token0.surplusAdvanced = st.advance != 0;
    }

    function seedSeniors(uint256 seniorShares) external {
        Utils._getMainStorage().token0.totalSupplyShares += uint160(seniorShares);
    }

    function writeDown(uint128 principalRemoved, uint256 debtBefore) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        LiquidationResult memory result;
        (result.reserve0, result.reserve1) = (s.token0.pricingReserve, s.token1.pricingReserve);
        result.liquidatedTicks0 = 1;
        result.totalAmount0 = principalRemoved;
        result.debtBefore0 = debtBefore;
        LiquidateCommit._updateLiquidationStorage(s, 0, type(int24).max, result);
    }

    function ledger() external view returns (uint256 advance_, bool flagged_, int128 frontedYield_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (advance_, flagged_, frontedYield_) = (s.surplusAdvance0, s.token0.surplusAdvanced, s.token0.frontedYield);
    }

    function junior()
        external
        view
        returns (uint256 reserve_, uint256 reserveShares_, uint256 totalSupplyShares_, uint256 dust_)
    {
        TokenStorage storage t = Utils._getMainStorage().token0;
        (reserve_, reserveShares_, totalSupplyShares_, dust_) =
        (t.pricingReserve, t.reserveShares, t.totalSupplyShares, t.reserveDust);
    }
}

contract SurplusAdvanceUnitTest is Test {
    using FixedPointMathLib for uint256;

    struct WrittenDown {
        uint256 advance;
        int128 front;
        uint256 reserve;
        uint256 reserveShares;
        uint256 totalSupplyShares;
        uint256 dust;
    }

    SurplusAdvanceUnitHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deploySurplusAdvanceUnitHarness()), address(this));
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
        (MockERC20 token0, MockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = SurplusAdvanceUnitHarness(address(p));
    }

    function _writeDown(int128 front, uint128 totalBorrowed, uint256 interest, uint128 advance, uint128 removed)
        internal
        returns (uint256 advance_, int128 frontedYield_)
    {
        SurplusAdvanceWriteDownHarness book = new SurplusAdvanceWriteDownHarness();
        book.seed(
            pair.grid(),
            AdvanceSeed({
                frontedYield: front,
                totalBorrowed: totalBorrowed,
                scaledBorrow: uint256(totalBorrowed) - removed + interest,
                advance: advance
            })
        );
        book.writeDown(removed, uint256(totalBorrowed) + interest);
        bool flagged;
        (advance_, flagged, frontedYield_) = book.ledger();
        assertEq(flagged, advance_ != 0, "the flag disagrees with the advance");
    }

    function _writtenDown(int128 front, uint128 totalBorrowed, uint256 interest, uint128 advance, uint128 removed)
        internal
        returns (WrittenDown memory w_)
    {
        w_ = _writtenDown(front, totalBorrowed, interest, advance, removed, 0);
    }

    function _writtenDown(
        int128 front,
        uint128 totalBorrowed,
        uint256 interest,
        uint128 advance,
        uint128 removed,
        uint256 seniorShares
    ) internal returns (WrittenDown memory w_) {
        SurplusAdvanceWriteDownHarness book = new SurplusAdvanceWriteDownHarness();
        book.seed(
            pair.grid(),
            AdvanceSeed({
                frontedYield: front,
                totalBorrowed: totalBorrowed,
                scaledBorrow: uint256(totalBorrowed) - removed + interest,
                advance: advance
            })
        );
        if (seniorShares != 0) book.seedSeniors(seniorShares);
        book.writeDown(removed, uint256(totalBorrowed) + interest);
        bool flagged;
        (w_.advance, flagged, w_.front) = book.ledger();
        assertEq(flagged, w_.advance != 0, "the flag disagrees with the advance");
        (w_.reserve, w_.reserveShares, w_.totalSupplyShares, w_.dust) = book.junior();
    }

    function _writtenDownWithAndWithoutTheAdvance(
        int128 front,
        uint128 totalBorrowed,
        uint256 interest,
        uint128 advance,
        uint128 removed,
        uint256 seniorShares
    ) internal returns (WrittenDown memory without_, WrittenDown memory with_) {
        without_ = _writtenDown(front, totalBorrowed, interest, 0, removed, seniorShares);
        with_ = _writtenDown(front, totalBorrowed, interest, advance, removed, seniorShares);
        assertEq(with_.reserve, without_.reserve, "an advance moved the reserve the junior write-down leaves");
        assertEq(with_.reserveShares, without_.reserveShares, "an advance spared the junior claim part of the loss");
        assertEq(with_.totalSupplyShares, without_.totalSupplyShares, "an advance moved the supply shares");
        assertEq(with_.dust, without_.dust, "an advance moved the junior claim's banked dust");
        assertLe(with_.advance, advance, "the write-down raised the advance");
        assertGe(with_.front, without_.front, "the advance pushed the ledger past the credit it books without one");
        assertLe(
            uint256(int256(with_.front) - int256(without_.front)),
            advance - with_.advance,
            "the held cash returned more than the advance the write-down released"
        );
    }

    function _envelope() internal view returns (uint256 envelope_) {
        envelope_ = IUniPoolPair(address(pair)).getSideCap(true);
    }

    function _seed(int128 front, uint128 totalBorrowed, uint256 interest, uint128 advance) internal {
        pair.seed(
            AdvanceSeed({
                frontedYield: front,
                totalBorrowed: totalBorrowed,
                scaledBorrow: uint256(totalBorrowed) + interest,
                advance: advance
            })
        );
        assertEq(pair.receivable(), interest, "seed: supplier-net receivable");
    }

    function _advance() internal view returns (uint256 advance_) {
        bool flagged;
        bool otherFlagged;
        uint256 other;
        (advance_, flagged, otherFlagged, other) = pair.advance();
        assertEq(flagged, advance_ != 0, "the flag disagrees with the advance");
        assertFalse(otherFlagged, "a token0 move flagged the token1 side");
        assertEq(other, 0, "a token0 move wrote the token1 advance");
    }

    function _room() internal view returns (uint256 room_) {
        int128 front = pair.front();
        room_ = pair.receivable().zeroFloorSub(front > 0 ? uint256(uint128(front)) : 0);
    }

    function test_book_growthPaidPastTheEnvelopeIsAdvancedExactly() public {
        uint128 totalBorrowed = uint128(_envelope()) - 20e18;
        _seed(0, totalBorrowed, 50e18, 0);
        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.SurplusAdvanceUpdated(true, 10e18);
        (uint128 booked, int128 frontAfter) = pair.book(30e18, 30e18, false);
        assertEq(booked, 20e18, "the booking is the envelope's room");
        assertEq(frontAfter, 20e18, "the front is the booking");
        assertEq(_advance(), 10e18, "the advance is the growth paid past the booking");
    }

    function test_book_advanceStopsAtTheReceivableTheFrontLeaves() public {
        uint128 totalBorrowed = uint128(_envelope()) - 20e18;
        _seed(0, totalBorrowed, 25e18, 0);
        pair.book(30e18, 30e18, false);
        assertEq(_advance(), 5e18, "the advance outgrew the receivable past the front");
        assertEq(_advance(), _room(), "the advance is not the room the front leaves");
    }

    function test_book_aPassThatBooksLessThanItPays_advancesTheRest() public {
        _seed(0, 100e18, 50e18, 0);
        (uint128 booked,) = pair.book(4e18, 9e18, false);
        assertEq(booked, 4e18, "the pass's leg is booked whole");
        assertEq(_advance(), 5e18, "the growth paid past the pass's leg is not the advance");
    }

    function test_book_aZeroLegPaysItsGrowthOutOfTheSurplusAsAnAdvance() public {
        _seed(0, 100e18, 50e18, 0);
        (uint128 booked, int128 frontAfter) = pair.book(0, 3e18, false);
        assertEq(booked, 0, "a zero leg booked");
        assertEq(frontAfter, 0, "a zero leg moved the front");
        assertEq(_advance(), 3e18, "the growth a zero leg pays is not the advance");
    }

    function test_book_onAParkedSideBooksNoFrontAndAdvancesTheWholeLeg() public {
        uint128 totalBorrowed = uint128(_envelope()) - 20e18;
        _seed(0, totalBorrowed, 50e18, 0);
        (uint128 booked,) = pair.book(30e18, 30e18, true);
        assertEq(booked, 0, "a parked side booked against a receivable its write-down may erase");
        assertEq(_advance(), 30e18, "a parked side's growth paid unbooked was not advanced");
    }

    function test_book_onAParkedSideAddsTheGrowthItPaysToAStandingAdvance() public {
        _seed(0, 100e18, 50e18, 30e18);
        pair.book(1e18, 2e18, true);
        assertEq(_advance(), 32e18, "a parked booking did not advance the growth it paid");
    }

    function test_book_onAParkedSideAdvancesNoFurtherThanTheReceivable() public {
        _seed(0, 100e18, 50e18, 40e18);
        pair.book(20e18, 20e18, true);
        assertEq(_advance(), 50e18, "a parked side advanced past its receivable");
    }

    function test_book_aRisingFrontPushesAStandingAdvanceBackInsideTheRoom() public {
        _seed(0, 100e18, 25e18, 10e18);
        (uint128 booked, int128 frontAfter) = pair.book(20e18, 20e18, false);
        assertEq(booked, 20e18, "the leg is booked whole");
        assertEq(frontAfter, 20e18, "the front is the booking");
        assertEq(_advance(), 5e18, "the advance outlived the receivable the risen front leaves");
    }

    function test_book_aCreditAbsorbsTheLegAndAdvancesNothing() public {
        _seed(-50e18, 100e18, 25e18, 0);
        (uint128 booked, int128 frontAfter) = pair.book(20e18, 20e18, false);
        assertEq(booked, 20e18, "the credit absorbs the whole leg");
        assertEq(frontAfter, -30e18, "the credit shrinks by the leg");
        assertEq(_advance(), 0, "a leg the credit absorbs advanced growth");
    }

    function test_book_noDebtLeftLeavesNoRoomForAnAdvance() public {
        _seed(0, 0, 0, 0);
        pair.book(5e18, 5e18, false);
        assertEq(_advance(), 0, "an advance stood with no debt to repay it");
    }

    function test_refill_reimbursesTheFrontThenTheAdvance() public {
        _seed(10e18, 100e18, 40e18, 5e18);
        assertEq(pair.refill(8e18), 0, "cash short of the front refilled the advance");
        assertEq(_advance(), 5e18, "cash short of the front moved the advance");
        assertEq(pair.refill(12e18), 2e18, "the refill is other than the cash past the front");
        assertEq(_advance(), 3e18, "the advance fell by other than the refill");
        assertEq(pair.refill(100e18), 3e18, "a refill took more than the advance");
        assertEq(_advance(), 0, "a refill past the advance left some");
    }

    function test_refill_aShrunkReceivableDropsTheAdvanceItNoLongerBacks() public {
        _seed(0, 100e18, 4e18, 5e18);
        assertEq(pair.refill(1e18), 1e18, "the refill is other than the cash past the front");
        assertEq(_advance(), 4e18, "the advance kept past the receivable the repay leaves");
    }

    function test_refill_aRepayShortOfTheFrontDropsTheAdvanceItsReceivableNoLongerBacks() public {
        _seed(10e18, 100e18, 11e18, 5e18);
        assertEq(pair.refill(3e18), 0, "cash short of the front refilled the advance");
        assertEq(_advance(), 4e18, "the advance kept past the receivable the retained front leaves");
    }

    function test_clamp_onlyLowersTheAdvanceToItsRoom() public {
        _seed(0, 100e18, 40e18, 7e18);
        assertEq(pair.clamp(10e18), 0, "a room above the advance dropped some");
        assertEq(_advance(), 7e18, "a room above the advance moved it");
        assertEq(pair.clamp(3e18), 4e18, "the clamp dropped other than the advance past the room");
        assertEq(_advance(), 3e18, "the clamp left other than the room");
        assertEq(pair.clamp(0), 3e18, "a zero room kept some advance");
        assertEq(_advance(), 0, "a zero room left an advance");
    }

    function test_writeDown_keepsTheFrontFirstAndOfTheAdvanceOnlyWhatTheSurvivingInterestBacksPastIt() public {
        (uint256 advance, int128 front) = _writeDown(4e18, 100e18, 10e18, 8e18, 0);
        assertEq(front, 4e18, "the write-down cut a front the surviving interest backs");
        assertEq(advance, 6e18, "the advance kept other than the surviving interest past the retained front");
    }

    function test_writeDown_aFrontPastTheSurvivingInterestLeavesNoRoomForTheAdvance() public {
        (uint256 advance, int128 front) = _writeDown(12e18, 100e18, 10e18, 8e18, 0);
        assertEq(front, 10e18, "the front kept other than the surviving interest");
        assertEq(advance, 0, "an advance outlived a front that takes the whole surviving interest");
    }

    function test_writeDown_ofTheWholeBookCutsTheJuniorAsWithNoAdvanceAndReturnsTheAdvanceOutOfTheHeldCash() public {
        (WrittenDown memory without, WrittenDown memory with) =
            _writtenDownWithAndWithoutTheAdvance(0, 100e18, 10e18, 8e18, 100e18, 1000e18);
        assertEq(with.advance, 0, "the whole book's write-down kept an advance");
        assertLt(without.front, -8e18, "the write-down held less cash than the advance");
        assertEq(int256(with.front) - int256(without.front), 8e18, "the held cash returned other than the advance");
    }

    function test_writeDown_withNoHeldCash_returnsTheAdvanceOutOfTheStandingCredit() public {
        (WrittenDown memory without, WrittenDown memory with) =
            _writtenDownWithAndWithoutTheAdvance(-20e18, 100e18, 10e18, 8e18, 100e18, 0);
        assertEq(without.front, -20e18, "the write-down booked held cash on a senior-less side at its reserve");
        assertEq(with.advance, 0, "the whole book's write-down kept an advance");
        assertEq(with.front, -12e18, "the standing credit returned other than the released advance");
    }

    function test_writeDown_ofPartOfTheBookReturnsOnlyTheAdvanceTheSurvivingInterestNoLongerBacks() public {
        (WrittenDown memory without, WrittenDown memory with) =
            _writtenDownWithAndWithoutTheAdvance(4e18, 100e18, 10e18, 15e18, 50e18, 1000e18);
        assertGt(with.advance, 0, "the surviving loans' interest backs none of the advance");
        assertLt(with.advance, 15e18, "the write-down released none of the advance");
        assertEq(
            int256(with.front) - int256(without.front),
            int256(15e18 - with.advance),
            "the held cash returned other than the advance the write-down released"
        );
    }

    function testFuzz_writeDown_theJuniorTakesTheWholeLossAndTheHeldCashReturnsAtMostTheReleasedAdvance(
        int128 front,
        uint128 totalBorrowed,
        uint256 interest,
        uint128 advance,
        uint128 removed,
        uint256 seniorShares
    ) public {
        seniorShares = bound(seniorShares, 0, 2000e18);
        totalBorrowed = uint128(bound(totalBorrowed, 1e18, 500e18));
        removed = uint128(bound(removed, 0, totalBorrowed));
        interest = bound(interest, 0, 100e18);
        front = int128(bound(front, -100e18, 100e18));
        advance = uint128(bound(advance, 0, 100e18));
        (WrittenDown memory without, WrittenDown memory with) =
            _writtenDownWithAndWithoutTheAdvance(front, totalBorrowed, interest, advance, removed, seniorShares);
        if (with.front > without.front) {
            assertLe(with.front, 0, "the held cash returned an advance ahead of the front");
        }
    }

    function test_writeDown_ofTheWholeBookDropsTheAdvance() public {
        (uint256 advance, int128 front) = _writeDown(4e18, 100e18, 10e18, 8e18, 100e18);
        assertLe(front, 0, "the whole book's write-down kept a front");
        assertEq(advance, 0, "the whole book's write-down kept an advance");
    }

    function test_book_atTheUint128EdgeSaturatesTheAdvanceInsteadOfReverting() public {
        _seed(0, 100e18, uint256(type(uint128).max) * 4, type(uint128).max - 5);
        pair.book(0, type(uint256).max, false);
        assertEq(_advance(), type(uint128).max, "the advance did not saturate at the uint128 edge");
        pair.book(type(uint256).max, type(uint256).max, false);
        assertLe(_advance(), _room(), "the advance outlived the room a saturated front leaves");
    }

    function test_refill_atTheUint128EdgeNeverReverts() public {
        _seed(type(int128).max, 100e18, uint256(type(uint128).max) * 4, type(uint128).max);
        assertEq(pair.refill(type(uint256).max), type(uint128).max, "the refill is other than the whole advance");
        assertEq(_advance(), 0, "a refill past the advance left some");
    }

    function testFuzz_bookAndRefill_neverRevertAndKeepTheAdvanceInsideItsRoom(
        int128 front,
        uint128 totalBorrowed,
        uint256 interest,
        uint128 advance,
        uint256 leg,
        uint256 extra,
        uint256 cash
    ) public {
        interest = bound(interest, 0, uint256(type(uint128).max) * 8);
        _seed(front, totalBorrowed, interest, advance);
        uint256 room = _room();
        if (advance > room) {
            pair.clamp(room);
        }
        uint256 before = _advance();
        uint256 paid = leg.saturatingAdd(extra);
        (uint128 booked, int128 frontAfter) = pair.book(leg, paid, false);
        uint256 afterBooking = _advance();
        assertLe(afterBooking, _room(), "a booking left the advance past its room");
        if (paid == booked && frontAfter <= front) {
            assertEq(afterBooking, before, "a booking with nothing past it moved the advance");
        }
        if (totalBorrowed != 0 && frontAfter <= 0) {
            uint256 owed = FixedPointMathLib.min(before.saturatingAdd(paid - booked), _room());
            assertEq(afterBooking, FixedPointMathLib.min(owed, type(uint128).max), "growth went unadvanced");
        }
        uint256 refilled = pair.refill(cash);
        assertLe(refilled, afterBooking, "a refill took more than the advance");
        assertLe(_advance(), afterBooking - refilled, "a refill raised the advance");
        assertLe(_advance(), _room(), "a refill left the advance past its room");
    }
}
