// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, SwapParams, TickGrid } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockCapacityModelReverting, MockCapacityModelZero } from "./UniPoolPairCapacityModel.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairHostileModelLentFillTest is Test {
    uint128 internal constant ORDER_SIZE = 20_000e18;
    uint128 internal constant FILL_IN = 5000e18;
    uint128 internal constant SWAP_IN = 200_000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal filler = address(0xF111);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    int24 internal tick;
    uint256 internal orderId;

    struct Outcome {
        uint128 quotedOut;
        uint128 quotedIn;
        uint128 fillOut;
        uint128 fillIn;
        uint256 firstCollect;
        uint256 swapOut;
        uint256 secondCollect;
        uint256 makerToken1;
        uint256 orderBalance0;
        uint256 fillClaimsOwed1;
        uint256 reserve0;
        uint256 reserve1;
    }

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
                            address(0xFEE),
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
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());

        tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, _grid()) - 1;
        token0.mint(maker, ORDER_SIZE);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, ORDER_SIZE, true, address(0));
        vm.stopPrank();
    }

    function test_fillTickSwapAndCollect_ofARestingLentOrderPayAsUnderTheDefaultModelWhenTheModelReverts() public {
        Outcome memory expected = _underTheDefaultModel();
        _setModel(new MockCapacityModelReverting());

        Outcome memory got = _fillAndCollect();

        _assertSame(got, expected);
        vm.expectRevert(MockCapacityModelReverting.MockCapacityModelBroken.selector);
        _view().getAvailableLentOrder(tick, true);
    }

    function test_fillTickSwapAndCollect_ofARestingLentOrderPayAsUnderTheDefaultModelWhenTheModelPricesZero() public {
        Outcome memory expected = _underTheDefaultModel();
        _setModel(new MockCapacityModelZero());

        Outcome memory got = _fillAndCollect();

        _assertSame(got, expected);
        (uint256 onTick, uint256 inRange) = _view().getAvailableLentOrder(tick, true);
        assertEq(onTick + inRange, 0, "the zero model is the one in force");
    }

    function _underTheDefaultModel() internal returns (Outcome memory outcome_) {
        uint256 snap = vm.snapshotState();
        outcome_ = _fillAndCollect();
        vm.revertToState(snap);
    }

    function _fillAndCollect() internal returns (Outcome memory o) {
        (o.quotedOut, o.quotedIn) = _view().quoteFillTick(true, tick, FILL_IN);

        token1.mint(filler, FILL_IN);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        (o.fillOut, o.fillIn) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: FILL_IN, amountOut: 0, to: filler })
        );
        vm.stopPrank();
        uint256 remaining = _view().getExecBucket(tick, true).remainingFactor;
        assertGt(remaining, 0, "the fillTick leaves part of the wall resting");
        assertLt(remaining, RAY, "the fillTick fills part of the wall");

        vm.prank(maker);
        (o.firstCollect,) = pair.collectOrder(orderId, address(0));

        token1.mint(taker, SWAP_IN);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        uint256 before = token0.balanceOf(taker);
        pair.swap(SwapParams({ amountIn: SWAP_IN, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        o.swapOut = token0.balanceOf(taker) - before;
        vm.stopPrank();
        assertEq(_view().getExecTickVersion(tick, true), 1, "the swap fills the rest of the wall");

        vm.prank(maker);
        (o.secondCollect,) = pair.collectOrder(orderId, address(0));

        o.makerToken1 = token1.balanceOf(maker);
        o.orderBalance0 = pair.ledger0().orderBalance;
        o.fillClaimsOwed1 = pair.ledger1().fillClaimsOwed;
        (o.reserve0, o.reserve1) = _view().getReserves();
    }

    function _assertSame(Outcome memory got, Outcome memory expected) internal pure {
        assertEq(got.quotedOut, expected.quotedOut, "quoteFillTick output");
        assertEq(got.quotedIn, expected.quotedIn, "quoteFillTick input");
        assertEq(got.fillOut, expected.fillOut, "fillTick output");
        assertEq(got.fillIn, expected.fillIn, "fillTick input used");
        assertEq(got.firstCollect, expected.firstCollect, "collect after the fillTick");
        assertEq(got.swapOut, expected.swapOut, "swap output across the wall");
        assertEq(got.secondCollect, expected.secondCollect, "collect after the swap");
        assertEq(got.makerToken1, expected.makerToken1, "maker proceeds");
        assertEq(got.orderBalance0, expected.orderBalance0, "order escrow left");
        assertEq(got.fillClaimsOwed1, expected.fillClaimsOwed1, "fill claims owed");
        assertEq(got.reserve0, expected.reserve0, "reserve0");
        assertEq(got.reserve1, expected.reserve1, "reserve1");
        assertGt(got.firstCollect, 0, "the first collect pays the fillTick's proceeds");
        assertGt(got.secondCollect, 0, "the second collect pays the swap's proceeds");
    }

    function _setModel(ICapacityModel model) internal {
        factory.setCapacityModel(address(model), _pairs());
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _grid() internal view returns (TickGrid grid_) {
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = _view().getTickGrid();
        grid_ = TickGrid.wrap(
            uint128(rangeSize) << 112 | uint128(uint24(maxTick)) << 88 | uint128(uint24(minTick)) << 64
                | uint128(lnBase)
        );
    }
}
