// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairPartialCancelTest is UniPoolPairFillFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    address internal maker2 = address(0x1A4F);

    uint256 internal placedEscrow;

    uint256 internal RAYC = 1e27;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _hotToken0Rates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 1,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _openToken0Loan(uint128 amount) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 baseTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        token1.mint(borrower, 500_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount,
                    liquidationTick: baseTick + IUniPoolPair(address(pair)).getTickBuffer() + 3,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _seasonToAtLeast(uint256 targetIndex) internal {
        _hotToken0Rates();
        LoanId loanId = _openToken0Loan(50_000e18);
        for (uint256 i; i < 600; ++i) {
            if (pair.ledger0().supplyIndex >= targetIndex) break;
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        }
        assertGe(pair.ledger0().supplyIndex, targetIndex, "the index reached the band by real accrual");
        _repayToken0(loanId);
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, 0, "the seasoning loan is repaid: its interest is cash, not a parked receivable");
    }

    function _repayToken0(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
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

    function _place(address who, uint128 offer, int24 tick, bool wantsLent) internal returns (uint256 id) {
        token0.mint(who, offer);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        uint128 rested;
        (id, rested) = pair.placeOrderTracked(true, tick, offer, wantsLent, address(0));
        vm.stopPrank();
        _bookAdmission(true, offer, rested);
        placedEscrow = rested;
    }

    function _fillTick(int24 tick, uint128 amountIn) internal returns (uint128 out) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (out,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _minTokenAmount0() internal view returns (uint128 m) {
        (m,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
    }

    function _order(uint256 id) internal view returns (Order memory o) {
        o = IUniPoolPair(address(pair)).getOrder(id);
    }

    function _restingValue(uint256 id) internal returns (uint256 v) {
        if (_order(id).owner == address(0)) return 0;
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        v = pair.cancelOrder(id, 0, false, address(0));
        vm.revertToState(snap);
    }

    function _wholeCancelPayout(uint256 id) internal returns (uint256 paid_) {
        uint256 snap = vm.snapshotState();
        uint256 base = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        paid_ = token0.balanceOf(maker) - base;
        _check("control whole cancel");
        vm.revertToState(snap);
    }

    function _sliceLoop(uint256 id, uint256 seed, uint256 k) internal returns (uint256 total_, uint256 slices_) {
        for (uint256 i; i < k; ++i) {
            uint256 rest = _restingValue(id);
            uint256 want = (seed >> (8 * (i + 1))) % 3 == 0 ? 1 : 1 + ((seed >> (4 * (i + 1))) % (rest / 2 + 1));
            if (want >= rest) break;
            vm.prank(maker);
            uint256 paid = pair.cancelOrder(id, want, false, address(0));
            assertGt(paid, 0, "a slice always moves value");
            total_ += paid;
            slices_++;
            _check("after slice");
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_slicesThenWhole_payTheWholeCancelToTheWei(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        uint256 escrow = placedEscrow;
        _seasonToAtLeast(2 * RAY);

        uint256 L = pair.ledger0().supplyIndex;
        assertGt(L, RAY, "L > RAY: the slice arithmetic is only interesting on a seasoned index");
        uint256 shares = _order(id).inputShares;
        uint256 control = _wholeCancelPayout(id);
        assertEq(control, shares.fullMulDiv(L, RAY), "the payout is the shares' redemption value at the live index");

        uint256 base = token0.balanceOf(maker);
        (uint256 total, uint256 slices) = _sliceLoop(id, seed, 1 + (seed % 6));
        assertGt(slices, 0, "the run actually sliced");
        vm.prank(maker);
        total += pair.cancelOrder(id, 0, false, address(0));
        _check("after the closing whole cancel");

        assertEq(token0.balanceOf(maker) - base, total, "the maker receives exactly what the calls report");
        assertLe(total, control, "k slices + a whole cancel pay above ONE whole cancel");
        assertLe(control - total, 2 * slices, "k slices + a whole cancel fall over two wei a slice short of ONE");
        assertGt(total, escrow, "the realized index yield is nonzero");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_oneWeiSlices_payTheWholeCancelLessAtMostAWeiASlice() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);

        uint256 snap = vm.snapshotState();
        uint256 base = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        uint256 control = token0.balanceOf(maker) - base;
        vm.revertToState(snap);

        base = token0.balanceOf(maker);
        uint256 total;
        for (uint256 i; i < 8; ++i) {
            vm.prank(maker);
            uint256 paid = pair.cancelOrder(id, 1, false, address(0));
            assertGe(paid, 1, "a 1 wei ask still moves at least one wei");
            total += paid;
            _check("after 1 wei slice");
        }
        vm.prank(maker);
        total += pair.cancelOrder(id, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - base, total, "the maker receives what the calls report");
        assertLe(total, control, "eight 1 wei slices + a whole cancel pay above ONE whole cancel");
        assertLe(control - total, 8, "eight 1 wei slices + a whole cancel fall over a wei a slice short of ONE");
        _check("after the closing whole cancel");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_slicesThenWhole_telescopeEveryAggregate(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _place(maker2, 25_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory cb = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        Ledger memory cl = pair.ledger0();
        int256 cs0 = _S(true);
        int256 cs1 = _S(false);
        vm.revertToState(snap);

        uint256 k = 1 + (seed % 5);
        uint256 slices;
        for (uint256 i; i < k; ++i) {
            uint256 rest = _restingValue(id);
            uint256 want = 1 + ((seed >> (5 * (i + 1))) % (rest / 2 + 1));
            if (want >= rest) break;
            vm.prank(maker);
            pair.cancelOrder(id, want, false, address(0));
            slices++;
            _check("after slice");
        }
        assertGt(slices, 0, "the run actually sliced");
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        _check("after the closing whole cancel");

        ExecBucket memory sb = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        Ledger memory sl = pair.ledger0();

        assertEq(sb.count, cb.count, "count");
        assertEq(sb.remainingFactor, cb.remainingFactor, "remainingFactor");
        assertEq(sb.orderYieldPrincipalNorm, cb.orderYieldPrincipalNorm, "orderYieldPrincipalNorm telescopes");
        assertEq(sb.orderFixedNorm, cb.orderFixedNorm, "orderFixedNorm telescopes");
        assertEq(sb.restingShares, cb.restingShares, "restingShares telescopes");
        assertEq(sb.orderNormShares, cb.orderNormShares, "orderNormShares telescopes");
        assertEq(sl.orderBalance, cl.orderBalance, "orderBalance telescopes");
        assertEq(sl.lentOrderTotal, cl.lentOrderTotal, "lentOrderTotal telescopes");
        assertEq(sl.totalSupplyShares, cl.totalSupplyShares, "totalSupplyShares telescopes");
        assertEq(sl.frontedYield, cl.frontedYield, "frontedYield telescopes");
        assertGe(_S(true), cs0, "the slices left less token0 backing surplus than ONE whole cancel");
        assertLe(_S(true) - cs0, int256(2 * slices), "the slices kept over two wei a slice of backing surplus");
        assertEq(_S(false), cs1, "the token1 backing surplus lands where ONE whole cancel leaves it");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_slice_neverTouchesTheBucketCount() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);

        for (uint256 i; i < 12; ++i) {
            uint256 want = _restingValue(id) / 3;
            vm.prank(maker);
            pair.cancelOrder(id, want, false, address(0));
            ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
            assertEq(b.count, 1, "the sole member is still a member");
            assertGt(b.remainingFactor, 0, "the factor is never reset by a slice");
            _check("after slice");
        }
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory after_ = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(after_.count, 0, "the whole cancel resets normally");
        assertEq(after_.remainingFactor, 0, "the whole cancel resets normally");
        _check("after the closing whole cancel");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_slice_leavesTheFilledOutputUntouched() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);
        _fillTick(tick, 8000e18);

        uint256 snap = vm.snapshotState();
        uint256 base = token1.balanceOf(maker);
        vm.prank(maker);
        pair.collectOrder(id, address(0));
        uint256 control = token1.balanceOf(maker) - base;
        assertGt(control, 0, "the fill left a real filled output to collect");
        vm.revertToState(snap);

        base = token1.balanceOf(maker);
        Order memory pre = _order(id);
        uint256 accBefore = IUniPoolPair(address(pair)).getExecBucket(tick, true).yieldFillAcc;
        uint256 slice = _restingValue(id) / 4;
        vm.prank(maker);
        pair.cancelOrder(id, slice, false, address(0));
        assertEq(token1.balanceOf(maker) - base, control, "the slice settles the SAME filled output, to the wei");
        _check("after the slice");

        _assertResnapped(id, tick, pre, accBefore);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(id, address(0));
    }

    function _assertResnapped(uint256 id, int24 tick, Order memory pre, uint256 accBefore) internal {
        Order memory post = _order(id);
        assertEq(
            post.yieldAccEntry,
            IUniPoolPair(address(pair)).getExecBucket(tick, true).yieldFillAcc,
            "the reward-debt basis was re-snapped"
        );
        uint256 eaten = ExecMath._memberAccrual(
            uint256(pre.inputShares) - uint256(post.inputShares), pre.entryFactor, 0, accBefore - pre.yieldAccEntry
        );
        console2.log("claim an un-resnapped slice would have eaten", eaten);
        assertGt(eaten, 0, "the ordering constraint is load-bearing at this state");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_afterEverySlice_residualPrincipalCoversItsShares(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        uint256 escrow = placedEscrow;
        uint256 shares0 = _order(id).inputShares;
        _seasonToAtLeast(3 * RAY);

        uint256 slices;
        for (uint256 i; i < 8; ++i) {
            uint256 rest = _restingValue(id);
            uint256 want = 1 + ((seed >> (6 * (i + 1))) % (rest / 2 + 1));
            if (want >= rest) break;
            vm.prank(maker);
            pair.cancelOrder(id, want, false, address(0));
            slices++;
            Order memory o = _order(id);
            assertGe(
                uint256(o.inputAmount),
                uint256(o.inputShares).fullMulDiv(escrow, shares0),
                "residual principal covers the residual shares at the placement index"
            );
            _check("after slice");
        }
        assertGt(slices, 0, "the run actually sliced");
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        _check("after the closing whole cancel");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_residueFloor_refusesASubMinimumResidue() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);

        uint256 rest = _restingValue(id);
        uint256 minTokenAmount = _minTokenAmount0();
        uint256 tooDeep = rest - minTokenAmount / 2;
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.cancelOrder(id, tooDeep, false, address(0));

        uint256 admitted = rest - 2 * minTokenAmount;
        vm.prank(maker);
        pair.cancelOrder(id, admitted, false, address(0));
        assertGe(_restingValue(id), minTokenAmount, "the residue lands at or above the placement minimum");
        _check("after the admitted slice");

        uint256 remainder = _restingValue(id);
        vm.prank(maker);
        pair.cancelOrder(id, remainder, false, address(0));
        assertEq(_order(id).owner, address(0), "taking the whole resting leg prunes the order");
        _check("after the pruning slice");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_residueFloor_holdsAcrossFillsAndSlices(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);
        uint256 minTokenAmount = _minTokenAmount0();

        for (uint256 i; i < 6; ++i) {
            if (_order(id).owner == address(0)) break;
            if ((seed >> (3 * (i + 1))) % 2 == 0) {
                uint128 amountIn = uint128(1e18 + ((seed >> (7 * (i + 1))) % 4000e18));
                token1.mint(taker, amountIn);
                vm.startPrank(taker);
                token1.approve(address(pair), type(uint256).max);
                try pair.fillTick(
                    FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
                ) { }
                    catch { }
                vm.stopPrank();
            } else {
                uint256 rest = _restingValue(id);
                if (rest == 0) break;
                uint256 want = 1 + ((seed >> (9 * (i + 1))) % rest);
                vm.prank(maker);
                try pair.cancelOrder(id, want, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
                    uint256, bytes memory bookBatch
                ) {
                    OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                } catch (bytes memory err) {
                    if (bytes4(err) == IUniPoolPairCore.UniPoolPairInvalidAmount.selector) {
                        assertLe(want, 3 * pair.ledger0().supplyIndex / RAY, "a slice above the dust moved no value");
                    } else {
                        assertEq(
                            bytes4(err),
                            IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
                            "the only other refusal a live slice may draw is the residue floor"
                        );
                    }
                }
            }
            uint256 residue = _restingValue(id);
            assertTrue(residue == 0 || residue >= minTokenAmount, "residue is 0 or at/above the placement minimum");
            _check("after the step");
        }
    }

    function test_liquidityPosition_neverReachableThroughThePlainCancel() public {
        int24 tick = _spotTick() - 5;
        uint256 nextId = IUniPoolPair(address(pair)).getNextOrderId();
        token0.mint(maker, 40_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, 40_000e18, 0, 0, address(0));
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getNextOrderId(), nextId, "a deposit assigns no order id");

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(nextId, 1000e18, false, address(0));

        vm.prank(maker);
        pair.closeLiquidity(tick, 1e18, address(0));
        assertEq(
            IUniPoolPair(address(pair)).getLiquidityPosition(maker, tick).shares, 0, "the liquidity door closes it"
        );
        _check("after the whole liquidity close");
    }

    function testFuzz_nonLentSlices_telescopeToTheWholeCancel(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, false);

        uint256 snap = vm.snapshotState();
        uint256 base = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        uint256 control = token0.balanceOf(maker) - base;
        vm.revertToState(snap);

        base = token0.balanceOf(maker);
        uint256 total;
        for (uint256 i; i < 1 + (seed % 5); ++i) {
            uint256 rest = _restingValue(id);
            uint256 want = 1 + ((seed >> (6 * (i + 1))) % (rest / 2 + 1));
            if (want >= rest) break;
            vm.prank(maker);
            total += pair.cancelOrder(id, want, false, address(0));
            _check("after non-lent slice");
        }
        vm.prank(maker);
        total += pair.cancelOrder(id, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - base, total, "the maker receives what the calls report");
        assertEq(total, control, "non-lent slices telescope to the whole cancel, to the wei");
        assertEq(total, placedEscrow, "a non-lent order returns exactly its escrow");
        _check("after the closing whole cancel");
    }

    function _wholeVersusMaximalSlice(uint256 id, address to) internal {
        uint256 snap = vm.snapshotState();
        uint256 base = token0.balanceOf(to);
        vm.prank(maker);
        uint256 whole = pair.cancelOrder(id, 0, false, to);
        uint256 wholePaid = token0.balanceOf(to) - base;
        Ledger memory wholeLedger = pair.ledger0();
        address wholeOwner = _order(id).owner;
        _check("whole cancel");
        vm.revertToState(snap);

        base = token0.balanceOf(to);
        vm.prank(maker);
        uint256 sliced = pair.cancelOrder(id, whole, false, to);

        assertEq(sliced, whole, "the maximal slice reports the same value");
        assertEq(token0.balanceOf(to) - base, wholePaid, "the recipient is paid the same wei");
        assertEq(_order(id).owner, wholeOwner, "the order is pruned either way");
        Ledger memory sliceLedger = pair.ledger0();
        assertEq(sliceLedger.orderBalance, wholeLedger.orderBalance, "same order custody");
        assertEq(sliceLedger.supplyBalance, wholeLedger.supplyBalance, "same supply bucket");
        assertEq(sliceLedger.totalSupplyShares, wholeLedger.totalSupplyShares, "same share count");
        assertEq(sliceLedger.lentOrderTotal, wholeLedger.lentOrderTotal, "same lent-order bucket");
        _check("maximal slice");
    }

    function test_cancelOrder_zeroAmountOutIsTheWholeCancel_nonLent() public {
        uint256 id = _place(maker, 40_000e18, _spotTick() - 5, false);
        _wholeVersusMaximalSlice(id, address(0xD0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_zeroAmountOutIsTheWholeCancel_lent() public {
        uint256 id = _place(maker, 40_000e18, _spotTick() - 5, true);
        _seasonToAtLeast(2 * RAY);
        assertGt(pair.ledger0().supplyIndex, RAY, "the index actually grew");
        _wholeVersusMaximalSlice(id, address(0xD0));
    }

    function test_cancelOrder_amountOutAboveTheRestingLeg_revertsNonLent() public {
        uint256 id = _place(maker, 40_000e18, _spotTick() - 5, false);
        uint256 overAsk = _restingValue(id) + 1;

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.cancelOrder(id, overAsk, false, address(0));

        assertEq(_order(id).owner, maker, "the refused over-ask leaves the order untouched");
        _check("after the refused over-ask");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_amountOutAboveTheRestingLeg_revertsLent() public {
        uint256 id = _place(maker, 40_000e18, _spotTick() - 5, true);
        _seasonToAtLeast(2 * RAY);
        uint256 overAsk = _restingValue(id) + 1e18;

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.cancelOrder(id, overAsk, false, address(0));

        assertEq(_order(id).owner, maker, "the refused over-ask leaves the order untouched");
        _check("after the refused over-ask");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_sliceEntryGates() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, 40_000e18, tick, true);
        _seasonToAtLeast(2 * RAY);

        uint256 overAsk = _restingValue(id) + 1e18;
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.cancelOrder(id, overAsk, false, address(0));

        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(id, 1e18, false, address(0));

        _fillTick(tick, 1_000_000e18);
        assertEq(_restingValue(id), 0, "the wall was consumed whole");
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderFilled.selector);
        pair.cancelOrder(id, 1e18, false, address(0));
        _check("after the mass fill");
    }

    function _placeSeasoned(address who, uint128 offer, int24 tick, bool wantsLent) internal returns (uint256 id) {
        token0.mint(who, offer);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        uint128 rested;
        (id, rested) = pair.placeOrderTracked(true, tick, offer, wantsLent, address(0));
        vm.stopPrank();
        _bookAdmission(true, offer, rested);
    }

    function _restingValue(uint256 id, address who) internal returns (uint256 v) {
        if (_order(id).owner == address(0)) return 0;
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        v = pair.cancelOrder(id, 0, false, address(0));
        vm.revertToState(snap);
    }

    /// Adversarial probes for a nonzero-`amountOut` cancelOrder.
    /// THE PROBE: place the sliced order into an ALREADY-FILLED bucket, so `entryFactor < RAY` and
    /// `_normalize` is no longer the identity map. Then k slices + a closing whole cancel must land
    /// every aggregate exactly where ONE whole cancel leaves it.
    function testFuzz_telescope_whenEntryFactorIsBelowRay(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        // maker2 opens the bucket at RAY and a real fill drags the factor down
        _placeSeasoned(maker2, 60_000e18, tick, true);
        _fillTick(tick, 9000e18);
        // maker now joins at entryFactor < RAY
        uint256 id = _placeSeasoned(maker, 40_000e18, tick, true);
        uint256 ef = _order(id).entryFactor;
        assertLt(ef, RAYC, "the probe requires entryFactor < RAY");

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory cb = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        Ledger memory cl = pair.ledger0();
        vm.revertToState(snap);

        uint256 k = 1 + (seed % 6);
        uint256 slices;
        for (uint256 i; i < k; ++i) {
            uint256 rest = _restingValue(id, maker);
            uint256 want = 1 + ((seed >> (5 * (i + 1))) % (rest / 2 + 1));
            if (want >= rest) break;
            if (!_sliced(id, want)) continue;
            slices++;
            _check("after slice");
        }
        vm.assume(slices > 0);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        _check("after the closing whole cancel");

        ExecBucket memory sb = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        Ledger memory sl = pair.ledger0();
        assertEq(sb.orderYieldPrincipalNorm, cb.orderYieldPrincipalNorm, "orderYieldPrincipalNorm telescopes");
        assertEq(sb.orderFixedNorm, cb.orderFixedNorm, "orderFixedNorm telescopes");
        assertEq(sb.orderNormShares, cb.orderNormShares, "orderNormShares telescopes");
        _assertWithin(sb.restingShares, cb.restingShares, slices, "restingShares");
        _assertWithin(sl.orderBalance, cl.orderBalance, slices, "orderBalance");
        _assertWithin(sl.lentOrderTotal, cl.lentOrderTotal, slices, "lentOrderTotal");
        _assertWithin(sl.totalSupplyShares, cl.totalSupplyShares, slices, "totalSupplyShares");
    }

    function _sliced(uint256 id, uint256 want) internal returns (bool sliced_) {
        vm.prank(maker);
        try pair.cancelOrder(id, want, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            sliced_ = true;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInvalidAmount.selector, "unexpected slice revert");
            assertLe(want, 2, "an ask of three wei or more was refused");
        }
    }

    function _assertWithin(uint256 sliced, uint256 whole, uint256 slices, string memory what) internal pure {
        assertGe(sliced, whole, string.concat(what, ": the slices took more than ONE whole cancel"));
        assertLe(sliced - whole, slices, string.concat(what, ": the slices left over one unit each behind"));
    }

    /// Same probe on the NON-LENT leg (orderFixedNorm is the pool that moves there).
    function testFuzz_telescope_nonLent_whenEntryFactorIsBelowRay(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        _placeSeasoned(maker2, 60_000e18, tick, false);
        _fillTick(tick, 9000e18);
        uint256 id = _placeSeasoned(maker, 40_000e18, tick, false);
        assertLt(_order(id).entryFactor, RAYC, "the probe requires entryFactor < RAY");

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory cb = IUniPoolPair(address(pair)).getExecBucket(tick, false);
        Ledger memory cl = pair.ledger0();
        vm.revertToState(snap);

        uint256 k = 1 + (seed % 6);
        uint256 slices;
        for (uint256 i; i < k; ++i) {
            uint256 rest = _restingValue(id, maker);
            uint256 want = 1 + ((seed >> (5 * (i + 1))) % (rest / 2 + 1));
            if (want >= rest) break;
            if (!_sliced(id, want)) continue;
            slices++;
            _check("after non-lent slice");
        }
        vm.assume(slices > 0);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));

        ExecBucket memory sb = IUniPoolPair(address(pair)).getExecBucket(tick, false);
        Ledger memory sl = pair.ledger0();
        assertEq(sb.orderFixedNorm, cb.orderFixedNorm, "orderFixedNorm telescopes");
        assertEq(sb.orderNormShares, cb.orderNormShares, "orderNormShares telescopes");
        _assertWithin(sl.orderBalance, cl.orderBalance, slices, "orderBalance");
        _assertWithin(sb.filledYieldValue, cb.filledYieldValue, slices, "filledYieldValue");
    }

    function _openSeasoningLoan(uint128 amount) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 baseTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        token1.mint(borrower, 500_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount,
                    liquidationTick: baseTick + IUniPoolPair(address(pair)).getTickBuffer() + 3,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _seasonWithTheLoanOpen(uint256 targetIndex) internal {
        _hotToken0Rates();
        _openSeasoningLoan(50_000e18);
        for (uint256 i; i < 600; ++i) {
            if (pair.ledger0().supplyIndex >= targetIndex) break;
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        }
        assertGe(pair.ledger0().supplyIndex, targetIndex, "the index reached the band by real accrual");
    }

    /// THE CEIL PROBE: season FIRST, then place, so `inputShares < inputAmount` strictly and the
    /// ceil/floor choice in `_planSlice`'s `newAmount` actually differs. Their twin places at L == RAY,
    /// where inputAmount == inputShares and the two round identically.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_residualCoversItsShares_whenPlacedAboveRay(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        _seasonWithTheLoanOpen(3 * RAY);
        uint256 id = _placeSeasoned(maker, 40_000e18, tick, true);
        Order memory p0 = _order(id);
        uint256 escrow = p0.inputAmount;
        uint256 shares0 = p0.inputShares;
        assertLt(shares0, escrow, "the probe requires a placement above RAY (shares < amount)");

        uint256 slices;
        for (uint256 i; i < 12; ++i) {
            uint256 want = 1 + (((seed >> (6 * (i + 1))) % 400) * 1e15);
            vm.prank(maker);
            try pair.cancelOrder(id, want, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                slices++;
            } catch {
                continue;
            }
            Order memory o = _order(id);
            if (o.owner == address(0)) break;
            assertGe(
                uint256(o.inputAmount),
                uint256(o.inputShares).fullMulDiv(escrow, shares0),
                "residual principal covers the residual shares at the placement index"
            );
            _check("after slice");
        }
        assertGt(slices, 0, "the run actually sliced");
    }

    /// THE INTERLEAVED PROBE: real fills move `remainingFactor` BETWEEN slices, which is the case the
    /// implementer's telescoping test never reaches (it slices in one block at a frozen factor).
    /// Fills never touch the norm pools, so once the sliced maker has fully exited, whatever remains must
    /// be EXACTLY the untouched maker2's registered norms. Any residue is phantom.
    function testFuzz_noPhantomNorm_whenFillsMoveTheFactorBetweenSlices(uint256 seed) public {
        int24 tick = _spotTick() - 5;
        uint256 id2 = _placeSeasoned(maker2, 60_000e18, tick, true);
        uint256 id = _placeSeasoned(maker, 40_000e18, tick, true);
        Order memory o2 = _order(id2);

        uint256 slices;
        uint256 fills;
        for (uint256 i; i < 10; ++i) {
            uint256 rest = _restingValue(id, maker);
            uint256 dust = 3 * pair.ledger0().supplyIndex / 1e27 + 1;
            if (rest <= dust) break;
            uint256 want = dust + ((seed >> (5 * (i + 1))) % (rest / 4 + 1));
            if (want >= rest) break;
            vm.prank(maker);
            pair.cancelOrder(id, want, false, address(0));
            slices++;
            _check("after slice");
            // a REAL fill between slices: remainingFactor moves, so the two ends of the next
            // reconstruction difference are no longer taken at the same factor
            uint128 amt = uint128(1e18 + ((seed >> (3 * (i + 1))) % 900) * 1e18);
            token1.mint(taker, amt);
            vm.startPrank(taker);
            token1.approve(address(pair), type(uint256).max);
            try pair.fillTick(
                FillTickParams({ isToken0Out: true, tick: tick, amountIn: amt, amountOut: 0, to: taker })
            ) {
                fills++;
            } catch { }
            vm.stopPrank();
            _check("after fill");
        }
        assertGt(slices, 0, "the run sliced");
        assertGt(fills, 0, "the run filled between slices");

        if (_order(id).owner != address(0)) {
            vm.prank(maker);
            pair.cancelOrder(id, 0, false, address(0));
        }
        _check("after the closing whole cancel");

        // maker has fully exited; maker2 never sliced, so its registered norms are untouched.
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        uint256 expectPrincipal = uint256(o2.inputAmount).fullMulDiv(1e27, o2.entryFactor);
        uint256 expectShares = uint256(o2.inputShares).fullMulDiv(1e27, o2.entryFactor);
        assertEq(b.orderYieldPrincipalNorm, expectPrincipal, "no phantom orderYieldPrincipalNorm survives");
        // orderNormShares is keyed by remainingFactor, so it is the pool the issue's 2*(steps+1) bound
        // is about. Report the drift rather than asserting exactness, then bound it.
        if (b.orderNormShares != expectShares) {
            console2.log("orderNormShares expected", expectShares);
            console2.log("orderNormShares actual  ", b.orderNormShares);
        }
        assertGe(b.orderNormShares, expectShares, "orderNormShares never drops BELOW the untouched member");
        assertLe(b.orderNormShares - expectShares, 2 * (slices + 1), "orderNormShares drift stays inside 2*(steps+1)");
    }
}
