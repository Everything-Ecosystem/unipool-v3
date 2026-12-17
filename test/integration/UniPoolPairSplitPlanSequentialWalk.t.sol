// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { OrderFilledData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../src/libraries/UniPoolPairSweepPlan.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairSplitPlanSequentialWalkTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant WALLS = 6;

    struct Walk {
        bool isToken0Out;
        int24[] ticks;
        uint256[] prices;
        uint256[] sizes;
        uint256[] costs;
        uint256[] positioning;
        uint256[] reach;
    }

    struct Fill {
        int24 tick;
        uint256 filledInput;
        bool massClosed;
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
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

    function _book(bool isToken0Out) internal returns (Walk memory w_) {
        int24[6] memory offsets = isToken0Out ? [int24(1), 2, 4, 5, 8, 11] : [int24(2), 3, 5, 6, 9, 12];
        uint256[6] memory units = [uint256(30_000), 5000, 60_000, 12_000, 40_000, 25_000];
        w_.isToken0Out = isToken0Out;
        w_.ticks = new int24[](WALLS);
        w_.prices = new uint256[](WALLS);
        w_.sizes = new uint256[](WALLS);
        w_.costs = new uint256[](WALLS);
        w_.positioning = new uint256[](WALLS);
        w_.reach = new uint256[](WALLS);
        int24 st = _spotTick();
        for (uint256 j; j < WALLS; ++j) {
            w_.ticks[j] = isToken0Out ? st - offsets[j] : st + offsets[j];
            w_.prices[j] = TickMath._calcPriceAtTick(w_.ticks[j], tickGrid);
            w_.sizes[j] = (isToken0Out ? units[j] : units[j] / 2) * 1e18;
            _place(isToken0Out, w_.ticks[j], w_.sizes[j]);
        }
    }

    function _place(bool inputIsToken0, int24 tick, uint256 amount) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, uint128(amount), false, address(0));
        vm.stopPrank();
    }

    function _referenceWalk(Walk memory w) internal view {
        CryptoSwapMath.CurveState memory c = _curve();
        uint256 funded;
        for (uint256 j; j < WALLS; ++j) {
            bool inRange;
            (w.positioning[j], inRange) = SweepPlan._curveInputToPriceForTest(c, w.isToken0Out, w.prices[j]);
            assertTrue(inRange, "every wall of the book is inside the reconstruction bracket");
            assertGt(w.positioning[j], 0, "every wall of the book lies ahead of the spot");
            w.reach[j] = funded + w.positioning[j];
            w.costs[j] =
                w.isToken0Out ? w.sizes[j].fullMulDivUp(WAD, w.prices[j]) : w.sizes[j].fullMulDivUp(w.prices[j], WAD);
            funded += w.costs[j];
            if (j != 0) {
                assertGt(w.reach[j], w.reach[j - 1] + w.costs[j - 1], "each wall is reached only past the last");
            }
        }
    }

    function _expectedStop(Walk memory w, uint256 budget) internal pure returns (uint256 k_) {
        while (k_ < WALLS && budget >= w.reach[k_]) {
            ++k_;
        }
    }

    function _budgets(Walk memory w) internal pure returns (uint256[] memory b_) {
        b_ = new uint256[](4 * WALLS + 2);
        uint256 n;
        b_[n++] = w.reach[0] / 2;
        b_[n++] = w.reach[0] - _eps(w, 0);
        for (uint256 k; k < WALLS; ++k) {
            b_[n++] = w.reach[k] + _eps(w, k);
            b_[n++] = w.reach[k] + w.costs[k] / 2;
            if (k + 1 < WALLS) {
                b_[n++] = (w.reach[k] + w.costs[k] + w.reach[k + 1]) / 2;
                b_[n++] = w.reach[k + 1] - _eps(w, k + 1);
            } else {
                b_[n++] = w.reach[k] + w.costs[k] + w.reach[k] / 4;
                b_[n++] = 2 * (w.reach[k] + w.costs[k]);
            }
        }
    }

    function _eps(Walk memory w, uint256 k) internal pure returns (uint256 eps_) {
        eps_ = w.positioning[k] / 1e6 + 1;
    }

    function _swap(bool isToken0Out, uint256 amountIn) internal returns (Fill[] memory fills_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: ""
            })
        );
        vm.stopPrank();
        fills_ = _fills(vm.getRecordedLogs());
    }

    function _fills(Vm.Log[] memory logs) internal view returns (Fill[] memory fills_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (_isFill(logs[i])) ++n;
        }
        fills_ = new Fill[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (!_isFill(logs[i])) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            fills_[n++] = Fill({
                tick: int24(int256(uint256(logs[i].topics[1])) >> 232),
                filledInput: d.filledInput,
                massClosed: d.massClosed
            });
        }
    }

    function _isFill(Vm.Log memory log) internal view returns (bool fill_) {
        fill_ = log.emitter == address(pair) && log.topics.length > 1
            && log.topics[0] == IUniPoolPairCore.OrderFilled.selector;
    }

    function _assertStopsWhereTheWalkStops(Walk memory w, uint256 budget) internal {
        uint256 snap = vm.snapshotState();
        uint256 k = _expectedStop(w, budget);
        string memory what = string.concat("budget ", vm.toString(budget), ", walk stops at wall ", vm.toString(k));
        Fill[] memory fills = _swap(w.isToken0Out, budget);
        assertEq(fills.length, k, string.concat(what, ": the swap fills exactly the walls the walk reaches"));
        for (uint256 j; j < k; ++j) {
            assertEq(fills[j].tick, w.ticks[j], string.concat(what, ": the walls fill in price order"));
            bool whole = j + 1 < k || budget >= w.reach[j] + w.costs[j];
            assertEq(fills[j].massClosed, whole, string.concat(what, ": every wall before the boundary fills whole"));
            if (whole) {
                assertEq(fills[j].filledInput, w.sizes[j], string.concat(what, ": a whole fill takes the wall"));
            } else {
                assertLt(fills[j].filledInput, w.sizes[j], string.concat(what, ": the boundary wall fills in part"));
            }
        }
        for (uint256 j = k; j < WALLS; ++j) {
            assertEq(
                _p().getExecTickVersionDead(w.ticks[j], w.isToken0Out),
                0,
                string.concat(what, ": every wall past the boundary rests")
            );
        }
        _assertSpotBetween(w, k, what);
        vm.revertToState(snap);
    }

    function _assertSpotBetween(Walk memory w, uint256 k, string memory what) internal view {
        uint256 spot = pair.spotWad();
        if (w.isToken0Out) {
            if (k != 0) {
                assertLe(spot, w.prices[k - 1], string.concat(what, ": the spot ends at or past the last wall"));
            }
            if (k < WALLS) assertGt(spot, w.prices[k], string.concat(what, ": the spot ends short of the next wall"));
        } else {
            if (k != 0) {
                assertGe(spot, w.prices[k - 1], string.concat(what, ": the spot ends at or past the last wall"));
            }
            if (k < WALLS) assertLt(spot, w.prices[k], string.concat(what, ": the spot ends short of the next wall"));
        }
    }

    function _run(bool isToken0Out) internal {
        Walk memory w = _book(isToken0Out);
        _referenceWalk(w);
        uint256[] memory budgets = _budgets(w);
        uint256[WALLS + 1] memory stops;
        for (uint256 i; i < budgets.length; ++i) {
            ++stops[_expectedStop(w, budgets[i])];
            _assertStopsWhereTheWalkStops(w, budgets[i]);
        }
        for (uint256 k; k <= WALLS; ++k) {
            assertGe(stops[k], 2, "every stop of the walk is exercised");
        }
    }

    function test_swap_fallingSplitPlan_stopsWhereASequentialWalkStops() public {
        _run(true);
    }

    function test_swap_risingSplitPlan_stopsWhereASequentialWalkStops() public {
        _run(false);
    }
}
