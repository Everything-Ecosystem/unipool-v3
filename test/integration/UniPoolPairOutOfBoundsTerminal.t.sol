// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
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
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairOutOfBoundsTerminalTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    uint256 internal lpMinted;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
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
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p, uint256 minted) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        lpMinted = minted;
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick) internal returns (uint256 id) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _valueUnits() internal view returns (uint256 value0_, uint256 value1_) {
        (,, uint256 priceScale,, uint256 prec0, uint256 prec1) = IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        value0_ = r0 * prec0;
        value1_ = (r1 * prec1).fullMulDiv(priceScale, 1e18);
    }

    function _burnToDust() internal {
        vm.prank(lp);
        pair.burn(lpMinted, lp);

        (uint256 value0, uint256 value1) = _valueUnits();
        assertLt(FixedPointMathLib.max(value0, value1), MIN_X, "the residue sits below the absolute MIN_X domain");
    }

    function _fundTaker(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.prank(taker);
        token0.approve(address(pair), type(uint256).max);
    }

    function test_fillTick_harvestsWallAtDustOutOfBoundsTerminal() public {
        int24 tick = _spotTick() + 5;
        _place(maker, false, 100e18, tick);
        _burnToDust();

        uint128 amountIn = 10e18;
        _fundTaker(amountIn);
        uint256 takerBal1 = token1.balanceOf(taker);
        uint256 reserve0Before = pair.ledger0().pricingReserve;

        vm.prank(taker);
        (uint128 amountOut,) = pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );

        assertGt(amountOut, 0, "the external fill harvested the wall off-curve");
        assertEq(token1.balanceOf(taker) - takerBal1, amountOut, "fill output delivered real");
        assertEq(pair.ledger0().pricingReserve, reserve0Before, "the retained fee stays off-curve on a dust curve");
    }

    function test_swap_revertsTypedAtDustOutOfBoundsTerminal() public {
        int24 tick = _spotTick() + 5;
        _place(maker, false, 100e18, tick);
        _burnToDust();

        _fundTaker(10e18);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: 10e18, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
    }

    function test_quoteAmountOut_matchesSwapRevertAtDustOutOfBoundsTerminal() public {
        int24 tick = _spotTick() + 5;
        _place(maker, false, 100e18, tick);
        _burnToDust();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(false, 10e18);
    }

    function test_quoteFillTick_matchesFillTickAtDustOutOfBoundsTerminal() public {
        int24 tick = _spotTick() + 5;
        _place(maker, false, 100e18, tick);
        _burnToDust();

        (uint128 quotedOut,) = IUniPoolPair(address(pair)).quoteFillTick(false, tick, 10e18);

        _fundTaker(10e18);
        vm.prank(taker);
        (uint128 amountOut,) = pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: 10e18, amountOut: 0, to: taker })
        );
        assertEq(amountOut, quotedOut, "fill quote == fill execution on the same state");
    }
}
