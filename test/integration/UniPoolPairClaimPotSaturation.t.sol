// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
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
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairClaimPotSaturationTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    uint128 internal constant WALL = 2.5e38;
    uint128 internal constant SWEEP_IN = 200e18;
    int16 internal constant WALL_OFFSET = 5;

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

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
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(pairs);
        factory.setDynamicFee(0, 1e16, pairs);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, uint128 inputAmount, int24 tick) internal returns (uint256 id) {
        token1.mint(who, inputAmount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(false, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _fill(address who, int24 tick, uint128 amountIn) internal returns (uint128 out) {
        token0.mint(who, amountIn);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (out,) = pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: who })
        );
        vm.stopPrank();
    }

    function _swapToken1Out(address who, uint128 amountIn) internal returns (uint256 out) {
        token0.mint(who, amountIn);
        uint256 before = token1.balanceOf(who);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: who, callBackData: "" }));
        vm.stopPrank();
        out = token1.balanceOf(who) - before;
    }

    function _pastUint128ClaimPot() internal returns (int24 tick_) {
        tick_ = _spotTick() + WALL_OFFSET;
        _place(maker, WALL, tick_);
        assertGt(_fill(taker, tick_, type(uint128).max - 1e18), 0, "the near-max fill lands");
        assertGt(_fill(taker, tick_, 4e18), 0, "the fill that crosses the old uint128 ceiling lands too");
        assertGt(
            pair.ledger0().fillClaimsOwed, uint256(type(uint128).max), "the claim ledger is past the old uint128 wall"
        );
        assertGt(
            IUniPoolPairViews(address(pair)).getExecBucketDead(tick_, false).orderFixedNorm, 0, "the wall still rests"
        );
    }

    function test_fillTick_claimPotPastUint128DoesNotBrickTheWall() public {
        int24 tick = _pastUint128ClaimPot();
        uint256 owed = pair.ledger0().fillClaimsOwed;

        assertGt(_fill(taker, tick, 8e18), 0, "a further fill on the saturated wall still delivers");
        assertGt(pair.ledger0().fillClaimsOwed, owed, "and it books its reservation instead of reverting");
    }

    function test_fillTick_claimPotPastUint128KeepsTheReservationIdentity() public {
        int24 tick = _pastUint128ClaimPot();

        assertEq(
            pair.ledger0().fillClaimsOwed,
            IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false).outputOwed,
            "fillClaimsOwed == the sole bucket's outputOwed, past uint128"
        );
        assertEq(IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false).potNorm, 0, "no cell pot on the wall");
    }

    function test_swap_claimPotPastUint128DoesNotBrickTheSweep() public {
        int24 tick = _pastUint128ClaimPot();
        uint256 reservedBefore = pair.ledger0().fillClaimsOwed;

        uint256 out = _swapToken1Out(taker, SWEEP_IN);

        assertGt(out, 0, "the swap crossing the wall still executes");
        assertGt(pair.ledger0().fillClaimsOwed, reservedBefore, "the sweep really filled the saturated wall");
        assertGe(_spotTick(), tick, "and the spot did not move backwards past it");
    }

    function test_quoteAmountOut_matchesTheSwapPastUint128() public {
        _pastUint128ClaimPot();

        (uint128 quoted,,,) = IUniPoolPairViews(address(pair)).quoteAmountOut(false, SWEEP_IN);
        uint256 out = _swapToken1Out(taker, SWEEP_IN);

        assertEq(out, quoted, "quote == execution past the uint128 claim wall");
    }

    function test_collectOrder_paysAClaimPotPastUint128() public {
        int24 tick = _pastUint128ClaimPot();
        uint256 owed = pair.ledger0().fillClaimsOwed;
        token0.mint(address(pair), owed);

        uint256 before = token0.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(1, address(0));

        assertGt(collected, uint256(type(uint128).max), "the payout follows the ledger past uint128");
        assertEq(claimed, 0, "paid real, never deferred");
        assertEq(token0.balanceOf(maker) - before, collected, "the maker receives exactly what the collect reports");
        assertEq(
            IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false).outputOwed,
            pair.ledger0().fillClaimsOwed,
            "the reservation identity survives the draw"
        );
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
