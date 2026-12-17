// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, LiquidityPosition, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

contract UniPoolPairLiquidityPositionForkTest is Test {
    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;

    address internal lp = makeAddr("lp");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal trader = makeAddr("trader");
    address internal collector = makeAddr("collector");

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolPairFillHarness internal harness;
    IERC20 internal token0;
    IERC20 internal token1;

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum");
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum RPC");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            collector,
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function _createPair(address a, uint128 amountA, address b, uint128 amountB) internal {
        (address t0, address t1, uint128 g0, uint128 g1) = a < b ? (a, b, amountA, amountB) : (b, a, amountB, amountA);
        deal(t0, address(this), g0);
        deal(t1, address(this), g1);
        IERC20(t0).approve(address(factory), g0);
        IERC20(t1).approve(address(factory), g1);
        (pair,) = createOpenPair(factory, t0, t1, 10_000, g0, g1, lp);
        harness = UniPoolPairFillHarness(address(pair));
        (token0, token1) = (IERC20(t0), IERC20(t1));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        address[3] memory actors = [alice, bob, trader];
        for (uint256 i; i < 3; ++i) {
            deal(t0, actors[i], type(uint128).max / 4);
            deal(t1, actors[i], type(uint128).max / 4);
            vm.startPrank(actors[i]);
            IERC20(t0).approve(address(pair), type(uint256).max);
            IERC20(t1).approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(harness.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _unit(bool isToken0) internal view returns (uint256 unit_) {
        unit_ = 10 ** IERC20Decimals(address(isToken0 ? token0 : token1)).decimals();
    }

    function _live(address who, int24 tick) internal view returns (uint256 shares_) {
        LiquidityPosition memory p = pair.getLiquidityPosition(who, tick);
        if (p.generation == pair.getFlipCell(tick).generation) shares_ = p.shares;
    }

    function _assertWhole(int24 tick, string memory where) internal view {
        assertEq(_live(alice, tick) + _live(bob, tick), pair.getFlipCell(tick).totalShares, where);
        (int256 ownerless0,) = pair.getRoundingSurplus(true);
        (int256 ownerless1,) = pair.getRoundingSurplus(false);
        assertGe(ownerless0, 0, string.concat("token0 short @", where));
        assertGe(ownerless1, 0, string.concat("token1 short @", where));
    }

    function _fill(bool isToken0Out, int24 tick, uint256 amountIn) internal {
        vm.prank(trader);
        pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out, tick: tick, amountIn: uint128(amountIn), amountOut: 0, to: trader
            })
        );
    }

    function _swap(bool isToken0Out, uint256 amountIn) internal {
        vm.prank(trader);
        pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: ""
            })
        );
    }

    function _genesisAndFill(int24 tick) internal {
        uint256 u0 = _unit(true);
        uint256 deposit0 = 7 * u0 + u0 / 3 + 17;
        vm.prank(alice);
        (uint128 shares,,) = pair.placeLiquidity(tick, uint128(deposit0), 0, 0, address(0));
        assertGt(shares, 0, "the genesis mints");
        _assertWhole(tick, "genesis");
        _fill(
            true,
            tick,
            deposit0 * 1e18 / TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID) * _unit(false) / u0 / 3 + 1
        );
        _assertWhole(tick, "first fill");
    }

    function _join(int24 tick) internal {
        uint128 max0 = uint128(5 * _unit(true) + 11);
        uint128 max1 = uint128(5 * _unit(false) + 13);
        (uint256 previewShares, uint256 pull0, uint256 pull1) = pair.previewLiquidityDeposit(tick, max0, max1);
        vm.prank(bob);
        (uint128 bobShares, uint128 used0, uint128 used1) = pair.placeLiquidity(tick, max0, max1, 0, address(0));
        assertEq(bobShares, previewShares, "preview shares == minted");
        assertEq(used0, pull0, "preview token0 == pulled");
        assertEq(used1, pull1, "preview token1 == pulled");
        _assertWhole(tick, "join");
    }

    function _closeAll(int24 tick) internal {
        vm.prank(bob);
        pair.closeLiquidity(tick, 0.4e18, address(0));
        _assertWhole(tick, "bob partial");
        vm.prank(alice);
        pair.closeLiquidity(tick, 1e18, address(0));
        _assertWhole(tick, "alice out");
        vm.prank(bob);
        pair.closeLiquidity(tick, 1e18, address(0));
        _assertWhole(tick, "bob out");
        assertEq(pair.getFlipCell(tick).totalShares, 0, "every share redeemed");
        assertEq(pair.getExecBucketDead(tick, true).potNorm, 0, "the token0 pot emptied");
        assertEq(pair.getExecBucketDead(tick, false).potNorm, 0, "the token1 pot emptied");
    }

    function _skim(bool isToken0) internal returns (uint256 skimmed_) {
        skimmed_ = factory.skimSurplus(pair, isToken0, address(0x5C1A), type(uint256).max);
    }

    function _cycle() internal {
        int24 tick = _spotTick();
        _genesisAndFill(tick);
        _join(tick);
        (uint256 r0, uint256 r1) = pair.getReserves();
        _swap(false, r0 / 20);
        _swap(true, r1 / 20);
        _assertWhole(tick, "swaps");
        _closeAll(tick);
        (, uint256 sweepable0) = pair.getRoundingSurplus(true);
        (, uint256 sweepable1) = pair.getRoundingSurplus(false);
        assertEq(_skim(true), sweepable0, "the token0 skim takes the skimmable surplus");
        assertEq(_skim(false), sweepable1, "the token1 skim takes the skimmable surplus");
        _assertWhole(tick, "skimmed");
    }

    function test_wethUsdc_positionsDepositFlipJoinCloseAndSkim() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        _cycle();
    }

    function test_wbtcUsdc_positionsDepositFlipJoinCloseAndSkim() public {
        _createPair(WBTC, 50e8, USDC, 5_000_000e6);
        _cycle();
    }

    function test_wbtcWeth_positionsDepositFlipJoinCloseAndSkim() public {
        _createPair(WBTC, 50e8, WETH, 1250e18);
        _cycle();
    }
}

interface IERC20Decimals {
    function decimals() external view returns (uint8 decimals_);
}
