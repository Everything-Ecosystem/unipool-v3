// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FillTickParams, LoanId, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { CurvePresets } from "./fixtures/CurvePresets.sol";
import { FeePresets } from "./fixtures/FeePresets.sol";
import { GasBenchCurves } from "./fixtures/GasBenchCurves.sol";
import { GasBenchFees } from "./fixtures/GasBenchFees.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";
import { GasBenchGrids } from "./fixtures/GasBenchGrids.sol";
import { GasBenchPairTypes } from "./fixtures/GasBenchPairTypes.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract GasBenchSwapPayer is IUniPoolSwapCallback {
    bool internal immutable CALLBACK;

    constructor(bool callback) {
        CALLBACK = callback;
    }

    function prepare(MockERC20Flex token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function swap(IUniPoolPair pair, SwapParams calldata params) external {
        pair.swap(params);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount);
    }

    function supportsInterface(bytes4 id) external view returns (bool) {
        return CALLBACK && (id == type(IERC165).interfaceId || id == type(IUniPoolSwapCallback).interfaceId);
    }
}

contract SwapGasBenchTest is GasBenchFixture {
    uint24 internal constant SURCHARGE_MAX_PIPS = 90_000;
    uint16 internal constant SURCHARGE_KINK_BPS = 10_000;
    uint128 internal constant DRAINING_SWAP_IN = 100_000e18;
    int24 internal constant FAR_BOOK_GAP = 12;
    uint24 internal constant TEN_BASIS_POINTS_TIER = 1000;
    string internal constant NO_WALL_ROOM = "the book's ticks lend less than its 20k lent walls";

    function _unhintedVsHinted(string memory id, string memory variant, uint128 amountIn, uint16 kStar) internal {
        uint256 snap = vm.snapshotState();
        (uint256 unhintedGas, uint256 unhintedOut, uint256 unhintedTicks) = _unhintedRun(amountIn);
        vm.revertToState(snap);
        (uint256 hintedGas, uint256 hintedOut, uint256 hintedTicks) = _hintedRun(amountIn, kStar);
        assertEq(hintedOut, unhintedOut, string.concat(id, " ", variant, ": hinted output == unhinted output"));
        assertEq(hintedTicks, unhintedTicks, string.concat(id, " ", variant, ": hinted fills == unhinted fills"));
        _record(id, string.concat(variant, "/unhinted"), unhintedGas);
        _record(id, string.concat(variant, "/hinted"), hintedGas);
    }

    function _planOf(uint128 amountIn) internal view returns (uint16 plan_) {
        try pair.quoteSwapPlan(true, amountIn) returns (uint16 plan) {
            plan_ = plan;
        } catch {
            plan_ = type(uint16).max;
        }
    }

    function _amountReaching(uint256 k) internal view returns (uint128 amount_) {
        uint128 lo = 1e18;
        uint128 hi = 4_000_000e18;
        while (hi - lo > 1e18) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_planOf(mid) >= k) hi = mid;
            else lo = mid;
        }
        amount_ = hi;
    }

    function _lentBook(uint256 n) internal returns (uint256 firstOrderId_) {
        firstOrderId_ = pair.getNextOrderId();
        _placeWalls(_ticksDown(_spotTick(), n), LENT);
    }

    function _ageForARamp() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
    }

    function _rampA() internal {
        (uint64 futureAnn, uint64 gamma) = _rampTarget();
        factory.rampAGamma(futureAnn, gamma, uint64(vm.getBlockTimestamp() + 60 days), _pairs());
    }

    function _swapIn(State state, string memory id, string memory variant, bool isToken0Out, uint128 amountIn)
        internal
    {
        _enterState(state);
        _measureSwap(id, variant, taker, isToken0Out, amountIn);
    }

    function test_gas_swap_curveOnlyFirstOfBlock_empty() public {
        _swapIn(State.Empty, "SWAP-01", "50k", true, 50_000e18);
    }

    function test_gas_swap_curveOnlyFirstOfBlock_loans() public {
        _swapIn(State.Loans, "SWAP-01", "50k", true, 50_000e18);
    }

    function _secondOfBlock(State state) internal {
        _enterState(state);
        _swap(taker2, true, 50_000e18);
        _measureSwap("SWAP-02", "50k", taker, true, 50_000e18);
    }

    function test_gas_swap_curveOnlySecondOfBlock_empty() public {
        _secondOfBlock(State.Empty);
    }

    function test_gas_swap_curveOnlySecondOfBlock_loans() public {
        _secondOfBlock(State.Loans);
    }

    function _reversal(State state) internal {
        _enterState(state);
        _swap(taker2, true, 50_000e18);
        _measureSwap("SWAP-03", "100k", taker, false, 100_000e18);
    }

    function test_gas_swap_reversalSameBlock_empty() public {
        _reversal(State.Empty);
    }

    function test_gas_swap_reversalSameBlock_loans() public {
        _reversal(State.Loans);
    }

    function test_gas_swap_token1Out_empty() public {
        _swapIn(State.Empty, "SWAP-04", "100k", false, 100_000e18);
    }

    function test_gas_swap_token1Out_loans() public {
        _swapIn(State.Loans, "SWAP-04", "100k", false, 100_000e18);
    }

    function test_gas_swap_curveOnlyFirstOfBlock_seasoned() public {
        _swapIn(State.Seasoned, "SWAP-01", "50k", true, 50_000e18);
    }

    function test_gas_swap_token1Out_seasoned() public {
        _swapIn(State.Seasoned, "SWAP-04", "100k", false, 100_000e18);
    }

    function test_gas_swap_curveOnlyFirstOfBlock_moved() public {
        _swapIn(State.Moved, "SWAP-01", "50k", true, 50_000e18);
    }

    function test_gas_swap_token1Out_moved() public {
        _swapIn(State.Moved, "SWAP-04", "100k", false, 100_000e18);
    }

    function test_gas_swap_largeCurveOnly_empty() public {
        _swapIn(State.Empty, "SWAP-05", "1.5M", true, _amountThePairTakes(true, 1_500_000e18));
    }

    function test_gas_swap_endsPartwayIntoAWall_empty() public {
        _lentBook(8);
        _enterState(State.Empty);
        uint128 amountIn = 181_898e18;
        uint16 plan = _planFor(true, amountIn);
        if (plan == 0 || plan >= 8) amountIn = _amountStoppingIn(4);
        (uint256 used, uint256 ticks,) = _sweep(amountIn);
        assertGt(ticks, 0, "reaches the book");
        assertLt(ticks, 8, "stops inside the book");
        _record("SWAP-06", "8 walls", used);
        _recordFact("SWAP-06", "8 walls", "walls filled", ticks);
    }

    function _secondSweep(uint256 n, uint128 flatAmountIn) internal {
        uint256 root = vm.snapshotState();
        _lentBook(n);
        uint128 amountIn = _amountThePairTakes(true, flatAmountIn);
        _swap(taker2, true, amountIn);
        _lentBook(n);
        amountIn = _amountReachingTheBook(true, amountIn);
        (uint256 used, uint256 ticks,) = _sweep(amountIn);
        assertGt(ticks, 0, "the second sweep fills");
        string memory variant = string.concat(vm.toString(n), n == 1 ? " wall" : " walls");
        _record("SWAP-07", variant, used);
        _recordFact("SWAP-07", variant, "walls filled", ticks);
        vm.revertToState(root);
    }

    function test_gas_swap_secondSweepAfterAMove_empty() public {
        _secondSweep(1, 100_000e18);
        _secondSweep(4, 160_000e18);
        _secondSweep(8, 240_000e18);
    }

    function test_gas_swap_callerCapBelowThePairCap_empty() public {
        _lentBook(20);
        _enterState(State.Empty);
        bytes memory data = _swapCall(_swapParams(true, _amountThePairTakes(true, 1_500_000e18, 8), taker), 8);
        vm.recordLogs();
        vm.prank(taker);
        (uint256 used,) = _measureCall(address(pair), data);
        (uint256 ticks,,) = _fillCounts();
        assertEq(ticks, 8, "the caller's cap binds");
        _record("SWAP-08", "20 walls, cap 8", used);
    }

    function test_gas_swap_repegCommitsOrNot_loans() public {
        _openLoanUpTo(seeder, true, 2000e18, 80);
        _openLoanUpTo(seeder, false, 1000e18, 80);
        _seedDueBacklog(0, 30 days);
        pair.updateState();
        stateName = "repegPending";
        uint128 push = 30_000e18;
        uint256 noCommit;
        bool committed;
        for (uint256 i; i < 48 && !committed && _takes(true, push); ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            vm.recordLogs();
            bytes memory data = _swapCall(_swapParams(true, push, taker));
            vm.prank(taker);
            (uint256 used,) = _measureCall(address(pair), data);
            committed = _hasLog(IUniPoolPairCore.RepegCommitted.selector);
            if (committed) _record("SWAP-09", "commits", used);
            else noCommit = used;
        }
        if (!committed) {
            string memory reason =
                "48 hourly 30k pushes do not earn the fees a repeg needs before the pool stops taking them";
            _recordSkip("SWAP-09", "commits", reason);
            if (noCommit != 0) _record("SWAP-09", "doesNotCommit", noCommit);
            else _recordSkip("SWAP-09", "doesNotCommit", reason);
            return;
        }
        assertGt(noCommit, 0, "a swap before it did not");
        _record("SWAP-09", "doesNotCommit", noCommit);
    }

    function test_gas_swap_duringARamp_loans() public {
        _ageForARamp();
        _rampA();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _swapIn(State.Loans, "SWAP-10", "50k, mid-ramp", true, 50_000e18);
    }

    function test_gas_swap_dueTicksSettledInThePreamble_due() public {
        uint256[3] memory dues = [uint256(1), 6, 12];
        for (uint256 i; i < dues.length; ++i) {
            uint256 root = vm.snapshotState();
            _enterState(State.Due, dues[i]);
            _measureSwap("SWAP-11", "50k", taker, true, 50_000e18);
            vm.revertToState(root);
        }
    }

    function _parkedSwap(bool isToken0Out) internal {
        bytes memory data = abi.encodeWithSignature(
            "swap((uint128,uint128,bool,address,bytes))", _swapParams(isToken0Out, 50_000e18, taker)
        );
        vm.prank(taker);
        (bool ok, uint256 used, bytes memory ret) = _tryMeasureCall(address(pair), 0, data);
        string memory side = isToken0Out ? "token0Out" : "token1Out";
        if (ok) {
            _record("SWAP-12", side, used);
        } else {
            assertEq(bytes4(ret), IUniPoolPairCore.UniPoolPairLiquidationParked.selector, "only the parked fence");
            _recordRevert("SWAP-12", side, bytes4(ret), used);
        }
    }

    function test_gas_swap_pastTheLiquidationBudget_dueOverCap() public {
        _enterState(State.DueOverCap);
        uint256 root = vm.snapshotState();
        _parkedSwap(true);
        vm.revertToState(root);
        _parkedSwap(false);
    }

    function _payerSwap(bool callback) internal {
        GasBenchSwapPayer payer = new GasBenchSwapPayer(callback);
        token1.mint(address(payer), 1_000_000e18);
        token0.mint(address(payer), 1_000_000e18);
        payer.prepare(token1, address(pair));
        bytes memory data = abi.encodeCall(GasBenchSwapPayer.swap, (pair, _swapParams(true, 50_000e18, address(payer))));
        (uint256 used,) = _measureCall(address(payer), data);
        _record("SWAP-13", callback ? "callback" : "transferFrom", used);
    }

    function test_gas_swap_payerContract_empty() public {
        uint256 root = vm.snapshotState();
        _payerSwap(true);
        vm.revertToState(root);
        _payerSwap(false);
    }

    function test_gas_swap_protocolFeeZero_empty() public {
        uint256 snap = vm.snapshotState();
        (uint24 lpFee,, uint24 burnFee) = pair.getFeesPips();
        vm.revertToState(snap);
        factory.setFees(lpFee, 0, burnFee, 0, 0, 0, 0, _pairs());
        _swapIn(State.Empty, "SWAP-14", "50k", true, 50_000e18);
    }

    function _mixedDecimals(State state, uint8 decimals0, uint8 decimals1, uint128 genesis0, uint128 genesis1)
        internal
    {
        uint256 root = vm.snapshotState();
        _createPair(decimals0, decimals1, genesis0, genesis1);
        _enterState(state);
        string memory label = string.concat(vm.toString(decimals0), "/", vm.toString(decimals1));
        uint256 entered = vm.snapshotState();
        _measureSwap("SWAP-15", string.concat(label, " token0Out"), taker, true, genesis1 / 20);
        vm.revertToState(entered);
        _measureSwap("SWAP-15", string.concat(label, " token1Out"), taker, false, genesis0 / 20);
        vm.revertToState(root);
    }

    function test_gas_swap_mixedDecimals_empty() public {
        _mixedDecimals(State.Empty, 18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        _mixedDecimals(State.Empty, 8, 6, 50e8 + 11, 5_000_000e6 + 13);
    }

    function test_gas_swap_mixedDecimals_loans() public {
        _mixedDecimals(State.Loans, 18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        _mixedDecimals(State.Loans, 8, 6, 50e8 + 11, 5_000_000e6 + 13);
    }

    function _enableSurcharge() internal {
        uint256 snap = vm.snapshotState();
        (uint24 lpFee, uint24 protocolFee,) = pair.getFeesPips();
        uint256 underPenalty = uint256(pair.getLiquidationPenaltyBps()) * 100 - lpFee - protocolFee - 1;
        vm.revertToState(snap);
        factory.setUtilizationFee(
            uint24(FixedPointMathLib.min(SURCHARGE_MAX_PIPS, underPenalty)), SURCHARGE_KINK_BPS, _pairs()
        );
    }

    function _surchargeBelowTheRamp(State state) internal {
        uint256 root = vm.snapshotState();
        _enterState(state);
        _measureSwap("SWAP-16", "50k, surcharge off", taker, true, 50_000e18);
        vm.revertToState(root);
        _enableSurcharge();
        _enterState(state);
        _measureSwap("SWAP-16", "50k, surcharge on, side below the ramp", taker, true, 50_000e18);
    }

    function test_gas_swap_utilizationSurchargeBelowTheRamp_empty() public {
        _surchargeBelowTheRamp(State.Empty);
    }

    function test_gas_swap_utilizationSurchargeBelowTheRamp_loans() public {
        _surchargeBelowTheRamp(State.Loans);
    }

    function _drainingSwap(bool surcharge, uint256 opened) internal returns (uint256 out_) {
        if (surcharge) _enableSurcharge();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 before = token0.balanceOf(taker);
        string memory variant =
            surcharge ? "100k, surcharge on, drains the side past the ramp start" : "100k, surcharge off";
        _measureSwap("SWAP-16", variant, taker, true, DRAINING_SWAP_IN);
        _recordFact("SWAP-16", variant, "loans near the side cap", opened);
        out_ = token0.balanceOf(taker) - before;
    }

    function test_gas_swap_utilizationSurchargeCharged_nearTheSideCap() public {
        uint256 opened = _borrowTowardTheSideCap();
        stateName = "empty+loans near the side cap, +1 h";
        uint256 root = vm.snapshotState();
        uint256 unchargedOut = _drainingSwap(false, opened);
        vm.revertToState(root);
        uint256 chargedOut = _drainingSwap(true, opened);
        assertLt(chargedOut, unchargedOut, "SWAP-16: the surcharge is charged");
    }

    function _measureSweep(string memory id, uint8 orderTypes, uint256 n, State state) internal {
        uint256 root = vm.snapshotState();
        _placeWalls(_ticksDown(_spotTick(), n), orderTypes);
        _enterState(state);
        (uint256 used, uint256 ticks, uint256 flips) = _sweep(_sweepAmount(n, orderTypes));
        uint256 expected = n > 64 ? 64 : n;
        assertEq(ticks, expected, string.concat(id, ": every collected tick fills"));
        if (orderTypes & LIQUIDITY != 0) assertEq(flips, expected, string.concat(id, ": every liquidity share flips"));
        _record(id, vm.toString(n), used);
        vm.revertToState(root);
    }

    function _measureSweeps(string memory id, uint8 orderTypes, State state) internal {
        uint256[4] memory ns = [uint256(1), 8, 20, 64];
        for (uint256 i; i < ns.length; ++i) {
            _measureSweep(id, orderTypes, ns[i], state);
        }
    }

    function test_gas_swap_unlentWalls_empty() public {
        _measureSweeps("MIX-01", UNLENT, State.Empty);
    }

    function test_gas_swap_unlentWalls_loans() public {
        _measureSweeps("MIX-01", UNLENT, State.Loans);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swap_lentWalls_due() public {
        _measureSweep("MIX-02", LENT, 4, State.Due);
        _measureSweep("MIX-02", LENT, 8, State.Due);
    }

    function test_gas_swap_lentWalls_empty() public {
        uint256[9] memory ns = [uint256(1), 2, 4, 8, 20, 40, 60, 80, 100];
        for (uint256 i; i < ns.length; ++i) {
            _measureSweep("MIX-02", LENT, ns[i], State.Empty);
        }
    }

    function test_gas_swap_liquidityWalls_empty() public {
        _measureSweeps("MIX-03", LIQUIDITY, State.Empty);
    }

    function test_gas_swap_unlentAndLentWalls_empty() public {
        _measureSweeps("MIX-04", UNLENT | LENT, State.Empty);
    }

    function test_gas_swap_unlentAndLiquidityWalls_empty() public {
        _measureSweeps("MIX-05", UNLENT | LIQUIDITY, State.Empty);
    }

    function test_gas_swap_lentAndLiquidityWalls_empty() public {
        _measureSweeps("MIX-06", LENT | LIQUIDITY, State.Empty);
    }

    function test_gas_swap_allThreeOrderTypesPerTick_empty() public {
        _measureSweeps("MIX-07", UNLENT | LENT | LIQUIDITY, State.Empty);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swap_allThreeOrderTypesPerTick_loans() public {
        _measureSweeps("MIX-07", UNLENT | LENT | LIQUIDITY, State.Loans);
    }

    function _measureMixCycle(string memory id, string memory label, uint8[] memory cycle, uint256 n, uint256 stride)
        internal
    {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        uint8 seen;
        for (uint256 i; i < n; ++i) {
            uint8 orderTypes = cycle[i % cycle.length];
            seen |= orderTypes;
            _placeWall(true, st - int24(int256(stride * i)), orderTypes, WALL_SIZE);
        }
        (uint256 used, uint256 ticks,) = _sweep(_sweepAmount(stride * n, seen, n));
        assertEq(ticks, n > 64 ? 64 : n, string.concat(id, ": every collected tick fills"));
        _record(id, string.concat(label, vm.toString(n)), used);
        vm.revertToState(root);
    }

    function _mixCycle(uint8 a, uint8 b, uint8 c, uint8 d) internal pure returns (uint8[] memory cycle_) {
        cycle_ = new uint8[](4);
        (cycle_[0], cycle_[1], cycle_[2], cycle_[3]) = (a, b, c, d);
    }

    function _singleMix(uint8 orderTypes) internal pure returns (uint8[] memory cycle_) {
        cycle_ = new uint8[](1);
        cycle_[0] = orderTypes;
    }

    function test_gas_swap_mixedBookWithGaps_empty() public {
        uint8[] memory cycle = _mixCycle(UNLENT, LENT, LIQUIDITY, UNLENT | LENT | LIQUIDITY);
        _measureMixCycle("MIX-08", "", cycle, 8, 2);
        _measureMixCycle("MIX-08", "", cycle, 20, 2);
        _measureMixCycle("MIX-08", "", cycle, 64, 2);
    }

    function _measureSpacings(string memory label, uint8 orderTypes) internal {
        uint256[2] memory strides = [uint256(2), 4];
        uint256[2] memory ns = [uint256(8), 20];
        for (uint256 i; i < strides.length; ++i) {
            for (uint256 j; j < ns.length; ++j) {
                string memory variant = string.concat(label, ", every ", vm.toString(strides[i]), " ticks, ");
                _measureMixCycle("MIX-15", variant, _singleMix(orderTypes), ns[j], strides[i]);
            }
        }
    }

    function test_gas_swap_unlentWallsWithGaps_empty() public {
        _measureSpacings("unlent", UNLENT);
    }

    function test_gas_swap_lentWallsWithGaps_empty() public {
        _measureSpacings("lent", LENT);
    }

    function test_gas_swap_allThreeWithGaps_empty() public {
        _measureSpacings("all three", UNLENT | LENT | LIQUIDITY);
    }

    function test_gas_swap_alternatingMixesWithoutGaps_empty() public {
        uint8[] memory alternating = new uint8[](2);
        (alternating[0], alternating[1]) = (UNLENT, LENT);
        uint8[] memory seven = new uint8[](7);
        (seven[0], seven[1], seven[2], seven[3]) = (UNLENT, LENT, LIQUIDITY, UNLENT | LENT);
        (seven[4], seven[5], seven[6]) = (UNLENT | LIQUIDITY, LENT | LIQUIDITY, UNLENT | LENT | LIQUIDITY);
        uint256[3] memory ns = [uint256(8), 20, 64];
        for (uint256 i; i < ns.length; ++i) {
            _measureMixCycle("MIX-16", "unlent, lent alternating, ", alternating, ns[i], 1);
            _measureMixCycle("MIX-16", "all seven mixes in turn, ", seven, ns[i], 1);
        }
    }

    function _depthOutOfReach(uint256 far, bool minimumSize) internal {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        _placeWalls(_ticksDown(st, 8), UNLENT);
        (, int24 minTick,,) = pair.getTickGrid();
        (uint128 min0,) = pair.getMinTokenAmounts();
        uint128 size = minimumSize ? min0 : WALL_SIZE;
        for (uint256 j; j < far; ++j) {
            int24 tick = st - _ticksLike(200) - _ticksLike(16) * int24(int256(j));
            assertGt(tick, minTick, "MIX-17: the far wall is on the grid");
            _placeWall(true, tick, UNLENT, size);
        }
        (uint256 used, uint256 ticks,) = _sweep(_amountFilling(true, 600_000e18, 8));
        assertEq(ticks, 8, "MIX-17: only the reachable walls fill");
        string memory variant = string.concat("8 reachable + ", vm.toString(far), " out of reach, 16 ticks apart");
        _record("MIX-17", minimumSize ? string.concat(variant, ", minimum size") : variant, used);
        vm.revertToState(root);
    }

    function test_gas_swap_restingDepthOutOfReach_empty() public {
        _depthOutOfReach(0, false);
        _depthOutOfReach(8, false);
        _depthOutOfReach(56, false);
        _depthOutOfReach(8, true);
        _depthOutOfReach(56, true);
    }

    function _setDefaultFillCap() internal {
        factory.setFillTicks(0, DefaultPairConfig.MAX_FILL_TICKS, _pairs());
    }

    function _atTheDefaultCap(uint8 orderTypes, string memory label) internal {
        uint256 root = vm.snapshotState();
        _setDefaultFillCap();
        _placeWalls(_ticksDown(_spotTick(), 20), orderTypes);
        _enterState(State.Empty);
        (uint256 used, uint256 ticks, uint256 flips) = _sweep(_sweepAmount(20, orderTypes));
        assertEq(ticks, DefaultPairConfig.MAX_FILL_TICKS, "MIX-24: the default cap binds");
        if (orderTypes & LIQUIDITY != 0) assertEq(flips, ticks, "MIX-24: every liquidity share flips");
        _record("MIX-24", string.concat(label, ", 20 walls, cap 8"), used);
        vm.revertToState(root);
    }

    function test_gas_swap_defaultFillCap_empty() public {
        _atTheDefaultCap(UNLENT, "unlent");
        _atTheDefaultCap(LENT, "lent");
        _atTheDefaultCap(LIQUIDITY, "liquidity");
        _atTheDefaultCap(UNLENT | LENT | LIQUIDITY, "all three");
    }

    function _depthOutOfReachAtTheDefaultCap(uint256 reachable, uint256 far) internal {
        uint256 root = vm.snapshotState();
        _setDefaultFillCap();
        int24 st = _spotTick();
        _placeWalls(_ticksDown(st, reachable), UNLENT);
        for (uint256 j; j < far; ++j) {
            _placeWall(true, st - _ticksLike(200) - _ticksLike(16) * int24(int256(j)), UNLENT, WALL_SIZE);
        }
        _enterState(State.Empty);
        (uint256 used, uint256 ticks,) = _sweep(_amountFilling(true, uint128(reachable) * 75_000e18, reachable));
        assertEq(ticks, reachable, "MIX-25: only the reachable walls fill");
        _record(
            "MIX-25",
            string.concat(vm.toString(reachable), " reachable + ", vm.toString(far), " out of reach, cap 8"),
            used
        );
        vm.revertToState(root);
    }

    function test_gas_swap_restingDepthOutOfReachAtTheDefaultCap_empty() public {
        _depthOutOfReachAtTheDefaultCap(2, 0);
        _depthOutOfReachAtTheDefaultCap(2, 8);
        _depthOutOfReachAtTheDefaultCap(2, 56);
        _depthOutOfReachAtTheDefaultCap(8, 56);
    }

    function _cancel(uint256 orderId, uint256 amountOut) internal {
        vm.prank(maker);
        pair.cancelOrder(orderId, amountOut, false, address(0));
    }

    function test_gas_swap_emptiedNonLentSubBucket_empty() public {
        int24[] memory ticks = _ticksDown(_spotTick(), 8);
        uint256 first = pair.getNextOrderId();
        _placeWalls(ticks, UNLENT | LENT);
        for (uint256 i = ticks.length; i > 0; --i) {
            _cancel(first + 2 * (i - 1), 0);
        }
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(8, LENT));
        assertEq(filled, 8, "MIX-18: every lent wall fills");
        _record("MIX-18", "8 unlent+lent ticks, every unlent order cancelled", used);
    }

    function test_gas_swap_cancelledWalls_empty() public {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        uint256 first = pair.getNextOrderId();
        _placeWalls(_ticksDown(st, 8), UNLENT);
        for (uint256 i = 8; i > 0; i -= 2) {
            _cancel(first + i - 1, 0);
        }
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(8, UNLENT, 4));
        assertEq(filled, 4, "MIX-19: the cancelled ticks are skipped");
        _record("MIX-19", "8 unlent walls placed, every other one cancelled", used);
        vm.revertToState(root);
        for (uint256 i; i < 4; ++i) {
            _placeWall(true, st - int24(int256(2 * i)), UNLENT, WALL_SIZE);
        }
        (used, filled,) = _sweep(_sweepAmount(8, UNLENT, 4));
        assertEq(filled, 4, "MIX-19: the control fills");
        _record("MIX-19", "4 unlent walls placed every 2 ticks (control)", used);
        vm.revertToState(root);
        _placeWalls(_ticksDown(st, 8), UNLENT);
        for (uint256 i; i < 8; ++i) {
            _cancel(first + i, WALL_SIZE / 2);
        }
        (used, filled,) = _sweep(_sweepAmount(8, UNLENT));
        assertEq(filled, 8, "MIX-19: the half-cancelled walls fill");
        _record("MIX-19", "8 unlent walls placed, each half cancelled", used);
        vm.revertToState(root);
        for (uint256 i; i < 8; ++i) {
            _placeWall(true, st - int24(int256(i)), UNLENT, WALL_SIZE / 2);
        }
        (used, filled,) = _sweep(_sweepAmount(8, UNLENT));
        assertEq(filled, 8, "MIX-19: the half-size control fills");
        _record("MIX-19", "8 unlent walls placed at half size (control)", used);
    }

    function _measureRisingSweep(string memory label, uint8 orderTypes, uint256 n) internal {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        for (uint256 i; i < n; ++i) {
            _placeWall(false, st + 1 + int24(int256(i)), orderTypes, WALL_SIZE / 2);
        }
        bytes memory data =
            _swapCall(_swapParams(false, _amountFilling(false, 2 * _flatSweepAmount(n, orderTypes), n), taker));
        vm.recordLogs();
        vm.prank(taker);
        (uint256 used,) = _measureCall(address(pair), data);
        (uint256 ticks,, uint256 flips) = _fillCounts();
        assertEq(ticks, n, "MIX-20: every rising wall fills");
        if (orderTypes & LIQUIDITY != 0) assertEq(flips, n, "MIX-20: every liquidity share flips");
        _record("MIX-20", string.concat(label, ", ", vm.toString(n)), used);
        vm.revertToState(root);
    }

    function test_gas_swap_risingWalls_empty() public {
        uint256[2] memory ns = [uint256(8), 64];
        for (uint256 i; i < ns.length; ++i) {
            _measureRisingSweep("unlent", UNLENT, ns[i]);
            _measureRisingSweep("lent", LENT, ns[i]);
            _measureRisingSweep("liquidity", LIQUIDITY, ns[i]);
            _measureRisingSweep("all three", UNLENT | LENT | LIQUIDITY, ns[i]);
        }
    }

    function test_gas_swap_unevenWallSizes_empty() public {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        for (uint256 i; i < 8; ++i) {
            _placeWall(true, st - int24(int256(i)), UNLENT, uint128(uint256(1000e18) << i));
        }
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(8, UNLENT));
        assertEq(filled, 8, "MIX-21: every doubling wall fills");
        _record("MIX-21", "8 unlent walls, 1k doubling to 128k", used);
        vm.revertToState(root);
        (uint128 min0,) = pair.getMinTokenAmounts();
        for (uint256 i; i < 8; ++i) {
            _placeWall(true, st - int24(int256(i)), UNLENT, min0);
        }
        (used, filled,) = _sweep(_sweepAmount(8, UNLENT));
        assertEq(filled, 8, "MIX-21: every minimum-size wall fills");
        _record("MIX-21", "8 unlent walls at the minimum order size", used);
    }

    function test_gas_swap_stalePrefixThenInPath_empty() public {
        _lentBook(8);
        SwapParams memory push = _swapParams(true, _amountPassing(400_000e18, 2, _spotTick() - 7), taker2);
        vm.prank(taker2);
        pair.swap(push, 2);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
        _lentBook(8);
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(14, LENT, 8));
        assertGe(filled, 14, "MIX-22: the stale prefix and the in-path walls fill");
        _record(
            "MIX-22",
            string.concat("8 placed, capped swap filled 2, 8 more in path, filled ", vm.toString(filled)),
            used
        );
    }

    function _fillTick(int24 tick, uint128 amountIn) internal {
        vm.prank(taker2);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker2 }));
    }

    function test_gas_swap_allThreeAfterAHalfFillPerTick_empty() public {
        int24[] memory ticks = _ticksDown(_spotTick(), 8);
        _placeWalls(ticks, UNLENT | LENT | LIQUIDITY);
        for (uint256 i; i < ticks.length; ++i) {
            _fillTick(ticks[i], 10_000e18);
        }
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(8, UNLENT | LENT | LIQUIDITY));
        assertEq(filled, 8, "MIX-09: every half-filled tick fills");
        _record("MIX-09", "8, half filled, flip targets open", used);
    }

    function test_gas_swap_allThreeAfterARoundTrip_empty() public {
        int24[] memory ticks = _ticksDown(_spotTick(), 8);
        _placeWalls(ticks, UNLENT | LENT | LIQUIDITY);
        _swap(taker2, true, _sweepAmount(8, UNLENT | LENT | LIQUIDITY));
        for (uint256 i; i < 40 && _spotTick() <= ticks[0]; ++i) {
            _swap(taker2, false, 250_000e18);
        }
        assertGt(_spotTick(), ticks[0], "the price is back above the book");
        for (uint256 i; i < ticks.length; ++i) {
            _placeWall(true, ticks[i], UNLENT | LENT, WALL_SIZE);
        }
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(8, UNLENT | LENT | LIQUIDITY));
        assertEq(filled, 8, "MIX-11: every reopened tick fills");
        _record("MIX-11", "8, drained and reopened", used);
    }

    function _borrowTowardTheSideCap() internal returns (uint256 opened_) {
        for (uint256 i; i < 60 && pair.getSideCap(true) > pair.getTotalBorrowed0() + 100_000e18; ++i) {
            int24 liqTick = _liquidationTick(true, int16(uint16(40 + i)));
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(liqTick, true);
            uint256 room = FixedPointMathLib.min(onTick, inRange) * 99 / 100;
            if (room < 1e18) continue;
            vm.prank(seeder);
            try pair.borrow(
                _borrowParams(seeder, true, uint128(FixedPointMathLib.min(50_000e18, room)), liqTick)
            ) returns (
                LoanId, uint128, bytes memory lbBatch1
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                opened_++;
            } catch {
                break;
            }
        }
        assertGt(opened_, 0, "borrowed toward the side cap");
        if (pair.getSideCap(true) > pair.getTotalBorrowed0() + 100_000e18) {
            _moveSideCapTo(pair.getTotalBorrowed0() * 103 / 100, false);
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swap_lentPartCapacityBound_empty() public {
        _placeWalls(_ticksDown(_spotTick(), 8), UNLENT | LENT | LIQUIDITY);
        uint256 opened = _borrowTowardTheSideCap();
        _moveSideCapTo(pair.getTotalBorrowed0() * 103 / 100, false);
        stateName = "empty+loans near the side cap";
        (uint256 used, uint256 filled,) = _sweep(300_000e18);
        assertGt(filled, 0, "MIX-12: the sweep reaches the book");
        _record("MIX-12", "8", used);
        _recordFact("MIX-12", "8", "loans near the side cap", opened);
        _recordFact("MIX-12", "8", "walls filled", filled);
    }

    function _makersBook(uint256 makers) internal {
        uint256 root = vm.snapshotState();
        int24[] memory ticks = _ticksDown(_spotTick(), 8);
        for (uint256 m; m < makers; ++m) {
            address who = address(uint160(0x10000 + m));
            token0.mint(who, ACTOR_BALANCE);
            vm.startPrank(who);
            token0.approve(address(pair), type(uint256).max);
            for (uint256 i; i < ticks.length; ++i) {
                pair.placeOrderTracked(true, ticks[i], uint128(WALL_SIZE / makers), true, address(0));
            }
            vm.stopPrank();
        }
        (uint256 used, uint256 filled,) = _sweep(_sweepAmount(8, LENT));
        assertEq(filled, 8, "MIX-13: every tick fills");
        _record("MIX-13", string.concat("8, ", vm.toString(makers), " makers per bucket"), used);
        vm.revertToState(root);
    }

    function test_gas_swap_makersPerBucket_empty() public {
        _makersBook(1);
        _makersBook(50);
    }

    function test_gas_swap_reversalIntoBothSidesOfATick_empty() public {
        int24[] memory ticks = _ticksDown(_spotTick(), 8);
        _placeWalls(ticks, UNLENT | LENT | LIQUIDITY);
        _swap(taker2, true, _sweepAmount(8, UNLENT | LENT | LIQUIDITY));
        for (uint256 i; i < ticks.length; ++i) {
            _placeWall(false, ticks[i], UNLENT | LENT, WALL_SIZE / 2);
        }
        bytes memory data = _swapCall(_swapParams(false, _amountFilling(false, 4_000_000e18, 8), taker));
        vm.recordLogs();
        vm.prank(taker);
        (uint256 used,) = _measureCall(address(pair), data);
        (uint256 filled,,) = _fillCounts();
        assertGe(filled, 8, "MIX-14: the reversal fills every tick of the book");
        _record("MIX-14", "8, token1 side unlent+lent plus flipped liquidity", used);
    }

    function _risingLeg(string memory variant, uint256 expectedFlips) internal {
        bytes memory data = _swapCall(_swapParams(false, _amountFilling(false, 1_000_000e18, 8), taker));
        vm.recordLogs();
        vm.prank(taker);
        (uint256 used,) = _measureCall(address(pair), data);
        (uint256 filled,, uint256 flips) = _fillCounts();
        assertEq(filled, 8, "MIX-23: the rising leg fills every tick");
        assertEq(flips, expectedFlips, "MIX-23: the flips");
        _record("MIX-23", variant, used);
    }

    function test_gas_swap_liquidityFlipBackAndForth_empty() public {
        _placeWalls(_ticksDown(_spotTick(), 8), LIQUIDITY);
        _swap(taker2, true, _amountFilling(true, 400_000e18, 8));
        _risingLeg("liquidity, second leg: the flipped legs fill and flip back", 8);
        (uint256 used, uint256 filled, uint256 flips) = _sweep(_amountFilling(true, 1_500_000e18, 8));
        assertEq(filled, 8, "MIX-23: the third leg fills every tick");
        assertEq(flips, 8, "MIX-23: the third leg flips every tick again");
        _record("MIX-23", "liquidity, third leg", used);
    }

    function test_gas_swap_liquidityFlipControl_empty() public {
        int24[] memory ticks = _ticksDown(_spotTick(), 8);
        _placeWalls(ticks, UNLENT);
        _swap(taker2, true, _amountFilling(true, 400_000e18, 8));
        for (uint256 i; i < ticks.length; ++i) {
            _placeWall(false, ticks[i], UNLENT, WALL_SIZE / 2);
        }
        _risingLeg("control: unlent walls, token1 unlent walls placed by hand, second leg", 0);
    }

    function _hintedBookOf(uint8 orderTypes, uint256 n, uint256 reach, State state)
        internal
        returns (uint128 amountIn_, uint16 kStar_)
    {
        _placeWalls(_ticksDown(_spotTick(), n), orderTypes);
        _enterState(state);
        amountIn_ = _amountReaching(reach);
        kStar_ = pair.quoteSwapPlan(true, amountIn_);
        assertGt(kStar_, 0, "the plan reaches the book");
    }

    function _hintedBook(uint256 n, State state) internal returns (uint128 amountIn_, uint16 kStar_) {
        (amountIn_, kStar_) = _hintedBookOf(LENT, n, n / 2, state);
    }

    function _freshHint(uint256 n, State state) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, state);
        _unhintedVsHinted("SWAP-HINT-01", vm.toString(n), amountIn, kStar);
        vm.revertToState(root);
    }

    function test_gas_swapWithHint_fresh_empty() public {
        _freshHint(8, State.Empty);
        _freshHint(20, State.Empty);
    }

    function _wholeBookHint(uint256 n) internal {
        uint256 root = vm.snapshotState();
        if (n != 0) _lentBook(n);
        uint128 amountIn = _amountFilling(true, n <= 20 ? 1_500_000e18 : 3_000_000e18, n);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        assertEq(kStar, n, "SWAP-HINT-01: the plan takes the whole book");
        _unhintedVsHinted("SWAP-HINT-01", string.concat(vm.toString(n), ", whole book"), amountIn, kStar);
        vm.revertToState(root);
    }

    function test_gas_swapWithHint_wholeBook_empty() public {
        uint256[6] memory ns = [uint256(0), 1, 4, 8, 20, 40];
        for (uint256 i; i < ns.length; ++i) {
            _wholeBookHint(ns[i]);
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_fresh_loans() public {
        _freshHint(8, State.Loans);
        _freshHint(20, State.Loans);
    }

    function _frontRunSameDirection(uint256 n, uint256 used) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Loans);
        _swap(taker2, true, _amountReaching(used));
        _unhintedVsHinted(
            "SWAP-HINT-02", string.concat(vm.toString(n), ", front-run used ", vm.toString(used)), amountIn, kStar
        );
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_frontRunInTheSameDirection_loans() public {
        _frontRunSameDirection(8, 1);
        _frontRunSameDirection(8, 3);
        _frontRunSameDirection(8, 8);
        _frontRunSameDirection(20, 1);
        _frontRunSameDirection(20, 3);
        _frontRunSameDirection(20, 20);
    }

    function _frontRunOtherDirection(uint256 n, uint128 frontRun) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Loans);
        _swap(taker2, false, frontRun);
        _unhintedVsHinted(
            "SWAP-HINT-03", string.concat(vm.toString(n), ", front-run ", vm.toString(frontRun / 1e18)), amountIn, kStar
        );
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_frontRunInTheOtherDirection_loans() public {
        _frontRunOtherDirection(8, 5000e18);
        _frontRunOtherDirection(8, 50_000e18);
        _frontRunOtherDirection(20, 5000e18);
        _frontRunOtherDirection(20, 50_000e18);
    }

    function _wallRemoved(uint256 n, bool cancel) internal {
        uint256 root = vm.snapshotState();
        uint256 first = pair.getNextOrderId();
        int24 second = _spotTick() - 1;
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Loans);
        if (cancel) {
            vm.prank(maker);
            pair.cancelOrder(first + 1, 0, false, address(0));
        } else {
            _fillTick(second, 100_000e18);
        }
        _unhintedVsHinted(
            "SWAP-HINT-04",
            string.concat(vm.toString(n), cancel ? ", wall cancelled" : ", wall filled"),
            amountIn,
            kStar
        );
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_wallRemovedFromThePath_loans() public {
        _wallRemoved(8, false);
        _wallRemoved(8, true);
        _wallRemoved(20, false);
        _wallRemoved(20, true);
    }

    function _wallsAdded(uint256 n) internal {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        for (uint256 i; i < n; ++i) {
            _placeWall(true, st - int24(int256(2 * i)), LENT, WALL_SIZE);
        }
        _enterState(State.Loans);
        uint128 amountIn = _amountReaching(n / 2);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        for (uint256 i; i < n; ++i) {
            _placeWall(true, st - int24(int256(2 * i + 1)), LENT, WALL_SIZE);
        }
        if (pair.quoteSwapPlan(true, amountIn) > kStar) {
            _unhintedVsHinted("SWAP-HINT-05", vm.toString(n), amountIn, kStar);
        } else {
            string memory reason = "the added walls absorb the swap before the old plan: the hint is not stale";
            _recordSkip("SWAP-HINT-05", string.concat(vm.toString(n), "/unhinted"), reason);
            _recordSkip("SWAP-HINT-05", string.concat(vm.toString(n), "/hinted"), reason);
        }
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_wallsAddedInThePath_loans() public {
        _wallsAdded(8);
        _wallsAdded(20);
    }

    function _bookOutOfReach(uint256 n) internal {
        uint256 root = vm.snapshotState();
        _lentBook(n);
        _enterState(State.Loans);
        uint128 amountIn = _amountReaching(1);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        _swap(taker2, false, 1_000_000e18);
        assertEq(pair.quoteSwapPlan(true, amountIn), 0, "the book is out of reach");
        _unhintedVsHinted("SWAP-HINT-06", vm.toString(n), amountIn, kStar);
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_bookMovedOutOfReach_loans() public {
        _bookOutOfReach(8);
        _bookOutOfReach(20);
    }

    function _zeroHintThenWalls(uint256 n) internal {
        uint256 root = vm.snapshotState();
        _enterState(State.Loans);
        uint128 amountIn = 400_000e18;
        assertEq(pair.quoteSwapPlan(true, amountIn), 0, "no book, no plan");
        _lentBook(n);
        _unhintedVsHinted("SWAP-HINT-07", vm.toString(n), amountIn, 0);
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_zeroHintThenWallsAdded_loans() public {
        _zeroHintThenWalls(8);
        _zeroHintThenWalls(20);
    }

    function _driftAfterQuote(uint256 n, bool ramp) internal {
        uint256 root = vm.snapshotState();
        if (ramp) _ageForARamp();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Loans);
        if (ramp) _rampA();
        vm.warp(vm.getBlockTimestamp() + (ramp ? 60 : 600));
        _unhintedVsHinted(
            "SWAP-HINT-08",
            string.concat(vm.toString(n), ramp ? ", ramp +60 s" : ", band decay +600 s"),
            amountIn,
            kStar
        );
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_bandDecayOrRampAfterTheQuote_loans() public {
        _driftAfterQuote(8, false);
        _driftAfterQuote(8, true);
        _driftAfterQuote(20, false);
        _driftAfterQuote(20, true);
    }

    function _preambleLiquidates(uint256 n) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Due);
        _unhintedVsHinted("SWAP-HINT-09", vm.toString(n), amountIn, kStar);
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_preambleLiquidatesFirst_due() public {
        _preambleLiquidates(8);
        _preambleLiquidates(20);
    }

    function _garbageHint(uint256 n) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Empty);
        _unhintedVsHinted("SWAP-HINT-10", string.concat(vm.toString(n), ", +3"), amountIn, kStar + 3);
        _unhintedVsHinted("SWAP-HINT-10", string.concat(vm.toString(n), ", max"), amountIn, type(uint16).max);
        vm.revertToState(root);
    }

    function test_gas_swapWithHint_garbageHint_empty() public {
        _garbageHint(8);
        _garbageHint(20);
    }

    function _freshHintOn(uint8 orderTypes, string memory label, uint256 n) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBookOf(orderTypes, n, n / 2, State.Loans);
        _unhintedVsHinted("SWAP-HINT-11", string.concat(label, ", ", vm.toString(n)), amountIn, kStar);
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_freshOnEveryOrderType_loans() public {
        uint256[2] memory ns = [uint256(8), 20];
        for (uint256 i; i < ns.length; ++i) {
            _freshHintOn(UNLENT, "unlent", ns[i]);
            _freshHintOn(LIQUIDITY, "liquidity", ns[i]);
            _freshHintOn(UNLENT | LENT | LIQUIDITY, "all three", ns[i]);
        }
    }

    function _farWallsComeIntoReach(uint8 orderTypes, string memory label) internal {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        _placeWalls(_ticksDown(st, 8), orderTypes);
        _placeWalls(_ticksDown(st - FAR_BOOK_GAP, 8), orderTypes);
        _enterState(State.Loans);
        uint128 amountIn = _amountReaching(4);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        assertEq(kStar, 4, "SWAP-HINT-12: the quote reaches 4 of the near walls");
        _swap(taker2, true, _amountReaching(8));
        assertGt(_planOf(amountIn), 0, "SWAP-HINT-12: the far walls come into reach");
        _unhintedVsHinted(
            "SWAP-HINT-12", string.concat(label, ", 8 quoted + 8 beyond, front-run filled the 8"), amountIn, kStar
        );
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_farWallsComeIntoReach_loans() public {
        _farWallsComeIntoReach(LENT, "lent");
        _farWallsComeIntoReach(UNLENT | LENT | LIQUIDITY, "all three");
    }

    function _hintOneWallOff(uint256 n) internal {
        uint256 root = vm.snapshotState();
        (uint128 amountIn, uint16 kStar) = _hintedBook(n, State.Loans);
        uint256 quoted = vm.snapshotState();
        _unhintedVsHinted("SWAP-HINT-14", string.concat(vm.toString(n), ", one wall low"), amountIn, kStar - 1);
        vm.revertToState(quoted);
        _unhintedVsHinted("SWAP-HINT-14", string.concat(vm.toString(n), ", one wall high"), amountIn, kStar + 1);
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_oneWallOff_loans() public {
        _hintOneWallOff(8);
        _hintOneWallOff(20);
    }

    function _gridName(uint24 tier) internal pure returns (string memory name_) {
        if (tier == FINEST_TIER) return "0.17 bp";
        if (tier == BASIS_POINT_TIER) return "1 bp";
        if (tier == TEN_BASIS_POINTS_TIER) return "10 bp";
        name_ = "100 bp";
    }

    function _onGrid(uint24 tier, uint256 n) internal returns (string memory head_, bool placed_) {
        PairCreationConfig memory config = GasBenchPairTypes._configOn(pairType, tier);
        config.curve.swapPriceToleranceBps = type(uint16).max;
        config.borrowRisk.tickBuffer = DefaultPairConfig.UNGUARDED_TICK_BUFFER;
        _createPair(18, 18, 2_000_000e18, 1_000_000e18, tier, config);
        head_ = string.concat(_gridName(tier), " ", vm.toString(n), ", ");
        int24[] memory ticks = _ticksDown(_spotTick(), n);
        for (uint256 i; i < ticks.length; ++i) {
            if (_lentSize(true, ticks[i], WALL_SIZE) < WALL_SIZE) return (head_, false);
            _placeWall(true, ticks[i], LENT, WALL_SIZE);
        }
        placed_ = true;
    }

    function _skipTwin(string memory id, string memory variant, string memory reason) internal view {
        _recordSkip(id, string.concat(variant, "/unhinted"), reason);
        _recordSkip(id, string.concat(variant, "/hinted"), reason);
    }

    function _wallOut(uint128 amountIn) internal view returns (uint256 wallOut_) {
        (, wallOut_,,) = pair.quoteAmountOut(true, amountIn);
    }

    function _amountStoppingIn(uint256 m) internal view returns (uint128 amount_) {
        uint128 lo = _amountReaching(m);
        uint128 hi = _amountReaching(m + 1);
        uint256 halfway = (2 * m - 1) * WALL_SIZE / 2;
        while (hi - lo > 1e18) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_wallOut(mid) >= halfway) hi = mid;
            else lo = mid;
        }
        amount_ = hi;
        assertLt(_wallOut(amount_), m * WALL_SIZE, "the swap stops inside that wall");
    }

    function _gridRow(string memory variant, uint128 amountIn, uint16 kStar) internal {
        uint256 snap = vm.snapshotState();
        _unhintedVsHinted("SWAP-HINT-15", variant, amountIn, kStar);
        vm.revertToState(snap);
    }

    function _freshOnGrid(uint24 tier, uint256 n) internal {
        uint256 root = vm.snapshotState();
        (string memory head, bool placed) = _onGrid(tier, n);
        uint256[3] memory stops = [uint256(1), n / 2, n - 1];
        if (!placed) {
            for (uint256 i; i < stops.length; ++i) {
                _skipTwin("SWAP-HINT-15", string.concat(head, "stop in wall ", vm.toString(stops[i])), NO_WALL_ROOM);
            }
            _skipTwin("SWAP-HINT-15", string.concat(head, "all filled"), NO_WALL_ROOM);
            vm.revertToState(root);
            return;
        }
        for (uint256 i; i < stops.length; ++i) {
            uint128 amountIn = _amountStoppingIn(stops[i]);
            uint16 kStar = pair.quoteSwapPlan(true, amountIn);
            assertEq(kStar, stops[i], "SWAP-HINT-15: the plan stops in that wall");
            _gridRow(string.concat(head, "stop in wall ", vm.toString(stops[i])), amountIn, kStar);
        }
        uint128 every = _amountReaching(n) + 100_000e18;
        uint16 kEvery = pair.quoteSwapPlan(true, every);
        assertEq(kEvery, n, "SWAP-HINT-15: the plan takes every wall");
        assertEq(_wallOut(every), n * WALL_SIZE, "SWAP-HINT-15: the swap fills every wall");
        _gridRow(string.concat(head, "all filled"), every, kEvery);
        vm.revertToState(root);
    }

    function test_gas_swapWithHint_fineGrids_empty() public {
        _freshOnGrid(FINEST_TIER, 10);
        _freshOnGrid(FINEST_TIER, 20);
        _freshOnGrid(BASIS_POINT_TIER, 10);
        _freshOnGrid(BASIS_POINT_TIER, 20);
    }

    function test_gas_swapWithHint_coarseGrids_empty() public {
        _freshOnGrid(TEN_BASIS_POINTS_TIER, 10);
        _freshOnGrid(TEN_BASIS_POINTS_TIER, 20);
        _freshOnGrid(OnePercentGrid.TIER, 10);
        _freshOnGrid(OnePercentGrid.TIER, 20);
    }

    function _staleOnGrid(uint24 tier, uint256 n) internal {
        uint256 root = vm.snapshotState();
        (string memory head, bool placed) = _onGrid(tier, n);
        if (!placed) {
            _skipTwin("SWAP-HINT-16", string.concat(head, "one wall low"), NO_WALL_ROOM);
            _skipTwin("SWAP-HINT-16", string.concat(head, "one wall high"), NO_WALL_ROOM);
            _skipTwin("SWAP-HINT-16", string.concat(head, "front-run used 3"), NO_WALL_ROOM);
            _skipTwin("SWAP-HINT-16", string.concat(head, "front-run 5000 the other way"), NO_WALL_ROOM);
            vm.revertToState(root);
            return;
        }
        uint128 amountIn = _amountStoppingIn(n / 2);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        assertEq(kStar, n / 2, "SWAP-HINT-16: the plan stops in the middle wall");
        uint256 quoted = vm.snapshotState();
        _unhintedVsHinted("SWAP-HINT-16", string.concat(head, "one wall low"), amountIn, kStar - 1);
        vm.revertToState(quoted);
        _unhintedVsHinted("SWAP-HINT-16", string.concat(head, "one wall high"), amountIn, kStar + 1);
        vm.revertToState(quoted);
        _swap(taker2, true, _amountReaching(3));
        _afterTheFrontRun(string.concat(head, "front-run used 3"), amountIn, kStar);
        vm.revertToState(quoted);
        _swap(taker2, false, 5000e18);
        _afterTheFrontRun(string.concat(head, "front-run 5000 the other way"), amountIn, kStar);
        vm.revertToState(root);
    }

    function _afterTheFrontRun(string memory variant, uint128 amountIn, uint16 kStar) internal {
        if (_takes(true, amountIn)) _unhintedVsHinted("SWAP-HINT-16", variant, amountIn, kStar);
        else _skipTwin("SWAP-HINT-16", variant, "after the front-run the curve does not take the quoted swap");
    }

    function test_gas_swapWithHint_staleOnFineGrids_empty() public {
        _staleOnGrid(FINEST_TIER, 10);
        _staleOnGrid(FINEST_TIER, 20);
        _staleOnGrid(BASIS_POINT_TIER, 10);
        _staleOnGrid(BASIS_POINT_TIER, 20);
    }

    function test_gas_swapWithHint_staleOnCoarseGrids_empty() public {
        _staleOnGrid(TEN_BASIS_POINTS_TIER, 10);
        _staleOnGrid(TEN_BASIS_POINTS_TIER, 20);
        _staleOnGrid(OnePercentGrid.TIER, 10);
        _staleOnGrid(OnePercentGrid.TIER, 20);
    }

    function _staleAtTheDefaultCap(uint256 change) internal {
        uint256 root = vm.snapshotState();
        _setDefaultFillCap();
        (uint128 amountIn, uint16 kStar) = _hintedBookOf(LENT, 20, change == 2 ? 1 : 4, State.Loans);
        string memory label = "20 walls, cap 8, fresh";
        if (change == 1) {
            _swap(taker2, true, _amountReaching(1));
            label = "20 walls, cap 8, front-run used 1";
        } else if (change == 2) {
            _swap(taker2, false, 1_000_000e18);
            assertEq(_planOf(amountIn), 0, "SWAP-HINT-13: the book is out of reach");
            label = "20 walls, cap 8, book moved out of reach";
        }
        _unhintedVsHinted("SWAP-HINT-13", label, amountIn, kStar);
        vm.revertToState(root);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swapWithHint_atTheDefaultFillCap_loans() public {
        _staleAtTheDefaultCap(0);
        _staleAtTheDefaultCap(1);
        _staleAtTheDefaultCap(2);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_swap_worstCase_due() public {
        _ageForARamp();
        _rampA();
        _placeWalls(_ticksDown(_spotTick(), 64), UNLENT | LENT | LIQUIDITY);
        _enterState(State.Due);
        uint256 unsettled = vm.snapshotState();
        pair.liquidate(type(uint256).max);
        uint128 amountIn = _sweepAmount(64, UNLENT | LENT | LIQUIDITY);
        vm.revertToState(unsettled);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        uint256 snap = vm.snapshotState();
        (uint256 unhintedGas,, uint256 unhintedTicks) = _unhintedRun(amountIn);
        assertEq(unhintedTicks, 64, "WORST-01: every tick of the book fills");
        vm.revertToState(snap);
        (uint256 hintedGas,, uint256 hintedTicks) = _hintedRun(amountIn, kStar);
        assertEq(hintedTicks, 64, "WORST-01: the hinted swap fills every tick");
        _record("WORST-01", "64 x all three, ramp, preamble settles, unhinted", unhintedGas);
        _record("WORST-01", "64 x all three, ramp, preamble settles, stale hint", hintedGas);
    }
}

abstract contract SwapGasBenchBooks is GasBenchCurves {
    function _curveSwap(string memory id, string memory variant, bool isToken0Out, uint128 amountIn) internal {
        uint256 root = vm.snapshotState();
        if (_takes(isToken0Out, amountIn)) {
            _measureSwap(id, variant, taker, isToken0Out, amountIn);
        } else {
            bytes memory data = _swapCall(_swapParams(isToken0Out, amountIn, taker));
            vm.prank(taker);
            (bool ok, uint256 used, bytes memory ret) = _tryMeasureCall(address(pair), 0, data);
            assertFalse(ok, string.concat(id, " ", variant, ": the swap goes through where its quote reverts"));
            _recordRevert(id, variant, bytes4(ret), used);
        }
        vm.revertToState(root);
    }

    function _gridName(uint24 tier) internal pure virtual returns (string memory name_) {
        name_ = tier == FINEST_TIER ? "0.17 bp" : "100 bp";
    }

    function _quotedWallOut(uint128 amountIn) internal view returns (bool quotes_, uint256 wallOut_) {
        try pair.quoteAmountOut(true, amountIn) returns (uint128, uint256 wallOut, uint256, uint256) {
            (quotes_, wallOut_) = (true, wallOut);
        } catch { }
    }

    function _largestQuotedAmount() internal view returns (uint128 amount_) {
        uint128 lo;
        uint128 hi = 4_000_000e18;
        (bool quotes,) = _quotedWallOut(hi);
        if (quotes) return hi;
        while (hi - lo > hi / 1000) {
            uint128 mid = lo + (hi - lo) / 2;
            (quotes,) = _quotedWallOut(mid);
            if (quotes) lo = mid;
            else hi = mid;
        }
        amount_ = lo;
    }

    function _amountForWallOut(uint256 target, uint128 limit) internal view returns (uint128 amount_, bool reached_) {
        (, uint256 wallOut) = _quotedWallOut(limit);
        if (wallOut < target) return (limit, false);
        uint128 lo;
        uint128 hi = limit;
        while (hi - lo > hi / 1000) {
            uint128 mid = lo + (hi - lo) / 2;
            (, wallOut) = _quotedWallOut(mid);
            if (wallOut >= target) hi = mid;
            else lo = mid;
        }
        (amount_, reached_) = (hi, true);
    }

    function _placedLentBook(int24[] memory ticks) internal returns (bool placed_) {
        for (uint256 i; i < ticks.length; ++i) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(ticks[i], true);
            if ((onTick < inRange ? onTick : inRange) < WALL_SIZE) return false;
            _placeWall(true, ticks[i], LENT, WALL_SIZE);
        }
        placed_ = true;
    }

    function _skipTwin(string memory variant, string memory reason) internal view {
        _recordSkip("SWAP-HINT-15", string.concat(variant, "/unhinted"), reason);
        _recordSkip("SWAP-HINT-15", string.concat(variant, "/hinted"), reason);
    }

    function _unhintedBookRun(uint128 amountIn)
        internal
        returns (uint256 gas_, uint256 out_, uint256 ticks_, uint256 flips_)
    {
        uint256 before = token0.balanceOf(taker);
        (gas_, ticks_, flips_) = _sweep(amountIn);
        out_ = token0.balanceOf(taker) - before;
    }

    function _hintedBookRow(string memory variant, uint128 amountIn, uint16 kStar, uint256 out, uint256 ticks)
        internal
    {
        uint256 snap = vm.snapshotState();
        (uint256 hintedGas, uint256 hintedOut, uint256 hintedTicks) = _hintedRun(amountIn, kStar);
        vm.revertToState(snap);
        assertEq(hintedOut, out, string.concat("SWAP-HINT-15 ", variant, ": hinted output == unhinted output"));
        assertEq(hintedTicks, ticks, string.concat("SWAP-HINT-15 ", variant, ": hinted fills == unhinted fills"));
        _record("SWAP-HINT-15", string.concat(variant, "/hinted"), hintedGas);
    }

    function _bookTwin(string memory variant, uint128 amountIn, uint256 walls, uint256 flips) internal {
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        assertEq(kStar, walls, string.concat("SWAP-HINT-15 ", variant, ": the plan"));
        uint256 snap = vm.snapshotState();
        (uint256 unhintedGas, uint256 out, uint256 ticks, uint256 flipped) = _unhintedBookRun(amountIn);
        vm.revertToState(snap);
        assertEq(ticks, walls, string.concat("SWAP-HINT-15 ", variant, ": every wall of the plan fills"));
        assertEq(flipped, flips, string.concat("SWAP-HINT-15 ", variant, ": every filled liquidity share flips"));
        _record("SWAP-HINT-15", string.concat(variant, "/unhinted"), unhintedGas);
        _hintedBookRow(variant, amountIn, kStar, out, ticks);
    }

    function _placedCurveBook(uint8 orderTypes, uint256 n) internal returns (bool placed_) {
        int24[] memory ticks = _ticksDown(_spotTick(), n);
        if (orderTypes == LENT) return _placedLentBook(ticks);
        _placeWalls(ticks, orderTypes);
        placed_ = true;
    }

    function _reachOf(uint128 limit, uint256 n) internal view returns (string memory reach_) {
        (, uint256 most) = _quotedWallOut(limit);
        reach_ = string.concat(
            "the largest swap the curve takes fills ",
            vm.toString(most / WALL_SIZE),
            " of the ",
            vm.toString(n),
            " walls"
        );
    }

    function _stopInTheMiddleWall(string memory head, uint256 n, uint128 limit) internal {
        uint256 m = n / 2;
        string memory variant = string.concat(head, "stop in wall ", vm.toString(m));
        (uint128 stop, bool reached) = _amountForWallOut((2 * m - 1) * WALL_SIZE / 2, limit);
        if (reached) _bookTwin(variant, stop, m, 0);
        else _skipTwin(variant, _reachOf(limit, n));
    }

    function _curveBook(uint8 orderTypes, string memory kind, uint256 n) internal {
        string memory head = string.concat(_gridName(curveTier), " ", vm.toString(n), " ", kind, ", ");
        if (!_placedCurveBook(orderTypes, n)) {
            _skipTwin(string.concat(head, "all filled"), "no lent-order room for a 20k wall");
            return;
        }
        uint128 limit = _largestQuotedAmount();
        (uint128 every, bool reached) = _amountForWallOut(n * WALL_SIZE, limit);
        if (orderTypes == UNLENT && n > 1) _stopInTheMiddleWall(head, n, reached ? every : limit);
        if (!reached) {
            _skipTwin(string.concat(head, "all filled"), _reachOf(limit, n));
            return;
        }
        uint128 past = every + every / 100;
        _bookTwin(string.concat(head, "all filled"), past < limit ? past : limit, n, orderTypes == LIQUIDITY ? n : 0);
    }

    function _curveBooks(uint8 orderTypes, string memory kind) internal {
        uint256[3] memory ns = [uint256(1), 8, 20];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            _curveBook(orderTypes, kind, ns[i]);
            vm.revertToState(root);
        }
    }
}

contract SwapGasBenchCurvesTest is SwapGasBenchBooks {
    function _curveOnlyRows() internal {
        _logCurveFacts();
        _curveSwap("SWAP-01", "50k", true, 50_000e18);
        _curveSwap("SWAP-04", "100k", false, 100_000e18);
        _curveSwap("SWAP-05", "1.5M", true, 1_500_000e18);
    }

    function test_gas_swap_curveOnlyOnEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _curveOnlyRows);
    }

    function _unlentBooks() internal {
        _curveBooks(UNLENT, "unlent");
    }

    function _lentBooks() internal {
        _curveBooks(LENT, "lent");
    }

    function _liquidityBooks() internal {
        _curveBooks(LIQUIDITY, "liquidity");
    }

    function test_gas_swapWithHint_unlentWallsOnEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _unlentBooks);
    }

    function test_gas_swapWithHint_lentWallsOnEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _lentBooks);
    }

    function test_gas_swapWithHint_liquidityWallsOnEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _liquidityBooks);
    }

    function test_gas_swapWithHint_unlentWallsOnTheFinestGridOnTheCornerCurves_empty() public {
        _onEveryCurve(CurvePresets.corners(), FINEST_TIER, _unlentBooks);
    }

    function test_gas_swapWithHint_lentWallsOnTheFinestGridOnTheCornerCurves_empty() public {
        _onEveryCurve(CurvePresets.corners(), FINEST_TIER, _lentBooks);
    }

    function test_gas_swapWithHint_liquidityWallsOnTheFinestGridOnTheCornerCurves_empty() public {
        _onEveryCurve(CurvePresets.corners(), FINEST_TIER, _liquidityBooks);
    }
}

contract SwapGasBenchGridsTest is SwapGasBenchBooks, GasBenchGrids {
    function _gridName(uint24 tier) internal pure override returns (string memory name_) {
        name_ = _tierName(tier);
    }

    function _gridBooks() internal {
        uint256 root = vm.snapshotState();
        _curveBook(UNLENT, "unlent", 1);
        vm.revertToState(root);
        _curveBook(UNLENT, "unlent", 20);
        vm.revertToState(root);
        _curveBook(LIQUIDITY, "liquidity", 20);
        vm.revertToState(root);
    }

    function test_gas_swapWithHint_booksBetweenTheCornerCurvesOnTheFinestGrid_empty() public {
        _onEveryCurveOf(_betweenTheCorners(), FINEST_TIER, _gridBooks);
    }

    function test_gas_swapWithHint_booksOnEveryCurveOnTheOneBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), BASIS_POINT_TIER, _gridBooks);
    }

    function test_gas_swapWithHint_booksOnEveryCurveOnTheFiveBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FIVE_BASIS_POINTS_TIER, _gridBooks);
    }

    function test_gas_swapWithHint_booksOnEveryCurveOnTheTenBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), TEN_BASIS_POINTS_TIER, _gridBooks);
    }

    function test_gas_swapWithHint_booksOnEveryCurveOnTheThirtyBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), THIRTY_BASIS_POINTS_TIER, _gridBooks);
    }
}

contract SwapGasBenchFeesTest is SwapGasBenchBooks, GasBenchFees {
    function _gridName(uint24 tier) internal pure override returns (string memory name_) {
        name_ = tier == OnePercentGrid.TIER ? "100 bp" : _tierName(tier);
    }

    function _feeStopInTheMiddleWall(string memory head, uint256 n, uint128 limit) internal {
        uint256 m = n / 2;
        string memory variant = _withFee(string.concat(head, "stop in wall ", vm.toString(m)));
        (uint128 stop, bool reached) = _amountForWallOut((2 * m - 1) * WALL_SIZE / 2, limit);
        if (reached) _bookTwin(variant, stop, m, 0);
        else _skipTwin(variant, _reachOf(limit, n));
    }

    function _feeBook(uint8 orderTypes, string memory kind, uint256 n) internal {
        string memory head = string.concat(_gridName(curveTier), " ", vm.toString(n), " ", kind, ", ");
        string memory allFilled = _withFee(string.concat(head, "all filled"));
        if (!_placedCurveBook(orderTypes, n)) {
            _skipTwin(allFilled, "no lent-order room for a 20k wall");
            return;
        }
        uint128 limit = _largestQuotedAmount();
        (uint128 every, bool reached) = _amountForWallOut(n * WALL_SIZE, limit);
        if (orderTypes == UNLENT && n > 1) _feeStopInTheMiddleWall(head, n, reached ? every : limit);
        if (!reached) {
            _skipTwin(allFilled, _reachOf(limit, n));
            return;
        }
        uint128 past = every + every / 100;
        _bookTwin(allFilled, past < limit ? past : limit, n, orderTypes == LIQUIDITY ? n : 0);
    }

    function _feeBooks() internal {
        uint256 root = vm.snapshotState();
        _feeBook(UNLENT, "unlent", 1);
        vm.revertToState(root);
        _feeBook(UNLENT, "unlent", 20);
        vm.revertToState(root);
        _feeBook(LIQUIDITY, "liquidity", 20);
        vm.revertToState(root);
    }

    function _feeSwaps() internal {
        _curveSwap("SWAP-01", _at("50k"), true, 50_000e18);
        _curveSwap("SWAP-04", _at("100k"), false, 100_000e18);
        _curveSwap("SWAP-05", _at("1.5M"), true, 1_500_000e18);
        _feeBooks();
    }

    function _sideCapSwaps() internal {
        _enterSideCap();
        bool surcharged = _surchargeOf(true, 50_000e18) != 0;
        (uint24 surchargeMaxPips,) = pair.getUtilizationFee();
        assertEq(surcharged, surchargeMaxPips != 0, "SWAP-01: the surcharge is charged on the capped side");
        assertEq(_surchargeOf(false, 100_000e18), 0, "SWAP-04: no surcharge on the side with no debt");
        _curveSwap("SWAP-01", _at("50k"), true, 50_000e18);
        _curveSwap("SWAP-04", _at("100k"), false, 100_000e18);
    }

    function test_gas_swap_staticFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.staticFee()), CurvePresets.every(), OnePercentGrid.TIER, _feeSwaps);
    }

    function test_gas_swap_dynamicFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicFee()), CurvePresets.every(), OnePercentGrid.TIER, _feeSwaps);
    }

    function test_gas_swap_surchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.surcharged()), CurvePresets.every(), OnePercentGrid.TIER, _feeSwaps);
    }

    function test_gas_swap_dynamicFeeAndSurchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicSurcharged()), CurvePresets.every(), OnePercentGrid.TIER, _feeSwaps);
    }

    function test_gas_swap_feeTypesOnTheFinestGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), FINEST_TIER, _feeSwaps);
    }

    function test_gas_swap_feeTypesOnTheOneBpGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), BASIS_POINT_TIER, _feeSwaps);
    }

    function test_gas_swapWithHint_makerFeesOnTheOneBpGrid_empty() public {
        _onEveryFee(FeePresets.withMakerFees(), _theDefaultCurve(), BASIS_POINT_TIER, _feeBooks);
    }

    function test_gas_swapWithHint_makerFeesOnTheOnePercentGrid_empty() public {
        _onEveryFee(FeePresets.withMakerFees(), _theDefaultCurve(), OnePercentGrid.TIER, _feeBooks);
    }

    function test_gas_swap_feeTypesAtTheSideCap_sideCap() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), OnePercentGrid.TIER, _sideCapSwaps);
    }
}
