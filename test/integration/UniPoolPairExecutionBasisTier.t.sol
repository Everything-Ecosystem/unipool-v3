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
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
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
import { ReconstructCurveHarness, deployReconstructCurveHarness } from "./UniPoolPairReconstructFast.t.sol";

contract ExecutionBasisWrapper {
    using FixedPointMathLib for uint256;

    function basis(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 priceBuy, uint256 priceSell)
        external
        pure
        returns (CryptoSwapMath.CurveState memory)
    {
        return PriceEma.executionBasis(curve, isToken0Out, priceBuy, priceSell);
    }

    function bisectionBasis(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 pick)
        external
        pure
        returns (bool ok, uint256 r0, uint256 r1)
    {
        uint256 targetP = _targetP(curve, isToken0Out, pick);
        uint256 x0;
        uint256 x1;
        (ok, x0, x1) = isToken0Out
            ? EffState._tryReconstructForDebt(curve.ann, curve.gamma, curve.d, targetP)
            : EffState._tryReconstructForCredit(curve.ann, curve.gamma, curve.d, targetP);
        if (!ok) return (false, 0, 0);
        r0 = x0 / curve.precision0;
        r1 = x1.fullMulDiv(WAD, curve.priceScale) / curve.precision1;
    }

    function fastHits(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 pick)
        external
        pure
        returns (bool ok)
    {
        uint256 uWarm = (curve.reserve0 * curve.precision0)
            * (curve.reserve1 * curve.precision1).fullMulDiv(curve.priceScale, WAD);
        (ok,,,) = EffState.tryFastReconstruct(
            curve.ann, curve.gamma, curve.d, _targetP(curve, isToken0Out, pick), !isToken0Out, uWarm
        );
    }

    function impliedGetP(CryptoSwapMath.CurveState memory curve, uint256 r0, uint256 r1)
        external
        pure
        returns (uint256)
    {
        return CryptoSwapMath._getP(
            curve.ann,
            curve.gamma,
            r0 * curve.precision0,
            (r1 * curve.precision1).fullMulDiv(curve.priceScale, WAD),
            curve.d
        );
    }

    function spot(CryptoSwapMath.CurveState memory curve) external pure returns (uint256) {
        return _spot(curve);
    }

    function dOf(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d, bool ok) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function _spot(CryptoSwapMath.CurveState memory curve) internal pure returns (uint256) {
        uint256 v0 = curve.reserve0 * curve.precision0;
        uint256 v1 = (curve.reserve1 * curve.precision1).fullMulDiv(curve.priceScale, WAD);
        return CryptoSwapMath._getP(curve.ann, curve.gamma, v0, v1, curve.d).fullMulDiv(curve.priceScale, WAD);
    }

    function _targetP(CryptoSwapMath.CurveState memory curve, bool isToken0Out, uint256 pick)
        internal
        pure
        returns (uint256)
    {
        return isToken0Out ? pick.fullMulDiv(WAD, curve.priceScale) : pick.fullMulDivUp(WAD, curve.priceScale);
    }
}

contract UniPoolPairExecutionBasisTierTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    ReconstructCurveHarness internal pair;
    ExecutionBasisWrapper internal w;

    function setUp() public {
        w = new ExecutionBasisWrapper();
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
        token1.mint(owner, 1_370_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_370_000e18, lp);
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

    function _swap(uint128 amountIn, bool isToken0Out) internal {
        vm.prank(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
    }

    function _assertBasis(CryptoSwapMath.CurveState memory st, bool isToken0Out, uint256 pick) internal view {
        uint256 spot = w.spot(st);
        (uint256 buy, uint256 sell) = isToken0Out ? (spot, pick) : (pick, spot);
        CryptoSwapMath.CurveState memory b = w.basis(st, isToken0Out, buy, sell);
        (bool okRef, uint256 r0Ref, uint256 r1Ref) = w.bisectionBasis(st, isToken0Out, pick);
        if (!okRef) {
            assertEq(b.reserve0, st.reserve0, "unbracketed pick leaves reserve0 raw");
            assertEq(b.reserve1, st.reserve1, "unbracketed pick leaves reserve1 raw");
            return;
        }
        if (!w.fastHits(st, isToken0Out, pick)) {
            assertEq(b.reserve0, r0Ref, "fallback reserve0 is the bisection's");
            assertEq(b.reserve1, r1Ref, "fallback reserve1 is the bisection's");
            return;
        }
        assertLe(
            b.reserve0.dist(r0Ref) * st.precision0,
            st.d / 1e8 + st.precision0,
            "reserve0 within 1e-8 of D of the bisection"
        );
        assertLe(
            (b.reserve1.dist(r1Ref) * st.precision1).fullMulDiv(st.priceScale, WAD),
            st.d / 1e8 + st.precision1.fullMulDiv(st.priceScale, WAD),
            "reserve1 within 1e-8 of D of the bisection"
        );
        uint256 targetP = isToken0Out ? pick.fullMulDiv(WAD, st.priceScale) : pick.fullMulDivUp(WAD, st.priceScale);
        uint256 pB = w.impliedGetP(st, b.reserve0, b.reserve1);
        if (isToken0Out) assertLe(pB, targetP + targetP / 1e15, "debt side");
        else assertGe(pB + targetP / 1e15, targetP, "credit side");
    }

    function _grid(CryptoSwapMath.CurveState memory st) internal view {
        uint256 spot = w.spot(st);
        uint256[8] memory disp =
            [uint256(1), spot / 1e8, spot / 1e6, spot / 1e4, spot / 1e3, spot / 100, spot / 20, spot / 5];
        for (uint256 i; i < disp.length; ++i) {
            _assertBasis(st, true, spot - disp[i]);
            _assertBasis(st, false, spot + disp[i]);
        }
    }

    function test_executionBasis_matchesBisection_balanced() public view {
        _grid(pair.extCurve());
    }

    function test_executionBasis_matchesBisection_imbalancedFall() public {
        _swap(400_000e18, true);
        _grid(pair.extCurve());
    }

    function test_executionBasis_matchesBisection_imbalancedRise() public {
        _swap(300_000e18, false);
        _grid(pair.extCurve());
    }

    function _assertPegAnchorHitsFastTier(CryptoSwapMath.CurveState memory st) internal view {
        uint256 spot = w.spot(st);
        uint256 peg = st.priceScale;
        if (peg == spot) return;
        bool isToken0Out = peg < spot;
        assertTrue(w.fastHits(st, isToken0Out, peg), "peg anchor hits the fast tier");
        _assertBasis(st, isToken0Out, peg);
    }

    function test_executionBasis_pegAnchorHitsFastTier_genesis() public view {
        _assertPegAnchorHitsFastTier(pair.extCurve());
    }

    function test_executionBasis_pegAnchorHitsFastTier_afterFall() public {
        _swap(200_000e18, true);
        _assertPegAnchorHitsFastTier(pair.extCurve());
    }

    function test_executionBasis_pegAnchorHitsFastTier_afterRise() public {
        _swap(150_000e18, false);
        _assertPegAnchorHitsFastTier(pair.extCurve());
    }

    function test_executionBasis_anchorAtSpotLeavesCurveRaw() public view {
        CryptoSwapMath.CurveState memory st = pair.extCurve();
        uint256 spot = w.spot(st);
        CryptoSwapMath.CurveState memory b = w.basis(st, true, spot, spot);
        assertEq(b.reserve0, st.reserve0);
        assertEq(b.reserve1, st.reserve1);
        b = w.basis(st, false, spot, spot);
        assertEq(b.reserve0, st.reserve0);
        assertEq(b.reserve1, st.reserve1);
    }

    function test_executionBasis_unbracketedAnchorLeavesCurveRaw() public view {
        CryptoSwapMath.CurveState memory st = pair.extCurve();
        uint256 spot = w.spot(st);
        _assertBasis(st, true, spot / 1000);
        _assertBasis(st, false, spot * 1000);
        CryptoSwapMath.CurveState memory b = w.basis(st, true, spot, spot / 1000);
        assertEq(b.reserve0, st.reserve0);
        b = w.basis(st, false, spot * 1000, spot);
        assertEq(b.reserve1, st.reserve1);
    }

    function testFuzz_executionBasis_matchesBisection(
        uint256 ann,
        uint256 gamma,
        uint256 x0v,
        uint256 ratioBps,
        uint256 dispBps,
        bool isToken0Out
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        x0v = bound(x0v, 1e18, 1e30);
        ratioBps = bound(ratioBps, 10, 10_000);
        dispBps = bound(dispBps, 1, 6000);
        uint256 x1v = x0v.fullMulDiv(ratioBps, 10_000);
        (uint256 d, bool okD) = w.dOf(ann, gamma, x0v, x1v);
        vm.assume(okD && d >= MIN_D && d <= MAX_D);
        CryptoSwapMath.CurveState memory st = CryptoSwapMath.CurveState({
            ann: ann, gamma: gamma, priceScale: WAD, d: d, precision0: 1, precision1: 1, reserve0: x0v, reserve1: x1v
        });
        uint256 spot = w.spot(st);
        vm.assume(spot > 10_000);
        uint256 pick =
            isToken0Out ? spot.fullMulDiv(10_000 - dispBps, 10_000) : spot.fullMulDiv(10_000 + dispBps, 10_000);
        _assertBasis(st, isToken0Out, pick);
    }
}
