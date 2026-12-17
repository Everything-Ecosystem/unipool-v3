// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    FrontReason,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderCancelledData,
    RepayParams,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairFrontedYieldTest is UniPoolPairFillFixture {
    struct FrontedEvt {
        bool isToken0;
        FrontReason reason;
        uint128 fronted;
        int128 frontedYieldAfter;
    }

    struct UnwoundEvt {
        bool isToken0;
        uint128 unwound;
        int128 frontedYieldAfter;
        bool isLoss;
    }

    struct UnsuppliedEvt {
        bool isToken0;
        uint128 principal;
        uint256 paid;
        uint128 shares;
        uint128 fronted;
    }

    using FixedPointMathLib for uint256;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _setLendFactor0(uint32 factorBps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, factorBps);
    }

    function _lendToken0(uint128 amount) internal {
        token0.mint(lp, amount);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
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
                amountOut: borrowAmount,
                liquidationTick: currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset,
                maxCollateralIn: type(uint128).max
            }),
            owner: maker,
            to: maker,
            callbackData: ""
        });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _repayToken0Full(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(maker, amountToRepay + 1e18);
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

    function _accrueUnrealizedToken0Yield() internal returns (LoanId loanId) {
        loanId = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    function _cancelEvent(Vm.Log[] memory logs) internal view returns (OrderCancelledData memory evt_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector) {
                evt_ = abi.decode(logs[i].data, (OrderCancelledData));
                ++n;
            }
        }
        assertEq(n, 1, "one OrderCancelled");
    }

    function _unsuppliedEvent(Vm.Log[] memory logs) internal view returns (UnsuppliedEvt memory evt_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.Unsupplied.selector) {
                evt_ = abi.decode(logs[i].data, (UnsuppliedEvt));
                ++n;
            }
        }
        assertEq(n, 1, "one Unsupplied");
    }

    function _frontedEvents(Vm.Log[] memory logs) internal view returns (FrontedEvt[] memory found) {
        uint256 n;
        found = new FrontedEvt[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.YieldFronted.selector) {
                found[n++] = abi.decode(logs[i].data, (FrontedEvt));
            }
        }
        assembly {
            mstore(found, n)
        }
    }

    function _unwoundEvents(Vm.Log[] memory logs) internal view returns (UnwoundEvt[] memory found) {
        uint256 n;
        found = new UnwoundEvt[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.FrontingUnwound.selector) {
                found[n++] = abi.decode(logs[i].data, (UnwoundEvt));
            }
        }
        assembly {
            mstore(found, n)
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_emitsYieldFrontedUnlendSupply() public {
        _setLendFactor0(10_000);
        _lendToken0(100_000e18);
        _accrueUnrealizedToken0Yield();

        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        vm.recordLogs();
        pair.unlendShares(true, held, address(0));

        FrontedEvt[] memory evts = _frontedEvents(vm.getRecordedLogs());
        assertEq(evts.length, 1, "one YieldFronted");
        assertTrue(evts[0].isToken0, "token0 side fronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.UNLEND_SUPPLY), "unlend reason");
        assertGt(evts[0].fronted, 0, "unrealized yield fronted");
        assertEq(
            evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger snapshot coherent"
        );
        assertEq(int256(uint256(evts[0].fronted)), int256(evts[0].frontedYieldAfter), "first front == whole ledger");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_unsuppliedCarriesTheBookedFront() public {
        _setLendFactor0(10_000);
        _lendToken0(100_000e18);
        _accrueUnrealizedToken0Yield();

        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        vm.recordLogs();
        pair.unlendShares(true, held, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        UnsuppliedEvt memory u = _unsuppliedEvent(logs);
        FrontedEvt[] memory evts = _frontedEvents(logs);
        assertEq(evts.length, 1, "one YieldFronted");
        assertGt(u.fronted, 0, "the unrealized growth is fronted");
        assertEq(u.fronted, evts[0].fronted, "the exit discloses the leg it booked");
        assertEq(u.paid, u.principal + u.fronted, "the whole growth leg is booked");
    }

    function test_unlend_unsuppliedCarriesZeroFrontWithoutGrowth() public {
        _setLendFactor0(10_000);
        _lendToken0(100_000e18);

        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        vm.recordLogs();
        pair.unlendShares(true, held, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        UnsuppliedEvt memory u = _unsuppliedEvent(logs);
        assertEq(_frontedEvents(logs).length, 0, "no YieldFronted");
        assertEq(u.paid, u.principal, "no growth paid");
        assertEq(u.fronted, 0, "nothing booked");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_emitsYieldFrontedUnlendCollateral() public {
        _setLendFactor0(10_000);
        (LoanId idA,) = _openToken1Loan(borrower, 1000e18, 6, true);
        _accrueUnrealizedToken0Yield();

        vm.prank(borrower);
        vm.recordLogs();
        pair.unlendCollateral(idA);

        FrontedEvt[] memory evts = _frontedEvents(vm.getRecordedLogs());
        assertEq(evts.length, 1, "one YieldFronted");
        assertTrue(evts[0].isToken0, "token0 collateral side fronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.UNLEND_COLLATERAL), "unlend-collateral reason");
        assertGt(evts[0].fronted, 0, "crystallized yield fronted");
        assertEq(
            evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger snapshot coherent"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repayLentCollateral_emitsYieldFrontedRepayCollateral() public {
        _setLendFactor0(10_000);
        (LoanId idA,) = _openToken1Loan(borrower, 1000e18, 6, true);
        _accrueUnrealizedToken0Yield();

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(idA);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m1);
        token1.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.repay(
            RepayParams({
                loanId: idA,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        FrontedEvt[] memory evts = _frontedEvents(vm.getRecordedLogs());
        assertEq(evts.length, 1, "one YieldFronted");
        assertTrue(evts[0].isToken0, "token0 collateral side fronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.REPAY_COLLATERAL), "repay-collateral reason");
        assertGt(evts[0].fronted, 0, "grown collateral return fronted");
        assertEq(
            evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger snapshot coherent"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelLentOrder_emitsYieldFrontedCancel() public {
        _setLendFactor0(10_000);
        int24 tick = _spotTick() - 5;
        token0.mint(lp, 50_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, 50_000e18, true, address(0));
        vm.stopPrank();
        _accrueUnrealizedToken0Yield();

        vm.prank(lp);
        vm.recordLogs();
        pair.cancelOrder(orderId, 0, false, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        FrontedEvt[] memory evts = _frontedEvents(logs);
        assertEq(evts.length, 1, "one YieldFronted");
        assertTrue(evts[0].isToken0, "order input side fronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.CANCEL), "cancel reason");
        assertGt(evts[0].fronted, 0, "resting yield fronted");
        assertEq(
            evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger snapshot coherent"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelLentOrder_frontsTheGrowthLegNotTheWholePayout() public {
        _setLendFactor0(10_000);
        int24 tick = _spotTick() - 1;
        token0.mint(lp, 400_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, 400_000e18, true, address(0));
        vm.stopPrank();
        _swapToken0Out(150_000e18);
        assertEq(pair.ledger0().frontedYield, 0, "nothing fronted before the index grows");
        _accrueUnrealizedToken0Yield();

        vm.prank(lp);
        vm.recordLogs();
        pair.cancelOrder(orderId, 0, false, address(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        OrderCancelledData memory c = _cancelEvent(logs);
        FrontedEvt[] memory evts = _frontedEvents(logs);
        assertEq(evts.length, 1, "one YieldFronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.CANCEL), "cancel reason");

        assertTrue(c.isLent, "lent cancel");
        assertGt(c.principalReturned, 0, "the partial fill left resting principal to return");
        assertGt(c.yieldPaid, 0, "the resting leg grew");
        assertLt(c.yieldPaid, c.principalReturned, "the growth is a fraction of the escrow riding it");
        assertEq(int256(uint256(c.fronted)), int256(evts[0].frontedYieldAfter), "this front IS the whole ledger");
        assertEq(c.fronted, c.yieldPaid, "the cancel advances the GROWTH leg, never the returned escrow");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_emitsYieldFrontedBurn() public {
        _accrueUnrealizedToken0Yield();

        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        vm.startPrank(lp);
        vm.recordLogs();
        pair.burn(lpBal / 10, lp);
        vm.stopPrank();

        FrontedEvt[] memory evts = _frontedEvents(vm.getRecordedLogs());
        assertEq(evts.length, 1, "one YieldFronted");
        assertTrue(evts[0].isToken0, "the accruing side fronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.BURN), "burn reason");
        assertGt(evts[0].fronted, 0, "interest leg beyond surplus fronted");
        assertEq(
            evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger snapshot coherent"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapFill_emitsYieldFrontedFill() public {
        _setLendFactor0(10_000);
        int24 tick = _spotTick() - 1;
        token0.mint(lp, 50_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, 50_000e18, true, address(0));
        vm.stopPrank();
        _accrueUnrealizedToken0Yield();

        vm.recordLogs();
        _swapToken0Out(300_000e18);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        FrontedEvt[] memory evts = _frontedEvents(logs);
        assertEq(evts.length, 1, "one YieldFronted");
        assertTrue(evts[0].isToken0, "order input side fronted");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.FILL), "fill reason");
        assertGt(evts[0].fronted, 0, "unrealized growth beyond surplus fronted");
        assertEq(
            evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger snapshot coherent"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapFill_multiTickFillsBookOneFrontForTheWholeSwap() public {
        _setLendFactor0(10_000);
        int24 tick = _spotTick();
        token0.mint(lp, 100_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick - 1, 50_000e18, true, address(0));
        pair.placeOrderTracked(true, tick - 2, 50_000e18, true, address(0));
        vm.stopPrank();
        _accrueUnrealizedToken0Yield();
        int128 frontedBefore = IUniPoolPair(address(pair)).getFrontedYield(true);

        vm.recordLogs();
        _swapToken0Out(500_000e18);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 lentFills;
        uint256 lastFill;
        uint256 frontAt;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) (lentFills, lastFill) = (lentFills + 1, i);
            if (logs[i].topics[0] == IUniPoolPairCore.YieldFronted.selector) frontAt = i;
        }
        FrontedEvt[] memory evts = _frontedEvents(logs);
        assertEq(lentFills, 2, "two lent sub-buckets filled");
        assertEq(evts.length, 1, "one FILL front for the whole swap");
        assertEq(uint8(evts[0].reason), uint8(FrontReason.FILL), "fill reason");
        assertGt(frontAt, lastFill, "the front follows the swap's last fill");
        assertEq(
            evts[0].frontedYieldAfter,
            IUniPoolPair(address(pair)).getFrontedYield(true),
            "the swap's final ledger value"
        );
        assertEq(
            int256(uint256(evts[0].fronted)),
            int256(evts[0].frontedYieldAfter) - frontedBefore,
            "the front is the sum of the fills' bookings"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_emitsFrontingUnwoundRealization() public {
        _setLendFactor0(10_000);
        _lendToken0(100_000e18);
        LoanId loanId = _accrueUnrealizedToken0Yield();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));
        int128 frontedBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(frontedBefore, 0, "front admitted (fixture sanity)");

        vm.recordLogs();
        _repayToken0Full(loanId);

        UnwoundEvt[] memory evts = _unwoundEvents(vm.getRecordedLogs());
        assertEq(evts.length, 1, "one FrontingUnwound");
        assertTrue(evts[0].isToken0, "token0 ledger unwound");
        assertFalse(evts[0].isLoss, "a realization, not a loss");
        assertLt(evts[0].frontedYieldAfter, 0, "the excess supplier cash accrues as the prepaid credit");
        assertEq(
            int256(evts[0].frontedYieldAfter),
            int256(frontedBefore) - int256(uint256(evts[0].unwound)),
            "the ledger decrements by exactly the disclosed unwind"
        );
        assertGt(int256(uint256(evts[0].unwound)), int256(frontedBefore), "the supplier cash exceeded the front");
        assertEq(evts[0].frontedYieldAfter, IUniPoolPair(address(pair)).getFrontedYield(true), "ledger coherent");
    }

    function _r3Reserved(Ledger memory l) internal view returns (uint256 reserved) {
        uint256 grossBorrowed = l.totalBorrowed + l.frontedYield;
        uint256 escrowSpill = grossBorrowed.zeroFloorSub(l.pricingReserve);
        uint256 realizedFee = IUniPoolPair(address(pair)).getRealizedFeeReserve(true);
        reserved = uint256(l.pricingReserve).zeroFloorSub(grossBorrowed) + realizedFee
            + (uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance).zeroFloorSub(escrowSpill)
            + l.fillClaimsOwed;
    }

    function _balance0() internal view returns (uint256) {
        return token0.balanceOf(address(pair));
    }

    function _assertR3Token0(string memory ctx) internal view {
        Ledger memory l = pair.ledger0();
        assertGe(_balance0(), _r3Reserved(l), string.concat("fill-backing solvency broken token0: ", ctx));
    }

    // ---- a NON-LENT collateral principal return must NOT be wrongly blocked by the
    // tight base under heavy token0-side spill (lent orders borrowed out + token0 borrowing). Liveness regression. ----
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_nonLentCollateral_notBlockedUnderToken0Spill() public {
        _setLendFactor0(10_000);

        // Standalone supply on token0 (100%-lent) -> lendable escrow on the collateral side, and a source of a
        // FRONT when unlent under utilization (the very scenario the collateral-return liveness fix exercises).
        token0.mint(lp, 200_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 100_000e18, address(0));
        vm.stopPrank();

        // Several NON-LENT token1 loans posting token0 collateral (real token0 sits in collateralBalance).
        (LoanId idA, uint128 collA) = _openToken1Loan(borrower, 1000e18, 6, false);
        _openToken1Loan(taker, 1000e18, 6, false);
        _openToken1Loan(address(0xCAFE), 1000e18, 6, false);

        // token0 borrowing + long accrual so a large unrealized token0 yield exists; unlend then FRONTS it,
        // driving frontedYield up so token0.totalBorrowed + frontedYield approaches/exceeds pricingReserve.
        _openToken0LoanViaFixture(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));

        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        Ledger memory l0 = pair.ledger0();
        emit log_named_uint("token0 totalBorrowed", l0.totalBorrowed);
        emit log_named_uint("token0 frontedYield", l0.frontedYield);
        emit log_named_uint("token0 pricingReserve", l0.pricingReserve);
        emit log_named_uint("token0 supplyBalance", l0.supplyBalance);
        emit log_named_uint("token0 collateralBalance", l0.collateralBalance);
        uint256 spill = uint256(l0.totalBorrowed) + l0.frontedYield > l0.pricingReserve
            ? uint256(l0.totalBorrowed) + l0.frontedYield - l0.pricingReserve
            : 0;
        emit log_named_uint("token0 gross-borrow vs reserve gap (spill)", spill);

        // repay the NON-LENT loan A: token0 collateral returned as raw principal. Must NOT revert.
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(idA);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m1);
        token1.mint(borrower, amountToRepay + 1e18);
        uint256 balCollBefore = token0.balanceOf(borrower);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: idA,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        uint256 got = token0.balanceOf(borrower) - balCollBefore;
        emit log_named_uint("non-lent collateral returned", got);
        emit log_named_uint("expected collA", collA);
        assertEq(got, collA, "NON-LENT collateral must be returned FULL REAL, not blocked by tight base");
        _assertR3Token0("after non-lent collateral return under spill");
    }

    // ---- unlendCollateral crystallizes unrealized yield: with a sibling non-lent collateral present the
    // sibling's raw custody covers it, so no front is needed and fill-backing solvency still holds ----
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_siblingCollateral_R3AndFront() public {
        _setLendFactor0(10_000);

        // loan A: token1 loan posting token0 collateral, LENT
        (LoanId idA,) = _openToken1Loan(borrower, 1000e18, 6, true);

        // two more token1 loans posting token0 collateral NON-LENT (real token0 in collateralBalance)
        _openToken1Loan(taker, 1000e18, 6, false);
        _openToken1Loan(address(0xCAFE), 1000e18, 6, false);

        // a token0 borrower borrows and never repays -> token0 supplyIndex grows (unrealized yield)
        _openToken0LoanViaFixture(15_000e18, 8);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        uint256 balBefore = _balance0();
        int128 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        uint128 cbBefore = pair.ledger0().collateralBalance;

        vm.prank(borrower);
        pair.unlendCollateral(idA);

        uint256 balAfter = _balance0();
        int128 frontAfter = IUniPoolPair(address(pair)).getFrontedYield(true);
        uint128 cbAfter = pair.ledger0().collateralBalance;

        emit log_named_uint("bal token0 before", balBefore);
        emit log_named_uint("bal token0 after", balAfter);
        emit log_named_uint("collateralBalance delta", cbAfter - cbBefore);
        emit log_named_int("frontedYield before", frontBefore);
        emit log_named_int("frontedYield after", frontAfter);
        emit log_named_uint("fill-backing reserved after", _r3Reserved(pair.ledger0()));

        _assertR3Token0("unlendCollateral with sibling non-lent collateral");
    }

    // Control: SAME op with NO sibling collateral (cb == collA) must front and hold fill-backing solvency.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_noSibling_control() public {
        _setLendFactor0(10_000);
        (LoanId idA,) = _openToken1Loan(borrower, 1000e18, 6, true);
        _openToken0LoanViaFixture(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        vm.prank(borrower);
        pair.unlendCollateral(idA);

        emit log_named_int("frontedYield (control)", IUniPoolPair(address(pair)).getFrontedYield(true));
        _assertR3Token0("unlendCollateral no sibling control");
    }

    // ---- after a supply-lend front, a liquidation write-down on a LIVE side must not pierce the wedge
    // (reserveShares claim stays >= pricingReserve) and must keep fill-backing solvency ----
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_supplyLend_unlend_liquidate_wedgeAndR3() public {
        _setLendFactor0(10_000);

        // standalone supply on token0
        token0.mint(lp, 200_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 100_000e18, address(0));
        vm.stopPrank();

        // open a token0 loan (collateral token1)
        LoanId id = _openToken0LoanTracked(15_000e18, 8);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // unlend -> should front the unrealized yield
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));
        int128 frontAfterUnlend = IUniPoolPair(address(pair)).getFrontedYield(true);
        emit log_named_int("frontedYield after unlend", frontAfterUnlend);
        _assertR3Token0("after supply unlend front");
        _assertWedgeSide0("after supply unlend front");

        // a token0 loan liquidates when token0 rises vs token1 -> buy token0 out (token1 in)
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        Ledger memory l = pair.ledger0();
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        emit log_named_uint("pricingReserve0 after liq", l.pricingReserve);
        emit log_named_uint("reserveShares*L/RAY after liq", claim);
        emit log_named_uint("balanceOf token0 after liq", _balance0());
        emit log_named_uint("totalBorrowed0 after liq", l.totalBorrowed);
        emit log_named_uint("frontedYield0 after liq", l.frontedYield);

        _assertWedgeSide0("after liquidation front-unwind");
        _assertR3Token0("after liquidation front-unwind");
        // suppress unused
        id;
    }

    function _buyToken0Out(uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _assertWedgeSide0(string memory ctx) internal view {
        Ledger memory l = pair.ledger0();
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(claim + 64, l.pricingReserve, string.concat("WEDGE inverted token0: ", ctx));
    }

    function _openToken0LoanViaFixture(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        loanId = _openToken0LoanTracked(borrowAmount, tickOffset);
    }

    function _openToken0LoanTracked(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * WAD) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: maker, to: maker, callbackData: "" });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    // ---- repay front-unwind must not leave frontedYield>0 once totalBorrowed hits 0 (no stuck front) ----
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_frontStuck_tbZero() public {
        _setLendFactor0(10_000);

        token0.mint(lp, 200_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 100_000e18, address(0));
        vm.stopPrank();

        // two token0 loans at DIFFERENT entry multipliers with odd principals
        LoanId idA = _openToken0LoanTracked(1001e18 + 7, 8);
        vm.warp(vm.getBlockTimestamp() + 111 days);
        pair.updateState();
        LoanId idB = _openToken0LoanTracked(503e18 + 3, 8);

        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();

        // unlend -> front the unrealized yield
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));
        int128 frontAfterUnlend = IUniPoolPair(address(pair)).getFrontedYield(true);
        emit log_named_int("frontedYield after unlend", frontAfterUnlend);
        assertGt(frontAfterUnlend, 0, "expected a front to be admitted");

        // fully repay both loans (repay the last-opened first so userIndex swap-pop does not reindex the other)
        _repayToken0Full(idB);
        _repayToken0Full(idA);

        emit log_named_uint("totalBorrowed0 after repays", pair.ledger0().totalBorrowed);
        emit log_named_uint("scaledBorrow0 after repays", pair.ledger0().scaledBorrow);
        emit log_named_int("frontedYield0 after repays", IUniPoolPair(address(pair)).getFrontedYield(true));

        // warp + updateState to fire the reset guard
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();

        uint256 tbFinal = pair.ledger0().totalBorrowed;
        uint256 sbFinal = pair.ledger0().scaledBorrow;
        int128 frontFinal = IUniPoolPair(address(pair)).getFrontedYield(true);
        emit log_named_uint("totalBorrowed0 final", tbFinal);
        emit log_named_uint("scaledBorrow0 final", sbFinal);
        emit log_named_int("frontedYield0 final", frontFinal);

        assertEq(tbFinal, 0, "totalBorrowed should be 0");
        assertLe(frontFinal, 0, "INVARIANT: no POSITIVE front survives totalBorrowed==0");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_frontUnwound_burnNotBrickedOnZeroLimitPair() public {
        _setLendFactor0(10_000);

        token0.mint(lp, 200_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 100_000e18, address(0));
        vm.stopPrank();

        LoanId idA = _openToken0LoanTracked(1001e18 + 7, 8);
        vm.warp(vm.getBlockTimestamp() + 111 days);
        pair.updateState();
        LoanId idB = _openToken0LoanTracked(503e18 + 3, 8);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();

        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));

        _repayToken0Full(idB);
        _repayToken0Full(idA);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();

        assertEq(pair.ledger0().totalBorrowed, 0, "tb==0");
        assertLe(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            0,
            "no positive front survives tb==0 (regression: no stuck front)"
        );
        assertEq(pair.ledger0().supplyBalance, 0, "no lent supply left");
        assertEq(pair.ledger0().lentCollatTotal, 0, "no lent collateral left");

        // borrowLimitBps == 0 pair: the front is correctly 0, so the side stays within its (escrow-only) cap and a
        // burn is NOT bricked. A stuck front would revert this with
        // UniPoolPairStateBorrowedExceedsMax.
        factory.setBorrowLimitBps(0, _pairsOf(IUniPoolPair(address(pair))));
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        assertGt(lpBal, 0, "lp has LP tokens");
        vm.startPrank(lp);
        pair.burn(lpBal / 100, lp);
        vm.stopPrank();
    }

    function _pairsOf(IUniPoolPair p) internal pure returns (IUniPoolPair[] memory a) {
        a = new IUniPoolPair[](1);
        a[0] = p;
    }

    // junior over-claim gap on token0: reserveShares*L/RAY (the junior CLAIM) minus the physical balance left for the
    // junior after every SENIOR obligation. >0 means the junior tranche claims more than the pool can physically back.
    function _juniorGap0() internal view returns (int256 gap) {
        Ledger memory l = pair.ledger0();
        uint256 juniorClaim = (uint256(l.reserveShares) * l.supplyIndex) / RAY + l.reserveDust;
        uint256 juniorFloor = uint256(l.pricingReserve).zeroFloorSub(uint256(l.totalBorrowed) + l.frontedYield);
        uint256 seniorOnly = _r3Reserved(l) - juniorFloor; // realizedFee + escrows + fillClaimsOwed (junior floor
        // removed)
        uint256 physicalForJunior = _balance0().zeroFloorSub(seniorOnly);
        gap = int256(juniorClaim) - int256(physicalForJunior);
    }

    // A liquidation on a side with a SURVIVING front (some loans default, others keep debt open so
    // survivingInterest>0) must not leave the junior reserveShares over-claiming. Pricing `backed` off the un-netted
    // `pricingReserve` in `_writeDownJuniorSlice` would keep ceil(survivingFront*RAY/L) too many reserveShares; once
    // the survivor repays and the front unwinds to 0, that phantom claim would exceed the physical junior backing. /
    // forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_writeDown_survivingFront_noJuniorOverClaim() public {
        _setLendFactor0(10_000);

        token0.mint(lp, 300_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 200_000e18, address(0));
        vm.stopPrank();

        // A defaults on the crash (near-money buffer); B survives with its debt (deep buffer) => survivingInterest>0
        LoanId idA = _openToken0LoanTracked(15_000e18, 8);
        LoanId idB = _openToken0LoanTracked(4000e18, 120);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // unlend fronts the unrealized supplier yield
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "unlend must front");

        // crash: token0 rises vs token1, A goes underwater, B stays above water
        _buyToken0Out(700_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        // killer state: a survivor keeps debt open (tb>0) AND the front survived the write-down (fa>0)
        assertGt(pair.ledger0().totalBorrowed, 0, "survivor keeps debt open (survivingInterest>0)");
        assertGt(pair.ledger0().frontedYield, 0, "front survived the write-down");
        idA;

        // settle the survivor: front unwinds to 0, the phantom junior claim (if any) surfaces against physical
        _repayToken0Full(idB);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        assertEq(pair.ledger0().totalBorrowed, 0, "all debt cleared");
        assertLe(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "no positive front survives");

        emit log_named_int("junior over-claim gap (wei)", _juniorGap0());
        // the junior never over-claims (un-netted: +2.473e18, the whole surviving front); the write-down moves the
        // claim by the pass's loss only, so pre-existing rounding surplus stays unclaimed rather than handed to the
        // junior
        assertLe(
            _juniorGap0(), int256(0), "junior reserveShares must not over-claim physical backing after the front unwind"
        );
        assertGe(_juniorGap0(), -int256(16), "junior under-claims physical backing by rounding dust at most");
    }

    // Mental model: two suppliers + a borrower. When the FIRST supplier exits early, it takes its accrued yield even
    // though the borrower has NOT paid it in cash yet — the pool FRONTS that yield (advances it from the reserve,
    // which
    // the SECOND, still-in supplier ultimately backs). So the early exiter is made whole out of the collective, and
    // `frontedYield` records the advance the remaining junior carries until the borrower repays.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_twoSuppliers_firstExitTakesFrontedYield() public {
        _setLendFactor0(10_000);
        address lp1 = address(0xD1);
        address lp2 = address(0xD2);
        token0.mint(lp1, 100_000e18);
        token0.mint(lp2, 100_000e18);
        vm.startPrank(lp1);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 100_000e18, address(0));
        vm.stopPrank();
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 100_000e18, address(0));
        vm.stopPrank();

        // a token0 borrower accrues unrealized supplier yield (no cash paid in yet)
        _openToken0LoanViaFixture(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // FIRST supplier exits: receives principal + its accrued yield, FRONTED (borrower has not repaid)
        (, uint128 lp1Held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp1, true);
        vm.prank(lp1);
        (uint256 got1,) = pair.unlendShares(true, lp1Held, address(0));
        int128 front = IUniPoolPair(address(pair)).getFrontedYield(true);
        emit log_named_uint("LP1 unlend withdrawn", got1);
        emit log_named_int("frontedYield after LP1 exit", front);

        assertGt(got1, 100_000e18, "first exiter took accrued yield ABOVE its principal");
        assertGt(front, 0, "that yield was FRONTED (advanced from the reserve the remaining supplier backs)");
        assertApproxEqAbs(
            uint256(uint128(front)), got1 - 100_000e18, 1e12, "the front == the advanced (uncashed) yield"
        );

        // the SECOND supplier's claim is intact — it backed the advance and still owns its grown position
        (,, uint256 lp2Value) = IUniPoolPair(address(pair)).getSupplyPosition(lp2, true);
        emit log_named_uint("LP2 remaining supply value", lp2Value);
        assertGe(lp2Value, 100_000e18, "second supplier still claims at least its principal (it carries the front)");
        _assertR3Token0("after first supplier's fronted exit");
    }

    // FUZZ of the worked example: for any (lend, two loan sizes, accrual, crash) that leaves a surviving front on a
    // partially-liquidated side, the junior must not over-claim once the survivor settles and the front unwinds.
    // FAILS on an un-netted `backed` (the gap grows to the surviving-front scale).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_writeDown_survivingFront_noJuniorOverClaim(
        uint128 lendSeed,
        uint128 loanASeed,
        uint128 loanBSeed,
        uint32 warpSeed,
        uint128 crashSeed
    ) public {
        _setLendFactor0(10_000);
        uint128 lendAmt = uint128(bound(lendSeed, 50_000e18, 300_000e18));
        uint128 loanA = uint128(bound(loanASeed, 8000e18, 14_000e18)); // near-money -> defaults
        uint128 loanB = uint128(bound(loanBSeed, 2000e18, 6000e18)); // deep buffer -> survives
        uint256 warpDays = bound(warpSeed, 180, 500);
        uint128 crashIn = uint128(bound(crashSeed, 500_000e18, 850_000e18));

        token0.mint(lp, lendAmt);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, lendAmt, address(0));
        vm.stopPrank();

        LoanId idA = _openToken0LoanTracked(loanA, 8);
        LoanId idB = _openToken0LoanTracked(loanB, 120);

        vm.warp(vm.getBlockTimestamp() + warpDays * 1 days);
        pair.updateState();

        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));

        _buyToken0Out(crashIn);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        LoanInfo memory lb = IUniPoolPair(address(pair)).getLoan(idB);
        if (lb.owner != address(0) && pair.ledger0().totalBorrowed > 0) {
            _repayToken0Full(idB);
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        }
        idA;

        assertLe(_juniorGap0(), int256(1024), "junior over-claim under fuzzed surviving-front liquidation");
        _assertWedgeSide0("fuzz surviving-front");
        _assertR3Token0("fuzz surviving-front");
    }

    function _openToken0LoanFor(address who, uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * WAD) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: who, to: who, callbackData: "" });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _repayToken0Full(LoanId id, address who) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(who, owed + 1e18);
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
    }

    function _accrueCollateralSideRealized() internal {
        LoanId mkId = _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0Full(mkId, maker);
        pair.updateState();
    }

    function _lc() internal view returns (uint256) {
        return IUniPoolPair(address(pair)).previewYieldAccumulator(false);
    }

    function _grown(uint128 shares) internal view returns (uint256) {
        return (uint256(shares) * _lc()) / RAY;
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

    function _tickData1(LoanId id) internal view returns (TickData memory) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        return IUniPoolPair(address(pair)).getTickData1(loan.tick, uint232(loan.tickVersion));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_lentLoanBehaviourUnchanged() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, true);
        uint128 shares = IUniPoolPair(address(pair)).getLoan(id).collateralShares;
        assertEq(shares, collateral, "genesis L_c == RAY: collateralShares == collateral");
        assertEq(_tickData1(id).collateralShares, shares, "tick aggregate mirrors the loan's shares at borrow");

        _accrueCollateralSideRealized();
        assertGt(_lc(), RAY, "collateral-side supply index accrued above RAY");
        uint256 expected = _grown(shares);
        assertGt(expected, collateral, "grown value strictly exceeds the raw deposit");

        uint128 back = _repayToken1(id, 5000e18);
        assertGt(back, collateral, "lent collateral returns MORE than the deposit (yield captured by the borrower)");
        assertApproxEqAbs(back, expected, 2, "returns toUnderlying(collateralShares, L_c_now)");
        assertEq(_tickData1(id).collateralShares, 0, "tick aggregate drained to zero on full repay (no drift)");
        _assertWedgeBoth();
    }

    function test_liquidation_rehomesCollateralSharesNoOrphan() public {
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);
        uint128 loanShares = IUniPoolPair(address(pair)).getLoan(id).collateralShares;
        assertEq(_tickData1(id).collateralShares, loanShares, "tick aggregate == loan shares pre-liquidation");

        _accrueCollateralSideRealized();
        assertGt(_lc(), RAY, "collateral-side index accrued (grown value to recover)");

        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();

        Ledger memory t0Before = pair.ledger0();
        pair.liquidate(100);
        Ledger memory t0After = pair.ledger0();

        assertEq(pair.ledger0().totalBorrowed, 0, "the lent token1 loan was liquidated");
        assertEq(pair.ledger0().lentCollatTotal, 0, "budget occupancy released");

        assertEq(
            uint256(t0After.reserveShares) - t0Before.reserveShares,
            loanShares,
            "the loan's OWNED collateral shares re-home EXACTLY into reserveShares (integral, no re-derivation)"
        );
        assertEq(
            t0After.totalSupplyShares,
            t0Before.totalSupplyShares,
            "no orphan left: totalSupplyShares unchanged (the shares moved, not minted/burned)"
        );
    }

    function test_liquidation_collateralWedgeHoldsWithRecoveredYield() public {
        _openToken1Loan(borrower, 5000e18, 6, true);
        _accrueCollateralSideRealized();
        assertGt(_lc(), RAY, "recovered yield exists");

        _crashAndLiquidate();

        Ledger memory l = pair.ledger0();
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(
            claim + l.reserveShares / 1e18, l.pricingReserve, "collateral wedge holds post re-home (margin = the yield)"
        );
        assertGt(claim, l.pricingReserve, "the recovered yield WIDENS the wedge (returned to the LP reserve)");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_recoveredYieldFrontedNotPhantomThenUnwinds() public {
        _openToken1Loan(borrower, 5000e18, 6, true);

        LoanId cpId = _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertGt(_lc(), RAY, "unrealized collateral yield (token0 borrowed out, cash absent)");

        _crashAndLiquidate();
        Ledger memory t0 = pair.ledger0();
        uint256 wedge = (uint256(t0.reserveShares) * t0.supplyIndex) / RAY;
        assertGt(wedge, t0.pricingReserve, "recovered yield sits in the collateral interest wedge (cash still absent)");
        assertEq(t0.frontedYield, 0, "no front yet: the re-home only grew reserveShares");

        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 4;
        vm.prank(lp);
        (uint128 a0,) = pair.burn(lpAmount, lp);
        assertGt(a0, 0, "the LP is paid its token0 claim");
        assertGt(
            pair.ledger0().frontedYield,
            0,
            "the physically-absent recovered yield is a RECORDED reserve front (not phantom cash)"
        );
        _assertWedgeBoth();

        _repayToken0Full(cpId, maker);
        pair.updateState();
        assertEq(pair.ledger0().frontedYield, 0, "the front UNWINDS once the counterparty repay lands the yield cash");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_tickCollateralSharesEqualsSumOverLoans(uint256 seed) public {
        LoanId[] memory ids = new LoanId[](4);
        bool[] memory alive = new bool[](4);
        for (uint256 i = 0; i < 4; i++) {
            (ids[i],) = _openToken1Loan(borrower, 4000e18, int16(int256(6 + i * 3)), true);
            alive[i] = true;
        }

        _accrueCollateralSideRealized();

        for (uint256 step = 0; step < 12; step++) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 pick = seed % 4;
            if (!alive[pick]) {
                continue;
            }
            uint256 action = (seed >> 8) % 3;
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(ids[pick]);
            if (action == 0 && loan.isLent) {
                vm.prank(borrower);
                pair.unlendCollateral(ids[pick]);
            } else if (action == 1) {
                uint128 part = loan.amount / 2;
                if (part == 0) {
                    _repayToken1(ids[pick], loan.amount);
                    alive[pick] = false;
                } else {
                    _repayToken1(ids[pick], part);
                }
            } else {
                _repayToken1(ids[pick], loan.amount);
                alive[pick] = false;
            }
            _assertTickAggregateMatchesLoans(ids, alive);
        }
        _assertWedgeBoth();
    }

    function _assertTickAggregateMatchesLoans(LoanId[] memory ids, bool[] memory alive) internal view {
        for (uint256 i = 0; i < ids.length; i++) {
            if (!alive[i]) {
                continue;
            }
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(ids[i]);
            uint256 sumShares;
            for (uint256 j = 0; j < ids.length; j++) {
                if (!alive[j]) {
                    continue;
                }
                LoanInfo memory other = IUniPoolPair(address(pair)).getLoan(ids[j]);
                if (other.tick == loan.tick && other.tickVersion == loan.tickVersion) {
                    sumShares += other.collateralShares;
                }
            }
            TickData memory td = IUniPoolPair(address(pair)).getTickData1(loan.tick, uint232(loan.tickVersion));
            assertEq(td.collateralShares, sumShares, "tick.collateralShares == sum over that tick's live loans");
        }
    }
}
