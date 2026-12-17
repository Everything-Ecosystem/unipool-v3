// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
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
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairWallConversionDecimalsTest is Test {
    uint256 internal constant RAY = 1e27;
    int16 internal constant WALL_TICK = 804;
    int16 internal constant BID_TICK = 796;
    int16 internal constant DUST_TICK = -763;
    int16 internal constant ASK_TICK = -755;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal attacker = address(0xBAD);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
    }

    function _deploySixEighteen(uint128 genesis0, uint128 genesis1) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(6);
        token1.setDecimals(18);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        vm.prank(address(factory));
        p.setFees(0, 0, 0, 0);
    }

    function _deployUsdcWeth() internal {
        _deploySixEighteen(3_000_000e6, 1000e18);
    }

    function _deployUsdcCheapToken() internal {
        _deploySixEighteen(1_000_000e6, 2_000_000_000e18);
    }

    function _place(address who, bool isToken0, int16 tick, uint128 amount) internal returns (uint256 id_) {
        DecimalMockERC20 token = isToken0 ? token0 : token1;
        token.mint(who, amount);
        vm.startPrank(who);
        token.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(isToken0, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _placeSliced(address who, bool isToken0, int16 tick, uint128 amount, uint128 keep) internal {
        uint256 id = _place(who, isToken0, tick, amount);
        vm.prank(who);
        pair.cancelOrder(id, amount - keep, false, address(0));
    }

    function _resting(bool isToken0, int16 tick) internal view returns (uint256 resting_) {
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(tick, isToken0);
        resting_ = bucket.orderFixedNorm * bucket.remainingFactor / RAY;
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal {
        DecimalMockERC20 tokenIn = isToken0Out ? token1 : token0;
        tokenIn.mint(taker, amountIn);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    function _sellToken1Below(uint256 target) internal {
        for (uint256 i; i < 80 && pair.spotWad() >= target; ++i) {
            _swap(true, 50e18);
        }
        assertLt(pair.spotWad(), target, "spot crossed");
    }

    function _sellToken0Above(uint256 target) internal {
        for (uint256 i; i < 80 && pair.spotWad() <= target; ++i) {
            _swap(false, 25_000e6);
        }
        assertGt(pair.spotWad(), target, "spot crossed");
    }

    function test_placeOrder_admitsSixDecimalMinimumOrderWorthNonzeroOutput() public {
        _deployUsdcWeth();
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 id = _place(maker, true, WALL_TICK, min0);
        assertEq(IUniPoolPair(address(pair)).getOrder(id).inputAmount, min0);
    }

    function test_swap_fillsSixDecimalWallSlicedToTheMinimum() public {
        _deployUsdcWeth();
        _placeSliced(maker, true, WALL_TICK, 3000, 1000);
        assertEq(_resting(true, WALL_TICK), 1000);
        _sellToken1Below(TickMath._calcPriceAtTick(WALL_TICK, OnePercentGrid.GRID));
        assertEq(_resting(true, WALL_TICK), 0);
    }

    function test_swap_slicedSixDecimalWallsDoNotStarveADeeperBid() public {
        _deployUsdcWeth();
        _place(maker, true, BID_TICK, 10_000e6);
        for (uint256 i; i < 8; ++i) {
            _placeSliced(attacker, true, int16(int256(BID_TICK) + 1 + int256(i)), 3000, 1000);
        }
        _sellToken1Below(TickMath._calcPriceAtTick(BID_TICK, OnePercentGrid.GRID));
        _swap(true, 50e18);
        assertEq(_resting(true, BID_TICK), 0);
    }

    function test_fillTick_paysSixDecimalMakerTheSingleFloorValue() public {
        _deployUsdcWeth();
        uint256 id = _place(maker, true, WALL_TICK, 2_000_000);
        token1.mint(taker, 1e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: WALL_TICK, amountIn: 1e18, amountOut: 0, to: taker }));
        vm.stopPrank();
        vm.prank(maker);
        pair.collectOrder(id, address(0));
        assertEq(
            token1.balanceOf(maker),
            uint256(2_000_000) * 1e12 * 1e18 / TickMath._calcPriceAtTick(WALL_TICK, OnePercentGrid.GRID)
        );
    }

    function test_swap_releasesTheSlotsOfWallsWorthLessThanOneRawUnit() public {
        _deployUsdcCheapToken();
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _place(maker, false, ASK_TICK, 1_000_000e18);
        for (uint256 i; i < 8; ++i) {
            _placeSliced(attacker, false, int16(int256(DUST_TICK) + int256(i)), 3 * min1, min1);
        }
        uint256 askBefore = _resting(false, ASK_TICK);
        _sellToken0Above(TickMath._calcPriceAtTick(ASK_TICK, OnePercentGrid.GRID));
        _swap(false, 1000e6);
        assertLt(_resting(false, ASK_TICK), askBefore);
        for (uint256 i; i < 8; ++i) {
            assertEq(_resting(false, int16(int256(DUST_TICK) + int256(i))), min1);
        }
        uint256 dustId = IUniPoolPair(address(pair)).getNextOrderId() - 1;
        uint256 balanceBefore = token1.balanceOf(attacker);
        vm.prank(attacker);
        pair.cancelOrder(dustId, 0, false, address(0));
        assertEq(token1.balanceOf(attacker) - balanceBefore, min1);
    }
}
