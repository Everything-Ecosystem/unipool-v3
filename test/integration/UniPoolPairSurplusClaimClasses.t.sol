// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { UniPoolPairLentCollateralWedgeFixture } from "./UniPoolPairLentCollateralWedge.t.sol";
import { UniPoolPairSurplusHelpers } from "./UniPoolPairSurplusSkim.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

abstract contract UniPoolPairSurplusClaimClassesTest is
    UniPoolPairLentCollateralWedgeFixture,
    UniPoolPairSurplusHelpers
{
    struct Paid {
        uint256 a;
        uint256 b;
    }

    struct Exits {
        uint256 borrower;
        uint256 rehomed;
        uint256 supplier;
        Paid lp;
    }

    function setUp() public override(UniPoolPairActorRoundingFixture, UniPoolPairLentCollateralWedgeFixture) {
        super.setUp();
    }

    function _amount() internal view returns (uint128 amount_) {
        amount_ = uint128(_reserve(true) / 40) + 7;
    }

    function _amount1() internal view returns (uint128 amount_) {
        amount_ = uint128(_reserve(false) / 400) + 7;
    }

    function _openToken0Loan() internal returns (LoanId id_) {
        int16 offset = 120;
        (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(true, offset), true);
        uint256 room = (onTick < inRange ? onTick : inRange) / 2;
        uint256 want = _reserve(true) / 30 + 3;
        id_ = _borrowFor(seasoner, true, uint128(want < room ? want : room), offset);
        _accrueChecked(11 days + 5);
    }

    function _repayToken0Loan(LoanId id) internal {
        if (_loan(id).owner == seasoner) _repayFor(seasoner, id, _loan(id).amount, address(0), false);
    }

    function _balances(address who) internal view returns (uint256 b0_, uint256 b1_) {
        b0_ = token0.balanceOf(who);
        b1_ = token1.balanceOf(who);
    }

    function _delta(address who, uint256 b0, uint256 b1) internal view returns (Paid memory p_) {
        p_.a = token0.balanceOf(who) - b0;
        p_.b = token1.balanceOf(who) - b1;
    }

    function _assertSamePayout(Paid memory plain, Paid memory skimmed, string memory what) internal pure {
        assertEq(skimmed.a, plain.a, string.concat(what, ": token0 paid the same after the skim"));
        assertEq(skimmed.b, plain.b, string.concat(what, ": token1 paid the same after the skim"));
    }

    function _lpBurnAll() internal returns (Paid memory p_) {
        (uint128 a0, uint128 a1) = _burn(lp, _lpBalance(lp));
        p_ = Paid({ a: a0, b: a1 });
    }

    function test_lpBurn_partialPaysTheSameAfterASkim() public {
        uint256 half = _lpBalance(lp) / 2 + 1;
        uint256 snap = vm.snapshotState();
        (uint128 a0, uint128 a1) = _burn(lp, half);
        vm.revertToState(snap);
        _skimEverything();
        (uint128 b0, uint128 b1) = _burn(lp, half);
        _assertSamePayout(Paid({ a: a0, b: a1 }), Paid({ a: b0, b: b1 }), "partial LP burn");
        _backedBoth();
    }

    function test_lpBurn_lastLpPaysTheSameAfterASkim() public {
        uint256 snap = vm.snapshotState();
        Paid memory plain = _lpBurnAll();
        vm.revertToState(snap);
        _skimEverything();
        _assertSamePayout(plain, _lpBurnAll(), "last LP burn");
        _backedBoth();
        assertGe(_ownerless(true), -1, "token0 owes nothing it cannot pay");
        assertGe(_ownerless(false), -1, "token1 owes nothing it cannot pay");
    }

    function test_supply_unlendSharesPaysTheSameAfterASkim() public {
        _lend(alice, true, _amount());
        LoanId id = _openToken0Loan();
        (, uint128 shares,) = ipair.getSupplyPosition(alice, true);
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (uint256 plain,) = ipair.unlendShares(true, shares, address(0));
        vm.revertToState(snap);
        _skimEverything();
        vm.prank(alice);
        (uint256 skimmed,) = ipair.unlendShares(true, shares, address(0));
        assertEq(skimmed, plain, "the lender's exit pays the same after the skim");
        _backedBoth();
        _repayToken0Loan(id);
    }

    function test_supply_unlendAssetsThenSharesPaysTheSameAfterASkim() public {
        _lend(alice, true, _amount());
        LoanId id = _openToken0Loan();
        _repayToken0Loan(id);
        uint128 slice = _amount() / 3;
        uint256 snap = vm.snapshotState();
        (uint256 b0, uint256 b1) = _balances(alice);
        vm.prank(alice);
        ipair.unlendAssets(true, slice, address(0));
        _unlendAll(alice, true);
        Paid memory plain = _delta(alice, b0, b1);
        vm.revertToState(snap);
        _skimEverything();
        (b0, b1) = _balances(alice);
        vm.prank(alice);
        ipair.unlendAssets(true, slice, address(0));
        _unlendAll(alice, true);
        _assertSamePayout(plain, _delta(alice, b0, b1), "assets then shares");
        _backedBoth();
    }

    function test_lentOrder_cashCancelPaysTheSameAfterASkim() public {
        uint256 orderId = _place(maker, true, _spotTick() - 40, _amount(), true);
        LoanId id = _openToken0Loan();
        _repayToken0Loan(id);
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        uint256 plain = ipair.cancelOrder(orderId, 0, true, address(0));
        vm.revertToState(snap);
        _skimEverything();
        vm.prank(maker);
        uint256 skimmed = ipair.cancelOrder(orderId, 0, true, address(0));
        assertEq(skimmed, plain, "the lent maker's cash cancel pays the same after the skim");
        _backedBoth();
    }

    function test_nonLentOrder_cancelPaysTheSameAfterASkim() public {
        uint256 orderId = _place(maker, true, _spotTick() - 40, _amount(), false);
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        uint256 plain = ipair.cancelOrder(orderId, 0, true, address(0));
        vm.revertToState(snap);
        _skimEverything();
        vm.prank(maker);
        uint256 skimmed = ipair.cancelOrder(orderId, 0, true, address(0));
        assertEq(skimmed, plain, "the non-lent maker's cancel pays the same after the skim");
        _backedBoth();
    }

    function test_filledOrder_collectPaysTheSameAfterASkim() public {
        int24 tick = _spotTick() - 40;
        uint256 orderId = _place(maker, true, tick, _amount(), false);
        _fillTick(true, tick, uint128(_valueCeil(true, _amount() / 2, tick)));
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        (uint256 plain,) = ipair.collectOrder(orderId, address(0));
        vm.revertToState(snap);
        _skimEverything();
        vm.prank(maker);
        (uint256 skimmed,) = ipair.collectOrder(orderId, address(0));
        assertGt(plain, 0, "setup: the fill left output to collect");
        assertEq(skimmed, plain, "the maker's filled output is the same after the skim");
        _backedBoth();
    }

    function test_liquidityPosition_closePaysTheSameAfterASkim() public {
        int24 tick = _spotTick() - 40;
        _token(true).mint(maker, _amount());
        vm.startPrank(maker);
        _token(true).approve(address(pair), type(uint256).max);
        ipair.placeLiquidity(tick, _amount(), 0, 0, address(0));
        vm.stopPrank();
        _fillTick(true, tick, uint128(_valueCeil(true, _amount() / 3, tick)));
        uint256 snap = vm.snapshotState();
        (uint256 b0, uint256 b1) = _balances(maker);
        vm.prank(maker);
        ipair.closeLiquidity(tick, 1e18, address(0));
        Paid memory plain = _delta(maker, b0, b1);
        vm.revertToState(snap);
        _skimEverything();
        (b0, b1) = _balances(maker);
        vm.prank(maker);
        ipair.closeLiquidity(tick, 1e18, address(0));
        _assertSamePayout(plain, _delta(maker, b0, b1), "liquidity position close");
        _backedBoth();
    }

    function test_lentCollateral_fullCashClosePaysTheSameAfterASkim() public {
        LoanId id = _openWedged(heir, _amount1(), 200, 1);
        _growCollateralIndex(9 days + 1);
        uint128 owed = _loan(id).amount;
        uint256 snap = vm.snapshotState();
        uint256 plain = _repayFor(heir, id, owed, address(0), true);
        vm.revertToState(snap);
        _skimEverything();
        uint256 skimmed = _repayFor(heir, id, owed, address(0), true);
        assertEq(skimmed, plain, "the lent collateral returns image plus wedge after the skim");
        _backedBoth();
    }

    function test_lentCollateral_partialRepayPaysTheSameAfterASkim() public {
        LoanId id = _openWedged(heir, _amount1(), 200, 1);
        _growCollateralIndex(9 days + 1);
        uint128 slice = _loan(id).amount / 3;
        uint256 snap = vm.snapshotState();
        uint256 plain = _repayFor(heir, id, slice, address(0), true);
        vm.revertToState(snap);
        _skimEverything();
        uint256 skimmed = _repayFor(heir, id, slice, address(0), true);
        assertEq(skimmed, plain, "the partial repay releases the same collateral after the skim");
        _backedBoth();
    }

    function test_lentCollateral_unlendPaysTheSameAfterASkim() public {
        LoanId id = _openWedged(heir, _amount1(), 200, 1);
        _growCollateralIndex(9 days + 1);
        uint128 owed = _loan(id).amount;
        uint256 snap = vm.snapshotState();
        vm.prank(heir);
        ipair.unlendCollateral(id);
        uint256 plain = _repayFor(heir, id, owed, address(0), true);
        vm.revertToState(snap);
        _skimEverything();
        vm.prank(heir);
        ipair.unlendCollateral(id);
        uint256 skimmed = _repayFor(heir, id, owed, address(0), true);
        assertEq(skimmed, plain, "an unlent loan returns the same collateral after the skim");
        _backedBoth();
    }

    function test_lentCollateral_rehomedCloseLeavesTheWedgeToTheSkimAndEveryClassExitsInFull() public {
        _lend(alice, true, _amount());
        LoanId id = _openWedged(heir, _amount1(), 200, 1);
        LoanInfo memory loan = _loan(id);
        _ladderCollateralSideToCap();
        _skimEverything();
        (int256 ownerless0, uint256 skimmable0) = _surplus(true);

        _repayFor(heir, id, loan.amount, address(0), false);
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(heir, true);
        (int256 ownerless1, uint256 skimmable1) = _surplus(true);
        assertEq(shares, loan.collateralShares, "setup: the close re-homed");
        assertEq(raw, FixedPointMathLib.min(loan.collateral - loan.collateralWedge, _img(shares)), "at most the image");
        assertEq(ownerless1 - ownerless0, int256(uint256(loan.collateralWedge)), "the wedge alone becomes ownerless");
        assertGe(skimmable1, skimmable0 + loan.collateralWedge, "and skimmable");
        assertApproxEqAbs(
            skimmable1, skimmable0 + loan.collateralWedge, 2, "with no more than the close's rounding past the credit"
        );
        _assertSurplusRead(true);

        uint256 snap = vm.snapshotState();
        Exits memory plain = _exitEveryClass();
        vm.revertToState(snap);
        assertEq(_skim(true, type(uint256).max), skimmable1, "the skim takes exactly what nobody is owed");
        Exits memory skimmed = _exitEveryClass();

        assertEq(skimmed.borrower, plain.borrower, "every borrower's collateral comes back the same after the skim");
        assertEq(skimmed.rehomed, plain.rehomed, "the re-homed position exits the same after the skim");
        assertEq(skimmed.supplier, plain.supplier, "the supplier exits the same after the skim");
        _assertSamePayout(plain.lp, skimmed.lp, "last LP burn");
        assertGe(_ownerless(true), -1, "token0 owes nothing it cannot pay");
        assertGe(_ownerless(false), -1, "token1 owes nothing it cannot pay");
    }

    function _exitEveryClass() internal returns (Exits memory e_) {
        LoanId[] memory owned = OwnedLoans.ids(ipair, seasoner);
        for (uint256 n = owned.length; n > 0; --n) {
            e_.borrower += _repayFor(seasoner, owned[n - 1], _loan(owned[n - 1]).amount, address(0), true);
        }
        (, uint128 shares,) = ipair.getSupplyPosition(heir, true);
        vm.prank(heir);
        (e_.rehomed,) = ipair.unlendShares(true, shares, address(0));
        e_.supplier = _unlendAll(alice, true);
        e_.lp = _lpBurnAll();
        _backedBoth();
    }

    function test_plainCollateral_repayPaysTheSameAfterASkim() public {
        LoanId id = _borrowFor(heir, false, _amount1(), 200);
        _accrueChecked(5 days);
        uint128 owed = _loan(id).amount;
        uint256 snap = vm.snapshotState();
        uint256 plain = _repayFor(heir, id, owed, address(0), true);
        vm.revertToState(snap);
        _skimEverything();
        uint256 skimmed = _repayFor(heir, id, owed, address(0), true);
        assertEq(skimmed, plain, "the raw collateral comes back whole after the skim");
        _backedBoth();
    }

    function test_lentCollateral_liquidationMovesTheSurplusOnlyByTheFoldedCrumbs() public {
        LoanId id = _openWedged(heir, _amount1(), 2, 1);
        LoanInfo memory loan = _loan(id);
        _skimEverything();
        _crashCollateral();
        int256 before = _ownerless(true);
        ipair.liquidate(100);
        assertFalse(ipair.getIsLoanActive(id), "COVERAGE: the lent loan was liquidated");
        int256 afterLiq = _ownerless(true);
        assertLe(afterLiq, before + 1, "the seizure creates no ownerless value");
        assertGe(afterLiq, before - 2, "and the folded crumbs are the only value it moves into the LP claim");
        assertGt(loan.collateralShares, 0);
        _backedBoth();
        _skimEverything();
    }

    function test_protocolCut_skimLeavesThePotWholeAndTheRepayRealizesIt() public {
        _rates(true, 1500, 3000, 0, 0);
        LoanId id = _openToken0Loan();
        _accrueChecked(30 days + 1);
        (uint256 pot,) = ipair.getAccumulatedProtocolFees();
        assertGt(pot, ipair.getRealizedFeeReserve(true), "setup: an unrealized cut is booked");
        _skimEverything();
        (uint256 potAfter,) = ipair.getAccumulatedProtocolFees();
        assertEq(potAfter, pot, "the skim leaves the fee pot whole, realized slice and cut");
        address collector = ipair.getFeeCollector();
        uint256 collectorBefore = _token(true).balanceOf(collector);
        _repayToken0Loan(id);
        ipair.distributeProtocolFees();
        assertGe(_token(true).balanceOf(collector) - collectorBefore, pot - 1, "the repay realizes the whole pot");
        _backedBoth();
    }

    function test_frontStates_skimWithALiveLoanThenAfterItsRepay() public {
        _lend(alice, true, _amount());
        LoanId id = _openToken0Loan();
        _unlendAll(alice, true);
        _skimEverything();
        _repayToken0Loan(id);
        assertLt(ipair.getFrontedYield(true), 0, "setup: the repay left a credit");
        _skimEverything();
        Paid memory paid = _lpBurnAll();
        assertGt(paid.a, 0);
        _backedBoth();
        assertGe(_ownerless(true), -1, "token0 owes nothing it cannot pay");
    }

    function _heldBack() internal view returns (uint256 held_) {
        (int256 ownerless, uint256 skimmable) = _surplus(true);
        if (ownerless > 0) held_ = uint256(ownerless) - skimmable;
    }

    function test_roundingSurplus_lentLoansHoldBackAtMostOneRawPerLoan() public {
        _skimEverything();
        uint256 heldBefore = _heldBack();
        uint256 n;
        for (uint256 i; i < 6; ++i) {
            _openLent(address(uint160(0x7000 + i)), _amount1() / 5 + uint128(i * 977), int16(int256(200 + i)));
            ++n;
        }
        _growCollateralIndex(3 days + 1);
        assertLe(_heldBack(), heldBefore + n + 1, "the escrow base holds back a raw unit per lent loan");
        _assertSurplusRead(true);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusClaimClasses18Test is UniPoolPairSurplusClaimClassesTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 0;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusClaimClasses6Test is UniPoolPairSurplusClaimClassesTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 1;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusClaimClasses8Test is UniPoolPairSurplusClaimClassesTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 4;
    }
}
