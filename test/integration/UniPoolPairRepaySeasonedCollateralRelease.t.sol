// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayResidualFixture } from "./UniPoolPairRepayResidualFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairRepaySeasonedCollateralReleaseTest is UniPoolPairRepayResidualFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant SEASONED = 1e6 * RAY;

    struct Expected {
        uint256 removed;
        uint256 principalRepaid;
        uint256 principalReleased;
        uint256 released;
        uint256 releasedOnTheRequest;
    }

    function setUp() public override {
        super.setUp();
        _deployPair(18, 18, 100_000, 100_000);
    }

    function test_partialRepay_seasoned_releasesCollateralForThePrincipalItWritesOff() public {
        _seasonToken0At(SEASONED);
        (LoanId id, LoanInfo memory loan) = _borrow(true, 1e18 + 7, 1000);
        uint128 requested = uint128(loan.amount / 2 + 999_999);

        Expected memory e = _expected(loan, requested);
        assertLt(e.principalReleased, requested, "the floored slice releases for less principal than the request");
        assertLt(e.released, e.releasedOnTheRequest, "the request would have released more collateral");

        (uint256 released, uint256 writtenOff) = _repayMeasured(id, requested);

        assertEq(released, e.released, "the release follows the principal of the removed slice, floored");
        assertEq(writtenOff, e.principalRepaid, "the write-off follows the removed slice, rounded up");
        assertLe(released * loan.amount, writtenOff * loan.collateral, "no collateral beyond the principal written off");
        _assertSurvivorBacked(id, loan, released, writtenOff);
    }

    function test_partialRepay_seasoned_survivorCoversAFreshBorrowAtItsTick() public {
        _seasonToken0At(SEASONED);
        (LoanId id, LoanInfo memory loan) = _borrow(true, 1e18 + 7, 1000);

        _repayMeasured(id, uint128(loan.amount / 3 + 777_777));

        LoanInfo memory survivor = ipair.getLoan(id);
        assertGe(
            survivor.collateral,
            _freshCollateral(survivor.tick, survivor.amount),
            "the survivor holds at least what a fresh loan of its principal posts at its tick"
        );
    }

    function testFuzz_partialRepay_seasoned_releasesNoCollateralBeyondThePrincipalWrittenOff(
        uint256 multiplier,
        uint128 principal,
        uint256 slice
    ) public {
        _seasonToken0At(bound(multiplier, RAY, SEASONED));
        (LoanId id, LoanInfo memory loan) = _borrow(true, uint128(bound(principal, 1e16, 1e18)), 1000);
        (uint128 min0,) = ipair.getMinTokenAmounts();
        uint128 requested = uint128(bound(slice, uint256(loan.amount) / 1000, uint256(loan.amount) - 2 * min0 - 1));

        Expected memory e = _expected(loan, requested);
        (uint256 released, uint256 writtenOff) = _repayMeasured(id, requested);

        assertEq(released, e.released, "the release follows the principal of the removed slice, floored");
        assertLe(released * loan.amount, writtenOff * loan.collateral, "no collateral beyond the principal written off");
        _assertSurvivorBacked(id, loan, released, writtenOff);
    }

    function _expected(LoanInfo memory loan, uint128 requested) internal view returns (Expected memory e_) {
        e_.removed = uint256(loan.scaledDebt).fullMulDiv(requested, loan.amount);
        uint256 amountToRepay = Repay._calcAmountToRepay(e_.removed, ipair.getInterestMultiplier0());
        e_.principalRepaid = FixedPointMathLib.min(e_.removed.fullMulDivUp(loan.amount, loan.scaledDebt), amountToRepay);
        e_.principalReleased = FixedPointMathLib.min(e_.removed.fullMulDiv(loan.amount, loan.scaledDebt), amountToRepay);
        e_.released = e_.principalReleased.fullMulDiv(loan.collateral, loan.amount);
        e_.releasedOnTheRequest = uint256(requested).fullMulDiv(loan.collateral, loan.amount);
    }

    function _repayMeasured(LoanId id, uint128 requested) internal returns (uint256 released_, uint256 writtenOff_) {
        uint256 collateralBefore = token1.balanceOf(borrower);
        uint256 borrowedBefore = pair.ledger0().totalBorrowed;
        _repay(borrower, id, requested);
        released_ = token1.balanceOf(borrower) - collateralBefore;
        writtenOff_ = borrowedBefore - pair.ledger0().totalBorrowed;
    }

    function _assertSurvivorBacked(LoanId id, LoanInfo memory loan, uint256 released, uint256 writtenOff)
        internal
        view
    {
        LoanInfo memory survivor = ipair.getLoan(id);
        assertEq(survivor.collateral, loan.collateral - released, "the survivor keeps the unreleased collateral");
        assertEq(survivor.amount, loan.amount - writtenOff, "the survivor keeps the principal not written off");
        assertGe(
            uint256(survivor.collateral) * loan.amount,
            uint256(loan.collateral) * survivor.amount,
            "the survivor's collateral per unit of principal never falls below the loan's"
        );
    }

    function _freshCollateral(int24 tick, uint128 amount) internal returns (uint128 collateral_) {
        uint256 snapshot = vm.snapshotState();
        BorrowParams memory bp = _borrowParams(true, amount, 0);
        bp.loanParams.liquidationTick = tick;
        bp.owner = heir;
        bp.to = heir;
        vm.prank(heir);
        (, collateral_) = ipair.borrowTracked(bp);
        vm.revertToState(snapshot);
    }
}
