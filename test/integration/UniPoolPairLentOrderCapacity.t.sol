// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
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
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairLentOrderCapacityTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal stranger = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = p;
    }

    function _place(address who, bool inputIsToken0, uint128 amount, int24 tick, bool wantsLent)
        internal
        returns (uint256 orderId)
    {
        MockERC20 t = inputIsToken0 ? token0 : token1;
        t.mint(who, amount);
        vm.startPrank(who);
        t.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(inputIsToken0, tick, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
    }

    function _placeVerdict(bool inputIsToken0, int24 tick, uint128 amount, bool wantsLent)
        internal
        returns (bool ok_, bytes4 selector_)
    {
        MockERC20 t = inputIsToken0 ? token0 : token1;
        uint256 snap = vm.snapshotState();
        t.mint(maker, amount);
        vm.startPrank(maker);
        t.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, amount, wantsLent, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            ok_ = true;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _assertStraddlesTheSpot(bool inputIsToken0, int24 restingTick, int24 crossedTick) internal {
        (bool restingOk,) = _placeVerdict(inputIsToken0, restingTick, 1e18, false);
        (bool crossedOk, bytes4 crossedSelector) = _placeVerdict(inputIsToken0, crossedTick, 1e18, false);
        assertTrue(restingOk, "setup: the resting tick refuses a non-lent wall");
        assertFalse(crossedOk, "setup: the crossed tick takes a non-lent wall");
        assertEq(crossedSelector, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector, "setup: not a crossing refusal");
    }

    function test_createPairWithConfig_seedsDefaultLentOrderFactor() public view {
        assertEq(pair.getLentOrderFactor(), FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS, "factor seeded");
        (uint32 tickBps, uint32 rangeBps) = pair.getMaxLentOrderPerTickAndRange();
        assertEq(tickBps, DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, "effective tick ratio == borrow tick ratio at 1x");
        assertEq(
            rangeBps,
            DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
            "effective range ratio == borrow range ratio at 1x"
        );
    }

    function test_placeOrder_lentBlockedBeyondTickCapacityNonLentUnaffected() public {
        (uint256 availTick, uint256 availRange) = pair.getAvailableLentOrder(67, true);
        assertGt(availTick, 0, "fresh pair has tick capacity");
        assertLt(availTick, availRange, "tick leg binds before the range leg at defaults");

        uint128 oversized = uint128(availTick + 1e18);
        token0.mint(maker, uint256(oversized) * 2);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, int16(67), oversized, availTick
            )
        );
        pair.placeOrderTracked(true, 67, oversized, true, address(0));
        pair.placeOrderTracked(true, 67, oversized, false, address(0));
        vm.stopPrank();
    }

    function test_placeOrder_nettingAccumulatesAndCancelRestores() public {
        (uint256 availBefore,) = pair.getAvailableLentOrder(67, true);
        uint128 first = uint128(availBefore * 3 / 4);
        uint256 orderId = _place(maker, true, first, 67, true);

        (uint256 availAfter,) = pair.getAvailableLentOrder(67, true);
        assertApproxEqAbs(availAfter, availBefore - first, 2, "netting subtracts the resting lent principal");

        token0.mint(maker, first);
        vm.startPrank(maker);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, int16(67), first, availAfter
            )
        );
        pair.placeOrderTracked(true, 67, first, true, address(0));
        vm.stopPrank();

        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        (uint256 availRestored,) = pair.getAvailableLentOrder(67, true);
        assertApproxEqAbs(availRestored, availBefore, 2, "cancel releases the netted capacity");
        _place(maker, true, first, 67, true);
    }

    function test_placeOrder_rangeLegBindsAcrossTicks() public {
        for (int24 tick = 68; tick >= 61; tick--) {
            if (tick == 64) continue;
            (uint256 availTick, uint256 availRange) = pair.getAvailableLentOrder(tick, true);
            uint256 chunk = FixedPointMathLib.min(availTick, availRange);
            if (chunk < 1e18) break;
            _place(maker, true, uint128(chunk), tick, true);
        }
        (uint256 endTick, uint256 endRange) = pair.getAvailableLentOrder(64, true);
        assertLt(endRange, 1e18, "the range leg is exhausted by accumulation across its ticks");
        assertGt(endTick, 1e18, "an untouched tick still has tick-leg headroom");

        token0.mint(maker, 1e18);
        vm.startPrank(maker);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, int16(64), uint128(1e18), endRange
            )
        );
        pair.placeOrderTracked(true, 64, 1e18, true, address(0));
        vm.stopPrank();
    }

    function test_placeOrder_token1GridGatedSymmetrically() public {
        (uint256 availTick,) = pair.getAvailableLentOrder(72, false);
        assertGt(availTick, 0, "token1 grid has capacity above spot");
        uint128 oversized = uint128(availTick + 1e18);
        token1.mint(maker, uint256(oversized) * 2);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, false, int16(72), oversized, availTick
            )
        );
        pair.placeOrderTracked(false, 72, oversized, true, address(0));
        pair.placeOrderTracked(false, 72, oversized, false, address(0));
        vm.stopPrank();
    }

    function test_setLentOrderFactor_boundsEventsAndAccessControl() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidLentOrderFactor.selector);
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS + 1, _pairs());

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidLentOrderFactor.selector);
        factory.setLentOrderFactor(type(uint32).max, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setLentOrderFactor(10_000, new IUniPoolPair[](0));

        vm.prank(stranger);
        vm.expectRevert();
        factory.setLentOrderFactor(10_000, _pairs());

        vm.prank(stranger);
        vm.expectRevert();
        pair.setLentOrderFactor(10_000);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LentOrderFactorUpdated(20_000);
        factory.setLentOrderFactor(20_000, _pairs());
        assertEq(pair.getLentOrderFactor(), 20_000, "factor updated");
        (uint32 tickBps, uint32 rangeBps) = pair.getMaxLentOrderPerTickAndRange();
        assertEq(tickBps, uint32(2) * DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, "2x factor doubles the tick ratio");
        assertEq(
            rangeBps, uint32(2) * DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, "2x factor doubles the range ratio"
        );

        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, _pairs());
        assertEq(pair.getLentOrderFactor(), FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, "the cap itself is admitted");
    }

    function test_setLentOrderFactor_zeroBlocksLentPlacementNonLentUnaffected() public {
        factory.setLentOrderFactor(0, _pairs());

        (uint32 tickBps, uint32 rangeBps) = pair.getMaxLentOrderPerTickAndRange();
        assertEq(tickBps, 0, "zero factor reads a zero tick ratio");
        assertEq(rangeBps, 0, "zero factor reads a zero range ratio");
        (uint256 availTick, uint256 availRange) = pair.getAvailableLentOrder(67, true);
        assertEq(availTick, 0, "zero factor admits nothing on the tick");
        assertEq(availRange, 0, "zero factor admits nothing in the range");

        token0.mint(maker, 2e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, int16(67), uint128(1e18), uint256(0)
            )
        );
        pair.placeOrderTracked(true, 67, 1e18, true, address(0));
        pair.placeOrderTracked(true, 67, 1e18, false, address(0));
        vm.stopPrank();
    }

    function test_setLentOrderFactor_maxScalesCapacityWithoutLiftingTheGate() public {
        (uint256 availDefault,) = pair.getAvailableLentOrder(67, true);

        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, _pairs());
        (uint32 tickBps,) = pair.getMaxLentOrderPerTickAndRange();
        assertEq(
            tickBps,
            uint32(
                uint256(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS) * DefaultPairConfig.MAX_BORROW_PER_TICK_BPS / 10_000
            ),
            "the cap scales the base tick shape"
        );

        (uint256 availMax, uint256 availMaxRange) = pair.getAvailableLentOrder(67, true);
        assertLt(availMax, type(uint256).max, "the largest factor still binds");
        assertLt(availMaxRange, type(uint256).max, "the range leg still binds");
        assertApproxEqRel(availMax, availDefault * 10, 0.01e18, "10x factor admits 10x the principal");
    }

    function test_getAvailableLentOrder_readsZeroOnTheCrossedTickRightAtTheSpotOnEachGrid() public {
        _assertStraddlesTheSpot(true, 69, 70);
        _assertStraddlesTheSpot(false, 70, 69);

        (uint256 sell0Resting, uint256 sell0RestingRange) = pair.getAvailableLentOrder(69, true);
        (uint256 sell0Crossed, uint256 sell0CrossedRange) = pair.getAvailableLentOrder(70, true);
        (uint256 sell1Resting, uint256 sell1RestingRange) = pair.getAvailableLentOrder(70, false);
        (uint256 sell1Crossed, uint256 sell1CrossedRange) = pair.getAvailableLentOrder(69, false);

        assertEq(sell0Crossed, 0, "token0 sell: the tick leg quotes the crossed tick");
        assertEq(sell1Crossed, 0, "token1 sell: the tick leg quotes the crossed tick");
        assertGt(sell0CrossedRange, 0, "token0 sell: the range leg stopped pricing the crossed tick's range");
        assertGt(sell1CrossedRange, 0, "token1 sell: the range leg stopped pricing the crossed tick's range");
        assertGt(sell0Resting, 0, "token0 sell: the resting tick quotes nothing");
        assertGt(sell1Resting, 0, "token1 sell: the resting tick quotes nothing");

        (bool sell0Ok,) = _placeVerdict(true, 69, uint128(FixedPointMathLib.min(sell0Resting, sell0RestingRange)), true);
        (bool sell1Ok,) =
            _placeVerdict(false, 70, uint128(FixedPointMathLib.min(sell1Resting, sell1RestingRange)), true);
        assertTrue(sell0Ok, "token0 sell: placeOrder refused the quote on the resting tick");
        assertTrue(sell1Ok, "token1 sell: placeOrder refused the quote on the resting tick");
    }

    function test_getAvailableLentOrder_zeroFactorReadsZeroOnBothSidesOfTheSpot() public {
        _assertStraddlesTheSpot(true, 69, 70);
        _assertStraddlesTheSpot(false, 70, 69);
        factory.setLentOrderFactor(0, _pairs());

        for (int24 tick = 69; tick <= 70; ++tick) {
            (uint256 sell0Tick, uint256 sell0Range) = pair.getAvailableLentOrder(tick, true);
            (uint256 sell1Tick, uint256 sell1Range) = pair.getAvailableLentOrder(tick, false);
            assertEq(sell0Tick, 0, "zero factor: token0 sell tick leg");
            assertEq(sell0Range, 0, "zero factor: token0 sell range leg");
            assertEq(sell1Tick, 0, "zero factor: token1 sell tick leg");
            assertEq(sell1Range, 0, "zero factor: token1 sell range leg");
        }

        (, bytes4 sell0Resting) = _placeVerdict(true, 69, 1e18, true);
        (, bytes4 sell0Crossed) = _placeVerdict(true, 70, 1e18, true);
        (, bytes4 sell1Resting) = _placeVerdict(false, 70, 1e18, true);
        (, bytes4 sell1Crossed) = _placeVerdict(false, 69, 1e18, true);
        assertEq(sell0Resting, IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, "token0 sell resting verdict");
        assertEq(sell0Crossed, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector, "token0 sell crossed verdict");
        assertEq(sell1Resting, IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, "token1 sell resting verdict");
        assertEq(sell1Crossed, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector, "token1 sell crossed verdict");
    }

    function test_getMaxLentOrderPerTickAndRange_zeroRatiosAgreeWithAvailability() public {
        factory.setMaxBorrowPerTickAndRange(0, 0, _pairs());

        assertEq(pair.getLentOrderFactor(), FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS, "factor still nonzero");
        (uint32 tickBps, uint32 rangeBps) = pair.getMaxLentOrderPerTickAndRange();
        assertEq(tickBps, 0, "a zero base shape reads a zero tick ratio");
        assertEq(rangeBps, 0, "a zero base shape reads a zero range ratio");
        (uint256 availTick, uint256 availRange) = pair.getAvailableLentOrder(67, true);
        assertEq(availTick, 0, "a zero ratio admits nothing on the tick");
        assertEq(availRange, 0, "a zero ratio admits nothing in the range");
    }

    function test_setLentOrderFactor_zeroNeverBlocksExit() public {
        (uint256 avail,) = pair.getAvailableLentOrder(67, true);
        uint256 orderId = _place(maker, true, uint128(avail / 2), 67, true);

        factory.setLentOrderFactor(0, _pairs());
        (uint256 availBlocked,) = pair.getAvailableLentOrder(67, true);
        assertEq(availBlocked, 0, "the kill switch admits nothing");

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertGt(cancelled, 0, "cancel pays out under the kill switch (placement-only envelope)");
    }

    function test_setMaxBorrowPerTickAndRange_scalesOrderGate() public {
        (uint256 availBefore,) = pair.getAvailableLentOrder(67, true);
        factory.setMaxBorrowPerTickAndRange(
            DefaultPairConfig.MAX_BORROW_PER_TICK_BPS / 2, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS / 2, _pairs()
        );
        (uint256 availAfter,) = pair.getAvailableLentOrder(67, true);
        assertApproxEqAbs(availAfter, availBefore / 2, 2, "halving the borrow tick shape halves order admission");
    }

    function test_gateIsPlacementOnly_shrinkNeverBlocksExit() public {
        (uint256 avail,) = pair.getAvailableLentOrder(67, true);
        uint256 orderId = _place(maker, true, uint128(avail / 2), 67, true);

        factory.setLentOrderFactor(1, _pairs());
        (uint256 availShrunk,) = pair.getAvailableLentOrder(67, true);
        assertEq(availShrunk, 0, "resting principal exceeds the shrunken shape");

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertGt(cancelled, 0, "cancel pays out under a shrunken gate (placement-only envelope)");
    }

    /// The ceiling is not an order tick: `[MIN_TICK, MAX_TICK)` is the ONE tick domain, shared by orders and borrow
    /// liquidation ticks. Both placement flavours and the capacity view give the same typed domain verdict there,
    /// and the top interior tick still rests (non-lent) / is priced (lent) as before.
    function test_placeOrder_rejectsTheCeilingTickForLentAndNonLent() public {
        token1.mint(stranger, 2e18);
        vm.startPrank(stranger);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrderTracked(false, OnePercentGrid.MAX_TICK, 1e18, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrderTracked(false, OnePercentGrid.MAX_TICK, 1e18, true, address(0));
        vm.stopPrank();

        uint256 topInteriorId = _place(maker, false, 1e18, OnePercentGrid.MAX_TICK - 1, false);
        assertGt(topInteriorId, 0, "the top interior tick still admits a resting wall");
    }

    function test_getAvailableLentOrder_rejectsOutsideTheOrderTickDomain() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.getAvailableLentOrder(OnePercentGrid.MAX_TICK, false);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.getAvailableLentOrder(OnePercentGrid.MAX_TICK + 1, false);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.getAvailableLentOrder(OnePercentGrid.MIN_TICK - 1, false);
        // the top interior tick is priced, not rejected: the same verdict placement gives one tick below the ceiling
        (uint256 availTick, uint256 availRange) = pair.getAvailableLentOrder(OnePercentGrid.MAX_TICK - 1, false);
        availTick;
        availRange;
    }
}
