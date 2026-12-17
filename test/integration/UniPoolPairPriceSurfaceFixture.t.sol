// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PriceSurfaceHarness, deployPriceSurfaceHarness } from "../harness/PriceSurfaceHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

abstract contract UniPoolPairPriceSurfaceFixture is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant GENESIS = 1_700_000_000;
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;

    struct Surface {
        uint256 priceScale;
        uint256 invariantD;
        uint256 priceOracle;
        uint256 lastPrices;
        uint256 priceTimestamp;
        uint256 xcpProfit;
        uint256 virtualPrice;
        uint256 lastStepTimestamp;
        uint256 reserve0;
        uint256 reserve1;
    }

    struct RepegPreview {
        bool available;
        uint256 candidate;
        uint256 virtualPrice;
        bool gatePassed;
        uint256 valueLost;
        uint256 donation0;
        uint256 donation1;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal donor = address(0xD0D0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    PriceSurfaceHarness internal pair;
    IUniPoolPair internal views;
    uint256 internal lpMinted;

    function setUp() public virtual {
        vm.warp(GENESIS);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployPriceSurfaceHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        token0.mint(owner, GENESIS0);
        token1.mint(owner, GENESIS1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (views, lpMinted) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS0, GENESIS1, lp);
        pair = PriceSurfaceHarness(address(views));
        address[2] memory actors = [trader, donor];
        for (uint256 i; i < actors.length; ++i) {
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _surface() internal view returns (Surface memory surface_) {
        (,, surface_.priceScale, surface_.invariantD,,) = views.getCurveParams();
        (
            surface_.priceOracle,
            surface_.lastPrices,
            surface_.priceTimestamp,
            surface_.xcpProfit,
            surface_.virtualPrice
        ) = views.getOracleState();
        surface_.lastStepTimestamp = pair.lastStepTimestamp();
        (surface_.reserve0, surface_.reserve1) = views.getReserves();
    }

    function _preview() internal view returns (RepegPreview memory v_) {
        (v_.available, v_.candidate, v_.virtualPrice, v_.gatePassed, v_.valueLost, v_.donation0, v_.donation1) =
            views.previewRepeg();
    }

    function _swap(bool isToken0In, uint256 amountIn) internal returns (uint256 out_) {
        MockERC20 tokenIn = isToken0In ? token0 : token1;
        MockERC20 tokenOut = isToken0In ? token1 : token0;
        tokenIn.mint(trader, amountIn);
        uint256 before = tokenOut.balanceOf(trader);
        vm.prank(trader);
        views.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !isToken0In, to: trader, callBackData: ""
            })
        );
        out_ = tokenOut.balanceOf(trader) - before;
    }

    function _trySwap(bool isToken0In, uint256 amountIn) internal returns (bool ok_, bytes4 error_) {
        (isToken0In ? token0 : token1).mint(trader, amountIn);
        vm.prank(trader);
        try views.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !isToken0In, to: trader, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
    }

    function _donate(uint256 amount0, uint256 amount1) internal returns (bool committed_) {
        token0.mint(donor, amount0);
        token1.mint(donor, amount1);
        vm.prank(donor);
        committed_ = views.repegDonate(uint128(amount0), uint128(amount1));
    }

    function _tryDonate(uint256 amount0, uint256 amount1) internal returns (bool committed_, bytes4 error_) {
        uint256 snapshot = vm.snapshotState();
        token0.mint(donor, amount0);
        token1.mint(donor, amount1);
        vm.prank(donor);
        try views.repegDonate(uint128(amount0), uint128(amount1)) returns (bool committed) {
            committed_ = committed;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
        vm.revertToState(snapshot);
    }

    function _driftPastTheFeeFundedRepeg() internal {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setFees(2000, 500, 0, 0, 0, 0, 0, _pairs());
        _swap(true, 300_000e18);
        for (uint256 i; i < 10; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            _swap(true, 1e18);
        }
    }

    function _first(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_, uint256 index_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics.length != 0 && logs[i].topics[0] == selector) {
                return (true, i);
            }
        }
    }

    function _count(Vm.Log[] memory logs, bytes32 selector) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics.length != 0 && logs[i].topics[0] == selector) {
                ++count_;
            }
        }
    }

    function _isSync(bytes32 topic) internal pure returns (bool sync_) {
        sync_ = topic == IUniPoolPairCore.ReserveSync.selector || topic == IUniPoolPairCore.OracleSync.selector
            || topic == IUniPoolPairCore.AccrualSync.selector || topic == IUniPoolPairCore.FeeSync.selector
            || topic == IUniPoolPairCore.DebtSync.selector || topic == IUniPoolPairCore.SharesSync.selector;
    }
}
