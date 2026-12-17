// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    InterestParams,
    LoanParams,
    PairToken
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MinResidualClampOracle } from "./MinResidualClampOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentClampSeasonedTest is UniPoolPairFillFixture, BackingSurplusOracle, MinResidualClampOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant SEASON_TARGET = 119 * RAY;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _clampPair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _setFeesZero() internal {
        _zeroFees(_pairs());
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

    function _openToken0Loan(uint128 amount) internal {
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

    function _seasonByRealAccrual(uint256 targetIndex) internal {
        _hotToken0Rates();
        _openToken0Loan(50_000e18);
        for (uint256 i; i < 900; ++i) {
            if (pair.ledger0().supplyIndex >= targetIndex) break;
            vm.warp(vm.getBlockTimestamp() + 20 days);
            pair.updateState();
        }
        assertGe(pair.ledger0().supplyIndex, targetIndex, "the index reached the band by real accrual");
        _check("after seasoning by real accrual");
    }

    function _place(int24 tick, uint128 offer, bool wantsLent) internal returns (uint256 id_) {
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        uint128 rested;
        (id_, rested) = pair.placeOrderTracked(true, tick, offer, wantsLent, address(0));
        vm.stopPrank();
        _bookAdmission(true, offer, rested);
    }

    function _fillToLeave(int24 tick, uint256 wantResting) internal {
        uint256 resting = _clampResting(tick, true, true) + _clampResting(tick, true, false);
        uint128 amountIn = uint128(
            (resting - wantResting).fullMulDiv(WAD, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID)) + 2
        );
        _clampMark(tick, true, true);
        _clampMark(tick, true, false);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _clampOnce(int24 tick, uint128 wall, bool wantsLent) internal returns (uint256 deficit_) {
        uint256 snap = vm.snapshotState();
        _place(tick, wall, wantsLent);
        _fillToLeave(tick, _clampMinTokenAmount(true) / 2);
        _assertClampGuarantee(tick, true, wantsLent, "after the clamped fill");
        _check("after the clamped fill");
        deficit_ = _clampDeficit(tick, true, wantsLent);
        vm.revertToState(snap);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_lentBucketAtSeasonedIndex_residualHonoursTheSharePriceSlack() public {
        _setFeesZero();
        _seasonByRealAccrual(SEASON_TARGET);
        int24 tick = _spotTick() - 5;
        uint256 sharePrice = SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex);
        assertGt(sharePrice, 1, "the probe requires a seasoned index, not the L == RAY degenerate point");

        _place(tick, 30_000e18, true);
        uint256 minTokenAmount = _clampMinTokenAmount(true);
        _fillToLeave(tick, minTokenAmount / 2);

        _assertClampGuarantee(tick, true, true, "after the clamped lent fill");
        _check("after the clamped lent fill");

        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        uint256 resting = _clampResting(tick, true, true);
        assertGt(resting, 0, "the clamp left the lent bucket resting");
        assertEq(b.orderFixedNorm, 0, "the lent sub-bucket carries only the share leg");
        assertGe(b.remainingFactor, ExecMath.MIN_ENTRY_FACTOR, "the clamped factor stays joinable");

        uint256 deficit = _clampDeficit(tick, true, true);
        assertGt(deficit, 0, "the lent leg lands BELOW the placement minimum: the slack is real, not padding");
        assertLe(deficit, sharePrice + 1, "the lent leg's residual stays inside one share price plus one wei");
        console2.log("seasoned L", pair.ledger0().supplyIndex);
        console2.log("one share price", sharePrice);
        console2.log("measured deficit", deficit);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_lentClampSlack_aRescaleAddsAtMostOneShare() public {
        _setFeesZero();
        _seasonByRealAccrual(SEASON_TARGET);
        int24 tick = _spotTick() - 5;
        uint256 sharePrice = SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex);

        uint256 worst;
        for (uint256 k; k < 64; ++k) {
            factory.setMinTokenAmount(true, uint128(1e15 + k), _pairs());
            uint256 snap = vm.snapshotState();
            _place(tick, 30_000e18, true);
            _fillToLeave(tick, _clampMinTokenAmount(true) / 2);
            assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).scale, 1, "the clamped fill rescaled");
            _assertClampGuarantee(tick, true, true, "after the rescaling clamped fill");
            _check("after the rescaling clamped fill");
            uint256 deficit = _clampDeficit(tick, true, true);
            vm.revertToState(snap);
            assertLe(deficit, 2 * sharePrice + 1, "a rescale costs at most one more share price");
            if (deficit > worst) worst = deficit;
        }
        console2.log("worst measured deficit across a rescale", worst);
        assertGt(worst, 0, "the rescaling fill lands the lent leg below the minimum");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_lentClampSlack_isTightAtTheSeasonedIndex() public {
        _setFeesZero();
        _seasonByRealAccrual(SEASON_TARGET);
        int24 tick = _spotTick() - 5;
        uint256 sharePrice = SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex);

        uint256 worst;
        uint256 worstMinTokenAmount;
        for (uint256 k; k < 64; ++k) {
            uint128 minTokenAmount = uint128(1e15 + k);
            factory.setMinTokenAmount(true, minTokenAmount, _pairs());
            uint256 deficit = _clampOnce(tick, 900e18, true);
            assertLe(deficit, sharePrice + 1, "the bound holds at every scanned placement minimum");
            if (deficit > worst) {
                worst = deficit;
                worstMinTokenAmount = minTokenAmount;
            }
        }
        console2.log("worst measured deficit", worst);
        console2.log("attained at minTokenAmount0", worstMinTokenAmount);
        assertEq(worst, sharePrice + 1, "the bound is ATTAINED: one share price plus one wei, not a generous cap");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_nonLentLegIsTheRayIndexCaseOfTheSameGuarantee() public {
        _setFeesZero();
        _seasonByRealAccrual(SEASON_TARGET);
        int24 tick = _spotTick() - 5;
        uint256 sharePrice = SupplyIndex._toUnderlying(1, pair.ledger0().supplyIndex);

        int24 deadTick = tick - 1;

        _place(deadTick, 900e18, false);
        _fillToLeave(deadTick, _clampMinTokenAmount(true) / 2);
        assertEq(
            _clampLegIndex(IUniPoolPair(address(pair)).getExecBucketDead(deadTick, true), true),
            RAY,
            "the non-lent leg's accumulator index is RAY on the very same seasoned pair"
        );
        assertEq(_clampSlack(deadTick, true, false), 2, "the L == RAY instance: one raw unit plus one wei");
        _assertClampGuarantee(deadTick, true, false, "after the clamped non-lent fill");
        _check("after the clamped non-lent fill");
        uint256 nonLentDeficit = _clampDeficit(deadTick, true, false);

        _place(tick, 900e18, true);
        _fillToLeave(tick, _clampMinTokenAmount(true) / 2);
        assertEq(
            _clampSlack(tick, true, true), sharePrice + 1, "the same expression on the lent leg reads the live index"
        );
        _assertClampGuarantee(tick, true, true, "after the clamped lent fill");
        _check("after both legs clamped");
        uint256 lentDeficit = _clampDeficit(tick, true, true);

        assertLe(nonLentDeficit, 1, "the L == RAY leg loses at most the reconstruction's last wei");
        assertGt(lentDeficit, nonLentDeficit, "the same guarantee, scaled by the leg's own unit price");
        console2.log("non-lent deficit at L == RAY", nonLentDeficit);
        console2.log("lent deficit at the seasoned index", lentDeficit);
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
