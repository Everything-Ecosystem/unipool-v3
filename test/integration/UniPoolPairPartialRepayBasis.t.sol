// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_SCALED_DEBT } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { UniPoolPairInterestRayPrecisionFixture } from "./UniPoolPairInterestRayPrecision.t.sol";
import {
    LiquidationEntryBasisHarness,
    deployLiquidationEntryBasisHarness
} from "./UniPoolPairLiquidationEntryBasis.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for LiquidationEntryBasisHarness;

contract UniPoolPairPartialRepayBasisTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant COARSE_MULTIPLIER = 1e10 * RAY;
    uint128 constant SCALED_RESIDUE_UNDER_THE_FLOOR = UniPoolFactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
    uint128 constant SCALED_RESIDUE_OVER_THE_FLOOR = 100 * UniPoolFactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
    int16 constant LARGE_LOAN_TICKS = 4;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    LiquidationEntryBasisHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        LiquidationEntryBasisHarness impl = deployLiquidationEntryBasisHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 100_000e18, 100_000e18, lp);
        pair = LiquidationEntryBasisHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);

        token0.mint(borrower, 100_000_000e18);
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_partialRepay_neverWritesOffMorePrincipalThanItCollects() public {
        _seasonAt(1e6 * RAY);
        (LoanId id, LoanInfo memory loan) = _borrow(1e18, 1000);
        assertLt(loan.scaledDebt, loan.amount, "the seasoned multiplier makes the scaled slice coarser than the raw");

        // Sit an order of magnitude clear of the repay residual floor, NOT one wei above it. The over-write-off
        // this test pins is bounded by one scaled unit (M/RAY) whatever the slice, so hugging the floor buys no
        // sensitivity — it only guarantees the test goes red again the next time that floor moves. The odd `+ 1`
        // keeps the slice off an exact pro-rata ratio, where `amountToRepay == params.amount` and the clamp under
        // test would be inert.
        uint128 requested = loan.amount - (2 * _minBorrow0() + 1);
        uint256 borrowedBefore = pair.ledger0().totalBorrowed;
        uint256 paid = _repay(id, requested);
        uint256 principalWrittenOff = borrowedBefore - pair.ledger0().totalBorrowed;

        assertLt(paid, requested, "the floored slice charges less cash than the principal the repay asked to clear");
        assertGe(paid, principalWrittenOff, "a partial repay must collect the principal it writes off");
    }

    function testFuzz_partialRepay_neverWritesOffMorePrincipalThanItCollects(
        uint256 multiplier,
        uint128 principal,
        uint256 slice
    ) public {
        _seasonAt(bound(multiplier, RAY, 1e6 * RAY));
        (LoanId id, LoanInfo memory loan) = _borrow(uint128(bound(principal, 1e16, 1e18)), 1000);
        // `hi` carries the same margin and the same anti-exactness offset as the deterministic slice: at
        // `amount - minTokenAmount` exactly, a round principal divides evenly and the clamp goes inert — and that is
        // precisely the value `bound()` biases toward.
        uint128 repaid =
            uint128(bound(slice, uint256(loan.amount) / 1000, uint256(loan.amount) - (2 * _minBorrow0() + 1)));

        uint256 borrowedBefore = pair.ledger0().totalBorrowed;
        uint256 paid = _repay(id, repaid);
        uint256 principalWrittenOff = borrowedBefore - pair.ledger0().totalBorrowed;

        assertGe(paid, principalWrittenOff, "a partial repay must collect the principal it writes off");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_partialRepay_largeLoansNeverWriteOffMorePrincipalThanTheyCollectAtAnySlice(
        uint256 multiplier,
        uint256 principal,
        uint256 slice
    ) public {
        _seasonAt(bound(multiplier, RAY, 1e6 * RAY));
        (LoanId id, LoanInfo memory loan) =
            _borrow(uint128(bound(principal, 1e18, _largestLoanAt(LARGE_LOAN_TICKS))), LARGE_LOAN_TICKS);
        _assertSliceCollectsItsWriteOff(
            id, loan, uint128(bound(slice, 1, uint256(loan.amount) - (2 * _minBorrow0() + 1)))
        );
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_partialRepay_slicesFromOneWeiToAFewScaledUnitsNeverWriteOffMorePrincipalThanTheyCollect(
        uint256 multiplier,
        uint256 principal,
        uint256 slice
    ) public {
        _seasonAt(bound(multiplier, RAY, 1e6 * RAY));
        (LoanId id, LoanInfo memory loan) =
            _borrow(uint128(bound(principal, 1e18, _largestLoanAt(LARGE_LOAN_TICKS))), LARGE_LOAN_TICKS);
        uint256 fourUnits = 4 * uint256(loan.amount).divUp(loan.scaledDebt);
        _assertSliceCollectsItsWriteOff(id, loan, uint128(bound(slice, 1, fourUnits)));
    }

    function test_partialRepay_aOneWeiSliceOfALargeLoanAtTheMillionfoldMultiplierIsRefusedAsRemovingNoScaledDebt()
        public
    {
        _seasonAt(1e6 * RAY);
        (LoanId id, LoanInfo memory loan) = _borrow(uint128(_largestLoanAt(LARGE_LOAN_TICKS)), LARGE_LOAN_TICKS);
        assertGt(loan.amount, 100e18, "a loan a hundred times the old fuzz domain's largest");
        _assertSliceCollectsItsWriteOff(id, loan, 1);
        assertEq(IUniPoolPair(address(pair)).getLoan(id).amount, loan.amount, "the refused slice leaves the loan whole");
    }

    function test_partialRepay_aOneScaledUnitSliceOfALargeLoanAtTheMillionfoldMultiplierCollectsItsWriteOff() public {
        _seasonAt(1e6 * RAY + 7);
        (LoanId id, LoanInfo memory loan) = _borrow(uint128(_largestLoanAt(LARGE_LOAN_TICKS)), LARGE_LOAN_TICKS);
        uint128 oneUnit = uint128(uint256(loan.amount).divUp(loan.scaledDebt));
        _assertSliceCollectsItsWriteOff(id, loan, oneUnit);
        assertLt(IUniPoolPair(address(pair)).getLoan(id).scaledDebt, loan.scaledDebt, "the slice removed a scaled unit");
    }

    function _assertSliceCollectsItsWriteOff(LoanId id, LoanInfo memory loan, uint128 repaid) internal {
        uint256 removed = uint256(loan.scaledDebt).fullMulDiv(repaid, loan.amount);
        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: repaid,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        if (removed == 0 || loan.scaledDebt - removed < MIN_SCALED_DEBT) {
            vm.prank(borrower);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
            pair.repay(rp);
            return;
        }
        uint256 borrowedBefore = pair.ledger0().totalBorrowed;
        uint256 paid = _repay(id, repaid);
        uint256 principalWrittenOff = borrowedBefore - pair.ledger0().totalBorrowed;
        assertGe(paid, principalWrittenOff, "a partial repay must collect the principal it writes off");
        LoanInfo memory rest = IUniPoolPair(address(pair)).getLoan(id);
        assertGe(
            Repay._calcAmountToRepay(rest.scaledDebt, IUniPoolPair(address(pair)).getInterestMultiplier0()),
            rest.amount,
            "the survivor's scaled slice still collects its principal at the close"
        );
    }

    function _largestLoanAt(int16 extraTicks) internal returns (uint256 amount_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 tick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks;
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, true);
        amount_ = FixedPointMathLib.min(onTick, inRange) / 2;
    }

    /// @notice The repay-side residual floor itself: a partial repay may not leave a stub too small to re-borrow.
    /// @dev The guard is in UniPoolPairRepay (`loan.amount - params.amount >= minTokenAmount`). The two tests above
    /// steer clear of the floor, so the branch is pinned deliberately here.
    function test_partialRepay_revertsWhenTheResidualWouldBeUnborrowable() public {
        _seasonAt(1e6 * RAY);
        (LoanId id, LoanInfo memory loan) = _borrow(1e18, 1000);

        uint128 min0 = _minBorrow0();
        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: loan.amount - (min0 - 1), // residual = min0 - 1, one wei under the floor
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        pair.repay(rp);
    }

    /// @notice The other side of that floor: a residual sitting exactly ON it is admitted.
    function test_partialRepay_admitsAResidualExactlyOnTheFloor() public {
        _seasonAt(1e6 * RAY);
        (LoanId id, LoanInfo memory loan) = _borrow(1e18, 1000);

        uint128 min0 = _minBorrow0();
        uint256 borrowedBefore = pair.ledger0().totalBorrowed;
        uint256 paid = _repay(id, loan.amount - min0);

        assertGe(
            paid, borrowedBefore - pair.ledger0().totalBorrowed, "the boundary repay still collects what it writes off"
        );
        assertEq(
            IUniPoolPair(address(pair)).getLoan(id).amount, min0, "a residual exactly on the floor survives as a loan"
        );
    }

    function test_partialRepay_revertsWhenTheScaledResidualFallsUnderTheMinimumScaledDebt() public {
        _seasonAt(COARSE_MULTIPLIER);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(true, UniPoolFactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, pairs);
        (LoanId id, LoanInfo memory loan) = _borrow(1e18, 1000);
        assertLt(loan.scaledDebt, uint256(loan.amount) / SCALED_RESIDUE_UNDER_THE_FLOOR * MIN_SCALED_DEBT);

        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: loan.amount - SCALED_RESIDUE_UNDER_THE_FLOOR,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.repay(rp);

        _repay(id, loan.amount - SCALED_RESIDUE_OVER_THE_FLOOR);
        LoanInfo memory rest = IUniPoolPair(address(pair)).getLoan(id);
        assertEq(rest.amount, SCALED_RESIDUE_OVER_THE_FLOOR);
        assertGe(rest.scaledDebt, MIN_SCALED_DEBT);
    }

    function _seasonAt(uint256 multiplier) internal {
        _borrow(_minBorrow0(), 1200);
        pair.forceInterestMultiplier(true, multiplier);
    }

    function _repay(LoanId id, uint128 amount) internal returns (uint256 paid_) {
        uint256 balanceBefore = token0.balanceOf(borrower);
        vm.prank(borrower);
        (bool ok,) = pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        assertTrue(ok, "the loan repaid rather than liquidating");
        paid_ = balanceBefore - token0.balanceOf(borrower);
    }

    function _borrow(uint128 amount, int16 extraTicks) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _minBorrow0() internal view returns (uint128 min0_) {
        (min0_,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
    }
}

contract UniPoolPairPartialRepaySurvivorTest is UniPoolPairInterestRayPrecisionFixture {
    uint128 internal constant SURVIVOR_AMOUNT = 164_924_325_316_441_158_833;
    uint128 internal constant SURVIVOR_FIRST = 80_007_713_138_402_924_286;
    uint128 internal constant SURVIVOR_SECOND = 34_789_744_326_600_389_118;

    function test_twoPartialRepaysThenClose_collectEveryPrincipalTheyWriteOff() public {
        _openSeasoned(0);
        _closeAfterTwoSlices(SURVIVOR_AMOUNT, SURVIVOR_FIRST, SURVIVOR_SECOND);
    }

    function testFuzz_twoPartialRepaysThenClose_collectEveryPrincipalTheyWriteOff(
        uint256 pick,
        uint256 amountSeed,
        uint256 firstSeed,
        uint256 secondSeed
    ) public {
        _openSeasoned(pick);
        (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(true, 100), true);
        uint256 lo = FixedPointMathLib.max(uint256(_minOrder(true)) * 40, 1e5) + 7;
        uint256 hi = FixedPointMathLib.max(FixedPointMathLib.min(onTick, inRange) / 2, lo);
        uint128 amount = uint128(bound(amountSeed, lo, hi));
        uint128 first = uint128(bound(firstSeed, amount / 40, amount / 2));
        uint128 second = uint128(bound(secondSeed, (amount - first) / 40, (amount - first) / 2));
        _closeAfterTwoSlices(amount, first, second);
    }

    function _openSeasoned(uint256 pick) internal {
        _open(_config(pick));
        _fivePercent(true, 150_000);
        _season(true);
    }

    function _closeAfterTwoSlices(uint128 amount, uint128 first, uint128 second) internal {
        LoanId id = _borrowAt(true, amount, 100);
        uint256 writtenOff = _repaySlice(id, first);
        _assertSurvivorCollectsItsPrincipal(id);
        writtenOff += _repaySlice(id, second);
        _assertSurvivorCollectsItsPrincipal(id);
        writtenOff += _repaySlice(id, ipair.getLoan(id).amount);
        assertEq(ipair.getLoan(id).owner, address(0), "the close deletes the loan");
        assertEq(writtenOff, amount, "the three repays write off the whole principal");
    }

    function _repaySlice(LoanId id, uint128 amount) internal returns (uint256 writtenOff_) {
        DecimalMockERC20 debtToken = _token(true);
        debtToken.mint(borrower, uint256(amount) * 2 + 1e18);
        uint256 borrowedBefore = _ledger(true).totalBorrowed;
        uint256 balanceBefore = debtToken.balanceOf(borrower);
        vm.startPrank(borrower);
        debtToken.approve(address(pair), type(uint256).max);
        ipair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        writtenOff_ = borrowedBefore - _ledger(true).totalBorrowed;
        assertGe(
            balanceBefore - debtToken.balanceOf(borrower), writtenOff_, "a repay collects the principal it writes off"
        );
        _assertBacked(true);
    }

    function _assertSurvivorCollectsItsPrincipal(LoanId id) internal view {
        LoanInfo memory loan = ipair.getLoan(id);
        assertGe(
            Repay._calcAmountToRepay(loan.scaledDebt, ipair.getInterestMultiplier0()),
            loan.amount,
            "the survivor's scaled slice still collects its principal at the close"
        );
    }
}
