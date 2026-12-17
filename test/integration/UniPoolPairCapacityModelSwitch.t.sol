// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolCapacityModelCurve } from "../../src/models/UniPoolCapacityModelCurve.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockCapacityModelZero } from "./UniPoolPairCapacityModel.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairCapacityModelSwitchTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant GAS_DELTA_BUDGET = 200_000;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);
    address internal maker = address(0x3A4E);

    MockERC20 internal token0;
    MockERC20 internal token1;
    MockERC20 internal tokenC;

    UniPoolFactory internal factory;
    UniPoolPair internal pairA;
    UniPoolPair internal pairB;

    UniPoolCapacityModelCurve internal curve;
    UniPoolCapacityModelCurve internal otherCurve;
    MockCapacityModelZero internal zero;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        tokenC = new MockERC20("Mock C", "MCKC");
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
        token0.mint(owner, 6_000_000e18);
        token1.mint(owner, 1_500_000e18);
        tokenC.mint(owner, 1_500_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        tokenC.approve(address(factory), type(uint256).max);
        (IUniPoolPair pa,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        (IUniPoolPair pb,) =
            createOpenPair(factory, address(token0), address(tokenC), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pairA = UniPoolPair(address(pa));
        pairB = UniPoolPair(address(pb));
        curve = deployUniPoolCapacityModelCurve();
        otherCurve = deployUniPoolCapacityModelCurve();
        zero = new MockCapacityModelZero();
    }

    function _setModel(UniPoolPair pair, ICapacityModel model) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setCapacityModel(address(model), pairs);
    }

    function _modelOf(UniPoolPair pair) internal view returns (address) {
        return address(IUniPoolPair(address(pair)).getCapacityModel());
    }

    function _liqTick(UniPoolPair pair, bool isToken0, int16 margin) internal returns (int24 liqTick) {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 m = isToken0 ? p.getInterestMultiplier0() : p.getInterestMultiplier1();
        uint256 yieldAcc = p.previewYieldAccumulator(isToken0);
        liqTick = p.calcTickAtPrice(price, m, yieldAcc, true) + p.getTickBuffer() + margin;
    }

    function _orderSpotTick(UniPoolPair pair) internal view returns (int24 tick) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        tick = IUniPoolPair(address(pair)).calcTickAtPrice((r0 * WAD) / r1, RAY, RAY, false);
    }

    function _borrowParams(UniPoolPair pair, bool isToken0, uint128 amount, int24 liqTick)
        internal
        returns (BorrowParams memory bp)
    {
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        bp = BorrowParams({ isToken0: isToken0, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        MockERC20 collateral = isToken0 ? (address(pair) == address(pairA) ? token1 : tokenC) : token0;
        collateral.mint(borrower, 100_000_000e18);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
    }

    function _placeOrder(UniPoolPair pair, bool inputIsToken0, int24 tick, uint128 amount, bool wantsLent)
        internal
        returns (uint256 orderId)
    {
        MockERC20 input = inputIsToken0 ? token0 : (address(pair) == address(pairA) ? token1 : tokenC);
        input.mint(maker, amount);
        vm.startPrank(maker);
        input.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(inputIsToken0, tick, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _previewBorrow(UniPoolPair pair, ICapacityModel model, int24 tick, bool isToken0)
        internal
        returns (uint256 onTick, uint256 inRange)
    {
        address before = _modelOf(pair);
        _setModel(pair, model);
        (onTick, inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, isToken0);
        _setModel(pair, ICapacityModel(before));
    }

    function _previewOrder(UniPoolPair pair, ICapacityModel model, int24 tick, bool inputIsToken0)
        internal
        returns (uint256 onTick, uint256 inRange)
    {
        address before = _modelOf(pair);
        _setModel(pair, model);
        (onTick, inRange) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, inputIsToken0);
        _setModel(pair, ICapacityModel(before));
    }

    function test_initialize_deploysTheCurveModelAsTheDefault() public view {
        assertEq(factory.getCapacityModel().codehash, address(curve).codehash, "the factory default is a Curve model");
        assertEq(_modelOf(pairA), factory.getCapacityModel(), "a new pair starts on the factory default");
    }

    function test_setCapacityModel_eachPairSetIndividually() public {
        address factoryDefault = factory.getCapacityModel();
        assertEq(_modelOf(pairA), factoryDefault);
        assertEq(_modelOf(pairB), factoryDefault);

        _setModel(pairA, curve);
        assertEq(_modelOf(pairA), address(curve), "pair A follows its own update");
        assertEq(_modelOf(pairB), factoryDefault, "pair B is untouched");
        assertEq(factory.getCapacityModel(), factoryDefault, "the factory default is untouched");

        _setModel(pairB, otherCurve);
        assertEq(_modelOf(pairA), address(curve));
        assertEq(_modelOf(pairB), address(otherCurve));

        IUniPoolPair[] memory both = new IUniPoolPair[](2);
        both[0] = IUniPoolPair(address(pairA));
        both[1] = IUniPoolPair(address(pairB));
        factory.setCapacityModel(address(curve), both);
        assertEq(_modelOf(pairA), address(curve));
        assertEq(_modelOf(pairB), address(curve));

        _setModel(pairA, otherCurve);
        assertEq(_modelOf(pairA), address(otherCurve), "A moves to the other model");
        assertEq(_modelOf(pairB), address(curve), "B keeps Curve");

        factory.setCapacityModel(address(curve), new IUniPoolPair[](0));
        assertEq(factory.getCapacityModel(), address(curve), "empty list sets the factory default only");
        assertEq(_modelOf(pairA), address(otherCurve), "existing pairs are untouched by the default");

        MockERC20 d = new MockERC20("Mock D", "MCKD");
        d.mint(owner, 1_000_000e18);
        d.approve(address(factory), type(uint256).max);
        (IUniPoolPair pairD,) =
            createOpenPair(factory, address(token0), address(d), 10_000, 1_000_000e18, 1_000_000e18, lp);
        assertEq(address(pairD.getCapacityModel()), address(curve), "a new pair picks up the Curve default");
    }

    function _assertCurveBorrowOnLivePair(bool isToken0) internal {
        int24 liqTick = _liqTick(pairA, isToken0, 7);
        (uint256 curveTick, uint256 curveRange) = _previewBorrow(pairA, curve, liqTick, isToken0);
        assertGt(curveTick, 0, "the fixture admits borrows near spot (tick)");
        assertGt(curveRange, 0, "the fixture admits borrows near spot (range)");

        _setModel(pairA, curve);
        uint128 amount = uint128(curveTick < curveRange ? curveTick : curveRange);
        BorrowParams memory bp = _borrowParams(pairA, isToken0, amount, liqTick);
        vm.prank(borrower);
        (LoanId loanId,) = pairA.borrowTracked(bp);
        assertEq(IUniPoolPair(address(pairA)).getLoan(loanId).amount, amount, "borrow at the curve capacity succeeds");

        (uint256 onTickAfter,) = IUniPoolPair(address(pairA)).getAvailableBorrow(liqTick, isToken0);
        assertEq(onTickAfter, curveTick - amount, "the curve leg nets the same-block borrow 1:1");

        BorrowParams memory bpOver = _borrowParams(pairA, isToken0, 1, liqTick);
        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, isToken0, liqTick, uint256(1), onTickAfter
            )
        );
        pairA.borrow(bpOver);
    }

    function test_borrow_curveModelOnLivePair_token0() public {
        _assertCurveBorrowOnLivePair(true);
    }

    function test_borrow_curveModelOnLivePair_token1() public {
        _assertCurveBorrowOnLivePair(false);
    }

    function _assertCurveLentOrderOnLivePair(bool inputIsToken0, int24 tick) internal {
        (uint256 curveTick, uint256 curveRange) = _previewOrder(pairA, curve, tick, inputIsToken0);
        assertGt(curveTick, 0, "the fixture admits lent orders (order tick)");
        assertGt(curveRange, 0, "the fixture admits lent orders (order range)");

        _setModel(pairA, curve);
        uint128 amount = uint128(curveTick < curveRange ? curveTick : curveRange);
        _placeOrder(pairA, inputIsToken0, tick, amount, true);
        (uint256 onTickAfter,) = IUniPoolPair(address(pairA)).getAvailableLentOrder(tick, inputIsToken0);
        assertEq(onTickAfter, curveTick - amount, "the curve order leg nets the resting lent principal 1:1");

        MockERC20 input = inputIsToken0 ? token0 : token1;
        input.mint(maker, 2 * uint256(amount));
        vm.startPrank(maker);
        input.approve(address(pairA), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, inputIsToken0, tick, amount, onTickAfter
            )
        );
        pairA.placeOrderTracked(inputIsToken0, tick, amount, true, address(0));
        pairA.placeOrderTracked(inputIsToken0, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function test_placeOrder_curveModelOnLivePair_token0Sell() public {
        _assertCurveLentOrderOnLivePair(true, _orderSpotTick(pairA) - 9);
    }

    function test_placeOrder_curveModelOnLivePair_token1Sell() public {
        _assertCurveLentOrderOnLivePair(false, _orderSpotTick(pairA) + 9);
    }

    function test_switch_modelsAreStatelessAndImmediate() public {
        _setModel(pairA, curve);
        int24 liqTick = _liqTick(pairA, true, 7);
        (uint256 curveTick, uint256 curveRange) = IUniPoolPair(address(pairA)).getAvailableBorrow(liqTick, true);
        assertGt(curveTick, 0);
        _setModel(pairA, zero);
        (uint256 zeroTick, uint256 zeroRange) = IUniPoolPair(address(pairA)).getAvailableBorrow(liqTick, true);
        assertEq(zeroTick, 0, "the switch takes effect at once (tick)");
        assertEq(zeroRange, 0, "the switch takes effect at once (range)");
        _setModel(pairA, curve);
        (uint256 backTick, uint256 backRange) = IUniPoolPair(address(pairA)).getAvailableBorrow(liqTick, true);
        assertEq(backTick, curveTick, "switching back restores the previous preview exactly");
        assertEq(backRange, curveRange);
        assertEq(_modelOf(pairB), factory.getCapacityModel(), "pair B never moved");
    }

    function test_borrow_curveModelFailsClosedWithTypedRevert() public {
        _setModel(pairA, curve);
        int24 farTick = OnePercentGrid.MAX_TICK - 1;
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pairA)).getAvailableBorrow(farTick, true);
        assertEq(onTick, 0, "an unreachable price fails closed on the live pair");
        assertEq(inRange, 0);

        BorrowParams memory bp = _borrowParams(pairA, true, 1e18, farTick);
        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, farTick, uint256(1e18), uint256(0)
            )
        );
        pairA.borrow(bp);
    }

    function _borrowGas(bool isToken0, ICapacityModel model) internal returns (uint256 used) {
        int24 liqTick = _liqTick(pairA, isToken0, 7);
        BorrowParams memory bp = _borrowParams(pairA, isToken0, 1000e18, liqTick);
        uint256 snap = vm.snapshotState();
        _setModel(pairA, model);
        vm.prank(borrower);
        uint256 g0 = gasleft();
        pairA.borrowTracked(bp);
        used = g0 - gasleft();
        vm.revertToState(snap);
    }

    function _placeOrderGas(bool inputIsToken0, bool wantsLent, ICapacityModel model) internal returns (uint256 used) {
        int24 tick = inputIsToken0 ? _orderSpotTick(pairA) - 9 : _orderSpotTick(pairA) + 9;
        MockERC20 input = inputIsToken0 ? token0 : token1;
        input.mint(maker, 1000e18);
        vm.prank(maker);
        input.approve(address(pairA), type(uint256).max);
        uint256 snap = vm.snapshotState();
        _setModel(pairA, model);
        vm.prank(maker);
        uint256 g0 = gasleft();
        pairA.placeOrderTracked(inputIsToken0, tick, 1000e18, wantsLent, address(0));
        used = g0 - gasleft();
        vm.revertToState(snap);
    }

    function _cancelOrderGas(ICapacityModel model) internal returns (uint256 used) {
        int24 tick = _orderSpotTick(pairA) - 9;
        uint256 snap = vm.snapshotState();
        uint256 orderId = _placeOrder(pairA, true, tick, 1000e18, true);
        _setModel(pairA, model);
        vm.prank(maker);
        uint256 g0 = gasleft();
        pairA.cancelOrder(orderId, 0, false, address(0));
        used = g0 - gasleft();
        vm.revertToState(snap);
    }

    function test_gas_borrowToken0_curve() public {
        console2.log("GAS borrow token0 curve:", _borrowGas(true, curve));
    }

    function test_gas_borrowToken1_curve() public {
        console2.log("GAS borrow token1 curve:", _borrowGas(false, curve));
    }

    function test_gas_lentOrderToken0_curve() public {
        console2.log("GAS lent order token0 curve:", _placeOrderGas(true, true, curve));
    }

    function test_gas_lentOrderToken1_curve() public {
        console2.log("GAS lent order token1 curve:", _placeOrderGas(false, true, curve));
    }

    function test_gas_nonLentOrder_curve() public {
        console2.log("GAS non-lent order curve:", _placeOrderGas(true, false, curve));
    }

    function test_gas_cancelOrder_curve() public {
        console2.log("GAS cancel order curve:", _cancelOrderGas(curve));
    }
}
