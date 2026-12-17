// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, InterestParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { Vm } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairFeeChangeTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint24 constant MAX_FEE_PIPS = 900_000;

    struct Snapshot {
        uint128 pricingReserve;
        uint128 reserveShares;
        uint256 totalSupplyShares;
        uint128 frontedYield;
        uint128 protocolFeesAccumulated;
        uint128 unrealizedInterestCut;
        uint256 realizedFeeReserve;
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _params1() internal view returns (InterestParams memory p1_) {
        (, p1_) = IUniPoolPair(address(pair)).getInterestParams();
    }

    function _setProtocolFee1(uint24 newPips) internal {
        InterestParams memory p = _params1();
        p.protocolInterestFeePips = newPips;
        vm.prank(address(factory));
        pair.setInterestRates(p, false);
    }

    function _accrueUnpaidInterest() internal returns (uint24 oldPips_) {
        _openToken1Loan(borrower, 1e21, 6);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        oldPips_ = _params1().protocolInterestFeePips;
        require(oldPips_ > 1, "precondition: nonzero protocol fee to lower");
    }

    function _fullRepay1(LoanId id) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, m1);
        token1.mint(loan.owner, owed + 1e18);
        vm.startPrank(loan.owner);
        token1.approve(address(pair), type(uint256).max);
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
    }

    function test_realizedCutOnPaidInterestSurvivesFeeLower() public {
        (LoanId id,) = _openToken1Loan(borrower, 1e21, 6);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        _fullRepay1(id);

        uint256 realizedBefore = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        assertGt(realizedBefore, 0, "protocol earned a real cut on the repaid interest");

        uint24 oldPips = _params1().protocolInterestFeePips;
        _setProtocolFee1(oldPips / 2);

        assertEq(
            IUniPoolPair(address(pair)).getRealizedFeeReserve(false),
            realizedBefore,
            "the fee lower does NOT claw back fees already earned on PAID interest (write-down targets unpaid only)"
        );
    }

    function test_noDebtLowerIsNoOp() public {
        uint256 reserveBefore = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        uint24 oldPips = _params1().protocolInterestFeePips;
        _setProtocolFee1(oldPips > 1 ? oldPips / 2 : 0);
        assertEq(
            IUniPoolPair(address(pair)).getRealizedFeeReserve(false),
            reserveBefore,
            "with no debt (no unpaid interest) a fee lower is a no-op on the reserve"
        );
    }

    function test_partialRepayWriteDownTargetsOnlyUnpaid() public {
        (LoanId id,) = _openToken1Loan(borrower, 1e21, 6);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, m1);
        token1.mint(loan.owner, owed + 1e18);
        vm.startPrank(loan.owner);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount / 2,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        uint256 reserveBefore = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        uint24 oldPips = _params1().protocolInterestFeePips;
        _setProtocolFee1(oldPips / 2);
        assertEq(
            IUniPoolPair(address(pair)).getRealizedFeeReserve(false),
            reserveBefore,
            "with partial repay the write-down still keeps the realized reserve invariant (touches unpaid cut only)"
        );
    }

    function test_raiseThenLowerNeverInflates() public {
        uint24 oldPips = _accrueUnpaidInterest();
        uint256 reserveStart = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);

        _setProtocolFee1(oldPips < 500_000 ? uint24(oldPips * 2) : oldPips);
        _setProtocolFee1(oldPips / 2);

        assertLe(
            IUniPoolPair(address(pair)).getRealizedFeeReserve(false),
            reserveStart,
            "a raise-then-lower sequence never inflates the reserve into phantom"
        );
    }

    function test_feeLowerComposesWithLiquidationReset() public {
        uint24 oldPips = _accrueUnpaidInterest();
        _setProtocolFee1(oldPips / 2);

        _crashAndLiquidate();
        pair.updateState();

        uint256 reserve = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        uint256 before = token1.balanceOf(feeCollector);
        pair.distributeProtocolFees();
        uint256 distributed = token1.balanceOf(feeCollector) - before;
        assertLe(distributed, reserve + 2, "no phantom distributed after fee-lower composed with a liquidation reset");
    }

    function test_loweringFeeDoesNotInflateDistributableReserve() public {
        uint24 oldPips = _accrueUnpaidInterest();
        uint256 reserveBefore = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);

        // lowering the protocol fee is a benign admin action; NO interest is repaid, so no new physical cash appears
        _setProtocolFee1(oldPips / 2);

        uint256 reserveAfter = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        assertEq(
            reserveAfter,
            reserveBefore,
            "lowering the fee leaves the distributable reserve bit-invariant (no phantom, no clawback)"
        );
    }

    function test_raisingFeeStaysSafe() public {
        uint24 oldPips = _accrueUnpaidInterest();
        uint256 reserveBefore = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);

        uint24 hiPips = oldPips < 500_000 ? uint24(oldPips * 2) : oldPips;
        _setProtocolFee1(hiPips);

        uint256 reserveAfter = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        assertLe(reserveAfter, reserveBefore, "raising the fee never inflates the distributable reserve");
    }

    function test_distributeCannotExceedPhysicalCutWhenUnpaid() public {
        uint24 oldPips = _accrueUnpaidInterest();
        _setProtocolFee1(oldPips / 2);

        uint256 collectorBefore = token1.balanceOf(feeCollector);
        pair.distributeProtocolFees();
        uint256 distributed = token1.balanceOf(feeCollector) - collectorBefore;

        // all accrued interest is still unpaid, so the physically-present protocol cut is ~0; a fee lower must not
        // let distributeProtocolFees pull phantom fees out of the physical reserves
        assertLe(distributed, 1, "no phantom protocol fee distributed after a fee lower with no repay");
    }

    function _params0() internal view returns (InterestParams memory p0_) {
        (p0_,) = IUniPoolPair(address(pair)).getInterestParams();
    }

    function _setProtocolFee0(uint24 newPips) internal {
        InterestParams memory p = _params0();
        p.protocolInterestFeePips = newPips;
        vm.prank(address(factory));
        pair.setInterestRates(p, true);
    }

    function _lendToken0(uint128 amount) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        token0.mint(lp, amount);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: maker,
            to: maker,
            callbackData: ""
        });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _repayToken0InFull(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(maker, Repay._calcAmountToRepay(loan.scaledDebt, m0) + 1e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _frontOnToken0() internal returns (LoanId survivor_) {
        _lendToken0(400_000e18);
        _openToken0Loan(15_000e18, 8);
        survivor_ = _openToken0Loan(15_000e18, 400);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "setup: a front must be admitted");
    }

    function _snapshot0() internal view returns (Snapshot memory s_) {
        Ledger memory l = pair.ledger0();
        s_ = Snapshot({
            pricingReserve: l.pricingReserve,
            reserveShares: l.reserveShares,
            totalSupplyShares: l.totalSupplyShares,
            frontedYield: l.frontedYield,
            protocolFeesAccumulated: l.protocolFeesAccumulated,
            unrealizedInterestCut: l.unrealizedInterestCut,
            realizedFeeReserve: IUniPoolPair(address(pair)).getRealizedFeeReserve(true)
        });
    }

    function _supplierReceivable0() internal view returns (uint256 receivable_) {
        Ledger memory l = pair.ledger0();
        receivable_ = l.scaledBorrow.fullMulDiv(l.interestMultiplier, RAY).zeroFloorSub(l.totalBorrowed)
            .zeroFloorSub(l.unrealizedInterestCut);
    }

    function _crashToken0Loans() internal {
        _swapToken0Out(1_400_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_raise_keepsTheFrontBackedByTheSupplierReceivable() public {
        _frontOnToken0();
        Snapshot memory before = _snapshot0();
        assertLe(before.frontedYield, _supplierReceivable0(), "setup: the front is admitted inside the receivable");

        _setProtocolFee0(MAX_FEE_PIPS);

        Snapshot memory after_ = _snapshot0();
        assertEq(after_.frontedYield, before.frontedYield, "the front is untouched by a fee change");
        assertLe(after_.frontedYield, _supplierReceivable0(), "the front stays backed by the supplier receivable");
        assertEq(after_.unrealizedInterestCut, before.unrealizedInterestCut, "the booked cut is not re-priced");
        assertEq(after_.protocolFeesAccumulated, before.protocolFeesAccumulated, "the pot is not re-priced");
        assertEq(after_.realizedFeeReserve, before.realizedFeeReserve, "the realized reserve is invariant");
        assertEq(after_.reserveShares, before.reserveShares, "no junior write-down at the setter");
        assertEq(after_.pricingReserve, before.pricingReserve, "no reserve impairment at the setter");
    }

    function test_lower_keepsTheBookedCut() public {
        _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        Snapshot memory before = _snapshot0();
        assertGt(before.unrealizedInterestCut, 0, "setup: a cut is booked on unpaid interest");

        _setProtocolFee0(_params0().protocolInterestFeePips / 2);

        Snapshot memory after_ = _snapshot0();
        assertEq(after_.unrealizedInterestCut, before.unrealizedInterestCut, "the booked cut is kept");
        assertEq(after_.protocolFeesAccumulated, before.protocolFeesAccumulated, "the pot is kept");
        assertEq(after_.realizedFeeReserve, before.realizedFeeReserve, "the realized reserve is invariant");
    }

    function test_sameBlockFeeLower_keepsThePotAndTheFeeHeartbeatConsistent() public {
        _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        uint128 pot0 = pair.ledger0().protocolFeesAccumulated;
        uint128 pot1 = pair.ledger1().protocolFeesAccumulated;
        uint128 cut0 = pair.ledger0().unrealizedInterestCut;

        vm.recordLogs();
        _setProtocolFee0(_params0().protocolInterestFeePips / 2);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(pair.ledger0().protocolFeesAccumulated, pot0, "a same-block lower writes nothing to the pot");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.FeeSync.selector) {
                continue;
            }
            (uint128 synced0, uint128 syncedCut0, uint128 synced1,) =
                abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
            assertEq(synced0, pot0, "a fee heartbeat never lags the token0 pot");
            assertEq(synced1, pot1, "a fee heartbeat never lags the token1 pot");
            assertEq(syncedCut0, cut0, "a fee heartbeat never lags the token0 cut");
        }
    }

    function test_repay_emitsTheFeeHeartbeatWithTheCashedDownCut() public {
        LoanId id = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        assertGt(pair.ledger0().unrealizedInterestCut, 0, "setup: a cut is booked on unpaid interest");

        vm.recordLogs();
        _repayToken0InFull(id);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(pair.ledger0().unrealizedInterestCut, 0, "the full repay cashes the whole cut");
        uint256 heartbeats;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.FeeSync.selector) {
                continue;
            }
            ++heartbeats;
            (uint128 syncedPot0, uint128 syncedCut0,,) = abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
            assertEq(syncedPot0, pair.ledger0().protocolFeesAccumulated, "the repay heartbeat carries the pot");
            assertEq(syncedCut0, 0, "the repay heartbeat carries the cashed-down cut");
        }
        assertEq(heartbeats, 1, "a repay that cashes a cut emits exactly one fee heartbeat");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_raiseBeforeLiquidation_isNeutralForJuniorsFrontAndFees() public {
        _frontOnToken0();
        _crashToken0Loans();

        uint256 snap = vm.snapshotState();
        pair.liquidate(100);
        Snapshot memory plain = _snapshot0();
        assertGt(pair.ledger0().totalBorrowed, 0, "setup: the far loan survives the liquidation");
        vm.revertToState(snap);

        Snapshot memory before = _snapshot0();
        _setProtocolFee0(MAX_FEE_PIPS);
        pair.liquidate(100);
        Snapshot memory raised = _snapshot0();

        assertEq(raised.reserveShares, plain.reserveShares, "the raise burns no extra junior shares");
        assertEq(raised.totalSupplyShares, plain.totalSupplyShares, "share lockstep is unchanged");
        assertEq(raised.pricingReserve, plain.pricingReserve, "the raise impairs no extra reserve");
        assertEq(raised.frontedYield, plain.frontedYield, "the raise writes off no extra front");
        assertEq(raised.protocolFeesAccumulated, plain.protocolFeesAccumulated, "the raise purges no extra fees");
        assertEq(raised.realizedFeeReserve, before.realizedFeeReserve, "the realized reserve is invariant");
    }

    function test_raiseThenRepay_realizesExactlyTheBookedCut() public {
        LoanId id = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        Snapshot memory before = _snapshot0();

        _setProtocolFee0(MAX_FEE_PIPS);
        _repayToken0InFull(id);

        Snapshot memory after_ = _snapshot0();
        assertEq(after_.unrealizedInterestCut, 0, "a full repay cashes the whole booked cut");
        assertEq(after_.protocolFeesAccumulated, before.protocolFeesAccumulated, "the pot is unchanged by the repay");
        assertEq(
            after_.realizedFeeReserve,
            before.realizedFeeReserve + before.unrealizedInterestCut,
            "the repay realizes the booked cut, not the raised rate"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repayAfterLiquidation_realizedReserveNeverExceedsThePot() public {
        LoanId survivor = _frontOnToken0();
        _crashToken0Loans();
        pair.liquidate(100);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(survivor);
        assertGt(loan.amount, 0, "setup: the far loan survives");

        Snapshot memory before = _snapshot0();
        _repayToken0InFull(survivor);

        Snapshot memory after_ = _snapshot0();
        assertLe(after_.realizedFeeReserve, after_.protocolFeesAccumulated, "realized never exceeds the pot");
        assertEq(after_.unrealizedInterestCut, 0, "the last repay cashes the whole surviving cut");
        assertEq(
            after_.realizedFeeReserve,
            before.realizedFeeReserve + before.unrealizedInterestCut,
            "the surviving cut is realized in full by the last repay"
        );
    }
}
