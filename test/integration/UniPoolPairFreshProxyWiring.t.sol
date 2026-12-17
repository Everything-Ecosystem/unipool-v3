// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import { InitPairParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployBeaconProxy } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairFreshProxyWiringTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    address internal constant SUPPLY_TOKEN_0 = address(0x5A7E0);
    address internal constant SUPPLY_TOKEN_1 = address(0x5A7E1);
    address internal constant LP_TOKEN = address(0x1970CE);

    address internal beacon;
    IUniPoolPair internal fresh;

    function setUp() public override {
        super.setUp();
        beacon = factory.getPairBeacon();
        fresh = IUniPoolPair(
            address(deployBeaconProxy(beacon, abi.encodeCall(IUniPoolPairCore.initialize, (_initParams()))))
        );
    }

    function _initParams() internal view returns (InitPairParams memory params_) {
        params_ = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: OnePercentGrid.TIER
        });
    }

    function _onlyLogOf(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 at_) {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) {
                at_ = i;
                ++count;
            }
        }
        assertEq(count, 1);
    }

    function test_initialize_revertsOnAZeroCapacityModel() public {
        InitPairParams memory params = _initParams();
        params.capacityModel = ICapacityModel(address(0));
        bytes memory init = abi.encodeCall(IUniPoolPairCore.initialize, (params));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        deployBeaconProxy(beacon, init);
    }

    function test_initialize_storesTheCapacityModel() public view {
        assertEq(address(fresh.getCapacityModel()), factory.getCapacityModel());
    }

    function test_setSupplyTokens_revertsOnAZeroToken0Satellite() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        fresh.setSupplyTokens(address(0), SUPPLY_TOKEN_1);
    }

    function test_setSupplyTokens_revertsOnAZeroToken1Satellite() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        fresh.setSupplyTokens(SUPPLY_TOKEN_0, address(0));
    }

    function test_setSupplyTokens_emitsAndReadsBackOnAFreshPair() public {
        vm.expectEmit(true, true, true, true, address(fresh));
        emit IUniPoolPairCore.SupplyTokensSet(SUPPLY_TOKEN_0, SUPPLY_TOKEN_1);
        vm.prank(address(factory));
        fresh.setSupplyTokens(SUPPLY_TOKEN_0, SUPPLY_TOKEN_1);

        (address supplyToken0, address supplyToken1) = fresh.getSupplyTokens();
        assertEq(supplyToken0, SUPPLY_TOKEN_0);
        assertEq(supplyToken1, SUPPLY_TOKEN_1);
    }

    function test_setLPToken_revertsOnAZeroAddress() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        fresh.setLPToken(address(0));
    }

    function test_setLPToken_emitsAndReadsBackOnAFreshPair() public {
        vm.expectEmit(true, true, true, true, address(fresh));
        emit IUniPoolPairCore.LPTokenSet(LP_TOKEN);
        vm.prank(address(factory));
        fresh.setLPToken(LP_TOKEN);

        assertEq(fresh.getLPToken(), LP_TOKEN);
    }

    function test_createPairWithConfig_emitsEachWiringOnceAndTheLPTokenBeforeTheGenesisMint() public {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);

        vm.recordLogs();
        (IUniPoolPair created,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 lpTokenSetAt = _onlyLogOf(logs, address(created), IUniPoolPairCore.LPTokenSet.selector);
        uint256 supplyTokensSetAt = _onlyLogOf(logs, address(created), IUniPoolPairCore.SupplyTokensSet.selector);
        (address supplyToken0, address supplyToken1) = created.getSupplyTokens();
        assertEq(logs[lpTokenSetAt].data, abi.encode(created.getLPToken()));
        assertEq(logs[supplyTokensSetAt].data, abi.encode(supplyToken0, supplyToken1));
        assertLt(lpTokenSetAt, supplyTokensSetAt);
        assertLt(lpTokenSetAt, _onlyLogOf(logs, address(created), IUniPoolPairCore.Mint.selector));
    }
}
