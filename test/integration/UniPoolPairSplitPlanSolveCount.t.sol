// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm, VmSafe } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { OrderFilledData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../src/libraries/UniPoolPairSweepPlan.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairSweepTraceFixture is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    struct Trace {
        uint256 sweeps;
        uint256 plans;
        uint256 positionings;
        uint256 bracketedSolves;
        uint256 segments;
        CryptoSwapMath.CurveState segmentStart;
        uint256 segmentNet;
        uint256 segmentD;
        int24[] fillTicks;
        uint256[] fillInputs;
    }

    int24[] internal wallTicks;
    uint256[] internal wallPrices;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public virtual override {
        super.setUp();
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, 0, 0, 0, 0, 0, only);
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, only);
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _walls(uint256 n, uint256 size, bool isToken0Out, uint256 first) internal {
        int24 st = isToken0Out ? _spotTick() - int24(int256(first)) : _spotTick() + int24(int256(first));
        delete wallTicks;
        delete wallPrices;
        for (uint256 i; i < n; ++i) {
            int24 tick = isToken0Out ? st - int24(int256(i)) : st + 1 + int24(int256(i));
            wallTicks.push(tick);
            wallPrices.push(TickMath._calcPriceAtTick(tick, tickGrid));
            MockERC20 tin = isToken0Out ? token0 : token1;
            tin.mint(maker, size);
            vm.startPrank(maker);
            tin.approve(address(pair), type(uint256).max);
            pair.placeOrderTracked(isToken0Out, tick, uint128(size), false, address(0));
            vm.stopPrank();
        }
    }

    function _tracedSwap(bool isToken0Out, uint256 amountIn) internal returns (Trace memory t_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(taker);
        pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: ""
            })
        );
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        _readFills(t_, vm.getRecordedLogs());
        _readCalls(t_, accesses);
    }

    function _readFills(Trace memory t, Vm.Log[] memory logs) internal view {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (_isFill(logs[i])) ++n;
        }
        t.fillTicks = new int24[](n);
        t.fillInputs = new uint256[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (!_isFill(logs[i])) continue;
            t.fillTicks[n] = int24(int256(uint256(logs[i].topics[1])) >> 232);
            t.fillInputs[n++] = abi.decode(logs[i].data, (OrderFilledData)).filledInput;
        }
    }

    function _isFill(Vm.Log memory log) internal view returns (bool fill_) {
        fill_ = log.emitter == address(pair) && log.topics.length > 1
            && log.topics[0] == IUniPoolPairCore.OrderFilled.selector;
    }

    function _isLibraryCall(Vm.AccountAccess memory a) internal pure returns (bool call_) {
        call_ = (a.kind == VmSafe.AccountAccessKind.DelegateCall || a.kind == VmSafe.AccountAccessKind.StaticCall)
            && a.data.length >= 4;
    }

    function _readCalls(Trace memory t, Vm.AccountAccess[] memory accesses) internal pure {
        uint256 sweepDepth;
        uint256 planDepth;
        bool inSweep;
        bool inPlan;
        for (uint256 i; i < accesses.length; ++i) {
            Vm.AccountAccess memory a = accesses[i];
            if (a.kind == VmSafe.AccountAccessKind.Resume) continue;
            if (inPlan && a.depth <= planDepth) inPlan = false;
            if (inSweep && a.depth <= sweepDepth) inSweep = false;
            if (!_isLibraryCall(a)) continue;
            bytes4 sel = bytes4(a.data);
            if (!inSweep) {
                if (sel == Sweep.sweep.selector) (inSweep, sweepDepth, t.sweeps) = (true, a.depth, t.sweeps + 1);
                continue;
            }
            if (!inPlan && sel == SweepPlan.planSplit.selector) {
                (inPlan, planDepth, t.plans) = (true, a.depth, t.plans + 1);
            } else if (inPlan) {
                if (sel == EffState.tryFastReconstruct.selector || sel == EffState.tryFastCanonical.selector) {
                    ++t.positionings;
                } else if (sel == EffState.solvePositioning.selector) {
                    ++t.bracketedSolves;
                }
            } else if (sel == CryptoSwapMath.tryGetDyOn.selector) {
                ++t.segments;
                (t.segmentStart,,, t.segmentNet, t.segmentD) =
                    abi.decode(_args(a.data), (CryptoSwapMath.CurveState, uint256, uint256, uint256, uint256));
            } else if (sel == CryptoSwapMath.tryGetDy.selector) {
                ++t.segments;
                (t.segmentStart,,, t.segmentNet) =
                    abi.decode(_args(a.data), (CryptoSwapMath.CurveState, uint256, uint256, uint256));
            }
        }
    }

    function _args(bytes memory data) internal pure returns (bytes memory args_) {
        args_ = new bytes(data.length - 4);
        for (uint256 i; i < args_.length; ++i) {
            args_[i] = data[i + 4];
        }
    }

    function _curve() internal view returns (CryptoSwapMath.CurveState memory c_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d, uint64 p0, uint64 p1) = _p().getCurveParams();
        (uint256 r0, uint256 r1) = _p().getReserves();
        c_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _reach(bool isToken0Out, uint256 size) internal view returns (uint256[] memory reach_) {
        CryptoSwapMath.CurveState memory c = _curve();
        reach_ = new uint256[](wallTicks.length);
        uint256 funded;
        for (uint256 j; j < wallTicks.length; ++j) {
            (uint256 positioning, bool inRange) = SweepPlan._curveInputToPriceForTest(c, isToken0Out, wallPrices[j]);
            assertTrue(inRange, "every wall lies inside the reconstruction bracket");
            reach_[j] = funded + positioning;
            funded += isToken0Out ? size.fullMulDivUp(WAD, wallPrices[j]) : size.fullMulDivUp(wallPrices[j], WAD);
        }
    }
}

contract UniPoolPairSplitPlanSolveCountTest is UniPoolPairSweepTraceFixture {
    uint256 internal constant WALLS = 64;
    uint256 internal constant SIZE = 2000e18;

    function _log2Ceil(uint256 x) internal pure returns (uint256 log_) {
        while ((uint256(1) << log_) < x) {
            ++log_;
        }
    }

    function _assertLogarithmicallyManySolves(bool isToken0Out) internal {
        uint256 size = isToken0Out ? SIZE : SIZE / 2;
        _walls(WALLS, size, isToken0Out, 0);
        uint256[] memory reach = _reach(isToken0Out, size);
        uint256[8] memory stops = [uint256(1), 2, 4, 8, 16, 32, 48, 63];
        uint256 deepest;
        for (uint256 i; i < stops.length; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 k = stops[i];
            string memory what = string.concat("stop at wall ", vm.toString(k));
            Trace memory t = _tracedSwap(isToken0Out, (reach[k] + reach[k - 1]) / 2);
            assertEq(t.sweeps, 1, string.concat(what, ": one sweep"));
            assertEq(t.plans, 1, string.concat(what, ": one split plan"));
            assertEq(t.fillTicks.length, k, string.concat(what, ": the plan fills the walls the budget reaches"));
            assertLe(
                t.positionings,
                _log2Ceil(k + 1) + 1,
                string.concat(what, ": the plan positions in O(log k*) solves, not one per wall")
            );
            assertLe(t.bracketedSolves, t.positionings, string.concat(what, ": a bracketed solve only backs a miss"));
            deepest = t.positionings;
            vm.revertToState(snap);
        }
        assertGe(deepest, 1, "the trace sees the deepest stop's positioning solve");
    }

    function test_swap_fallingSplitPlan_positionsTheBoundaryInLogarithmicallyManySolves() public {
        _assertLogarithmicallyManySolves(true);
    }

    function test_swap_risingSplitPlan_positionsTheBoundaryInLogarithmicallyManySolves() public {
        _assertLogarithmicallyManySolves(false);
    }
}
