// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import {
    ExecutionBasisDomainHarness,
    deployExecutionBasisDomainHarness
} from "../harness/ExecutionBasisDomainHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for ExecutionBasisDomainHarness;

contract UniPoolPairExecutionBasisDomainTest is Test {
    uint8 internal constant OUT_OF_RATIO = 1;
    uint128 internal constant GENESIS = 1000e18;
    uint128 internal constant DUST_RESERVE = 1e12;
    uint128 internal constant AMOUNT_IN = 500e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    ExecutionBasisDomainHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        ExecutionBasisDomainHarness impl = deployExecutionBasisDomainHarness();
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
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = ExecutionBasisDomainHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _openRampWindow() internal {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        (uint64 ann, uint64 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        factory.rampAGamma(ann, gamma, uint64(vm.getBlockTimestamp() + 7 days), _pairs());
        (,,,,, uint64 debt) = IUniPoolPair(address(pair)).getAGammaRampState();
        assertGt(debt, 0, "the ramp holds the virtual-price gate open, so it cannot be what refuses the swap");
    }

    function _writeDownToken1ToDust() internal {
        pair.forcePricingReserve(false, DUST_RESERVE);
        assertEq(pair.committedStatus(), OUT_OF_RATIO, "the committed reserves are outside the priceable domain");
    }

    function _swapToken1In(uint128 amountIn) internal returns (uint256 out_) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        out_ = token0.balanceOf(taker) - before;
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick) internal returns (uint256 id_) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function test_quoteAmountOut_refusesResidualFromOutOfRatioCommittedReserves() public {
        _writeDownToken1ToDust();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(true, AMOUNT_IN);
    }

    function test_swap_refusesResidualFromOutOfRatioCommittedReserves() public {
        _openRampWindow();
        _writeDownToken1ToDust();

        token1.mint(taker, AMOUNT_IN);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_getAmountIn_andExactInAgreeAtOutOfRatioCommittedReserves() public {
        _openRampWindow();
        _writeDownToken1ToDust();

        SwapLib.SwapInfo memory info = SwapLib.getSwapInfo(address(factory), address(pair), address(token1));
        assertTrue(info.isToken0Out, "token1 in, token0 out");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        FeesLib.getAmountIn(info.curve, info.isToken0Out, 1e18, info.fees);

        token1.mint(taker, AMOUNT_IN);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_swap_harvestsTheStaleWallAtTheDrainedTerminal() public {
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 5;
        _place(maker, false, 100e18, tick);
        pair.forcePricingReserve(false, 0);

        token0.mint(taker, 10e18);
        uint256 before = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 10e18, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertGt(token1.balanceOf(taker) - before, 0, "the stale wall still fills: the terminal harvest stays live");
        assertEq(pair.ledger1().pricingReserve, 0, "and the dead curve was never drawn");
    }

    function test_swap_pricesTheResidualOnAPriceableCurve() public {
        (uint128 quotedOut,,, uint256 residualOut) = IUniPoolPair(address(pair)).quoteAmountOut(true, 10e18);
        assertGt(residualOut, 0, "a priceable curve still prices its residual through the execution basis");

        uint256 out = _swapToken1In(10e18);
        assertEq(out, quotedOut, "quote matches execution on a priceable curve");
    }
}
