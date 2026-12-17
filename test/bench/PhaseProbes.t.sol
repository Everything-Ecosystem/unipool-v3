// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSwapFillFixture } from "../integration/UniPoolPairSwapFill.t.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract PhaseProbes is UniPoolPairSwapFillFixture {
    uint256 internal sink;

    function test_probe_calcPriceAtTick() public {
        int24 st = _spotTick();
        uint256 acc;
        uint256 g0 = gasleft();
        for (int24 i = 0; i < 8; i++) {
            acc += TickMath._calcPriceAtTick(st - i, OnePercentGrid.GRID);
        }
        uint256 used = g0 - gasleft();
        sink = acc;
        console2.log("PROBE|_calcPriceAtTick x8", used);
        uint256 b = TickMath._calcPriceAtTick(st, OnePercentGrid.GRID);
        g0 = gasleft();
        for (uint256 i = 0; i < 8; i++) {
            b = b * 1e18 / 1_010_000_000_000_000_000;
            acc += b;
        }
        used = g0 - gasleft();
        sink = acc;
        console2.log("PROBE|multiplicative step x8", used);
    }

    struct Solve {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 priceScale;
        uint256 live;
        uint256 root;
    }

    function _solveInputs() internal view returns (Solve memory s_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d, uint64 p0, uint64 p1) =
            IUniPoolPairViews(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPairViews(address(pair)).getReserves();
        s_.ann = ann;
        s_.gamma = gamma;
        s_.d = d;
        s_.priceScale = priceScale;
        s_.live = r0 * p0 * ((r1 * p1) * priceScale / 1e18);
    }

    function _target(Solve memory s, int24 away) internal view returns (uint256 target_) {
        target_ = TickMath._calcPriceAtTick(_spotTick() - away, OnePercentGrid.GRID) * 1e18 / s.priceScale;
    }

    function _solve(Solve memory s, string memory tag, uint256 target, uint256 uWarm) internal returns (bool ok_) {
        uint256 g0 = gasleft();
        (bool ok, uint256 x0, uint256 x1,) = EffState.tryFastReconstruct(s.ann, s.gamma, s.d, target, true, uWarm);
        console2.log(tag, g0 - gasleft());
        if (ok && s.root == 0) s.root = x0 * x1;
        sink = x0;
        return ok;
    }

    function test_probe_solveWarmStart() public {
        Solve memory s = _solveInputs();
        uint256 target1 = _target(s, 1);
        bool ok0 = _solve(s, "PROBE|solve cold (uWarm 0)", target1, 0);
        bool ok1 = _solve(s, "PROBE|solve from the live balance product", target1, s.live);
        bool ok2 = _solve(s, "PROBE|solve from its own root (perfect warm start)", target1, s.root);
        bool ok3 = _solve(s, "PROBE|solve next tick from the previous root", _target(s, 2), s.root);
        console2.log("PROBE|ok flags", (ok0 ? 1000 : 0) + (ok1 ? 100 : 0) + (ok2 ? 10 : 0) + (ok3 ? 1 : 0));
        bool ok4 = _solve(s, "PROBE|solve 10 ticks away from the previous root", _target(s, 10), s.root);
        bool ok5 = _solve(s, "PROBE|solve 10 ticks away from the live product", _target(s, 10), s.live);
        bool ok6 = _solve(s, "PROBE|solve 100 ticks away from the previous root", _target(s, 100), s.root);
        bool ok7 = _solve(s, "PROBE|solve 100 ticks away from the live product", _target(s, 100), s.live);
        console2.log("PROBE|ok flags far", (ok4 ? 1000 : 0) + (ok5 ? 100 : 0) + (ok6 ? 10 : 0) + (ok7 ? 1 : 0));
        for (int24 away = 25; away <= 75; away += 25) {
            console2.log("PROBE|ticks away", uint256(uint24(away)));
            _solve(s, "PROBE|  from the previous root", _target(s, away), s.root);
            _solve(s, "PROBE|  from the live product", _target(s, away), s.live);
        }
    }

    function test_probe_secondSwapAfterAFirst() public {
        int24 st = _spotTick();
        _place(maker, true, 20_000e18, st);
        _place(maker, true, 20_000e18, st - 1);
        token1.mint(taker, 4_000_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 100_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        int24 st2 = _spotTick();
        _place(maker, true, 20_000e18, st2);
        vm.startPrank(taker);
        uint256 g0 = gasleft();
        pair.swap(SwapParams({ amountIn: 100_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        console2.log("PROBE|second swap gas", g0 - gasleft());
        console2.log("PROBE|ticks moved by the first swap", uint256(uint24(st - st2)));
        vm.stopPrank();
        int24 st3 = _spotTick();
        _place(maker, true, 20_000e18, st3);
        vm.startPrank(taker);
        g0 = gasleft();
        pair.swap(SwapParams({ amountIn: 100_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        console2.log("PROBE|third swap gas", g0 - gasleft());
        console2.log("PROBE|ticks moved by the second swap", uint256(uint24(st2 - st3)));
        vm.stopPrank();
    }

    function test_probe_bracket() public {
        (uint64 ann, uint64 gamma,, uint256 d,,) = IUniPoolPairViews(address(pair)).getCurveParams();
        uint256 g0 = gasleft();
        EffState.Bracket memory br = EffState.bracket(ann, gamma, d);
        uint256 used = g0 - gasleft();
        console2.log("PROBE|bracket(ann,gamma,d)", used);
        g0 = gasleft();
        (bool ok,,, uint256 p) = EffState.tryFastReconstruct(ann, gamma, d, br.pLo, true, 0);
        used = g0 - gasleft();
        console2.log("PROBE|tryFastReconstruct", used);
        sink = ok ? p : 1;
    }
}
