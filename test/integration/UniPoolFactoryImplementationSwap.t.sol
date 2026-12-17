// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { Ownable } from "@openzeppelin-contracts-5/access/Ownable.sol";
import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    UniPoolFactoryNextGeneration,
    deployUniPoolFactoryNextGeneration
} from "../harness/UniPoolFactoryNextGeneration.t.sol";
import {
    deployUniPoolCapacityModelCurve,
    deployUniPoolLPToken,
    deployUniPoolSupplyToken
} from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer } from "../utils/OpenPair.sol";
import { DefaultPairConfig, GridPreset, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolFactoryImplementationSwapTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    uint64 internal constant CHANGED_DELAY = 30;

    address internal upgrader = address(0x0F6A);
    address internal configurator = address(0xC0F1);
    address internal creator = address(0xC4EA);
    address internal pauser = address(0x9A05);
    address internal unpauser = address(0x0FF9);
    address internal stranger = address(0x5712);
    address internal beaconOwner = address(0xBEAC);
    address internal collector = address(0xC011EC7);

    IUniPoolPair internal second;
    address internal model;
    address internal next;

    function setUp() public override {
        super.setUp();
        second = _create(
            owner,
            GridPreset.BASIS_POINT_TIER,
            atMinTickBuffer(factory, GridPreset.BASIS_POINT_TIER, defaultPairCreationConfig())
        );
        factory.grantRole(factory.UPGRADER_ROLE(), upgrader);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), configurator);
        factory.grantRole(factory.PAIR_CREATOR_ROLE(), creator);
        factory.grantRole(factory.PAUSER_ROLE(), pauser);
        factory.grantRole(factory.UNPAUSER_ROLE(), unpauser);

        model = address(deployUniPoolCapacityModelCurve());
        factory.setCapacityModel(model, new IUniPoolPair[](0));
        factory.setFeeCollector(collector, new IUniPoolPair[](0));
        factory.setCorrectionDelay(CHANGED_DELAY);
        next = address(deployUniPoolFactoryNextGeneration());
    }

    function _create(address from, uint24 tier, PairCreationConfig memory config)
        internal
        returns (IUniPoolPair created_)
    {
        token0.mint(from, GENESIS);
        token1.mint(from, GENESIS);
        vm.startPrank(from);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (created_,) = factory.createPairWithConfig(address(token0), address(token1), tier, GENESIS, GENESIS, lp, config);
        vm.stopPrank();
    }

    function _list(IUniPoolPair a) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = a;
    }

    function _denial(address who, bytes32 role) internal pure returns (bytes memory denial_) {
        denial_ = abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, who, role);
    }

    function _implementation() internal view returns (address implementation_) {
        implementation_ = address(uint160(uint256(vm.load(address(factory), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _upgrade() internal {
        vm.prank(upgrader);
        factory.upgradeToAndCall(next, "");
    }

    function _addresses() internal view returns (bytes memory state_) {
        state_ = abi.encode(
            factory.getPairBeacon(),
            factory.getSupplyTokenBeacon(),
            factory.getLPTokenBeacon(),
            factory.getCapacityModel(),
            factory.getFeeCollector(),
            factory.getCorrectionDelay(),
            factory.minTickBuffer(OnePercentGrid.TIER, defaultPairCreationConfig())
        );
    }

    function _registry() internal view returns (bytes memory state_) {
        state_ = abi.encode(
            factory.getAllPairsLength(),
            factory.getPairAtIndex(0),
            factory.getPairAtIndex(1),
            factory.isPair(address(pair)),
            factory.isPair(address(second)),
            factory.isPair(stranger),
            factory.getPairTier(address(pair)),
            factory.getPairTier(address(second)),
            factory.getPairCount(address(token0), address(token1)),
            factory.getPairCount(address(token1), address(token0)),
            factory.getPairBySalt(address(token0), address(token1), 0),
            factory.getPairBySalt(address(token1), address(token0), 1),
            factory.getPairsOf(address(token0), address(token1))
        );
    }

    function _roles() internal view returns (bytes memory state_) {
        address[7] memory accounts = [owner, upgrader, configurator, creator, pauser, unpauser, stranger];
        bytes32[6] memory roles = [
            factory.DEFAULT_ADMIN_ROLE(),
            factory.UPGRADER_ROLE(),
            factory.CONFIGURATOR_ROLE(),
            factory.PAIR_CREATOR_ROLE(),
            factory.PAUSER_ROLE(),
            factory.UNPAUSER_ROLE()
        ];
        bool[] memory held = new bool[](accounts.length * roles.length);
        bytes32[] memory admins = new bytes32[](roles.length);
        for (uint256 r; r < roles.length; ++r) {
            admins[r] = factory.getRoleAdmin(roles[r]);
            for (uint256 a; a < accounts.length; ++a) {
                held[r * accounts.length + a] = factory.hasRole(roles[r], accounts[a]);
            }
        }
        state_ = abi.encode(held, admins, factory.defaultAdmin(), factory.owner(), factory.defaultAdminDelay());
    }

    function test_upgradeToAndCall_keepsTheDefaultsTheRegistryAndTheRoles() public {
        bytes memory addresses = _addresses();
        bytes memory registry = _registry();
        bytes memory roles = _roles();

        _upgrade();

        assertEq(_implementation(), next, "the proxy points at the new implementation");
        assertEq(UniPoolFactoryNextGeneration(address(factory)).generation(), 2, "the new code answers");
        assertEq(_addresses(), addresses, "the beacons, the defaults and the delay");
        assertEq(_registry(), registry, "the registry");
        assertEq(_roles(), roles, "the roles");

        assertEq(factory.getCapacityModel(), model, "the default model set before the upgrade");
        assertEq(factory.getFeeCollector(), collector, "the default collector set before the upgrade");
        assertEq(factory.getCorrectionDelay(), CHANGED_DELAY, "the delay set before the upgrade");
        assertEq(factory.getAllPairsLength(), 2, "both pairs are listed");
        assertEq(factory.getPairTier(address(pair)), OnePercentGrid.TIER, "the first pair's tier");
        assertEq(factory.getPairTier(address(second)), GridPreset.BASIS_POINT_TIER, "the second pair's tier");
        assertTrue(factory.hasRole(factory.CONFIGURATOR_ROLE(), configurator), "a granted role survives");
        assertFalse(factory.hasRole(factory.CONFIGURATOR_ROLE(), upgrader), "and reaches no other account");
    }

    function test_upgradeToAndCall_leavesEveryRoleItsJobOnTheOldAndTheNewPairs() public {
        _upgrade();

        vm.prank(configurator);
        factory.setTickBuffer(40, _list(IUniPoolPair(address(pair))));
        assertEq(IUniPoolPair(address(pair)).getTickBuffer(), 40, "a pair created before the upgrade is configured");

        IUniPoolPair third = _create(
            creator, OnePercentGrid.TIER, atMinTickBuffer(factory, OnePercentGrid.TIER, defaultPairCreationConfig())
        );
        assertEq(factory.getAllPairsLength(), 3, "a creation after the upgrade is registered");
        assertEq(factory.getPairBySalt(address(token0), address(token1), 2), address(third), "under the next salt");
        assertEq(address(third.getCapacityModel()), model, "with the default model");
        assertEq(third.getFeeCollector(), collector, "and the default collector");
        assertEq(third.getPausedMask(), PairConstants.PAUSE_ALL, "born paused");

        vm.prank(unpauser);
        factory.unpause(PairConstants.PAUSE_ALL, _list(third));
        assertEq(third.getPausedMask(), 0, "the unpauser opens it");

        vm.prank(pauser);
        factory.pause(PairConstants.PAUSE_SWAP, _list(third));
        assertEq(third.getPausedMask(), PairConstants.PAUSE_SWAP, "the pauser pauses it");
    }

    function test_upgradeToAndCall_leavesTheProxyAndTheNewImplementationInitialized() public {
        _upgrade();

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        factory.initialize(
            stranger, address(1), address(1), address(1), address(1), address(1), DefaultPairConfig.CORRECTION_DELAY
        );
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        UniPoolFactory(next)
            .initialize(
                stranger, address(1), address(1), address(1), address(1), address(1), DefaultPairConfig.CORRECTION_DELAY
            );
        assertEq(factory.defaultAdmin(), owner, "the admin is the one the first initialize named");
    }

    function test_upgradeToAndCall_revertsForEveryRoleButTheUpgraders() public {
        address[5] memory others = [configurator, creator, pauser, unpauser, stranger];
        bytes32 role = factory.UPGRADER_ROLE();
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(_denial(others[i], role));
            vm.prank(others[i]);
            factory.upgradeToAndCall(next, "");
        }

        factory.revokeRole(role, owner);
        vm.expectRevert(_denial(owner, role));
        factory.upgradeToAndCall(next, "");
        assertTrue(_implementation() != next, "no refused call moved the proxy");
    }

    function test_upgradeToAndCall_revertsOnAnImplementationThatIsNotAFactory() public {
        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, address(token0)));
        vm.prank(upgrader);
        factory.upgradeToAndCall(address(token0), "");
        assertTrue(_implementation() != address(token0), "the proxy keeps its implementation");
    }

    function test_beaconUpgrades_belongToTheBeaconOwnerNotToTheFactoryRoles() public {
        address[3] memory beacons =
            [factory.getPairBeacon(), factory.getSupplyTokenBeacon(), factory.getLPTokenBeacon()];
        address[3] memory implementations = [
            address(deployUniPoolPairFillHarness()),
            address(deployUniPoolSupplyToken()),
            address(deployUniPoolLPToken())
        ];

        for (uint256 i; i < beacons.length; ++i) {
            UpgradeableBeacon beacon = UpgradeableBeacon(beacons[i]);
            address before = beacon.implementation();
            beacon.transferOwnership(beaconOwner);

            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, upgrader));
            vm.prank(upgrader);
            beacon.upgradeTo(implementations[i]);

            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
            beacon.upgradeTo(implementations[i]);

            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(factory)));
            vm.prank(address(factory));
            beacon.upgradeTo(implementations[i]);
            assertEq(beacon.implementation(), before, "a refused upgrade leaves the beacon");

            vm.prank(beaconOwner);
            beacon.upgradeTo(implementations[i]);
            assertEq(beacon.implementation(), implementations[i], "the beacon's owner upgrades it");
        }

        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        assertGt(reserve0 * reserve1, 0, "the pair still answers behind the new implementation");
        assertEq(factory.getPairBeacon(), beacons[0], "the factory names the same beacon");
    }
}
