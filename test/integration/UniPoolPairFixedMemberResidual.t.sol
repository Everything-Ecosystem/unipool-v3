// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, console2 } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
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
import { MockERC20Dec6 } from "./UniPoolPairFillTick.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairFixedMemberResidualTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal makerA = address(0x1A4E);
    address internal makerB = address(0x1B4E);
    address internal taker = address(0xB0B);

    MockERC20Dec6 internal token0;
    MockERC20Dec6 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function setUp() public {
        MockERC20Dec6 a = new MockERC20Dec6();
        MockERC20Dec6 b = new MockERC20Dec6();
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
        token0.mint(owner, 2_000_000e6);
        token1.mint(owner, 1_000_000e6);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e6, 1_000_000e6, lp);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(pairs);
        factory.setDynamicFee(0, 1e16, pairs);
        factory.setMinTokenAmount(false, 1000, pairs);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, uint128 amount, int24 tick) internal returns (uint256 id) {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(false, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _exit(address who, uint256 id) internal returns (uint256 recovered) {
        uint256 before0 = token0.balanceOf(who);
        uint256 before1 = token1.balanceOf(who);
        vm.startPrank(who);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch { }
        try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch { }
        vm.stopPrank();
        recovered = (token0.balanceOf(who) - before0) + (token1.balanceOf(who) - before1);
    }

    function _fill(uint128 amountIn, int24 tick) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) { }
            catch { }
        vm.stopPrank();
    }

    function _twoMinimumWall() internal returns (int24 tick_, uint256 idA_, uint256 idB_) {
        tick_ = _spotTick() + 5;
        idA_ = _place(makerA, 1000, tick_);
        idB_ = _place(makerB, 1000, tick_);
        assertEq(pair.ledger1().orderBalance, 2000, "both minimum-size makers rest in the same bucket");
    }

    function test_fillTick_partialFillLeavesEveryMemberAResting() public {
        (int24 tick,,) = _twoMinimumWall();
        _fill(3000, tick);

        ExecBucket memory bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        uint256 bucketResting = ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor);
        uint256 memberResting =
            ExecMath._memberResting(1000, ExecMath._fullFactor(), bucket.scale, bucket.remainingFactor);

        assertGt(bucketResting, 0, "the partial fill left the wall resting");
        assertEq(memberResting * 2, bucketResting, "the members' resting sums to the bucket's resting");
    }

    function test_cancelOrder_partialFillStrandsNoPrincipalWithoutAnOwner() public {
        (int24 tick, uint256 idA, uint256 idB) = _twoMinimumWall();
        _fill(3000, tick);

        uint256 recoveredA = _exit(makerA, idA);
        uint256 recoveredB = _exit(makerB, idB);

        assertGt(recoveredA, 0, "the first maker out is paid");
        assertGt(recoveredB, 0, "the second maker out is paid too");
        assertEq(pair.ledger1().orderBalance, 0, "no principal is left in escrow without an owner");
    }

    function test_fillTick_minSizeJoinerCannotPinADeepWall() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(false, 1000, pairs);

        int24 tick = _spotTick() + 5;
        uint256 idA = _place(makerA, 1_000_000_000, tick);
        _place(makerB, 1000, tick);

        _fill(200_000_000, tick);

        ExecBucket memory bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertGt(bucket.remainingFactor, 0, "the wall survives");
        assertLt(bucket.remainingFactor, ExecMath._fullFactor(), "and the partial fill landed");
        assertGt(_exit(makerA, idA), 0, "the deep maker is paid");
    }

    function _setFloor(uint128 floor) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(false, floor, pairs);
    }

    function test_fillTick_atTheRawFloorOneFillWithholdsOnlyThePlacementMinimum() public {
        _setFloor(uint128(FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS));

        int24 tick = _spotTick() + 5;
        uint128 wall = 1e12;
        _place(makerA, wall, tick);
        assertEq(pair.ledger1().orderBalance, wall, "the whole wall rests");

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _fill(uint128((uint256(wall) - 1) * b / 1e18), tick);

        uint256 withheld = pair.ledger1().orderBalance;
        console2.log("wall", wall);
        console2.log("withheld by the floor", withheld);
        console2.log("filled in one fill", uint256(wall) - withheld);
        console2.log("fillable ppm", (uint256(wall) - withheld) * 1_000_000 / wall);

        assertGt(withheld, 0, "the fill is partial, not a whole-bucket consume");
        assertEq(withheld, FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS, "a 1e12 wall withholds only the minimum");
        assertEq(uint256(wall) - withheld, 1e12 - 1000, "one fill takes all of the wall but the minimum");
        ExecBucket memory bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertEq(bucket.scale, 1, "the fill under the rescale floor rescaled the bucket");
        assertEq(
            ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor),
            withheld,
            "the bucket reads its escrow"
        );
    }

    function test_fillTick_atTheRawFloorHalfAndDeepAndWholeAllFill() public {
        _setFloor(uint128(FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS));
        uint128 wall = 1e12;

        uint256 half = _fillFreshWall(wall, 2, 1);
        uint256 deep = _fillFreshWall(wall, 1000, 999);
        uint256 whole = _fillFreshWall(wall, 1, 1);

        console2.log("half fill out", half);
        console2.log("99.9% fill out", deep);
        console2.log("whole fill out", whole);

        assertApproxEqAbs(half, uint256(wall) / 2, 2, "half the wall fills");
        assertApproxEqAbs(deep, uint256(wall) * 999 / 1000, 2, "99.9% of the wall fills");
        assertEq(whole, wall, "the whole wall fills");
    }

    /// @param wall The wall size to rest on a fresh tick.
    /// @param den The requested fraction's denominator.
    /// @param num The requested fraction's numerator.
    /// @return out_ The taker's token1 output.
    function _fillFreshWall(uint128 wall, uint256 den, uint256 num) internal returns (uint256 out_) {
        int24 tick = _spotTick() + 5;
        uint256 id = _place(makerA, wall, tick);
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint256 before = token1.balanceOf(taker);
        _fill(uint128(uint256(wall) * num / den * b / 1e18 + 2), tick);
        out_ = token1.balanceOf(taker) - before;
        _exit(makerA, id);
    }

    function test_fillTick_wholeWallStillFillsAndPaysBothMakers() public {
        (int24 tick, uint256 idA, uint256 idB) = _twoMinimumWall();
        _fill(5000, tick);

        assertEq(pair.ledger1().orderBalance, 0, "the whole wall was consumed");
        assertGt(_exit(makerA, idA), 0, "the first maker collects its fill");
        assertGt(_exit(makerB, idB), 0, "the second maker collects its fill");
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
