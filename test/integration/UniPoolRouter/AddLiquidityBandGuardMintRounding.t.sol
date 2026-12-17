// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SwapParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { MockERC20Flex } from "../../utils/MockERC20Flex.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterAddLiquidityBandGuardMintRoundingTest is UniPoolRouterFixture {
    uint256 internal constant DEPOSITS = 40;
    uint256 internal constant WIDE = 1e30;
    uint256 internal constant FUNDS = 1e30;
    uint256 internal constant ONE_BLOCK = 12;
    uint128 internal constant USD_GENESIS = 10_000_000e6;
    uint128 internal constant BTC_GENESIS = 100e8;
    uint256 internal constant BTC_SOLD = 15e7;
    uint256 internal constant USD_PER_BTC_RAW = 1000;

    IUniPoolPair internal usdBtc;
    MockERC20Flex internal usd;
    MockERC20Flex internal btc;

    function setUp() public override {
        super.setUp();
        _openLowDecimalsPair(USD_GENESIS, BTC_GENESIS);
    }

    function test_addLiquidity_lowDecimalsIdlePoolPassesWithZeroSlack() public {
        _sell(true, BTC_SOLD);
        for (uint256 i = 1; i <= DEPOSITS; ++i) {
            vm.warp(vm.getBlockTimestamp() + usdBtc.getPriceDecay() + 1);
            _depositAtZeroSlack(i);
        }
    }

    function test_addLiquidity_smallLowDecimalsPoolFarOffPegPassesWithZeroSlack() public {
        _openLowDecimalsPair(20_000e6, 2e7);
        _sell(true, 3e7);
        for (uint256 i = 1; i <= DEPOSITS; ++i) {
            vm.warp(vm.getBlockTimestamp() + usdBtc.getPriceDecay() + 1);
            _depositAtZeroSlack(i);
        }
    }

    function test_addLiquidity_lowDecimalsBlockAfterASwapPassesWithZeroSlack() public {
        for (uint256 i = 1; i <= DEPOSITS; ++i) {
            (uint256 r0, uint256 r1) = usdBtc.getReserves();
            if (i % 2 == 0) _sell(true, r1 / 200 + i);
            else _sell(false, r0 / 200 + i);
            vm.warp(vm.getBlockTimestamp() + ONE_BLOCK);
            _depositAtZeroSlack(i);
        }
    }

    function test_addLiquidity_lowDecimalsSecondDepositOfABlockPassesWithZeroSlack() public {
        _sell(true, BTC_SOLD);
        for (uint256 i = 1; i <= DEPOSITS; ++i) {
            vm.warp(vm.getBlockTimestamp() + usdBtc.getPriceDecay() + 1);
            (uint256 r0, uint256 r1) = usdBtc.getReserves();
            _addLiquidity(r0 / 5000 + i * 11, r1, WIDE);
            _depositAtZeroSlack(i);
        }
    }

    function test_addLiquidity_lowDecimalsSameBlockDisplacementIsStillRefused() public {
        vm.warp(vm.getBlockTimestamp() + usdBtc.getPriceDecay() + 1);
        usdBtc.updateState();
        (uint256 r0, uint256 r1) = usdBtc.getReserves();
        _sell(true, r1 / 200);
        (r0, r1) = usdBtc.getReserves();

        vm.expectRevert(IUniPoolModule.UniPoolModuleSpreadTooHigh.selector);
        _addLiquidity(r0, r1 / 10_000, 0);
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_addLiquidity_lowDecimalsFirstTouchPassesWithZeroSlack(
        uint256 btcGenesis,
        uint256 soldBps,
        bool sellBtc,
        uint256 idle,
        uint256 depositBps,
        bool usdBinds
    ) public {
        btcGenesis = bound(btcGenesis, 2e7, 500e8);
        _openLowDecimalsPair(uint128(btcGenesis * USD_PER_BTC_RAW), uint128(btcGenesis));
        (uint256 r0, uint256 r1) = usdBtc.getReserves();
        soldBps = bound(soldBps, 0, 15_000);
        if (soldBps != 0) _sell(sellBtc, (sellBtc ? r1 : r0) * soldBps / 10_000);
        vm.warp(vm.getBlockTimestamp() + bound(idle, 1, 2 * uint256(usdBtc.getPriceDecay())));

        (r0, r1) = usdBtc.getReserves();
        depositBps = bound(depositBps, 1, 5000);
        if (usdBinds) _addLiquidity(r0 * depositBps / 10_000 + 1, r1, 0);
        else _addLiquidity(r0, r1 * depositBps / 10_000 + 1, 0);
    }

    function _openLowDecimalsPair(uint128 usdGenesis, uint128 btcGenesis) internal {
        usd = new MockERC20Flex("Six", "SIX", 6);
        btc = new MockERC20Flex("Eight", "EIGHT", 8);
        usd.mint(owner, usdGenesis);
        btc.mint(owner, btcGenesis);
        usd.approve(address(factory), type(uint256).max);
        btc.approve(address(factory), type(uint256).max);
        (usdBtc,) = createOpenPair(factory, address(usd), address(btc), 10_000, usdGenesis, btcGenesis, lp);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = usdBtc;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        usd.mint(lp, FUNDS);
        btc.mint(lp, FUNDS);
        usd.mint(trader, FUNDS);
        btc.mint(trader, FUNDS);
        vm.startPrank(lp);
        usd.approve(address(router), type(uint256).max);
        btc.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(trader);
        usd.approve(address(usdBtc), type(uint256).max);
        btc.approve(address(usdBtc), type(uint256).max);
        vm.stopPrank();
    }

    function _sell(bool sellBtc, uint256 amountIn) internal {
        vm.prank(trader);
        usdBtc.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: sellBtc, to: trader, callBackData: ""
            })
        );
    }

    function _depositAtZeroSlack(uint256 i) internal {
        (uint256 r0, uint256 r1) = usdBtc.getReserves();
        if (i % 10 == 0) _addLiquidity(r0 / 3, r1, 0);
        else if (i % 2 == 0) _addLiquidity(r0 / 10_000 + i * (r0 / 1_000_000) + i * 7 + 1, r1, 0);
        else _addLiquidity(r0, r1 / 10_000 + i * (r1 / 1_000_000) + i * 3 + 1, 0);
    }

    function _addLiquidity(uint256 usdDesired, uint256 btcDesired, uint256 slack) internal {
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(usdBtc),
            tokenA: address(usd),
            tokenB: address(btc),
            amountADesired: usdDesired,
            amountBDesired: btcDesired,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: slack,
            vrBMaxDelta: slack,
            to: lp
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(lp);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY))), inputs);
    }
}
