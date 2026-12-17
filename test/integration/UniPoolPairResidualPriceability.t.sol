// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairResidualPriceabilityTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;

    uint128 internal constant EXTREME_IN = 37_500e18;
    uint128 internal constant NORMAL_IN = 1000e18;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPair impl = _newImpl();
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
        token0.mint(owner, 1000e18);
        token1.mint(owner, 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 1000e18, lp);
        pair = p;

        token0.mint(trader, 10_000_000e18);
        token1.mint(trader, 10_000_000e18);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _newImpl() internal virtual returns (UniPoolPair impl_) {
        impl_ = deployUniPoolPair(address(deployUniPoolPairViews()));
    }

    function _params(uint128 amountIn) internal view returns (SwapParams memory) {
        return SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" });
    }

    function _disableSpreadGuard() internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
    }

    function _committedGetDOk() internal view returns (bool ok) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        (uint256 ann, uint256 gamma, uint256 ps,,,) = pair.getCurveParams();
        uint256 value1 = (r1 * ps) / WAD;
        (, ok) = CryptoSwapMath._tryGetD(ann, gamma, r0, value1);
    }

    function test_swap_extremeResidualCannotCommitUnpriceableState() public {
        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(_params(EXTREME_IN));
    }

    function test_swap_extremeResidualRevertsEvenWithGuardDisabled() public {
        _disableSpreadGuard();
        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(_params(EXTREME_IN));
    }

    function test_quoteAmountOut_extremeResidualRevertsWithSwapParity() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.quoteAmountOut(false, EXTREME_IN);
    }

    function test_swap_normalResidualSwapSucceedsAndStaysPriceable() public {
        _disableSpreadGuard();
        uint256 invBefore;
        {
            (,,, uint256 inv,,) = pair.getCurveParams();
            invBefore = inv;
        }
        vm.prank(trader);
        pair.swap(_params(NORMAL_IN));

        assertTrue(_committedGetDOk(), "normal swap must leave a priceable state");
        (,,, uint256 invAfter,,) = pair.getCurveParams();
        assertGt(invAfter, invBefore, "normal swap must advance the invariant (no stale D)");
    }
}
