// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { InitPairParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLPToken } from "../../src/interfaces/IUniPoolLPToken.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import {
    deployBeaconProxy,
    deployERC1967Proxy,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews
} from "../utils/DeployArtifact.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolInitializerLocksTest is UniPoolPairFillFixture {
    address internal stranger = address(0x57A6);
    address internal hostileFactory = address(0xBAD);

    function test_initialize_aSecondCallOnAPairRevertsForTheFactoryTheCreatorAndAStranger() public {
        IUniPoolPair views = IUniPoolPair(address(pair));
        IUniPoolFactory factoryBefore = views.getFactory();
        (IERC20 token0Before, IERC20 token1Before) = views.getTokens();
        bytes32 domainBefore = pair.DOMAIN_SEPARATOR();
        InitPairParams memory hijack = _initParams();
        hijack.factory = IUniPoolFactory(hostileFactory);

        address[3] memory callers = [address(factory), owner, stranger];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(Initializable.InvalidInitialization.selector);
            pair.initialize(hijack);
        }

        (IERC20 token0After, IERC20 token1After) = views.getTokens();
        assertEq(address(views.getFactory()), address(factoryBefore), "the factory was re-pointed");
        assertEq(address(token0After), address(token0Before), "token0 was re-pointed");
        assertEq(address(token1After), address(token1Before), "token1 was re-pointed");
        assertEq(pair.DOMAIN_SEPARATOR(), domainBefore, "the signing domain moved");
    }

    function test_initialize_thePairImplementationRevertsWhereAFreshProxyInitializes() public {
        address beacon = factory.getPairBeacon();
        UniPoolPair bare = deployUniPoolPair(address(deployUniPoolPairViews()));
        UniPoolPair live = UniPoolPair(UpgradeableBeacon(beacon).implementation());
        InitPairParams memory params = _initParams();

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        bare.initialize(params);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        live.initialize(params);

        IUniPoolPair fresh =
            IUniPoolPair(address(deployBeaconProxy(beacon, abi.encodeCall(IUniPoolPairCore.initialize, (params)))));
        assertEq(address(fresh.getFactory()), address(factory), "the same arguments initialize a proxy");
    }

    function test_initialize_theFactoryImplementationRevertsWhereAFreshProxyInitializes() public {
        UniPoolFactory implementation = deployUniPoolFactory();
        address pairBeacon = factory.getPairBeacon();
        address supplyTokenBeacon = factory.getSupplyTokenBeacon();
        address lpTokenBeacon = factory.getLPTokenBeacon();
        address capacityModel = factory.getCapacityModel();

        vm.prank(stranger);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(
            stranger,
            pairBeacon,
            feeCollector,
            supplyTokenBeacon,
            lpTokenBeacon,
            capacityModel,
            DefaultPairConfig.CORRECTION_DELAY
        );

        UniPoolFactory fresh = UniPoolFactory(address(deployERC1967Proxy(address(implementation), _factoryInit())));
        assertEq(fresh.getPairBeacon(), pairBeacon, "the same arguments initialize a proxy");
        assertEq(fresh.defaultAdmin(), stranger, "and hand it its admin");
    }

    function test_initialize_theLPTokenImplementationRevertsWhereAFreshProxyInitializes() public {
        address beacon = factory.getLPTokenBeacon();
        IUniPoolLPToken implementation = IUniPoolLPToken(UpgradeableBeacon(beacon).implementation());

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(IUniPoolPair(address(pair)));

        IUniPoolLPToken fresh = IUniPoolLPToken(
            address(
                deployBeaconProxy(beacon, abi.encodeCall(IUniPoolLPToken.initialize, (IUniPoolPair(address(pair)))))
            )
        );
        assertEq(address(fresh.getPair()), address(pair), "the same arguments initialize a proxy");
    }

    function test_initialize_anLPTokenProxyOnAZeroPairRevertsZeroAddress() public {
        address beacon = factory.getLPTokenBeacon();

        vm.expectRevert(IUniPoolLPToken.UniPoolLPTokenZeroAddress.selector);
        deployBeaconProxy(beacon, abi.encodeCall(IUniPoolLPToken.initialize, (IUniPoolPair(address(0)))));
    }

    function test_initialize_theSupplyTokenImplementationRevertsWhereAFreshProxyInitializes() public {
        address beacon = factory.getSupplyTokenBeacon();
        IUniPoolSupplyToken implementation = IUniPoolSupplyToken(UpgradeableBeacon(beacon).implementation());

        vm.prank(address(factory));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(IUniPoolPair(address(pair)), true);

        vm.prank(address(factory));
        IUniPoolSupplyToken fresh = IUniPoolSupplyToken(
            address(
                deployBeaconProxy(
                    beacon, abi.encodeCall(IUniPoolSupplyToken.initialize, (IUniPoolPair(address(pair)), true))
                )
            )
        );
        assertEq(address(fresh.getPair()), address(pair), "the same arguments initialize a proxy");
    }

    function test_initialize_aSupplyTokenProxyOnAZeroPairRevertsZeroAddressEvenFromTheFactory() public {
        address beacon = factory.getSupplyTokenBeacon();

        vm.prank(address(factory));
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenZeroAddress.selector);
        deployBeaconProxy(beacon, abi.encodeCall(IUniPoolSupplyToken.initialize, (IUniPoolPair(address(0)), true)));
    }

    function _initParams() internal view returns (InitPairParams memory params_) {
        params_ = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: 10_000
        });
    }

    function _factoryInit() internal view returns (bytes memory init_) {
        init_ = abi.encodeCall(
            UniPoolFactory.initialize,
            (
                stranger,
                factory.getPairBeacon(),
                feeCollector,
                factory.getSupplyTokenBeacon(),
                factory.getLPTokenBeacon(),
                factory.getCapacityModel(),
                DefaultPairConfig.CORRECTION_DELAY
            )
        );
    }
}
