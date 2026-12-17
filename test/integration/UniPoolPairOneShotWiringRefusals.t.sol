// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { InitPairParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployBeaconProxy } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairOneShotWiringRefusalsTest is UniPoolPairFillFixture {
    address internal constant FIRST_SATELLITE_0 = address(0x5A7E10);
    address internal constant FIRST_SATELLITE_1 = address(0x5A7E11);
    address internal constant FIRST_LP_TOKEN = address(0x1970CF);
    address internal constant OTHER = address(0x07E4);

    IUniPoolPair internal fresh;

    function setUp() public override {
        super.setUp();
        InitPairParams memory params = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: OnePercentGrid.TIER
        });
        fresh = IUniPoolPair(
            address(deployBeaconProxy(factory.getPairBeacon(), abi.encodeCall(IUniPoolPairCore.initialize, (params))))
        );
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _expectLPTokenSet(IUniPoolPair target, address lpToken) internal {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLPTokenSet.selector);
        target.setLPToken(lpToken);
    }

    function _expectSupplyTokensSet(IUniPoolPair target, address supplyToken0, address supplyToken1) internal {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairSupplyTokensSet.selector);
        target.setSupplyTokens(supplyToken0, supplyToken1);
    }

    function test_setLPToken_onACreatedPair_isRefusedAsSetBeforeItsAddressIsChecked() public {
        address wired = _v().getLPToken();

        _expectLPTokenSet(_v(), address(0));
        _expectLPTokenSet(_v(), wired);
        _expectLPTokenSet(_v(), OTHER);

        assertEq(_v().getLPToken(), wired, "the LP token the creation wired stays");
    }

    function test_setSupplyTokens_onACreatedPair_isRefusedAsSetBeforeItsAddressesAreChecked() public {
        (address wired0, address wired1) = _v().getSupplyTokens();

        _expectSupplyTokensSet(_v(), address(0), address(0));
        _expectSupplyTokensSet(_v(), address(0), OTHER);
        _expectSupplyTokensSet(_v(), wired0, wired1);
        _expectSupplyTokensSet(_v(), wired1, wired0);

        (address after0, address after1) = _v().getSupplyTokens();
        assertEq(after0, wired0, "the token0 satellite the creation wired stays");
        assertEq(after1, wired1, "the token1 satellite the creation wired stays");
    }

    function test_setLPToken_onAFreshProxy_aRefusedZeroLeavesTheDoorOpen_thenTheFirstWiringClosesIt() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        fresh.setLPToken(address(0));
        assertEq(fresh.getLPToken(), address(0), "the refused zero wired nothing");

        vm.prank(address(factory));
        fresh.setLPToken(FIRST_LP_TOKEN);

        _expectLPTokenSet(fresh, OTHER);
        _expectLPTokenSet(fresh, FIRST_LP_TOKEN);
        _expectLPTokenSet(fresh, address(0));
        assertEq(fresh.getLPToken(), FIRST_LP_TOKEN, "the first wiring stays");
    }

    function test_setSupplyTokens_onAFreshProxy_aRefusedZeroLeavesTheDoorOpen_thenTheFirstWiringClosesIt() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        fresh.setSupplyTokens(FIRST_SATELLITE_0, address(0));
        (address none0, address none1) = fresh.getSupplyTokens();
        assertEq(none0, address(0), "the refused pair wired no token0 satellite");
        assertEq(none1, address(0), "the refused pair wired no token1 satellite");

        vm.prank(address(factory));
        fresh.setSupplyTokens(FIRST_SATELLITE_0, FIRST_SATELLITE_1);

        _expectSupplyTokensSet(fresh, OTHER, OTHER);
        _expectSupplyTokensSet(fresh, FIRST_SATELLITE_1, FIRST_SATELLITE_0);
        _expectSupplyTokensSet(fresh, address(0), address(0));
        (address after0, address after1) = fresh.getSupplyTokens();
        assertEq(after0, FIRST_SATELLITE_0, "the first token0 satellite stays");
        assertEq(after1, FIRST_SATELLITE_1, "the first token1 satellite stays");
    }
}
