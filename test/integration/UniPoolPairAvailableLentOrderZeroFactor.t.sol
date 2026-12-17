// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { InitPairParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_D } from "../../src/libraries/CryptoSwapConstants.sol";
import {
    deployBeaconProxy,
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairAvailableLentOrderZeroFactorTest is Test {
    int16 internal constant TICK = 67;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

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
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
    }

    function test_getAvailableLentOrder_zeroFactorReturnsZero_afterNearTotalBurn() public {
        factory.setLentOrderFactor(0, _pairs());
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(TICK, true);
        assertEq(onTick, 0, "priceable curve, zero factor: tick leg");
        assertEq(inRange, 0, "priceable curve, zero factor: range leg");

        uint256 burnShares = lpOf(address(pair)).totalSupply() - pair.getLockedLiquidity();
        vm.startPrank(lp);
        pair.burn(burnShares, lp);
        vm.stopPrank();

        (,,, uint256 invariantD,,) = pair.getCurveParams();
        assertLt(invariantD, MIN_D, "the near-total burn leaves a sub-floor committed invariant");
        assertEq(pair.getLentOrderFactor(), 0, "factor still zero");

        (onTick, inRange) = pair.getAvailableLentOrder(TICK, true);
        assertEq(onTick, 0, "unpriceable curve, zero factor: tick leg");
        assertEq(inRange, 0, "unpriceable curve, zero factor: range leg");
    }

    function test_getAvailableLentOrder_zeroFactorReturnsZero_preGenesis() public {
        IUniPoolPair preGenesis = _deployUninitializedCurvePair();
        (,,, uint256 invariantD,,) = preGenesis.getCurveParams();
        assertEq(invariantD, 0, "no genesis mint, no invariant");

        preGenesis.setLentOrderFactor(0);
        assertEq(preGenesis.getLentOrderFactor(), 0, "factor zeroed");

        (uint256 onTick, uint256 inRange) = preGenesis.getAvailableLentOrder(TICK, true);
        assertEq(onTick, 0, "pre-genesis, zero factor: tick leg");
        assertEq(inRange, 0, "pre-genesis, zero factor: range leg");
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pair;
    }

    function _deployUninitializedCurvePair() internal returns (IUniPoolPair pair_) {
        InitPairParams memory params = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(this)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: 10_000
        });
        pair_ = IUniPoolPair(
            address(deployBeaconProxy(factory.getPairBeacon(), abi.encodeCall(IUniPoolPairCore.initialize, (params))))
        );
    }
}
