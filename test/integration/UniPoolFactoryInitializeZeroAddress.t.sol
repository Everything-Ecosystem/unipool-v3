// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { deployERC1967Proxy, deployUniPoolFactory } from "../utils/DeployArtifact.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";

contract UniPoolFactoryInitializeZeroAddressTest is Test {
    address internal constant PAIR_BEACON = address(0xBEAC01);
    address internal constant FEE_COLLECTOR = address(0xFEE);
    address internal constant SUPPLY_TOKEN_BEACON = address(0xBEAC02);
    address internal constant LP_TOKEN_BEACON = address(0xBEAC03);
    address internal constant CAPACITY_MODEL = address(0xCA9AC17);

    address internal implementation;

    function setUp() public {
        implementation = address(deployUniPoolFactory());
    }

    function _init(address pairBeacon, address feeCollector, address supplyTokenBeacon, address lpTokenBeacon)
        internal
        view
        returns (bytes memory init_)
    {
        init_ = abi.encodeCall(
            UniPoolFactory.initialize,
            (
                address(this),
                pairBeacon,
                feeCollector,
                supplyTokenBeacon,
                lpTokenBeacon,
                CAPACITY_MODEL,
                DefaultPairConfig.CORRECTION_DELAY
            )
        );
    }

    function test_initialize_storesTheBeaconsAndTheFeeCollector() public {
        bytes memory init = _init(PAIR_BEACON, FEE_COLLECTOR, SUPPLY_TOKEN_BEACON, LP_TOKEN_BEACON);
        UniPoolFactory factory = UniPoolFactory(address(deployERC1967Proxy(implementation, init)));
        assertEq(factory.getPairBeacon(), PAIR_BEACON);
        assertEq(factory.getFeeCollector(), FEE_COLLECTOR);
        assertEq(factory.getSupplyTokenBeacon(), SUPPLY_TOKEN_BEACON);
        assertEq(factory.getLPTokenBeacon(), LP_TOKEN_BEACON);
    }

    function test_initialize_revertsOnAZeroPairBeacon() public {
        bytes memory init = _init(address(0), FEE_COLLECTOR, SUPPLY_TOKEN_BEACON, LP_TOKEN_BEACON);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        deployERC1967Proxy(implementation, init);
    }

    function test_initialize_revertsOnAZeroFeeCollector() public {
        bytes memory init = _init(PAIR_BEACON, address(0), SUPPLY_TOKEN_BEACON, LP_TOKEN_BEACON);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        deployERC1967Proxy(implementation, init);
    }

    function test_initialize_revertsOnAZeroSupplyTokenBeacon() public {
        bytes memory init = _init(PAIR_BEACON, FEE_COLLECTOR, address(0), LP_TOKEN_BEACON);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        deployERC1967Proxy(implementation, init);
    }

    function test_initialize_revertsOnAZeroLPTokenBeacon() public {
        bytes memory init = _init(PAIR_BEACON, FEE_COLLECTOR, SUPPLY_TOKEN_BEACON, address(0));
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        deployERC1967Proxy(implementation, init);
    }
}
