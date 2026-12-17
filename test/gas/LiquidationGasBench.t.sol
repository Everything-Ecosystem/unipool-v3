// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MAX_X, MIN_X, MIN_X_RATIO } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { CurvePresets } from "./fixtures/CurvePresets.sol";
import { GasBenchCurves } from "./fixtures/GasBenchCurves.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";
import { GasBenchGrids } from "./fixtures/GasBenchGrids.sol";

using LoanBook for IUniPoolPair;

contract LiquidationGasBenchTest is GasBenchFixture {
    using FixedPointMathLib for uint256;

    function _measureLiquidate(string memory id, string memory variant, uint256 iter)
        internal
        returns (LiquidationResult memory result_)
    {
        result_ = abi.decode(_recordCall(id, variant, address(pair), _liquidateCall(iter)), (LiquidationResult));
        _recordFact(id, variant, "ticks settled", result_.liquidatedTicks0 + result_.liquidatedTicks1);
    }

    function test_gas_liquidate_nothingDue_loans() public {
        _onReferenceOnly();
        _enterState(State.Loans);
        LiquidationResult memory r = _measureLiquidate("LIQUIDATE-01", "liquidate()", 0);
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, 0, "LIQUIDATE-01: nothing settles");
    }

    function test_gas_liquidate_nothingDue_seasoned() public {
        _onReferenceOnly();
        _enterState(State.Seasoned);
        LiquidationResult memory r = _measureLiquidate("LIQUIDATE-01", "liquidate()", 0);
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, 0, "LIQUIDATE-01: nothing settles");
    }

    function test_gas_liquidate_nothingDue_moved() public {
        _onReferenceOnly();
        _enterState(State.Moved);
        LiquidationResult memory r = _measureLiquidate("LIQUIDATE-01", "liquidate()", 0);
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, 0, "LIQUIDATE-01: nothing settles");
    }

    function test_gas_liquidate_cascadeAfterThirtyDays_due() public {
        _enterState(State.Due);
        LiquidationResult memory r = _measureLiquidate("LIQUIDATE-02", "liquidate()", 0);
        assertGe(r.liquidatedTicks0 + r.liquidatedTicks1, DEFAULT_DUE_TICKS, "LIQUIDATE-02: the backlog settles");
    }

    function test_gas_liquidate_iterationBudgets_due() public {
        uint256[3] memory dues = [uint256(1), 6, 12];
        for (uint256 i; i < dues.length; ++i) {
            uint256 root = vm.snapshotState();
            _enterState(State.Due, dues[i]);
            uint256 entered = vm.snapshotState();
            _measureLiquidate("LIQUIDATE-03", "liquidate(1)", 1);
            vm.revertToState(entered);
            _measureLiquidate("LIQUIDATE-03", "liquidate(max)", type(uint256).max);
            vm.revertToState(root);
        }
    }

    function _priceable(uint256 r0, uint256 r1) internal view returns (bool ok_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) = pair.getCurveParams();
        uint256 value0 = r0 * precision0;
        uint256 value1 = (r1 * precision1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return false;
        (, ok_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }

    function _value1() internal view returns (uint256 value1_) {
        (,, uint256 priceScale,,,) = pair.getCurveParams();
        (, uint256 r1) = pair.getReserves();
        value1_ = r1.fullMulDiv(priceScale, WAD);
    }

    function _postWalkRatioWad() internal view returns (uint256 ratio_) {
        (uint256 r0,) = pair.getReserves();
        ratio_ = (r0 - pair.getTotalBorrowed0()).fullMulDiv(WAD, _value1());
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        vm.prank(taker2);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker2, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
    }

    function _drainToken0ToRatio(uint256 targetWad) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 64; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            uint256 ratio = ok ? _postWalkRatioWad() : 0;
            vm.revertToState(snap);
            if (ok && ratio >= targetWad) lo = mid;
            else hi = mid;
        }
        assertTrue(_trySwapToken1In(lo), "the drain swap lands");
    }

    function _residualPriceable() internal view returns (bool ok_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint256 borrowed = pair.getTotalBorrowed0();
        ok_ = r0 > borrowed && _priceable(r0 - borrowed, r1);
    }

    function _atTheDomainEdge() internal view returns (bool ok_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint256 borrowed = pair.getTotalBorrowed0();
        ok_ = _priceable(r0, r1) && r0 > borrowed && (r0 - borrowed).fullMulDiv(WAD, _value1()) >= MIN_X_RATIO
            && !_priceable(r0 - borrowed, r1);
    }

    function _drainToTheDomainEdge() internal returns (bool landed_) {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 64; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            bool inside = ok && _residualPriceable();
            vm.revertToState(snap);
            if (inside) lo = mid;
            else hi = mid;
        }
        landed_ = _trySwapToken1In(hi);
    }

    function _settleTheBand() internal {
        vm.warp(vm.getBlockTimestamp() + pair.getPriceDecay());
        pair.updateState();
    }

    function test_gas_liquidate_crossingThePriceDomain_due() public {
        _createPair(18, 18, 1000e18, 500e18);
        for (uint256 j; j < 10; ++j) {
            _openLoanUpTo(seeder, true, 30e18, int16(int256(6 + j)));
        }
        uint256 fresh = vm.snapshotState();
        _drainToken0ToRatio(1.8e14);
        _settleTheBand();
        if (!_atTheDomainEdge()) {
            vm.revertToState(fresh);
            bool landed = _drainToTheDomainEdge();
            if (landed) _settleTheBand();
            if (!landed || !_atTheDomainEdge()) {
                stateName = "dueParks10";
                string memory reason = "no swap leaves a state that prices while the walk's end state does not";
                _recordSkip("LIQUIDATE-04", "liquidate()", reason);
                _recordSkip("LIQUIDATE-04", "liquidate(max)", reason);
                return;
            }
        }
        (uint256 r0, uint256 r1) = pair.getReserves();
        assertTrue(_priceable(r0, r1), "LIQUIDATE-04: the committed state prices");
        uint256 residual = r0 - pair.getTotalBorrowed0();
        assertGe(residual.fullMulDiv(WAD, _value1()), MIN_X_RATIO, "LIQUIDATE-04: inside the ratio floor");
        assertFalse(_priceable(residual, r1), "LIQUIDATE-04: the walk's end state does not price");
        stateName = "dueParks10";
        uint256 root = vm.snapshotState();
        LiquidationResult memory r = _measureLiquidate("LIQUIDATE-04", "liquidate()", 0);
        assertTrue(r.parked0 || r.parked1, "LIQUIDATE-04: the walk parks");
        vm.revertToState(root);
        _measureLiquidate("LIQUIDATE-04", "liquidate(max)", type(uint256).max);
    }

    function test_gas_liquidate_seizesALentLoan_due() public {
        LoanId loanId = _openLoan(borrower, false, 1000e18, 8);
        vm.prank(borrower);
        pair.lendCollateral(loanId);
        _swap(taker2, false, 1_500_000e18);
        for (uint256 i; i < 8; ++i) {
            vm.warp(vm.getBlockTimestamp() + 6 hours);
            pair.updateState();
        }
        stateName = "dueLentCollateral";
        uint256 debt = pair.getTotalBorrowed1();
        _measureLiquidate("LIQUIDATE-05", "liquidate(max), lent collateral", type(uint256).max);
        assertLt(pair.getTotalBorrowed1(), debt, "LIQUIDATE-05: the lent loan was liquidated");
    }

    function test_gas_liquidate_seizesAnUnlentLoanAfterAPriceMove_due() public {
        _openLoan(borrower, false, 1000e18, 8);
        _swap(taker2, false, 1_500_000e18);
        for (uint256 i; i < 8; ++i) {
            vm.warp(vm.getBlockTimestamp() + 6 hours);
            pair.updateState();
        }
        stateName = "duePriceMove";
        uint256 debt = pair.getTotalBorrowed1();
        _measureLiquidate("LIQUIDATE-08", "liquidate(max), unlent collateral", type(uint256).max);
        assertLt(pair.getTotalBorrowed1(), debt, "LIQUIDATE-08: the loan was liquidated");
    }

    function test_gas_liquidate_pastTheBudget_dueOverCap() public {
        _enterState(State.DueOverCap);
        uint256 root = vm.snapshotState();
        LiquidationResult memory first = _measureLiquidate("LIQUIDATE-07", "liquidate(), first call", 0);
        _measureLiquidate("LIQUIDATE-07", "liquidate(), the call after", 0);
        assertGt(first.liquidatedTicks0 + first.liquidatedTicks1, 0, "LIQUIDATE-07: the first call settles");
        vm.revertToState(root);
        LiquidationResult memory all = _measureLiquidate("LIQUIDATE-07", "liquidate(max)", type(uint256).max);
        assertGt(
            all.liquidatedTicks0 + all.liquidatedTicks1, 64, "LIQUIDATE-07: one call settles past the preamble budget"
        );
    }
}

contract LiquidationGasBenchCurvesTest is GasBenchCurves {
    function _roomFor(bool isToken0, int16 offset, uint256 amount) internal returns (bool fits_) {
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(_liquidationTick(isToken0, offset), isToken0);
        fits_ = FixedPointMathLib.min(onTick, inRange) >= amount;
    }

    function _curveDueBacklogFits() internal returns (bool fits_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        fits_ = _roomFor(false, 10, r1 / 1000) && _roomFor(false, 11, r1 / 1000);
        for (uint256 i; fits_ && i < DEFAULT_DUE_TICKS; ++i) {
            fits_ = _roomFor(true, int16(uint16(3 + i)), r0 / 1000);
        }
    }

    function _curveCascade() internal {
        stateName = string.concat("due", vm.toString(DEFAULT_DUE_TICKS));
        string memory variant = "liquidate(max)";
        if (!_curveDueBacklogFits()) {
            _recordSkip("LIQUIDATE-03", variant, "no borrow room for the due backlog");
            return;
        }
        (, uint256 r1) = pair.getReserves();
        _openLoan(seeder, false, uint128(r1 / 1000), 10);
        _openLoan(seeder, false, uint128(r1 / 1000), 11);
        _seedDueBacklog(DEFAULT_DUE_TICKS, 30 days);
        assertGe(_dueTicks(), DEFAULT_DUE_TICKS, "LIQUIDATE-03: the due backlog settles");
        LiquidationResult memory r = abi.decode(
            _recordCall("LIQUIDATE-03", variant, address(pair), _liquidateCall(type(uint256).max)), (LiquidationResult)
        );
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, DEFAULT_DUE_TICKS, "LIQUIDATE-03: every due tick settles");
    }

    function test_gas_liquidate_cascadeOnEveryCurve_due() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _curveCascade);
    }
}

contract LiquidationGasBenchGridsTest is GasBenchGrids {
    function _openAll(bool isToken0, LoanParams[] memory loans) internal {
        for (uint256 i; i < loans.length; ++i) {
            BorrowParams memory params = _borrowParams(seeder, isToken0, loans[i].amountOut, loans[i].liquidationTick);
            vm.prank(seeder);
            pair.borrowTracked(params);
        }
    }

    function _gridDueBacklog() internal returns (bool built_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        (LoanParams[] memory healthy, bool healthyFits) = _sizedLoans(false, 2, uint128(r1 / 1000), 10);
        (LoanParams[] memory due, bool dueFits) = _sizedLoans(true, DEFAULT_DUE_TICKS, uint128(r0 / 1000), 3);
        if (!healthyFits || !dueFits) return false;
        _openAll(false, healthy);
        _openAll(true, due);
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
        vm.warp(vm.getBlockTimestamp() + 30 days);
        built_ = true;
    }

    function _gridCascade() internal {
        stateName = string.concat("due", vm.toString(DEFAULT_DUE_TICKS));
        string memory variant = _at("liquidate(max)");
        if (!_gridDueBacklog()) {
            _recordSkip("LIQUIDATE-03", variant, "no borrow room for the due backlog at the minimum loan size");
            return;
        }
        assertGe(_dueTicks(), DEFAULT_DUE_TICKS, "LIQUIDATE-03: the due backlog settles");
        LiquidationResult memory r = abi.decode(
            _recordCall("LIQUIDATE-03", variant, address(pair), _liquidateCall(type(uint256).max)), (LiquidationResult)
        );
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, DEFAULT_DUE_TICKS, "LIQUIDATE-03: every due tick settles");
    }

    function test_gas_liquidate_cascadeOnEveryCurveOnTheFinestGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FINEST_TIER, _gridCascade);
    }

    function test_gas_liquidate_cascadeOnEveryCurveOnTheOneBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), BASIS_POINT_TIER, _gridCascade);
    }

    function test_gas_liquidate_cascadeOnEveryCurveOnTheFiveBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FIVE_BASIS_POINTS_TIER, _gridCascade);
    }

    function test_gas_liquidate_cascadeOnEveryCurveOnTheTenBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), TEN_BASIS_POINTS_TIER, _gridCascade);
    }

    function test_gas_liquidate_cascadeOnEveryCurveOnTheThirtyBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), THIRTY_BASIS_POINTS_TIER, _gridCascade);
    }
}
