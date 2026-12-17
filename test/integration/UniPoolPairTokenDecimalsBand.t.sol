// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairTokenDecimalsBandTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    UniPoolFactory internal factory;

    function setUp() public {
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
    }

    DecimalMockERC20 internal p0;
    DecimalMockERC20 internal p1;
    uint128 internal s0;
    uint128 internal s1;

    function _stage(uint8 dec0, uint8 dec1) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 t0, DecimalMockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.setDecimals(dec0);
        t1.setDecimals(dec1);
        s0 = uint128(1_000_000 * 10 ** uint256(dec0));
        s1 = uint128(1_000_000 * 10 ** uint256(dec1));
        t0.mint(owner, s0);
        t1.mint(owner, s1);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (p0, p1) = (t0, t1);
    }

    function _create(uint8 dec0, uint8 dec1) internal returns (IUniPoolPair pair_) {
        _stage(dec0, dec1);
        (pair_,) = createOpenPair(factory, address(p0), address(p1), 10_000, s0, s1, lp);
    }

    function _expectBandRevert(uint8 dec0, uint8 dec1) internal {
        _stage(dec0, dec1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairTokenDecimalsOutOfBand.selector);
        factory.createPairWithConfig(address(p0), address(p1), 10_000, s0, s1, lp, defaultPairCreationConfig());
    }

    function test_createPairWithConfig_admitsSixDecimals() public {
        assertTrue(address(_create(6, 18)) != address(0));
    }

    function test_createPairWithConfig_admitsEighteenBothSides() public {
        assertTrue(address(_create(18, 18)) != address(0));
    }

    function test_createPairWithConfig_admitsSixBothSides() public {
        assertTrue(address(_create(6, 6)) != address(0));
    }

    function test_createPairWithConfig_rejectsFiveDecimals() public {
        _expectBandRevert(5, 18);
    }

    function test_createPairWithConfig_rejectsTwoDecimals() public {
        _expectBandRevert(18, 2);
    }

    function test_createPairWithConfig_rejectsZeroDecimals() public {
        _expectBandRevert(0, 18);
    }

    function test_createPairWithConfig_rejectsAboveEighteen() public {
        _expectBandRevert(20, 18);
    }

    function testFuzz_createPair_admitsExactlyTheBand(uint8 rawDec) public {
        uint8 dec = uint8(bound(rawDec, 0, 24));
        if (dec >= 6 && dec <= 18) {
            assertTrue(address(_create(dec, 18)) != address(0));
        } else {
            _expectBandRevert(dec, 18);
        }
    }
}
