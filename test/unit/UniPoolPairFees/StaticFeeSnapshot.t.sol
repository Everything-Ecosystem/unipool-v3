// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { SwapFlowData, SwapParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";
import { StaticFeeSnapshotHarness, deployStaticFeeSnapshotHarness } from "../../harness/StaticFeeSnapshotHarness.t.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../../utils/LPToken.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../../utils/SupplyTokenBeacon.sol";

contract UniPoolPairFeesStaticFeeSnapshotTest is Test {
    uint24 internal constant STATIC_PIPS = DefaultPairConfig.LP_SWAP_FEE_PIPS
        + DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
    uint128 internal constant AMOUNT_IN = 10_000e18;

    UniPoolFactory internal factory;
    StaticFeeSnapshotHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployStaticFeeSnapshotHarness()), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), 2_000_000e18);
        token1.mint(address(this), 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, address(0xA11CE)
        );
        pair = StaticFeeSnapshotHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setLiquidationPenaltyBps(2500, _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory curve_) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        curve_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _assertNoCurve(bool isToken0Out, string memory what) internal view {
        (uint24 rate, FeesLib.FillFeeSnapshot memory snap) = pair.feeSnapshot(isToken0Out, AMOUNT_IN);
        CryptoSwapMath.CurveState memory none;
        assertEq(rate, STATIC_PIPS, string.concat(what, ": the static rate"));
        assertEq(abi.encode(snap.curve), abi.encode(none), string.concat(what, ": no curve state is built"));
        assertEq(snap.fees.freeReserve0, 0, string.concat(what, ": no token0 attribution read"));
        assertEq(snap.fees.freeReserve1, 0, string.concat(what, ": no token1 attribution read"));
        assertEq(pair.swapFeePipsOf(isToken0Out, AMOUNT_IN), rate, string.concat(what, ": the swap resolves it"));
    }

    function _assertLiveCurve(bool isToken0Out, string memory what) internal view {
        (, FeesLib.FillFeeSnapshot memory snap) = pair.feeSnapshot(isToken0Out, AMOUNT_IN);
        assertEq(abi.encode(snap.curve), abi.encode(_liveCurve()), string.concat(what, ": the live curve is built"));
    }

    function _swapRate(bool isToken0Out) internal returns (uint24 rate_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(address(this), AMOUNT_IN);
        tin.approve(address(pair), AMOUNT_IN);
        vm.recordLogs();
        pair.swap(
            SwapParams({
                amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.Swap.selector) continue;
            (found, rate_) = (true, abi.decode(logs[i].data, (SwapFlowData)).totalSwapFeePips);
        }
        assertTrue(found, "the swap emitted its rate");
    }

    function test_fillFeeSnapshot_theStaticRateWithTheSurchargeOffBuildsNoCurveState() public {
        _assertNoCurve(true, "token0 out");
        _assertNoCurve(false, "token1 out");
        assertEq(_swapRate(true), STATIC_PIPS, "a token0-out swap charges the static rate");
        _assertNoCurve(false, "token1 out after a swap moved the reserves");
        assertEq(_swapRate(false), STATIC_PIPS, "a token1-out swap charges the static rate");
    }

    function test_fillFeeSnapshot_theSurchargeOnTheStaticPathBuildsOnlyTheLiveCurve() public {
        factory.setUtilizationFee(90_000, 10_000, _pairs());
        (uint24 rate, FeesLib.FillFeeSnapshot memory snap) = pair.feeSnapshot(true, AMOUNT_IN);
        assertEq(snap.fees.swapFeeGamma, 0, "the LP rate stays static");
        assertEq(rate, STATIC_PIPS, "no debt: the surcharge adds nothing");
        assertEq(snap.fees.freeReserve0, IUniPoolPair(address(pair)).getFreeReserve(true), "token0 free reserve read");
        _assertLiveCurve(true, "token0 out with the surcharge on");
        _assertLiveCurve(false, "token1 out with the surcharge on");

        factory.setUtilizationFee(0, 10_000, _pairs());
        _assertNoCurve(true, "token0 out once the surcharge is off again");
    }

    function test_fillFeeSnapshot_theDynamicRateBuildsTheLiveCurveAndDisablingItDropsTheBuild() public {
        factory.setDynamicFee(200_000, 1e15, _pairs());
        _assertLiveCurve(true, "token0 out with the dynamic rate on");
        _assertLiveCurve(false, "token1 out with the dynamic rate on");

        factory.setDynamicFee(0, 0, _pairs());
        _assertNoCurve(true, "token0 out once the dynamic rate is off");
        _assertNoCurve(false, "token1 out once the dynamic rate is off");
    }
}
