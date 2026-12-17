// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import {
    IAccessControlDefaultAdminRules
} from "@openzeppelin-contracts-5/access/extensions/IAccessControlDefaultAdminRules.sol";
import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";

import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { deployUniPoolFactory } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryRoleLifecycleTest is UniPoolPairFillFixture {
    struct Job {
        string name;
        bytes32 role;
        address holder;
        bytes data;
    }

    uint128 internal constant GENESIS = 1_000_000e18;
    uint256 internal constant JOBS = 5;

    address internal upgrader = address(0x0F6A);
    address internal configurator = address(0xC0F1);
    address internal creator = address(0xC4EA);
    address internal pauser = address(0x9A05);
    address internal unpauser = address(0x0FF9);
    address internal stranger = address(0x5712);

    address internal nextImplementation;

    function setUp() public override {
        super.setUp();
        nextImplementation = address(deployUniPoolFactory());
        factory.grantRole(factory.UPGRADER_ROLE(), upgrader);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), configurator);
        factory.grantRole(factory.PAIR_CREATOR_ROLE(), creator);
        factory.grantRole(factory.PAUSER_ROLE(), pauser);
        factory.grantRole(factory.UNPAUSER_ROLE(), unpauser);

        token0.mint(creator, GENESIS);
        token1.mint(creator, GENESIS);
        vm.startPrank(creator);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        vm.stopPrank();
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _jobs() internal view returns (Job[] memory jobs_) {
        jobs_ = new Job[](JOBS);
        jobs_[0] = Job({
            name: "upgradeToAndCall",
            role: factory.UPGRADER_ROLE(),
            holder: upgrader,
            data: abi.encodeCall(factory.upgradeToAndCall, (nextImplementation, ""))
        });
        jobs_[1] = Job({
            name: "setCorrectionDelay",
            role: factory.CONFIGURATOR_ROLE(),
            holder: configurator,
            data: abi.encodeCall(IUniPoolFactory.setCorrectionDelay, (2))
        });
        jobs_[2] = Job({
            name: "createPairWithConfig",
            role: factory.PAIR_CREATOR_ROLE(),
            holder: creator,
            data: abi.encodeCall(
                IUniPoolFactory.createPairWithConfig,
                (
                    address(token0),
                    address(token1),
                    OnePercentGrid.TIER,
                    GENESIS,
                    GENESIS,
                    lp,
                    defaultPairCreationConfig()
                )
            )
        });
        jobs_[3] = Job({
            name: "pause",
            role: factory.PAUSER_ROLE(),
            holder: pauser,
            data: abi.encodeCall(IUniPoolFactory.pause, (PairConstants.PAUSE_SWAP, _pairs()))
        });
        jobs_[4] = Job({
            name: "unpause",
            role: factory.UNPAUSER_ROLE(),
            holder: unpauser,
            data: abi.encodeCall(IUniPoolFactory.unpause, (PairConstants.PAUSE_SWAP, _pairs()))
        });
    }

    function _run(Job memory job, address caller) internal returns (bool ok_, bytes memory returned_) {
        vm.prank(caller);
        (ok_, returned_) = address(factory).call(job.data);
    }

    function _denial(address who, bytes32 role) internal pure returns (bytes memory denial_) {
        denial_ = abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, who, role);
    }

    function _implementation() internal view returns (address implementation_) {
        implementation_ = address(uint160(uint256(vm.load(address(factory), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function test_roles_eachHolderHoldsItsRoleAndNoOther() public view {
        Job[] memory jobs = _jobs();
        for (uint256 i; i < JOBS; ++i) {
            for (uint256 j; j < JOBS; ++j) {
                assertEq(factory.hasRole(jobs[j].role, jobs[i].holder), i == j, jobs[j].name);
            }
            assertFalse(factory.hasRole(factory.DEFAULT_ADMIN_ROLE(), jobs[i].holder), "no holder is the admin");
        }
    }

    function test_roles_theUpgraderAloneUpgrades() public {
        vm.prank(upgrader);
        factory.upgradeToAndCall(nextImplementation, "");
        assertEq(_implementation(), nextImplementation, "the proxy points at the new implementation");
    }

    function test_roles_theConfiguratorAloneConfigures() public {
        vm.prank(configurator);
        factory.setCorrectionDelay(2);
        assertEq(factory.getCorrectionDelay(), 2, "the delay is set");

        vm.prank(configurator);
        factory.setTickBuffer(14, _pairs());
        assertEq(IUniPoolPair(address(pair)).getTickBuffer(), 14, "a pair setter goes through");
    }

    function test_roles_thePairCreatorAloneCreatesAndPaysTheGenesisItself() public {
        vm.prank(creator);
        (IUniPoolPair created, uint256 lpAmount) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );

        assertTrue(factory.isPair(address(created)), "registered");
        assertGt(lpAmount, 0, "the genesis LP is minted");
        assertEq(token0.balanceOf(creator), 0, "the creator paid token0");
        assertEq(token1.balanceOf(creator), 0, "the creator paid token1");
        assertEq(created.getPausedMask(), PairConstants.PAUSE_ALL, "the creator cannot open it");

        IUniPoolPair[] memory list = new IUniPoolPair[](1);
        list[0] = created;
        vm.expectRevert(_denial(creator, factory.UNPAUSER_ROLE()));
        vm.prank(creator);
        factory.unpause(PairConstants.PAUSE_ALL, list);
    }

    function test_roles_thePauserAlonePausesAndTheUnpauserAloneUnpauses() public {
        vm.prank(pauser);
        factory.pause(PairConstants.PAUSE_SWAP, _pairs());
        assertEq(IUniPoolPair(address(pair)).getPausedMask(), PairConstants.PAUSE_SWAP, "paused");

        vm.prank(unpauser);
        factory.unpause(PairConstants.PAUSE_SWAP, _pairs());
        assertEq(IUniPoolPair(address(pair)).getPausedMask(), 0, "unpaused");
    }

    function test_roles_eachSingleRoleHolderIsDeniedEveryOtherRolesJob() public {
        Job[] memory jobs = _jobs();
        for (uint256 i; i < JOBS; ++i) {
            for (uint256 j; j < JOBS; ++j) {
                if (i == j) continue;
                (bool ok, bytes memory returned) = _run(jobs[j], jobs[i].holder);
                assertFalse(ok, jobs[j].name);
                assertEq(returned, _denial(jobs[i].holder, jobs[j].role), jobs[j].name);
            }
        }
        assertTrue(_implementation() != nextImplementation, "no denied call upgraded the proxy");
        assertEq(factory.getAllPairsLength(), 1, "no denied call created a pair");
        assertEq(IUniPoolPair(address(pair)).getPausedMask(), 0, "no denied call paused the pair");
    }

    function test_roles_noSingleRoleHolderGrantsOrRevokes() public {
        Job[] memory jobs = _jobs();
        bytes32 admin = factory.DEFAULT_ADMIN_ROLE();
        for (uint256 i; i < JOBS; ++i) {
            vm.expectRevert(_denial(jobs[i].holder, admin));
            vm.prank(jobs[i].holder);
            factory.grantRole(jobs[i].role, stranger);

            vm.expectRevert(_denial(jobs[i].holder, admin));
            vm.prank(jobs[i].holder);
            factory.revokeRole(jobs[i].role, owner);
        }
    }

    function test_renounceRole_aHolderGivesUpItsRoleAndIsThenDenied() public {
        bytes32 role = factory.PAUSER_ROLE();

        vm.expectEmit(true, true, true, true, address(factory));
        emit IAccessControl.RoleRevoked(role, pauser, pauser);
        vm.prank(pauser);
        factory.renounceRole(role, pauser);

        assertFalse(factory.hasRole(role, pauser), "the role is gone");
        vm.expectRevert(_denial(pauser, role));
        vm.prank(pauser);
        factory.pause(PairConstants.PAUSE_SWAP, _pairs());
        assertTrue(factory.hasRole(role, owner), "the other holder keeps it");
    }

    function test_renounceRole_revertsForAnyoneButTheAccountItself() public {
        bytes32 role = factory.PAUSER_ROLE();

        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        vm.prank(stranger);
        factory.renounceRole(role, pauser);

        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        factory.renounceRole(role, pauser);

        assertTrue(factory.hasRole(role, pauser), "the holder keeps its role");
    }

    function test_renounceRole_ofARoleNotHeldChangesNothing() public {
        bytes32 role = factory.UPGRADER_ROLE();
        vm.prank(pauser);
        factory.renounceRole(role, pauser);

        assertTrue(factory.hasRole(role, upgrader), "the upgrader keeps its role");
        assertTrue(factory.hasRole(factory.PAUSER_ROLE(), pauser), "the caller keeps its own");
    }

    function test_renounceRole_revertsForTheDefaultAdminWithoutAScheduledRenounce() public {
        bytes32 admin = factory.DEFAULT_ADMIN_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, 0)
        );
        factory.renounceRole(admin, owner);
        assertEq(factory.defaultAdmin(), owner, "the admin stays");
    }

    function test_cancelDefaultAdminTransfer_aCancelledTransferCannotBeAccepted() public {
        address newAdmin = address(0xAD);
        factory.beginDefaultAdminTransfer(newAdmin);
        (address pending, uint48 schedule) = factory.pendingDefaultAdmin();
        assertEq(pending, newAdmin, "the transfer is pending");

        factory.cancelDefaultAdminTransfer();
        (pending,) = factory.pendingDefaultAdmin();
        assertEq(pending, address(0), "the transfer is cancelled");

        vm.warp(uint256(schedule) + 1);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, newAdmin)
        );
        vm.prank(newAdmin);
        factory.acceptDefaultAdminTransfer();

        assertEq(factory.defaultAdmin(), owner, "the admin did not move");
        assertFalse(factory.hasRole(factory.DEFAULT_ADMIN_ROLE(), newAdmin), "the candidate holds nothing");
    }

    function test_cancelDefaultAdminTransfer_aSecondTransferReplacesTheFirstCandidate() public {
        address first = address(0xAD);
        address second = address(0xAD2);
        factory.beginDefaultAdminTransfer(first);
        factory.beginDefaultAdminTransfer(second);
        (, uint48 schedule) = factory.pendingDefaultAdmin();

        vm.warp(uint256(schedule) + 1);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, first)
        );
        vm.prank(first);
        factory.acceptDefaultAdminTransfer();

        vm.prank(second);
        factory.acceptDefaultAdminTransfer();
        assertEq(factory.defaultAdmin(), second, "the last candidate named takes the role");
    }

    function test_changeDefaultAdminDelay_appliesOnlyOnceItsOwnWaitHasPassed() public {
        factory.changeDefaultAdminDelay(3 days);
        (uint48 newDelay, uint48 schedule) = factory.pendingDefaultAdminDelay();
        assertEq(newDelay, 3 days, "the pending delay");
        assertEq(schedule, vm.getBlockTimestamp() + 3 days, "an increase waits for the new delay");
        assertEq(factory.defaultAdminDelay(), 1 days, "the old delay still applies");

        vm.warp(uint256(schedule));
        assertEq(factory.defaultAdminDelay(), 1 days, "the old delay applies up to the schedule");
        vm.warp(uint256(schedule) + 1);
        assertEq(factory.defaultAdminDelay(), 3 days, "the new delay applies once the schedule has passed");

        address newAdmin = address(0xAD);
        factory.beginDefaultAdminTransfer(newAdmin);
        (, uint48 transferSchedule) = factory.pendingDefaultAdmin();
        assertEq(transferSchedule, vm.getBlockTimestamp() + 3 days, "a transfer now waits three days");

        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, transferSchedule
            )
        );
        vm.prank(newAdmin);
        factory.acceptDefaultAdminTransfer();

        vm.warp(uint256(transferSchedule) + 1);
        vm.prank(newAdmin);
        factory.acceptDefaultAdminTransfer();
        assertEq(factory.defaultAdmin(), newAdmin, "accepted after the longer delay");
    }

    function test_rollbackDefaultAdminDelay_dropsAPendingDelayChange() public {
        factory.changeDefaultAdminDelay(3 days);
        factory.rollbackDefaultAdminDelay();

        (uint48 newDelay, uint48 schedule) = factory.pendingDefaultAdminDelay();
        assertEq(newDelay, 0, "no pending delay");
        assertEq(schedule, 0, "no schedule");
        vm.warp(vm.getBlockTimestamp() + 4 days);
        assertEq(factory.defaultAdminDelay(), 1 days, "the delay never changed");
    }
}
