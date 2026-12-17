// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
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
import {
    LiquidationEntryBasisHarness,
    deployLiquidationEntryBasisHarness
} from "./UniPoolPairLiquidationEntryBasis.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger, MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for LiquidationEntryBasisHarness;

contract UniPoolPairBorrowCreditBasisTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;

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

    function test_repay_atSeasonedMultiplierDeliversTheDebtItRemoves() public {
        _borrow(1e15, 1000);
        pair.forceInterestMultiplier(true, 10 * RAY);

        (LoanId id, LoanInfo memory loan) = _borrow(1e18 + 7, 1000);
        assertEq(
            loan.scaledDebt,
            SupplyIndex._scaledDebt(loan.amount, 10 * RAY),
            "the loan entered at the seasoned multiplier"
        );
        uint256 carried = uint256(loan.scaledDebt).fullMulDivUp(10 * RAY, RAY);
        assertGt(carried, loan.amount, "the ceil in the stored slice carries debt above the raw principal");

        uint256 debtBefore = _aggregateDebt();
        uint256 paid = _repayInFull(id, loan);
        assertEq(paid, carried, "the repay collects exactly the slice it removes, valued at the multiplier");
        assertGe(paid, debtBefore - _aggregateDebt(), "the cash delivered covers the debt the accumulator dropped");
    }

    function test_repay_leavesNoUncollectedSupplierReceivable() public {
        (LoanId anchorId, LoanInfo memory anchor) = _borrow(1e15, 1000);
        pair.forceInterestMultiplier(true, 10 * RAY);
        (LoanId id, LoanInfo memory loan) = _borrow(1e18 + 7, 1000);

        _repayInFull(id, loan);
        _repayInFull(anchorId, anchor);

        Ledger memory l = pair.ledger0();
        assertEq(l.scaledBorrow, 0, "a full unwind leaves no scaled debt");
        assertEq(
            SupplyIndex._supplierUnpaidInterest(l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, 0, 0),
            0,
            "no receivable survives a full unwind"
        );
        assertLe(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "no positive front survives a full unwind");
    }

    function testFuzz_repay_collectsAtLeastTheDebtItRemoves(uint128 amount, uint256 entryMul) public {
        _borrow(1e15, 1000);
        pair.forceInterestMultiplier(true, bound(entryMul, RAY, 10 * RAY));

        (LoanId id, LoanInfo memory loan) = _borrow(uint128(bound(amount, 1e15, 1e18)), 1000);
        uint256 debtBefore = _aggregateDebt();
        assertGe(
            _repayInFull(id, loan),
            debtBefore - _aggregateDebt(),
            "the repay never collects less than the debt it removed from the accumulator"
        );
    }

    function testFuzz_partialRepay_collectsAtLeastTheDebtItRemoves(uint128 amount, uint256 entryMul, uint256 part)
        public
    {
        _borrow(1e15, 1000);
        pair.forceInterestMultiplier(true, bound(entryMul, RAY, 10 * RAY));

        (LoanId id, LoanInfo memory loan) = _borrow(uint128(bound(amount, 2e15, 1e18)), 1000);
        uint128 slice = uint128(bound(part, 1e12, loan.amount - 1e15));

        uint256 debtBefore = _aggregateDebt();
        uint256 paid = _repay(id, slice);
        assertGe(paid, debtBefore - _aggregateDebt(), "a partial repay never collects less than the debt it removed");
    }

    function test_partialRepay_revertsWhenItWouldRemoveNoDebt() public {
        _borrow(1e15, 1000);
        pair.forceInterestMultiplier(true, 10 * RAY);
        (LoanId id,) = _borrow(1e18 + 7, 1000);

        RepayParams memory params = RepayParams({
            loanId: id,
            amount: 1,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.repay(params);
    }

    function _aggregateDebt() internal view returns (uint256) {
        Ledger memory l = pair.ledger0();
        return SupplyIndex._aggregateDebt(l.scaledBorrow, l.interestMultiplier);
    }

    function _repayInFull(LoanId id, LoanInfo memory loan) internal returns (uint256 paid_) {
        paid_ = _repay(id, loan.amount);
    }

    function _repay(LoanId id, uint128 amount) internal returns (uint256 paid_) {
        uint256 balBefore = token0.balanceOf(borrower);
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
        paid_ = balBefore - token0.balanceOf(borrower);
    }

    function _borrow(uint128 amount, int16 extraTicks) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        BorrowParams memory bp = _borrowParams(amount, extraTicks);
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _borrowParams(uint128 amount, int16 extraTicks) internal returns (BorrowParams memory bp_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        bp_ = BorrowParams({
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
    }
}

contract UniPoolPairMinScaledDebtFloorTest is Test {
    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    UniPoolFactory internal factory;
    LiquidationEntryBasisHarness internal pair;

    function setUp() public {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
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
        token0.setDecimals(6);
        token1.setDecimals(18);
        token0.mint(owner, 1_000_000e6);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e6, 1_000_000e18, lp);
        pair = LiquidationEntryBasisHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);

        token0.mint(borrower, 1_000_000e6);
        token1.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_revertsBelowTheMinimumScaledDebt() public {
        _borrow(1e6, 1000);
        pair.forceInterestMultiplier(true, 10 * RAY);
        BorrowParams memory bp = _borrowParams(5e3, 1000);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.borrow(bp);
    }

    function test_borrow_admitsAtTheMinimumScaledDebt() public {
        _borrow(1e6, 1000);
        pair.forceInterestMultiplier(true, 10 * RAY);
        (, LoanInfo memory loan) = _borrow(1e4, 1000);
        assertEq(loan.scaledDebt, 1e3, "a loan sitting exactly on the floor is admitted");
    }

    function _borrow(uint128 amount, int16 extraTicks) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        BorrowParams memory bp = _borrowParams(amount, extraTicks);
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _borrowParams(uint128 amount, int16 extraTicks) internal returns (BorrowParams memory bp_) {
        pair.updateState();
        (, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                FixedPointMathLib.fullMulDivUp(WAD, WAD, priceSell),
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        bp_ = BorrowParams({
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
    }
}
