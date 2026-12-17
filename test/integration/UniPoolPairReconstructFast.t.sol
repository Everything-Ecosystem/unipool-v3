// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { ReconstructCurveHarness, deployReconstructCurveHarness } from "../harness/ReconstructCurveHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract EffStateWrapper {
    function fast(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 u0)
        external
        pure
        returns (bool ok, uint256 x0, uint256 x1, uint256 p)
    {
        return EffState.tryFastReconstruct(ann, gamma, d, targetP, favorCredit, u0);
    }

    function canonical(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit)
        external
        pure
        returns (bool ok, uint256 x0, uint256 x1)
    {
        return favorCredit
            ? EffState._tryReconstructForCredit(ann, gamma, d, targetP)
            : EffState._tryReconstructForDebt(ann, gamma, d, targetP);
    }

    function bracketed(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit)
        external
        pure
        returns (bool ok, uint256 x0, uint256 x1, uint256 width, uint256 pLo, uint256 pHi)
    {
        EffState.Bracket memory b = EffState.bracket(ann, gamma, d);
        if (targetP < b.pLo || targetP > b.pHi) return (false, 0, 0, 0, 0, 0);
        b = EffState.solvePositioning(ann, gamma, d, targetP, b);
        x0 = favorCredit ? b.hi : b.lo;
        x1 = favorCredit ? b.yHi : b.yLo;
        if (x1 == 0) x1 = CryptoSwapMath._getY(ann, gamma, x0, d);
        (width, pLo, pHi) = (b.hi - b.lo, b.pLo, b.pHi);
        ok = true;
    }

    function window(uint256 ann, uint256 gamma, uint256 d) external pure returns (uint256 pLo, uint256 pHi) {
        (,, pLo, pHi) = EffState._canonicalBracket(ann, gamma, d);
    }

    function p(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }

    function dOf(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d, bool ok) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function yOf(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }
}

contract UniPoolPairReconstructFastTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    ReconstructCurveHarness internal pair;
    EffStateWrapper internal w;

    function setUp() public {
        w = new EffStateWrapper();
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        ReconstructCurveHarness impl = deployReconstructCurveHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = ReconstructCurveHarness(address(p));
        IUniPoolPair[] memory off = new IUniPoolPair[](1);
        off[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, off);

        token0.mint(taker, 100_000_000e18);
        token1.mint(taker, 100_000_000e18);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _valueUnits(CryptoSwapMath.CurveState memory st) internal pure returns (uint256 x0, uint256 x1) {
        x0 = st.reserve0 * st.precision0;
        x1 = (st.reserve1 * st.precision1).fullMulDiv(st.priceScale, WAD);
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal {
        vm.prank(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
    }

    /// @dev Three-way parity at one (params, target, side): the canonical bisection is the reference; a tier-1
    /// fast HIT must sit on the solvency side with the canonical x0 nearby; the tier-2 bracketed solve must sit on
    /// the solvency side within its price tolerance envelope. A fast MISS asserts nothing (the sweep falls back).
    function _assertParity(uint256 ann, uint256 gamma, uint256 d, uint256 target, bool favorCredit, uint256 u0)
        internal
    {
        (bool okOld, uint256 x0Old,) = w.canonical(ann, gamma, d, target, favorCredit);
        if (!okOld) {
            _assertFastMissesFarOutsideTheWindow(ann, gamma, d, target, favorCredit, u0);
            return;
        }
        _assertFastParity(ann, gamma, d, target, favorCredit, u0, x0Old);
        _assertBracketedParity(ann, gamma, d, target, favorCredit);
    }

    function _assertFastParity(
        uint256 ann,
        uint256 gamma,
        uint256 d,
        uint256 target,
        bool favorCredit,
        uint256 u0,
        uint256 x0Old
    ) internal view {
        (bool okFast, uint256 x0New, uint256 x1New, uint256 pAnch) = w.fast(ann, gamma, d, target, favorCredit, u0);
        if (!okFast) return;
        uint256 pNew = w.p(ann, gamma, x0New, x1New, d);
        assertEq(pNew, pAnch, "anchored price is the canonical get_p");
        if (favorCredit) assertGe(pNew, target, "fast credit side");
        else assertLe(pNew, target, "fast debt side");
        uint256 diff = x0New > x0Old ? x0New - x0Old : x0Old - x0New;
        assertLe(diff, x0Old / 1e8 + 2, "fast x0 proximity");
    }

    function _assertBracketedParity(uint256 ann, uint256 gamma, uint256 d, uint256 target, bool favorCredit)
        internal
        view
    {
        (bool okBr, uint256 x0Br, uint256 x1Br, uint256 widthBr, uint256 pLoBr, uint256 pHiBr) =
            w.bracketed(ann, gamma, d, target, favorCredit);
        assertTrue(okBr, "bracketed ok parity");
        assertLe(pLoBr, target, "bracketed straddle lo");
        assertGe(pHiBr, target, "bracketed straddle hi");
        uint256 pBr = w.p(ann, gamma, x0Br, x1Br, d);
        if (favorCredit) assertGe(pBr, target, "bracketed credit side");
        else assertLe(pBr, target, "bracketed debt side");
        if (widthBr > 1) {
            uint256 diffP = pBr > target ? pBr - target : target - pBr;
            assertLe(diffP, target.fullMulDiv(EffState.POSITIONING_TOL_WAD, WAD) + 2, "bracketed price proximity");
        }
    }

    function _assertFastMissesFarOutsideTheWindow(
        uint256 ann,
        uint256 gamma,
        uint256 d,
        uint256 target,
        bool favorCredit,
        uint256 u0
    ) internal view {
        (uint256 pLo, uint256 pHi) = w.window(ann, gamma, d);
        if (target >= pLo.fullMulDiv(WAD - 1e9, WAD) && target <= pHi.fullMulDiv(WAD + 1e9, WAD)) return;
        (bool okFast,,,) = w.fast(ann, gamma, d, target, favorCredit, u0);
        assertFalse(okFast, "the fast tier never reconstructs a target the canonical bracket refuses");
    }

    function _gridAt(uint256 u0) internal {
        CryptoSwapMath.CurveState memory st = pair.extCurve();
        (uint256 x0c, uint256 x1c) = _valueUnits(st);
        uint256 pNow = w.p(st.ann, st.gamma, x0c, x1c, st.d);
        uint16[7] memory bumps = [uint16(1), 10, 50, 100, 500, 2000, 6000]; // 0.01% .. 60%
        for (uint256 k = 0; k < bumps.length; k++) {
            uint256 up = pNow.fullMulDiv(10_000 + uint256(bumps[k]), 10_000);
            uint256 dn = pNow.fullMulDiv(10_000 - uint256(bumps[k]), 10_000);
            _assertParity(st.ann, st.gamma, st.d, up, true, u0);
            _assertParity(st.ann, st.gamma, st.d, up, false, u0);
            _assertParity(st.ann, st.gamma, st.d, dn, true, u0);
            _assertParity(st.ann, st.gamma, st.d, dn, false, u0);
        }
    }

    function _u0() internal view returns (uint256) {
        (uint256 x0c, uint256 x1c) = _valueUnits(pair.extCurve());
        return x0c * x1c;
    }

    function test_fast_matchesCanonical_balanced() public {
        _gridAt(_u0());
    }

    function test_fast_matchesCanonical_coldStart() public {
        _gridAt(0);
    }

    function test_fast_matchesCanonical_imbalancedFall() public {
        _swap(400_000e18, true);
        _gridAt(_u0());
    }

    function test_fast_matchesCanonical_imbalancedRise() public {
        _swap(300_000e18, false);
        _gridAt(_u0());
    }

    function test_fast_outOfWindowParity() public {
        CryptoSwapMath.CurveState memory st = pair.extCurve();
        _assertParity(st.ann, st.gamma, st.d, 1, true, _u0());
        _assertParity(st.ann, st.gamma, st.d, type(uint128).max, false, _u0());
    }

    function testFuzz_fast_matchesCanonical(
        uint256 ann,
        uint256 gamma,
        uint256 x0v,
        uint256 ratioBps,
        uint256 bumpBps,
        bool up,
        bool favorCredit,
        bool useWarm
    ) public {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        x0v = bound(x0v, 1e18, 1e30);
        ratioBps = bound(ratioBps, 10, 10_000); // x1/x0 from 0.1% to 100% (getD ratio floor is 1e-4)
        bumpBps = bound(bumpBps, 1, 6000); // 0.01% .. 60% price bump
        uint256 x1v = x0v.fullMulDiv(ratioBps, 10_000);

        _fuzzBody(ann, gamma, x0v, x1v, bumpBps, up, favorCredit, useWarm ? x0v * x1v : 0);
    }

    function _fuzzBody(
        uint256 ann,
        uint256 gamma,
        uint256 x0v,
        uint256 x1v,
        uint256 bumpBps,
        bool up,
        bool favorCredit,
        uint256 u0
    ) internal {
        (uint256 d, bool okD) = w.dOf(ann, gamma, x0v, x1v);
        vm.assume(okD && d >= MIN_D && d <= MAX_D);
        (uint256 yChk, bool okY) = w.yOf(ann, gamma, x0v, d);
        vm.assume(okY && yChk > 0);

        uint256 pNow = w.p(ann, gamma, x0v, x1v, d);
        uint256 target = up ? pNow.fullMulDiv(10_000 + bumpBps, 10_000) : pNow.fullMulDiv(10_000 - bumpBps, 10_000);
        vm.assume(target > 0);

        _assertParity(ann, gamma, d, target, favorCredit, u0);
    }

    /// On a flat curve the closed-form construction is valid only from close to the root outwards. Before the search
    /// backed off, its doubling steps jumped past that range for whole bands of targets: A 10,000 at gamma 0.1 missed
    /// every target from 46 to 70 bp and beyond about -250 bp (469 of the 1,000 targets within ±5% hit), and the
    /// ceiling missed 507 of its 659 in-window targets. Every in-window target within ±5% is now a fast hit.
    function test_fast_hitsEveryInWindowTarget_A10000Gamma01() public view {
        _assertFastHitsInWindow(4 * 10_000 * 10_000, 1e17);
    }

    function test_fast_hitsEveryInWindowTarget_A10000Gamma015() public view {
        _assertFastHitsInWindow(4 * 10_000 * 10_000, 15e16);
    }

    function test_fast_hitsEveryInWindowTarget_atTheCeiling() public view {
        _assertFastHitsInWindow(MAX_A, MAX_GAMMA);
    }

    function test_fast_hitsEveryInWindowTarget_A5000Gamma005() public view {
        _assertFastHitsInWindow(4 * 10_000 * 5000, 5e16);
    }

    /// From any on-curve state with `gamma >= 1e12`, warm-started at its own balance product, a target up to 5% away
    /// that lies inside the canonical window is a fast hit. Before the bracketing backed off to its last valid point,
    /// a target between a near-peg state and the peg missed: its root sits just under the invalid ceiling `u = D²/4`.
    /// Below `1e12` a state at the peg can still miss a far target, a gas cost the exact fallback absorbs.
    function testFuzz_fast_hitsInsideTheWindowAcrossTheBox(
        uint256 ann,
        uint256 gamma,
        uint256 x0v,
        uint256 ratioBps,
        uint256 moveBps,
        bool up,
        bool favorCredit
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, 1e12, MAX_GAMMA);
        (uint256 d, uint256 u0, uint256 pNow) = _onCurveState(ann, gamma, x0v, ratioBps);
        uint256 bump = bound(moveBps, 1, 500);
        uint256 target = up ? pNow.fullMulDiv(10_000 + bump, 10_000) : pNow.fullMulDiv(10_000 - bump, 10_000);
        vm.assume(_insideWindow(ann, gamma, d, target));
        (bool ok,,,) = w.fast(ann, gamma, d, target, favorCredit, u0);
        assertTrue(ok, "the fast tier hits a target inside the window");
    }

    function _onCurveState(uint256 ann, uint256 gamma, uint256 x0v, uint256 ratioBps)
        internal
        view
        returns (uint256 d_, uint256 u0_, uint256 pNow_)
    {
        x0v = bound(x0v, 1e18, 1e30);
        uint256 x1v = x0v.fullMulDiv(bound(ratioBps, 1000, 10_000), 10_000);
        bool okD;
        (d_, okD) = w.dOf(ann, gamma, x0v, x1v);
        vm.assume(okD && d_ >= MIN_D && d_ <= MAX_D);
        (u0_, pNow_) = (x0v * x1v, w.p(ann, gamma, x0v, x1v, d_));
    }

    function _insideWindow(uint256 ann, uint256 gamma, uint256 d, uint256 target) internal view returns (bool inside_) {
        (uint256 pLo, uint256 pHi) = w.window(ann, gamma, d);
        inside_ = target > pLo.fullMulDiv(1e6 + 1, 1e6) && target < pHi.fullMulDiv(1e6 - 1, 1e6);
    }

    function _assertFastHitsInWindow(uint256 ann, uint256 gamma) internal view {
        uint256 d = 2e24;
        for (int256 b = -500; b <= 500; b += 5) {
            if (b == 0) continue;
            uint256 target = uint256(int256(WAD) + b * 1e14);
            if (!_insideWindow(ann, gamma, d, target)) continue;
            (bool ok,,,) = w.fast(ann, gamma, d, target, b > 0, (d / 2) * (d / 2));
            assertTrue(
                ok, string.concat("the fast tier hits the target ", vm.toString(b), " bp from the balanced pool")
            );
        }
    }

    function testFuzz_fast_missesJustOutsideTheBracketWindow(
        uint256 ann,
        uint256 gamma,
        uint256 x0v,
        uint256 ratioBps,
        uint256 outsideBps,
        bool above,
        bool favorCredit
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        x0v = bound(x0v, 1e18, 1e30);
        uint256 x1v = x0v.fullMulDiv(bound(ratioBps, 10, 10_000), 10_000);
        (uint256 d, bool okD) = w.dOf(ann, gamma, x0v, x1v);
        vm.assume(okD && d >= MIN_D && d <= MAX_D);
        _assertBothTiersRefuse(
            ann, gamma, d, _outside(ann, gamma, d, bound(outsideBps, 1, 1000), above), favorCredit, x0v * x1v
        );
    }

    function _outside(uint256 ann, uint256 gamma, uint256 d, uint256 offBps, bool above)
        internal
        view
        returns (uint256 target_)
    {
        (uint256 pLo, uint256 pHi) = w.window(ann, gamma, d);
        target_ = above ? pHi.fullMulDiv(10_000 + offBps, 10_000) : pLo.fullMulDiv(10_000 - offBps, 10_000);
    }

    function _assertBothTiersRefuse(uint256 ann, uint256 gamma, uint256 d, uint256 target, bool favorCredit, uint256 u0)
        internal
        view
    {
        (bool okC,,) = w.canonical(ann, gamma, d, target, favorCredit);
        assertFalse(okC, "the canonical bracket refuses a target outside its window");
        (bool okF,,,) = w.fast(ann, gamma, d, target, favorCredit, u0);
        assertFalse(okF, "and so does the fast tier");
    }
}
