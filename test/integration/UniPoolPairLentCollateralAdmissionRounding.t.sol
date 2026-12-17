// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// @title The pair's ONE asset -> share conversion site, and the wedge it leaves behind.
/// @notice `borrow` admits collateral as PURE CUSTODY and never converts; {IUniPoolPairCore.lendCollateral} is the
/// only place a collateral amount becomes supply shares, and it FLOORS. A loan whose derived collateral is not a
/// whole multiple of the share price therefore owns shares worth strictly LESS than its custody.
///
/// That wedge reaches nobody but its owner: it is stored on the loan (`collateralWedge`) as non-lent custody, paid
/// back at every exit, and seized with the non-lent subset at a liquidation, so the LP claim ledger recovers the
/// FULL seized custody, not the floored image.
///
/// Every loan here borrows token0 against token1 collateral, so the COLLATERAL index under test is token1's `L`
/// (`previewYieldAccumulator(true)`), seasoned well above RAY by {_accrueToken1SideDeep} so the floor actually bites.
contract UniPoolPairLentCollateralAdmissionRoundingTest is UniPoolPairFillFixture, BackingSurplusOracle {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _lc() internal view returns (uint256) {
        return IUniPoolPair(address(pair)).previewYieldAccumulator(true);
    }

    function _token1Fees() internal view returns (uint256 fee1) {
        (, fee1) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();
    }

    function _wedge(LoanId id) internal view returns (uint256 wedge_) {
        wedge_ = IUniPoolPair(address(pair)).getLoan(id).collateralWedge;
    }

    /// @dev One share of the collateral side, in raw units — the doctrine's bound on every DOWN conversion.
    function _oneSharePrice() internal view returns (uint256) {
        return SupplyIndex._toUnderlying(1, _lc());
    }

    function _repayAmountToken1(LoanId id, uint128 amount) internal view returns (uint256) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        return Repay._calcAmountToRepay(FixedPointMathLib.fullMulDiv(loan.scaledDebt, amount, loan.amount), m1);
    }

    function _repayToken1(LoanId id, uint128 amount) internal returns (uint128 collatBack) {
        uint256 owed = _repayAmountToken1(id, amount);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        token1.mint(loan.owner, owed + 1e18);
        uint256 balBefore = token0.balanceOf(loan.owner);
        vm.startPrank(loan.owner);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        collatBack = uint128(token0.balanceOf(loan.owner) - balBefore);
    }

    function _accrueToken1SideDeep() internal {
        token0.mint(maker, 1e30);
        (LoanId mkId,) = _openToken1Loan(maker, 1000e18, 800);
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 100_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
        vm.warp(vm.getBlockTimestamp() + 675 days);
        pair.updateState();
        _repayToken1(mkId, IUniPoolPair(address(pair)).getLoan(mkId).amount);
        pair.updateState();
    }

    function _token0BorrowParams(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (BorrowParams memory bp)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, _lc(), true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    /// @dev Opens the loan and MEASURES the collateral leg of the pull (total token1 out of the wallet, less the
    /// loan fee the pair banked as protocol revenue), so every recovery assertion below compares against a wallet
    /// delta rather than a reported figure.
    function _borrowToken0(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (LoanId loanId, uint128 collateralReported, uint256 pulledCollateral)
    {
        BorrowParams memory bp = _token0BorrowParams(who, borrowAmount, tickOffset);
        token1.mint(who, 5_000_000e18);
        uint256 balBefore = token1.balanceOf(who);
        uint256 feeBefore = _token1Fees();
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId, collateralReported) = pair.borrowTracked(bp);
        vm.stopPrank();
        uint256 pulledTotal = balBefore - token1.balanceOf(who);
        uint256 feePaid = _token1Fees() - feeBefore;
        pulledCollateral = pulledTotal - feePaid;
        console2.log("borrow: total token1 pulled", pulledTotal);
        console2.log("borrow: loan fee (token1)  ", feePaid);
        console2.log("borrow: collateral pulled  ", pulledCollateral);
        console2.log("borrow: collateral reported", uint256(collateralReported));
    }

    /// @dev The SECOND call — the only asset -> share conversion the pair has left. Owner-only, all-or-nothing.
    function _lendCollateral(LoanId id) internal {
        vm.prank(IUniPoolPair(address(pair)).getLoan(id).owner);
        pair.lendCollateral(id);
    }

    function _repayToken0Full(LoanId id, address who) internal returns (uint256 returnedCollateral) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(who, owed + 1e18);
        uint256 balBefore = token1.balanceOf(who);
        uint256 feeBefore = _token1Fees();
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        returnedCollateral = token1.balanceOf(who) - balBefore;
        assertEq(_token1Fees(), feeBefore, "repay charges no collateral-side protocol fee");
        console2.log("repay: collateral returned ", returnedCollateral);
    }

    /// @notice THE BORROW PATH NEVER CONVERTS. At a collateral index well above RAY the loan still books zero
    /// shares, a false lend flag, and a custody equal to the pull — nothing on this path can round.
    function test_borrow_admitsPureCustodyAndMintsNoShares() public {
        _accrueToken1SideDeep();
        assertGt(_lc(), RAY, "setup: collateral-side supply index strictly above RAY");

        Ledger memory before = pair.ledger1();
        (LoanId id, uint128 reported, uint256 pulled) = _borrowToken0(borrower, 10e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        Ledger memory afterBorrow = pair.ledger1();

        assertFalse(loan.isLent, "borrow admits PURE CUSTODY, never lent");
        assertEq(loan.collateralShares, 0, "and mints no supply shares at all");
        assertEq(pulled, uint256(reported), "the measured pull equals the reported collateral");
        assertEq(uint256(loan.collateral), pulled, "the loan books exactly what was pulled");
        assertEq(afterBorrow.totalSupplyShares, before.totalSupplyShares, "no share was minted on the borrow path");
        assertEq(afterBorrow.lentCollatTotal, before.lentCollatTotal, "and no lend budget was occupied");
        assertEq(
            afterBorrow.collateralBalance - before.collateralBalance,
            pulled,
            "the custody aggregate grew by the whole pull"
        );
        _assertWedgeBoth();
        _check("admission rounding");
    }

    /// @notice THE OPT-IN FLOORS. `lendCollateral` leaves the custody untouched and mints `_toShares(collateral, L)`
    /// rounded DOWN, so the share claim redeems for at most the custody — the wedge is unclaimed custody, and it is
    /// bounded by one share price.
    function test_lendCollateral_floorsTheShareClaimAndLeavesTheCustodyWhole() public {
        _accrueToken1SideDeep();
        uint256 lAtLend = _lc();
        assertGt(lAtLend, RAY, "setup: the collateral-side index is strictly above RAY");

        (LoanId id,, uint256 pulled) = _borrowToken0(borrower, 10e18, 8);
        Ledger memory before = pair.ledger1();
        _lendCollateral(id);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        Ledger memory afterLend = pair.ledger1();

        assertTrue(loan.isLent, "toggled into lending");
        assertEq(uint256(loan.collateral), pulled, "the custody is untouched by the toggle");
        assertEq(
            SupplyIndex._toShares(loan.collateral, lAtLend),
            uint256(loan.collateralShares),
            "the mint is `_toShares` of the whole custody, the DOWN conversion, with no re-derivation"
        );
        assertLe(
            SupplyIndex._toUnderlying(loan.collateralShares, lAtLend),
            uint256(loan.collateral),
            "the share claim redeems for AT MOST the custody: rounding favours the pool"
        );
        assertEq(
            _wedge(id),
            uint256(loan.collateral) - SupplyIndex._priceOfShares(loan.collateralShares, lAtLend),
            "the stored wedge is the custody past the price the shares cost"
        );
        assertLt(_wedge(id), _oneSharePrice() + 1, "and the unclaimed slice is bounded by ONE share price");
        assertEq(
            afterLend.lentCollatTotal - before.lentCollatTotal,
            pulled - _wedge(id),
            "the budget is occupied by the shares' price, never by the wedge"
        );
        assertEq(afterLend.collateralBalance, before.collateralBalance, "the custody aggregate is untouched");
        assertEq(
            afterLend.totalSupplyShares - before.totalSupplyShares,
            uint256(loan.collateralShares),
            "and the mint is exactly the loan's own share claim"
        );
        _assertWedgeBoth();
        _check("admission rounding");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCollateralRepay_returnsTheShareImagePlusTheStoredWedgeAndNeverMoreThanThePull() public {
        _accrueToken1SideDeep();
        uint256 lAtBorrow = _lc();
        assertGt(lAtBorrow, RAY, "setup: collateral-side supply index strictly above RAY");

        uint256 tsBefore = vm.getBlockTimestamp();
        (LoanId id,, uint256 pulled) = _borrowToken0(borrower, 10e18, 8);
        _lendCollateral(id);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        assertGt(loan.collateralShares, 0, "the opt-in minted shares");

        uint256 returned = _repayToken0Full(id, borrower);
        assertEq(vm.getBlockTimestamp(), tsBefore, "borrow, opt-in and repay in the same block: L_c is unchanged");
        assertEq(_lc(), lAtBorrow, "L_c unchanged across the sequence");

        assertEq(
            returned,
            SupplyIndex._toUnderlying(loan.collateralShares, lAtBorrow) + loan.collateralWedge,
            "a full close pays the share image plus the stored wedge, read through production"
        );
        assertLe(returned, pulled, "never more than the pull at the opt-in index");
        assertGe(returned + 1, pulled, "and short of it by the opt-in's rounding unit at most, kept by the pool");
        _assertWedgeBoth();
        _check("admission rounding");
    }

    /// @notice THE LEND INTENT NEVER MOVES THE PULL. Two loans opened identically pull identically, because the
    /// intent is not a borrow parameter any more — the whole class of "the two admission sites disagree" bugs is
    /// unreachable by construction.
    function test_borrow_pullsTheSameCollateralWhateverTheCallerIntendsToDoNext() public {
        _accrueToken1SideDeep();
        uint256 snap = vm.snapshotState();

        (,, uint256 pulledPlain) = _borrowToken0(borrower, 10e18, 8);
        vm.revertToState(snap);
        (LoanId id,, uint256 pulledThenLent) = _borrowToken0(borrower, 10e18, 8);
        _lendCollateral(id);

        assertEq(pulledThenLent, pulledPlain, "the pull is the same wei: the borrow path has no lend branch left");
        assertEq(
            uint256(IUniPoolPair(address(pair)).getLoan(id).collateral),
            pulledPlain,
            "and the opt-in does not restate the custody either"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateralBeforeRepay_andAStraightRepay_returnTheSameWei() public {
        _accrueToken1SideDeep();
        uint256 lAtBorrow = _lc();
        uint256 tsBefore = vm.getBlockTimestamp();

        (LoanId idA,, uint256 pulledA) = _borrowToken0(borrower, 10e18, 8);
        _lendCollateral(idA);

        vm.prank(borrower);
        pair.unlendCollateral(idA);
        LoanInfo memory unlent = IUniPoolPair(address(pair)).getLoan(idA);
        assertFalse(unlent.isLent, "opted out of lending");
        assertEq(unlent.collateralShares, 0, "owned shares cleared");
        assertEq(unlent.collateralWedge, 0, "the opt-out returns the wedge to plain custody");
        assertLe(uint256(unlent.collateral), pulledA, "the opt-out never books past the pull");
        assertGe(uint256(unlent.collateral) + 1, pulledA, "and keeps it but for the opt-in's rounding unit");
        uint256 viaUnlend = _repayToken0Full(idA, borrower);

        (LoanId idB,, uint256 pulledB) = _borrowToken0(borrower, 10e18, 8);
        _lendCollateral(idB);
        uint256 straight = _repayToken0Full(idB, borrower);

        assertEq(vm.getBlockTimestamp(), tsBefore, "the whole sequence stays in one block");
        assertEq(_lc(), lAtBorrow, "L_c unchanged across the sequence");
        assertEq(pulledB, pulledA, "the two loans are twins");
        assertEq(viaUnlend, unlent.collateral, "opting out first returns what the opt-out booked");
        assertEq(viaUnlend, straight, "and closing directly returns the same wei");
        _assertWedgeBoth();
        _check("admission rounding");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lendUnlendCycle_neverGainsAndKeepsTheRoundingInThePair() public {
        _accrueToken1SideDeep();
        uint256 tsBefore = vm.getBlockTimestamp();
        (LoanId id,, uint256 pulled) = _borrowToken0(borrower, 10e18, 8);

        Ledger memory before = pair.ledger1();
        _lendCollateral(id);
        vm.prank(borrower);
        pair.unlendCollateral(id);
        Ledger memory afterCycle = pair.ledger1();
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);

        assertEq(vm.getBlockTimestamp(), tsBefore, "the cycle stays in one block");
        assertFalse(loan.isLent, "back to non-lent");
        assertLe(uint256(loan.collateral), pulled, "the collateral never grows at a constant index");
        assertGe(uint256(loan.collateral) + 1, pulled, "and shrinks by the opt-in's rounding unit at most");
        assertEq(loan.collateralShares, 0, "no share claim survives");
        assertEq(afterCycle.totalSupplyShares, before.totalSupplyShares, "no share was minted or burned");
        assertEq(afterCycle.lentCollatTotal, before.lentCollatTotal, "the lent bucket closed where it opened");
        assertEq(
            uint256(before.collateralBalance) - afterCycle.collateralBalance,
            pulled - loan.collateral,
            "the custody sheds exactly the unit the pool keeps"
        );
        assertEq(loan.collateralWedge, 0, "a non-lent loan carries no wedge");
        _check("lend/unlend cycle");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCollateralRepay_comesBackWithinOneRawOfItsNonLentTwin() public {
        _accrueToken1SideDeep();
        uint256 snap = vm.snapshotState();

        (LoanId lentId,, uint256 lentPulled) = _borrowToken0(borrower, 10e18, 8);
        _lendCollateral(lentId);
        uint256 lentBack = _repayToken0Full(lentId, borrower);
        vm.revertToState(snap);

        (LoanId plainId,, uint256 plainPulled) = _borrowToken0(borrower, 10e18, 8);
        uint256 plainBack = _repayToken0Full(plainId, borrower);

        assertEq(lentPulled, plainPulled, "the two loans pulled the same collateral");
        assertEq(plainBack, plainPulled, "the non-lent loan returns exactly what it pulled");
        assertLe(lentBack, lentPulled, "the lent loan never returns more than it pulled");
        assertGe(lentBack + 1, lentPulled, "and short of it by the opt-in's rounding unit at most");
        _check("lent and plain twins");
    }

    function test_liquidation_seizesTheWedgeAsNonLentCustodyIntoTheLPClaim() public {
        _accrueToken1SideDeep();
        (LoanId id,, uint256 pulled) = _borrowToken0(borrower, 10e18, 2);
        _lendCollateral(id);
        uint256 wedge = _wedge(id);

        // token1 in / token0 out drops the token1 collateral against the token0 debt: the token0 loan liquidates.
        // The swap is NOT part of the measurement — it pours token1 into the pricing reserve on its own — so the
        // claim ledger is snapshotted after it, with the seizure still pending.
        _swapToken0Out(1_400_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();

        Ledger memory before = pair.ledger1();
        assertEq(before.lentCollatTotal, uint128(pulled - wedge), "the seizure has not happened yet at the snapshot");
        uint256 claimBefore = _lpClaim(before);

        pair.liquidate(100);

        LoanInfo memory dead = IUniPoolPair(address(pair)).getLoan(id);
        Ledger memory afterLiq = pair.ledger1();
        assertEq(pair.ledger0().totalBorrowed, 0, "the token0 debt was unwound: the loan liquidated");
        assertEq(afterLiq.lentCollatTotal, 0, "the lent budget occupancy was released by the seizure");
        assertEq(afterLiq.supplyIndex, before.supplyIndex, "L_c unmoved across the seizure: the claim delta is real");

        assertEq(
            uint256(before.collateralBalance) - afterLiq.collateralBalance,
            pulled,
            "the seizure took this loan's custody and nothing else"
        );
        assertEq(
            uint256(afterLiq.pricingReserve) - before.pricingReserve,
            pulled,
            "and committed the WHOLE custody into the pricing reserve, wedge included"
        );

        uint256 image = SupplyIndex._toUnderlying(dead.collateralShares, before.supplyIndex);
        uint256 lent = pulled - wedge;
        assertGe(lent, image, "the lent principal covers its shares' image");
        assertLe(lent - image, 1, "by the opt-in's rounding unit at most");
        _assertSeizureFold(before, afterLiq, dead.collateralShares, lent, wedge);

        assertGe(
            _lpClaim(afterLiq) - claimBefore,
            pulled,
            "the LP claim ledger recovered the FULL custody: the wedge was seized, not dropped"
        );
        _assertWedgeBoth();
        _check("admission rounding");
    }

    function _assertSeizureFold(
        Ledger memory before,
        Ledger memory afterLiq,
        uint128 collateralShares,
        uint256 lent,
        uint256 wedge
    ) internal pure {
        (uint256 unrepresented, uint256 unrepresentedFraction) =
            SupplyIndex._unrepresented(lent, collateralShares, before.supplyIndex);
        (uint256 foldShares, uint256 foldDust, uint256 foldFraction) = SupplyIndex._foldReserveInflow(
            wedge + unrepresented,
            unrepresentedFraction,
            before.reserveDust,
            before.reserveDustFraction,
            before.supplyIndex
        );
        assertEq(
            uint256(afterLiq.reserveShares) - before.reserveShares,
            uint256(collateralShares) + foldShares,
            "reserveShares = the integral re-home PLUS the wedge and the pool's rounding unit, folded"
        );
        assertEq(afterLiq.reserveDust, foldDust, "and the sub-share remainder was banked, not dropped");
        assertEq(afterLiq.reserveDustFraction, foldFraction, "to the RAY fraction");
    }

    function _lpClaim(Ledger memory l) internal pure returns (uint256) {
        return SupplyIndex._lpPricingBasis(l.reserveShares, l.supplyIndex, l.reserveDust, l.reserveDustFraction);
    }
}
