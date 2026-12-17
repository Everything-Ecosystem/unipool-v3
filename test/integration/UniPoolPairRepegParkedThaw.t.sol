// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairParkedBacklogFixture is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant CHUNK = 30e18;
    uint256 internal constant LOAN_COUNT = 10;
    uint256 internal constant TARGET_RATIO_WAD = 1.8e14;
    uint128 internal constant HEALING_INFLOW = 60e18;
    uint128 internal constant BUDGET_CHUNK = 0.05e18;
    uint256 internal constant BUDGET_LOAN_COUNT = UniPoolPairConstants.PREAMBLE_LIQUIDATION_ITER + 1;
    uint256 internal constant BUDGET_RATIO_WAD = 0.25e18;

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _priceable(uint256 reserve0, uint256 reserve1) internal view returns (bool priceable_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) =
            _views().getCurveParams();
        uint256 value0 = reserve0 * precision0;
        uint256 value1 = (reserve1 * precision1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return false;
        (, priceable_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }

    function _postWalkRatioWad() internal view returns (uint256 ratio_) {
        Ledger memory l0 = pair.ledger0();
        (,, uint256 priceScale,,,) = _views().getCurveParams();
        uint256 value1 = uint256(pair.ledger1().pricingReserve).fullMulDiv(priceScale, WAD);
        ratio_ = (uint256(l0.pricingReserve) - l0.totalBorrowed).fullMulDiv(WAD, value1);
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _swapToken0In(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _drainToken0ToRatio(uint256 targetWad) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 64; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snapshot = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            uint256 ratio = ok ? _postWalkRatioWad() : 0;
            vm.revertToState(snapshot);
            if (ok && ratio >= targetWad) lo = mid;
            else hi = mid;
        }
        assertTrue(_trySwapToken1In(lo), "the draining swap is admitted");
    }

    function _openLadder(uint256 count, uint128 chunk) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < count; ++j) {
            _tryBorrowToken0(chunk, int16(int256(6 + j)));
        }
        assertEq(loans.length, count, "the ladder opened every loan");
    }

    function _seedBacklogTheDomainParks() internal {
        _swap(200e18, true);
        _swap(200e18, false);
        _openLadder(LOAN_COUNT, CHUNK);
        _drainToken0ToRatio(TARGET_RATIO_WAD);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
        Ledger memory l0 = pair.ledger0();
        assertTrue(_priceable(l0.pricingReserve, pair.ledger1().pricingReserve), "the committed reserves price");
        assertFalse(
            _priceable(uint256(l0.pricingReserve) - l0.totalBorrowed, pair.ledger1().pricingReserve),
            "the reserves the walk would leave do not"
        );
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function _seedBacklogTheTickBudgetParks() internal {
        _swap(200e18, true);
        _swap(200e18, false);
        _openLadder(BUDGET_LOAN_COUNT, BUDGET_CHUNK);
        _drainToken0ToRatio(BUDGET_RATIO_WAD);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
        Ledger memory l0 = pair.ledger0();
        assertTrue(
            _priceable(uint256(l0.pricingReserve) - l0.totalBorrowed, pair.ledger1().pricingReserve),
            "the reserves the walk leaves price"
        );
    }

    function _priceScale() internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = _views().getCurveParams();
    }

    function _liveLoans() internal view returns (uint256 loans0_) {
        (loans0_,) = LiveLoans.count(_views());
    }

    function _swapAndCountSteps(uint128 amountIn) internal returns (uint256 steps_, uint256 refreshes_) {
        vm.recordLogs();
        _swapToken0In(amountIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.RepegCommitted.selector) ++steps_;
            if (logs[i].topics[0] == IUniPoolPairCore.CurveCheckpointRefreshed.selector) ++refreshes_;
        }
    }

    function _virtualPrice() internal view returns (uint256 virtualPrice_) {
        (,,,, virtualPrice_) = _views().getOracleState();
    }

    function _assertFrozenWhileTheTickBudgetParks() internal returns (uint256 priceScale_) {
        priceScale_ = _priceScale();
        (bool available,,,,,,) = _views().previewRepeg();
        assertFalse(available, "the preview announces a step behind a walk that will park");

        (uint256 steps, uint256 refreshes) = _swapAndCountSteps(0.05e18);

        assertGt(refreshes, 0, "the walk settled its tick budget");
        assertEq(_liveLoans(), 1, "the walk settled exactly its tick budget");
        assertEq(steps, 0, "a step committed in the call whose walk parked");
        assertEq(_priceScale(), priceScale_, "the price scale moved in the call whose walk parked");
    }
}

contract UniPoolPairRepegParkedThawTest is UniPoolPairParkedBacklogFixture {
    /// forge-config: default.isolate = false
    function test_swap_repegCommitsInTheNextSwapOfTheTransactionOnceItsWalkNoLongerParks() public {
        _seedBacklogTheTickBudgetParks();
        uint256 frozenScale = _assertFrozenWhileTheTickBudgetParks();

        (uint256 steps, uint256 refreshes) = _swapAndCountSteps(0.05e18);

        assertEq(_liveLoans(), 0, "the swap's walk settled the rest of the backlog");
        assertGt(refreshes, 0, "the settle re-based the checkpoint");
        assertEq(steps, 1, "the swap whose walk no longer parks took no step");
        assertTrue(_priceScale() != frozenScale, "the price scale stayed frozen after the park cleared");
        assertGt(_virtualPrice(), WAD, "the step left the pool above break-even");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_repegCommitsInALaterTransactionOnceAKeeperSettledTheBacklog() public {
        _seedBacklogTheTickBudgetParks();
        uint256 frozenScale = _assertFrozenWhileTheTickBudgetParks();

        LiquidationResult memory settled = pair.liquidate(type(uint256).max);
        assertFalse(settled.parked0 || settled.parked1, "the keeper's walk still parks");
        assertEq(settled.liquidatedTicks0, 1, "the keeper settled the rest of the backlog");
        assertEq(_priceScale(), frozenScale, "a liquidation moved the price scale");
        (bool available,,, bool gatePassed,,,) = _views().previewRepeg();
        assertTrue(available && gatePassed, "a funded step is due once the backlog is settled");

        (uint256 steps, uint256 refreshes) = _swapAndCountSteps(0.05e18);

        assertEq(refreshes, 0, "nothing was left to settle");
        assertEq(steps, 1, "the first swap after the settle took no step");
        assertTrue(_priceScale() != frozenScale, "the price scale stayed frozen after the backlog settled");
    }

    /// forge-config: default.isolate = false
    function test_forceRepeg_commitsOnceItsOwnWalkNoLongerParks() public {
        _seedBacklogTheTickBudgetParks();
        uint256 frozenScale = _priceScale();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();

        assertFalse(factory.forceRepeg(pairs)[0], "the forced call stepped behind a walk that parked");
        assertEq(_priceScale(), frozenScale);
        assertEq(_liveLoans(), 1, "the forced call's walk settled exactly its tick budget");

        assertTrue(factory.forceRepeg(pairs)[0], "the forced call took no step once its walk no longer parks");
        assertEq(_liveLoans(), 0);
        assertTrue(_priceScale() != frozenScale);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_afterALossReBaselineUnderBreakEven_noGatedStepCommitsAndTheForcedDoorDoes() public {
        _seedBacklogTheDomainParks();
        uint256 frozenScale = _priceScale();
        (uint256 parkedSteps,) = _swapAndCountSteps(0.05e18);
        assertEq(parkedSteps, 0, "a step committed while the walk parks");
        assertEq(_liveLoans(), LOAN_COUNT, "the parked walk settled a loan");
        _swapAndCountSteps(HEALING_INFLOW);
        LiquidationResult memory settled = pair.liquidate(type(uint256).max);
        assertFalse(settled.parked0 || settled.parked1, "the keeper's walk still parks");
        assertEq(settled.liquidatedTicks0, LOAN_COUNT, "the keeper settled the whole backlog");
        (,,, uint256 xcpProfit, uint256 virtualPrice) = _views().getOracleState();
        assertLt(virtualPrice, WAD, "the settle's loss left the virtual price under break-even");
        assertLt(xcpProfit, WAD, "the settle re-based the profit tracker with it");

        (bool available,, uint256 candidateVirtualPrice, bool gatePassed,,,) = _views().previewRepeg();
        assertTrue(available, "a step toward the oracle is due");
        assertLt(candidateVirtualPrice, WAD, "the step would land under break-even");
        assertFalse(gatePassed, "the preview announces a gated step under break-even");
        (uint256 steps,) = _swapAndCountSteps(0.05e18);
        assertEq(steps, 0, "a gated step committed under break-even");
        assertEq(_priceScale(), frozenScale);

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        assertTrue(factory.forceRepeg(pairs)[0], "the forced door is past the gate");
        assertTrue(_priceScale() != frozenScale);
    }
}
