// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BandSpreadHarness, deployBandSpreadHarness } from "./UniPoolPairBandSpread.t.sol";

contract UniPoolPairBandWalkSplitGainTest is Test {
    uint24 internal constant TIER = 10_000;
    uint128 internal constant ETH_RESERVE = 1000e18;
    uint128 internal constant USDT_RESERVE = 3_000_000e6;
    uint24 internal constant LP_FEE_PIPS = 3000;
    uint16 internal constant TOLERANCE_BPS = 1000;
    uint64 internal constant PRICE_DECAY = 120;
    uint256 internal constant BLOCK_TIME = 12;
    uint256 internal constant SEARCH_STEPS = 48;
    uint256 internal constant PPM = 1e6;
    uint256 internal constant MAX_SPLIT_GAIN_PPM = 50;

    struct Outcome {
        bool okOne;
        bool okWalked;
        bool okFlat;
        uint256 one;
        uint256 walked;
        uint256 flat;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    UniPoolFactory internal factory;
    MockERC20Flex internal eth;
    MockERC20Flex internal usdt;
    IUniPoolPair internal ethUsdt;
    bool internal ethIsToken0;

    function setUp() public {
        BandSpreadHarness impl = deployBandSpreadHarness();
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
    }

    function _ethUsdtPool(uint64 ann, uint64 gamma) internal {
        eth = new MockERC20Flex("Ether", "ETH", 18);
        usdt = new MockERC20Flex("Tether USD", "USDT", 6);
        ethIsToken0 = address(eth) < address(usdt);
        eth.mint(owner, ETH_RESERVE);
        usdt.mint(owner, USDT_RESERVE);
        eth.approve(address(factory), type(uint256).max);
        usdt.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = ann;
        config.curve.gamma = gamma;
        config.curve.swapPriceToleranceBps = TOLERANCE_BPS;
        config.curve.priceDecay = PRICE_DECAY;
        config.fees.lpSwapFeePips = LP_FEE_PIPS;
        config.fees.lpSwapOutFeePips = LP_FEE_PIPS;
        config.fees.protocolSwapFeePips = 0;
        int256 minBuffer = int256(factory.minTickBuffer(TIER, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (ethUsdt,) = ethIsToken0
            ? createOpenPairWithConfig(
                factory, address(eth), address(usdt), TIER, ETH_RESERVE, USDT_RESERVE, lp, config
            )
            : createOpenPairWithConfig(
                    factory, address(usdt), address(eth), TIER, USDT_RESERVE, ETH_RESERVE, lp, config
                );
        eth.mint(trader, 1_000_000e18);
        usdt.mint(trader, 1_000_000_000e6);
        vm.startPrank(trader);
        eth.approve(address(ethUsdt), type(uint256).max);
        usdt.approve(address(ethUsdt), type(uint256).max);
        vm.stopPrank();
    }

    function _trade(bool buyEth, uint256 amountIn) internal returns (bool ok_, uint256 out_) {
        MockERC20Flex tokenOut = buyEth ? eth : usdt;
        uint256 before = tokenOut.balanceOf(trader);
        vm.prank(trader);
        try ethUsdt.swap(
            SwapParams({
                amountIn: uint128(amountIn),
                amountOut: 0,
                isToken0Out: buyEth == ethIsToken0,
                to: trader,
                callBackData: ""
            })
        ) {
            ok_ = true;
            out_ = tokenOut.balanceOf(trader) - before;
        } catch { }
    }

    function _largestAdmitted(bool buyEth) internal returns (uint256 lo_) {
        uint256 hi = buyEth ? USDT_RESERVE : ETH_RESERVE;
        for (uint256 i; i < SEARCH_STEPS; ++i) {
            uint256 mid = (lo_ + hi) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,) = _trade(buyEth, mid);
            vm.revertToState(snap);
            if (ok) lo_ = mid;
            else hi = mid;
        }
    }

    function _nextBlock() internal {
        vm.warp(vm.getBlockTimestamp() + BLOCK_TIME);
        vm.roll(vm.getBlockNumber() + 1);
        ethUsdt.updateState();
    }

    function _pieces(bool buyEth, uint256 total, uint256 n, bool flat) internal returns (bool ok_, uint256 out_) {
        (uint256 priceBuy, uint256 priceSell) = ethUsdt.getPriceBand();
        ok_ = true;
        for (uint256 i; i < n && ok_; ++i) {
            uint256 got;
            (ok_, got) = _trade(buyEth, total / n);
            out_ += got;
            if (flat) BandSpreadHarness(address(ethUsdt)).extSetBand(priceBuy, priceSell);
        }
    }

    function _measure(bool buyEth, uint256 total, uint256 n) internal returns (Outcome memory o_) {
        uint256 snap = vm.snapshotState();
        (o_.okOne, o_.one) = _trade(buyEth, total);
        vm.revertToState(snap);
        (o_.okWalked, o_.walked) = _pieces(buyEth, total, n, false);
        vm.revertToState(snap);
        (o_.okFlat, o_.flat) = _pieces(buyEth, total, n, true);
        vm.revertToState(snap);
    }

    function _print(string memory label, uint256 total, uint256 n, Outcome memory o) internal view {
        if (!vm.envOr("BAND_WALK_SPLIT_TABLE", false)) return;
        console2.log(
            string.concat(
                label,
                "|",
                vm.toString(n),
                "|",
                vm.toString(total),
                "|",
                o.okFlat ? "main ok" : "main refused",
                "|",
                vm.toString(o.one),
                "|",
                vm.toString(o.walked),
                "|",
                vm.toString(o.flat)
            )
        );
    }

    function _assertSplit(string memory label, Outcome memory o) internal pure {
        assertTrue(o.okOne && o.okWalked, string.concat(label, ": one swap and the pieces land inside the tolerance"));
        assertLe(o.walked * PPM, o.one * (PPM + MAX_SPLIT_GAIN_PPM), string.concat(label, ": the split gains 50 ppm"));
        if (o.okFlat) assertLe(o.walked, o.flat, string.concat(label, ": the walk gives a split more than main"));
    }

    function _sizes(string memory curve, bool buyEth, uint256 max) internal {
        uint256[6] memory percents = [uint256(10), 25, 50, 75, 90, 99];
        uint256[3] memory pieces = [uint256(2), 5, 10];
        for (uint256 s; s < percents.length; ++s) {
            uint256 total = max * percents[s] / 100 / 10 * 10;
            string memory label = string.concat(
                curve, "|", buyEth ? "buy ETH after a crash" : "sell ETH after a pump", "|", vm.toString(percents[s])
            );
            for (uint256 k; k < pieces.length; ++k) {
                Outcome memory o = _measure(buyEth, total, pieces[k]);
                _print(label, total, pieces[k], o);
                _assertSplit(label, o);
            }
        }
    }

    function _afterAPushToTheTolerance(string memory curve, bool buyEth) internal {
        uint256 root = vm.snapshotState();
        (bool pushed,) = _trade(!buyEth, _largestAdmitted(!buyEth));
        assertTrue(pushed, "the push to the tolerance lands");
        _nextBlock();
        _sizes(curve, buyEth, _largestAdmitted(buyEth));
        vm.revertToState(root);
    }

    function _bothWays(string memory curve, uint64 ann, uint64 gamma) internal {
        _ethUsdtPool(ann, gamma);
        _afterAPushToTheTolerance(curve, true);
        _afterAPushToTheTolerance(curve, false);
    }

    function test_splitSwap_ethUsdtConcentratedCurve_gainsUnderFiftyPpmAndNeverMoreThanMain() public {
        _bothWays("A 100, gamma 1e16", 4_000_000, 1e16);
    }

    function test_splitSwap_ethUsdtFlatCurve_gainsUnderFiftyPpmAndNeverMoreThanMain() public {
        _bothWays("A 10, gamma 1.5e14", 400_000, 1.5e14);
    }
}
