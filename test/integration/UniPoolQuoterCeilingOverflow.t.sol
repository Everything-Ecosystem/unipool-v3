// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFees } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { atMinTickBuffer, openPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

contract UniPoolQuoterCeilingOverflowTest is Test {
    uint128 internal constant RESERVE1 = 1e37;
    uint24 internal constant TIER = 10_000;
    uint24 internal constant LP_SWAP_OUT_FEE_PIPS = 85_000;
    uint64 internal constant SWAP_FEE_GAMMA = 23e14;
    uint256 internal constant UNCOVERABLE_OUT_BPS = 9878;
    uint256 internal constant COVERABLE_OUT_BPS = 9800;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0x7A4E2);

    UniPoolFactory internal factory;
    UniPoolQuoter internal quoter;
    IUniPoolPair internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;
    uint128 internal reserve0;

    function setUp() public {
        vm.warp(1_700_000_000);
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
        quoter = deployQuoter(owner, address(factory));
        _openFloorPairWithDynamicFee();
    }

    function curveOut(UniPoolPairSwap.SwapInfo memory info, uint128 amountIn) external pure returns (uint128) {
        return UniPoolPairFees.getAmountOut(info.curve, info.isToken0Out, amountIn, info.fees);
    }

    function test_getAmountIn_dynamicFee_refusesAnOutputNoUint128InputBuys() public {
        uint128 amountOut = _outputAt(UNCOVERABLE_OUT_BPS);
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token1));
        assertLt(this.curveOut(info, type(uint128).max), amountOut, "uint128.max buys less than the output");

        vm.expectRevert(SafeCastLib.Overflow.selector);
        quoter.getAmountIn(address(pair), address(token1), amountOut);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        quoter.getAmountIn(info.curve, info.isToken0Out, amountOut, info.fees);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        quoter.getAmountsIn(amountOut, _path());
    }

    function test_getAmountIn_dynamicFee_ceilingBelowUint128MaxBuysTheOutput() public {
        uint128 amountOut = _outputAt(COVERABLE_OUT_BPS);
        uint128 amountIn = quoter.getAmountIn(address(pair), address(token1), amountOut);
        assertEq(quoter.getAmountsIn(amountOut, _path())[0], amountIn, "the route ceiling is the pair ceiling");

        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), amountIn);
        UniPoolPair(address(pair))
            .swap(
                SwapParams({ amountIn: amountIn, amountOut: amountOut, isToken0Out: true, to: taker, callBackData: "" })
            );
        vm.stopPrank();
        assertGe(token0.balanceOf(taker), amountOut, "the swap of the ceiling delivers the output");
    }

    function _openFloorPairWithDynamicFee() internal {
        reserve0 = uint128(uint256(RESERVE1) * Constants.MIN_PRICE_SCALE / 1e18);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, reserve0);
        token1.mint(owner, RESERVE1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapOutFeePips = LP_SWAP_OUT_FEE_PIPS;
        config.fees.swapFeeGamma = SWAP_FEE_GAMMA;
        config = atMinTickBuffer(factory, TIER, config);
        (pair,) = factory.createPairWithConfig(address(token0), address(token1), TIER, reserve0, RESERVE1, lp, config);
        openPair(factory, pair);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
    }

    function _outputAt(uint256 bps) internal view returns (uint128 amountOut_) {
        amountOut_ = uint128(uint256(reserve0) * bps / 10_000);
    }

    function _path() internal view returns (address[] memory path_) {
        path_ = new address[](3);
        path_[0] = address(token1);
        path_[1] = address(pair);
        path_[2] = address(token0);
    }
}
