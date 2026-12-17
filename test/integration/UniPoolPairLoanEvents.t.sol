// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    LoanData,
    LoanId,
    LoanInfo,
    LoanParams,
    LoanRepaidData,
    RepayParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { deployLoanEventsHarness } from "../harness/LoanEventsHarness.t.sol";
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
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairLoanEventsTest is Test {
    struct ToggledEvt {
        bool isToken0;
        bool isLent;
        uint128 collateral;
        uint128 collateralShares;
        uint128 yieldCrystallized;
        uint128 fronted;
        uint128 lentCollatTotalAfter;
        uint128 collateralBalanceAfter;
        uint256 collateralWedge;
    }

    struct TickEvt {
        bool isToken0;
        uint256 loans;
        uint128 amount;
        uint128 collateral;
        uint128 lentCollateral;
        uint256 scaledDebt;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployLoanEventsHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));
    }

    function _findLog(bytes32 selector) internal returns (bool found, Vm.Log memory log) {
        return _findLog(vm.getRecordedLogs(), selector);
    }

    function _findLog(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found, Vm.Log memory log) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                return (true, logs[i]);
            }
        }
    }

    function _liqTick(int16 offset) internal returns (int24 tick) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r1 * 1e18) / r0;
        tick = IUniPoolPair(address(pair))
            .calcTickAtPrice(price, IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + offset;
    }

    function _borrowParams(uint128 amount, int24 tick) internal view returns (BorrowParams memory) {
        return BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _openLoan(uint128 amount, bool lent) internal returns (LoanId loanId) {
        return _openLoanAtOffset(amount, lent, 4);
    }

    /// @dev `lent` is a POST-borrow opt-in ({IUniPoolPairCore.lendCollateral}): `borrow` admits pure custody, so a
    /// lent loan is two calls and the events under test come from the second one.
    function _openLoanAtOffset(uint128 amount, bool lent, int16 offset) internal returns (LoanId loanId) {
        int24 tick = _liqTick(offset);
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(_borrowParams(amount, tick));
        if (lent) pair.lendCollateral(loanId);
        vm.stopPrank();
    }

    function _openDriverToken1Loan(uint128 amount) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r0 * 1e18) / r1;
        int24 tick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                price,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 30;
        token0.mint(trader, 5_000_000e18);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: trader,
                to: trader,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _accrueCollateralSide(bool realize) internal {
        LoanId driverId = _openDriverToken1Loan(5000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        if (!realize) return;
        LoanInfo memory driver = IUniPoolPair(address(pair)).getLoan(driverId);
        uint256 owed = Repay._calcAmountToRepay(driver.scaledDebt, IUniPoolPair(address(pair)).getInterestMultiplier1());
        token1.mint(trader, owed + 1e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: driverId,
                amount: driver.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        pair.updateState();
    }

    function _repay(LoanId loanId, uint128 amount) internal {
        token0.mint(borrower, amount);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _decodeTickId(TickId tickId) internal pure returns (int24 tick, uint232 version) {
        uint256 raw = TickId.unwrap(tickId);
        tick = int24(uint24(raw >> 232));
        version = uint232(raw);
    }

    function test_borrow_emitsLoanWithTickIdAndFee() public {
        int24 tick = _liqTick(4);
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        (LoanId loanId,) = pair.borrowTracked(_borrowParams(1e19, tick));
        vm.stopPrank();

        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.Loan.selector);
        assertTrue(found, "Loan emitted");
        assertEq(log.topics[1], bytes32(uint256(uint160(borrower))), "owner topic");
        assertEq(uint256(log.topics[3]), LoanId.unwrap(loanId), "loanId topic");

        LoanData memory d = abi.decode(log.data, (LoanData));
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        (int24 eventTick, uint232 eventVersion) = _decodeTickId(d.tickId);
        assertEq(eventTick, loan.tick, "tickId round-trips the liquidation tick");
        assertEq(eventVersion, uint232(loan.tickVersion), "tickId round-trips the tick version");
        assertTrue(d.isToken0, "borrowed side");
        assertEq(d.amount, loan.amount, "principal");
        assertEq(d.collateral, loan.collateral, "collateral");
        assertFalse(d.isLent, "non-lent custody");
        assertEq(d.collateralShares, 0, "no shares for non-lent collateral");
        assertGt(d.loanFeeAsCollat, 0, "the single-borrow path carries the actual fee");
        assertEq(d.entryMultiplier, IUniPoolPair(address(pair)).getInterestMultiplier0(), "entry multiplier");
    }

    function test_borrowMultiple_perLoanFeeZeroAggregateOnMultiLoans() public {
        int24 tick = _liqTick(4);
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = LoanParams({ amountOut: 5e18, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        loans[1] = LoanParams({ amountOut: 5e18, liquidationTick: tick + 1, maxCollateralIn: type(uint128).max });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: "" })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 loanEvents;
        bool foundMulti;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.Loan.selector) {
                LoanData memory d = abi.decode(logs[i].data, (LoanData));
                assertEq(d.loanFeeAsCollat, 0, "per-loan fee is zero on the multi path");
                loanEvents++;
            } else if (logs[i].topics[0] == IUniPoolPairCore.MultiLoans.selector) {
                foundMulti = true;
                (LoanId[] memory ids, uint128 totalFee) = abi.decode(logs[i].data, (LoanId[], uint128));
                assertEq(ids.length, 2, "both loans grouped");
                assertGt(totalFee, 0, "the aggregate fee rides on MultiLoans");
            }
        }
        assertEq(loanEvents, 2, "one Loan event per created loan");
        assertTrue(foundMulti, "MultiLoans emitted");
    }

    function test_repay_direct_settlementIdentity() public {
        LoanId loanId = _openLoan(1e19, false);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        token0.mint(borrower, 1e19);
        uint256 balBefore = token1.balanceOf(borrower);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 1e19,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.LoanRepaid.selector);
        assertTrue(found, "LoanRepaid emitted");
        assertEq(log.topics[3], bytes32(uint256(uint160(borrower))), "caller topic");
        LoanRepaidData memory d = abi.decode(log.data, (LoanRepaidData));
        assertEq(d.amount, 1e19, "principal repaid");
        assertEq(d.remainingAmount, 0, "full repay");
        assertEq(d.remainingCollateral, 0, "no collateral left");
        assertEq(d.collateralWithdrawn, loan.collateral, "full collateral released");
        assertEq(d.fronted, 0, "nothing fronted with non-lent collateral");
        assertEq(token1.balanceOf(borrower) - balBefore, d.collateralPayout, "payout amount paid real");
    }

    function test_repay_partial_settlementIdentity() public {
        LoanId loanId = _openLoan(1e19, false);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        token0.mint(borrower, 1e19);
        uint256 balBefore = token1.balanceOf(borrower);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 5e18,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.LoanRepaid.selector);
        assertTrue(found, "LoanRepaid emitted");
        LoanRepaidData memory d = abi.decode(log.data, (LoanRepaidData));
        LoanInfo memory after_ = IUniPoolPair(address(pair)).getLoan(loanId);
        assertEq(d.amount, 5e18, "partial principal repaid");
        assertEq(d.remainingAmount, after_.amount, "remaining principal matches storage");
        assertEq(d.remainingAmount, loan.amount - 5e18, "half the debt remains");
        assertEq(d.remainingCollateral, after_.collateral, "remaining collateral matches storage");
        assertEq(d.collateralWithdrawn, loan.collateral - after_.collateral, "withdrawn is the storage delta");
        assertEq(token1.balanceOf(borrower) - balBefore, d.collateralPayout, "payout amount paid real");
    }

    function test_repay_full_deletesLoanRecordAndReportsInactive() public {
        LoanId loanId = _openLoan(1e19, false);
        assertTrue(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "a live loan is active");

        _repay(loanId, 1e19);

        LoanInfo memory closed = IUniPoolPair(address(pair)).getLoan(loanId);
        assertEq(closed.owner, address(0), "owner zeroed");
        assertEq(closed.amount, 0, "principal cleared");
        assertEq(closed.collateral, 0, "collateral cleared");
        assertEq(closed.collateralShares, 0, "shares cleared");
        assertEq(closed.scaledDebt, 0, "scaled debt cleared");
        assertEq(closed.tickVersion, 0, "tick version cleared");
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "a repaid loan is not active");
    }

    function test_repay_full_revertsWhenRepaidAgain() public {
        LoanId loanId = _openLoan(1e19, false);
        _repay(loanId, 1e19);

        token0.mint(borrower, 1e19);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 1e19,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function test_repay_revertsWhenLoanNeverExisted() public {
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(
            RepayParams({
                loanId: LoanId.wrap(999_999),
                amount: 1e19,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function test_getIsLoanActive_falseForAClosedEntryOfALiveBatch() public {
        LoanId first = _openLoan(1e19, false);
        LoanId second = _openLoan(1e19, false);
        _repay(first, 1e19);

        assertEq(IUniPoolPair(address(pair)).getLoan(first).owner, address(0), "a closed entry reads as no loan");
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(first), "and is not live");
        assertTrue(IUniPoolPair(address(pair)).getIsLoanActive(second), "the other loan still is");
    }

    function test_repay_partial_keepsLoanRecordAndLiveness() public {
        LoanId loanId = _openLoan(1e19, false);
        LoanInfo memory opened = IUniPoolPair(address(pair)).getLoan(loanId);

        _repay(loanId, 5e18);

        LoanInfo memory live = IUniPoolPair(address(pair)).getLoan(loanId);
        assertEq(live.owner, borrower, "owner kept");
        assertEq(
            live.scaledDebt,
            opened.scaledDebt - FixedPointMathLib.fullMulDiv(opened.scaledDebt, 5e18, opened.amount),
            "entry multiplier kept"
        );
        assertEq(live.tickVersion, opened.tickVersion, "tick version kept");
        assertGt(live.scaledDebt, 0, "scaled debt remains");
        assertLt(live.scaledDebt, opened.scaledDebt, "scaled debt reduced");
        assertTrue(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "a partially repaid loan stays active");
    }

    function test_unlendCollateral_revertsWhenLoanFullyRepaid() public {
        LoanId loanId = _openLoan(1e19, true);

        _repay(loanId, 1e19);

        assertFalse(IUniPoolPair(address(pair)).getLoan(loanId).isLent, "lent flag went with the record");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.unlendCollateral(loanId);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_realizedYieldBooksFromThePrepaidCreditWithoutAFront() public {
        LoanId loanId = _openLoanAtOffset(1e19, true, 12);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        _accrueCollateralSide(true);
        int128 creditBefore = IUniPoolPair(address(pair)).getFrontedYield(false);
        assertLt(creditBefore, 0, "the driver repay left a prepaid credit on the collateral side");

        vm.prank(borrower);
        vm.recordLogs();
        pair.unlendCollateral(loanId);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool found, Vm.Log memory log) = _findLog(logs, IUniPoolPairCore.CollateralLendToggled.selector);
        assertTrue(found, "toggle emitted");
        ToggledEvt memory t = abi.decode(log.data, (ToggledEvt));
        assertFalse(t.isLent, "opted out");
        assertTrue(t.isToken0, "loan's borrowed side (token0)");
        assertGt(t.yieldCrystallized, 0, "accrued yield crystallized");
        assertEq(t.collateral, loan.collateral + t.yieldCrystallized, "post-toggle collateral carries the yield");
        assertEq(t.fronted, t.yieldCrystallized, "the full yield leg is booked onto the ledger");
        int128 creditAfter = IUniPoolPair(address(pair)).getFrontedYield(false);
        assertEq(int256(creditAfter), int256(creditBefore) + int256(uint256(t.fronted)), "the leg consumed the credit");
        assertLe(creditAfter, 0, "realized yield builds no positive front");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).collateral, t.collateral, "loan storage matches the event");

        (bool foundTick, Vm.Log memory tickLog) = _findLog(logs, IUniPoolPairCore.TickDataUpdated.selector);
        assertTrue(foundTick, "tick snapshot emitted");
        TickEvt memory tick = abi.decode(tickLog.data, (TickEvt));
        assertEq(tick.collateral, t.collateral, "tick collateral grew by the crystallized yield");
        assertEq(tick.lentCollateral, 0, "tick lent subset released");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_emitsFrontWhenYieldUnrealized() public {
        LoanId loanId = _openLoanAtOffset(1e19, true, 12);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        _accrueCollateralSide(false);

        vm.prank(borrower);
        vm.recordLogs();
        pair.unlendCollateral(loanId);

        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.CollateralLendToggled.selector);
        assertTrue(found, "toggle emitted");
        ToggledEvt memory t = abi.decode(log.data, (ToggledEvt));
        assertTrue(t.isToken0, "loan's borrowed side (token0)");
        assertGt(t.yieldCrystallized, 0, "unrealized yield crystallized");
        assertGt(t.fronted, 0, "the reserve fronted the unrealized yield");
        assertEq(t.collateral, loan.collateral + t.yieldCrystallized, "post-toggle collateral carries the yield");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).collateral, t.collateral, "loan storage matches the event");
    }

    function test_lendCollateral_emitsAmountsAndTickSnapshot() public {
        LoanId loanId = _openLoan(1e19, false);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        vm.prank(borrower);
        vm.recordLogs();
        pair.lendCollateral(loanId);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool found, Vm.Log memory log) = _findLog(logs, IUniPoolPairCore.CollateralLendToggled.selector);
        assertTrue(found, "toggle emitted");
        ToggledEvt memory t = abi.decode(log.data, (ToggledEvt));
        assertTrue(t.isLent, "opted in");
        assertTrue(t.isToken0, "loan's borrowed side (token0)");
        assertEq(t.collateral, loan.collateral, "collateral unchanged by a lend");
        assertGt(t.collateralShares, 0, "shares booked");
        assertEq(t.yieldCrystallized, 0, "no yield on a lend");
        assertEq(t.fronted, 0, "nothing fronted on a lend");
        assertEq(
            t.collateralWedge, IUniPoolPair(address(pair)).getLoan(loanId).collateralWedge, "event carries the wedge"
        );
        assertEq(
            t.lentCollatTotalAfter, loan.collateral - t.collateralWedge, "occupancy equals the only lent loan's image"
        );
        assertEq(t.collateralBalanceAfter, loan.collateral, "escrow aggregate equals the only loan");

        (bool foundTick, Vm.Log memory tickLog) = _findLog(logs, IUniPoolPairCore.TickDataUpdated.selector);
        assertTrue(foundTick, "tick snapshot emitted on a lend toggle");
        TickEvt memory tick = abi.decode(tickLog.data, (TickEvt));
        assertTrue(tick.isToken0, "loan grid side");
        assertEq(tick.loans, 1, "one loan in the tick");
        assertEq(tick.amount, loan.amount, "tick principal");
        assertEq(tick.collateral, loan.collateral, "tick collateral");
        assertEq(tick.lentCollateral, loan.collateral - t.collateralWedge, "tick lent subset after the toggle");
    }

    function test_unlendCollateral_emitsGrownValueAndTickSnapshot() public {
        LoanId loanId = _openLoan(1e19, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        vm.prank(borrower);
        vm.recordLogs();
        pair.unlendCollateral(loanId);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool found, Vm.Log memory log) = _findLog(logs, IUniPoolPairCore.CollateralLendToggled.selector);
        assertTrue(found, "toggle emitted");
        ToggledEvt memory t = abi.decode(log.data, (ToggledEvt));
        assertFalse(t.isLent, "opted out");
        assertTrue(t.isToken0, "loan's borrowed side (token0)");
        assertEq(t.collateral, loan.collateral + t.yieldCrystallized, "post-toggle collateral carries the yield");
        assertEq(t.collateralShares, 0, "shares fully released");
        assertEq(t.yieldCrystallized, 0, "no accrual window, no yield");
        assertEq(t.fronted, 0, "present value needs no front");
        assertEq(t.lentCollatTotalAfter, 0, "occupancy released");
        assertEq(t.collateralWedge, 0, "the opt-out zeroes the wedge");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).collateral, t.collateral, "loan storage matches the event");

        (bool foundTick, Vm.Log memory tickLog) = _findLog(logs, IUniPoolPairCore.TickDataUpdated.selector);
        assertTrue(foundTick, "tick snapshot emitted on an unlend toggle");
        TickEvt memory tick = abi.decode(tickLog.data, (TickEvt));
        assertEq(tick.collateral, t.collateral, "tick collateral grew by the crystallized yield");
        assertEq(tick.lentCollateral, 0, "tick lent subset released");
    }

    function test_transferLoan_emitsBothOwners() public {
        LoanId loanId = _openLoan(1e19, false);
        vm.prank(borrower);
        vm.recordLogs();
        pair.transferLoan(loanId, trader);

        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.LoanOwnershipTransferred.selector);
        assertTrue(found, "transfer emitted");
        assertEq(uint256(log.topics[1]), LoanId.unwrap(loanId), "loanId topic");
        assertEq(log.topics[2], bytes32(uint256(uint160(borrower))), "from topic");
        assertEq(log.topics[3], bytes32(uint256(uint160(trader))), "to topic");
        assertEq(log.data.length, 0, "every field is a topic");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, trader, "the recipient owns the loan");
    }
}
