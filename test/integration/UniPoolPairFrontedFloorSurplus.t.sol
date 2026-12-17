// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FeeParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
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
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for LiquidationEntryBasisHarness;

contract UniPoolPairFrontedFloorSurplusTest is Test {
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);
    address internal supplierA = address(0xAA01);
    address internal supplierB = address(0xBB01);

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

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_overpaidInterestAccruesCreditAndClaimsConsumeIt() public {
        _supply(supplierA, 2000e18);
        _supply(supplierB, 2000e18);
        (LoanId id, LoanInfo memory loan) = _borrow(300e18, 200);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        (uint256 withdrawnA, uint128 principalA) = _unlendAll(supplierA);
        int128 frontAfterA = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(withdrawnA, principalA, "supplier A exits with an interest leg");
        assertEq(int256(frontAfterA), int256(withdrawnA - principalA), "the ledger books A's full interest leg exactly");

        uint256 paid = _repay(id, loan.amount);
        uint256 interestPaid = paid - loan.amount;
        int128 frontAfterRepay = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(interestPaid, uint256(uint128(frontAfterA)), "the repay delivers more interest than was claimed");
        assertLt(frontAfterRepay, 0, "the overpaid interest is recorded as a negative (prepaid) ledger");
        assertLe(
            int256(frontAfterA) - int256(frontAfterRepay),
            int256(interestPaid),
            "the ledger decrement never exceeds the arriving interest cash"
        );

        (uint256 withdrawnB, uint128 principalB) = _unlendAll(supplierB);
        int128 frontAfterB = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(withdrawnB, principalB, "supplier B exits with an interest leg");
        assertEq(
            int256(frontAfterB),
            int256(frontAfterRepay) + int256(withdrawnB - principalB),
            "B's claim consumes the prepaid credit exactly"
        );
        assertLt(frontAfterB, 0, "the remaining credit is still recorded");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_donationDoesNotMoveTheLedger() public {
        _supply(supplierA, 2000e18);
        _supply(supplierB, 2000e18);
        _borrow(300e18, 200);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        uint256 snapshot = vm.snapshotState();
        (uint256 withdrawnBaseline,) = _unlendAll(supplierA);
        int128 frontBaseline = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(frontBaseline, 0, "A's interest leg is booked");
        vm.revertToState(snapshot);

        uint128 donation = uint128(frontBaseline / 2);
        token0.mint(address(this), donation);
        token0.transfer(address(pair), donation);

        (uint256 withdrawnDonated, uint128 principalA) = _unlendAll(supplierA);
        int128 frontDonated = IUniPoolPair(address(pair)).getFrontedYield(true);

        assertEq(withdrawnDonated, withdrawnBaseline, "the donation does not change what the exit is owed");
        assertEq(frontDonated, frontBaseline, "the ledger is donation-immune: it tracks interest flows, not balances");
        assertGt(withdrawnDonated, principalA, "the interest leg is still paid in full");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_interestRate_pricesThePositiveFrontAndIgnoresThePrepaidCredit() public {
        _supply(supplierA, 2000e18);
        _supply(supplierB, 2000e18);
        (LoanId id, LoanInfo memory loan) = _borrow(300e18, 200);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _unlendAll(supplierA);
        int128 front = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(front, 0, "setup: supplier A's exit left an outstanding front");

        uint256 tb = pair.ledger0().totalBorrowed;
        uint256 gross = tb + uint256(uint128(front));
        uint256 cap = _sideCap0();
        InterestParams memory p = _params0();
        uint256 rate = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        assertEq(rate, State._calcInterestRate(gross, cap, p), "the rate prices totalBorrowed + max(fronted, 0)");
        assertGt(rate, State._calcInterestRate(tb, cap, p), "the outstanding front raises the rate");

        pair.updateState();
        uint256 mNow = IUniPoolPair(address(pair)).getInterestMultiplier0();
        assertEq(
            IUniPoolPair(address(pair)).previewInterestMultiplier0(vm.getBlockTimestamp() + 1 days),
            State._calcInterestMultiplier(1 days, uint128(tb), gross, cap, p, mNow),
            "the accrual compounds the front-inclusive rate"
        );

        _repay(id, loan.amount);
        assertLt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the repay left a prepaid credit");
        _borrow(300e18, 200);
        int128 credit = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertLt(credit, 0, "the credit survives the new borrow");

        tb = pair.ledger0().totalBorrowed;
        cap = _sideCap0();
        assertEq(
            IUniPoolPair(address(pair)).calcVariableInterestRate0(),
            State._calcInterestRate(tb, cap, p),
            "the prepaid credit does not lower the rate: utilization reads max(fronted, 0) == 0"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_utilizationFee_pricesThePositiveFrontAndIgnoresThePrepaidCredit() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setUtilizationFee(90_000, 10_000, pairs);
        _supply(supplierA, 2000e18);
        _supply(supplierB, 2000e18);
        (LoanId id, LoanInfo memory loan) = _borrow(300e18, 200);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _unlendAll(supplierA);
        int128 front = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(front, 0, "setup: an outstanding front");
        uint256 gross = pair.ledger0().totalBorrowed + uint256(uint128(front));
        assertEq(_surchargeFree0(), _expectedFree0(gross), "the surcharge reads totalBorrowed + max(fronted, 0)");
        assertLt(_surchargeFree0(), _expectedFree0(pair.ledger0().totalBorrowed), "the front depletes the reserve");

        _repay(id, loan.amount);
        _borrow(300e18, 200);
        assertLt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "setup: a prepaid credit with live debt");
        assertEq(
            _surchargeFree0(),
            _expectedFree0(pair.ledger0().totalBorrowed),
            "the prepaid credit does not refill the reserve: max(fronted, 0) == 0"
        );
    }

    function _surchargeFree0() internal view returns (uint256 free_) {
        (,, FeeParams memory fees) = IUniPoolPair(address(pair)).getReservesAndFees();
        free_ = fees.freeReserve0;
    }

    function _expectedFree0(uint256 gross) internal view returns (uint256 free_) {
        (uint256 lentTotal, uint256 lendableTotal) = _lentWeights0();
        uint256 reserve = pair.ledger0().pricingReserve;
        uint256 spill = Availability._calcEscrowAttribution(
            gross,
            reserve,
            IUniPoolPair(address(pair)).getBorrowLimitBps(),
            IUniPoolPair(address(pair)).getLendBorrowBps(),
            lentTotal,
            lendableTotal
        );
        free_ = reserve > gross - spill ? reserve - (gross - spill) : 0;
    }

    function _lentWeights0() internal view returns (uint256 lentTotal_, uint256 lendableTotal_) {
        (
            uint128 orderBalance,
            uint128 collateralBalance,
            uint128 supplyBalance,
            uint128 lentOrderTotal,
            uint128 lentCollatTotal,
        ) = IUniPoolPair(address(pair)).getSideLedger(true);
        lentTotal_ = uint256(lentOrderTotal) + lentCollatTotal + supplyBalance;
        lendableTotal_ = (lentOrderTotal < orderBalance ? lentOrderTotal : orderBalance)
            + (lentCollatTotal < collateralBalance ? lentCollatTotal : collateralBalance) + supplyBalance;
    }

    function _sideCap0() internal view returns (uint256 cap_) {
        (,, uint128 supplyBalance, uint128 lentOrderTotal, uint128 lentCollatTotal,) =
            IUniPoolPair(address(pair)).getSideLedger(true);
        cap_ = Availability._calcSideCap(
            pair.ledger0().pricingReserve,
            IUniPoolPair(address(pair)).getBorrowLimitBps(),
            IUniPoolPair(address(pair)).getLendBorrowBps(),
            IUniPoolPair(address(pair)).getLendFactor(true),
            lentOrderTotal,
            lentCollatTotal,
            supplyBalance,
            false
        );
    }

    function _params0() internal view returns (InterestParams memory p_) {
        (p_,) = IUniPoolPair(address(pair)).getInterestParams();
    }

    function _supply(address supplier, uint128 amount) internal {
        token0.mint(supplier, amount);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _unlendAll(address supplier) internal returns (uint256 withdrawn_, uint128 principal_) {
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        vm.prank(supplier);
        (withdrawn_, principal_) = pair.unlendShares(true, held, address(0));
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
}
