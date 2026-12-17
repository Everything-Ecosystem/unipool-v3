// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";

import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { ErrorsLib } from "../vendor/morpho-vault-v2/libraries/ErrorsLib.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract ClosedGate {
    function canReceiveShares(address) external pure returns (bool allowed_) {
        allowed_ = false;
    }

    function canSendAssets(address) external pure returns (bool allowed_) {
        allowed_ = false;
    }
}

contract UniPoolMorphoSupplyAdapterFactorySetupOrderingTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant MIN_TIMELOCK = 3 days;
    uint256 internal constant SEED = 1e9;
    uint256 internal constant FLOORED = 14;

    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address internal vaultOwner = address(0x0A11);
    address internal vaultCurator = address(0xC04A);

    VaultV2Factory internal vaultFactory;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;
    UniPoolMorphoSupplyAdapterFactory internal floorlessFactory;

    function setUp() public override {
        super.setUp();
        vaultFactory = new VaultV2Factory();
        adapterFactory = deployUniPoolMorphoSupplyAdapterFactory(
            factory, IMorphoVaultV2Factory(address(vaultFactory)), MIN_TIMELOCK
        );
        floorlessFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(vaultFactory)), 0);
        token0.mint(address(this), 2 * SEED);
        token0.approve(address(adapterFactory), SEED);
        token0.approve(address(floorlessFactory), SEED);
    }

    function _flooredSelectors() internal pure returns (bytes4[14] memory selectors_) {
        selectors_ = [
            IMorphoVaultV2.setIsAllocator.selector,
            IMorphoVaultV2.setReceiveSharesGate.selector,
            IMorphoVaultV2.setSendSharesGate.selector,
            IMorphoVaultV2.setReceiveAssetsGate.selector,
            IMorphoVaultV2.setSendAssetsGate.selector,
            IMorphoVaultV2.removeAdapter.selector,
            IMorphoVaultV2.abdicate.selector,
            IMorphoVaultV2.setPerformanceFee.selector,
            IMorphoVaultV2.setManagementFee.selector,
            IMorphoVaultV2.setPerformanceFeeRecipient.selector,
            IMorphoVaultV2.setManagementFeeRecipient.selector,
            IMorphoVaultV2.increaseAbsoluteCap.selector,
            IMorphoVaultV2.increaseRelativeCap.selector,
            IMorphoVaultV2.setForceDeallocatePenalty.selector
        ];
    }

    function _raise(bytes4 selector, uint256 duration) internal pure returns (bytes memory call_) {
        call_ = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (selector, duration));
    }

    function _delayIncreaseTimelock() internal pure returns (bytes memory call_) {
        call_ = _raise(IMorphoVaultV2.increaseTimelock.selector, 1 days);
    }

    function _floorRaisedBySetupThenIncreaseTimelockDelayed(uint256 duration, uint256 omitted)
        internal
        pure
        returns (bytes[] memory setup_)
    {
        bytes4[14] memory selectors = _flooredSelectors();
        setup_ = new bytes[](omitted < FLOORED ? FLOORED : FLOORED + 1);
        uint256 next;
        for (uint256 i; i < FLOORED; ++i) {
            if (i != omitted) setup_[next++] = _raise(selectors[i], duration);
        }
        setup_[next] = _delayIncreaseTimelock();
    }

    function _one(bytes memory call) internal pure returns (bytes[] memory setup_) {
        setup_ = new bytes[](1);
        setup_[0] = call;
    }

    function _two(bytes memory first, bytes memory second) internal pure returns (bytes[] memory setup_) {
        setup_ = new bytes[](2);
        (setup_[0], setup_[1]) = (first, second);
    }

    function _create(UniPoolMorphoSupplyAdapterFactory from, bytes[] memory setup)
        internal
        returns (VaultV2 vault_, UniPoolMorphoSupplyAdapter adapter_)
    {
        (IMorphoVaultV2 vault, IUniPoolMorphoSupplyAdapter adapter) =
            from.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        (vault_, adapter_) = (VaultV2(address(vault)), UniPoolMorphoSupplyAdapter(address(adapter)));
    }

    function test_createVault_revertsWhenSetupDelaysIncreaseTimelockBeforeTheFloorIsUp() public {
        vm.expectRevert(ErrorsLib.TimelockNotExpired.selector);
        adapterFactory.createVault(
            address(token0), bytes32(0), vaultOwner, vaultCurator, _one(_delayIncreaseTimelock())
        );
    }

    function test_createVault_succeedsWhenSetupRaisesEveryFlooredSelectorBeforeDelayingIncreaseTimelock() public {
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) =
            _create(adapterFactory, _floorRaisedBySetupThenIncreaseTimelockDelayed(MIN_TIMELOCK, FLOORED));

        bytes4[14] memory selectors = _flooredSelectors();
        for (uint256 i; i < FLOORED; ++i) {
            assertEq(vault.timelock(selectors[i]), MIN_TIMELOCK, "the floor setup raised");
        }
        assertEq(vault.timelock(IMorphoVaultV2.increaseTimelock.selector), 1 days, "hardening now waits");
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.writeOff.selector), MIN_TIMELOCK, "adapter floor");
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.increaseTimelock.selector), 0, "adapter hardening");
        assertEq(vault.owner(), vaultOwner, "the owner role is handed over");
        assertEq(vault.curator(), vaultCurator, "the curator role is handed over");
    }

    function test_createVault_revertsWhenSetupLeavesAnyOneFlooredSelectorUnraisedBeforeTheDelay() public {
        for (uint256 omitted; omitted < FLOORED; ++omitted) {
            bytes[] memory setup = _floorRaisedBySetupThenIncreaseTimelockDelayed(MIN_TIMELOCK, omitted);
            vm.expectRevert(ErrorsLib.TimelockNotExpired.selector);
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        }
    }

    function test_createVault_revertsWhenSetupRaisesTheFlooredSelectorsOneSecondShortBeforeTheDelay() public {
        bytes[] memory setup = _floorRaisedBySetupThenIncreaseTimelockDelayed(MIN_TIMELOCK - 1, FLOORED);

        vm.expectRevert(ErrorsLib.TimelockNotExpired.selector);
        adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
    }

    function test_createVault_revertsWhenARaiseFollowsTheDelayOfIncreaseTimelockInSetup() public {
        bytes[] memory setup =
            _two(_delayIncreaseTimelock(), _raise(IMorphoVaultV2.setIsAllocator.selector, MIN_TIMELOCK));

        vm.expectRevert(ErrorsLib.TimelockNotExpired.selector);
        floorlessFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
    }

    function test_createVault_withAZeroFloorRaisesNoTimelockOnTheVaultOrItsAdapter() public {
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) = _create(floorlessFactory, new bytes[](0));

        bytes4[14] memory selectors = _flooredSelectors();
        for (uint256 i; i < FLOORED; ++i) {
            assertEq(vault.timelock(selectors[i]), 0, "zero means no floor");
        }
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.writeOff.selector), 0, "no floor on writeOff");
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.restore.selector), 0, "no floor on restore");
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.abdicate.selector), 0, "no floor on abdicate");
        assertEq(floorlessFactory.getMinTimelock(), 0, "the factory reports its floor");
        assertTrue(floorlessFactory.isVault(address(vault)), "the vault is registered");
        assertEq(vault.curator(), vaultCurator, "the curator role is handed over");
    }

    function test_createVault_withAZeroFloorKeepsWhatSetupRaisedAndAdmitsADelayOfIncreaseTimelockAlone() public {
        bytes[] memory setup = _two(_raise(IMorphoVaultV2.setIsAllocator.selector, 7 days), _delayIncreaseTimelock());

        (VaultV2 vault,) = _create(floorlessFactory, setup);

        assertEq(vault.timelock(IMorphoVaultV2.setIsAllocator.selector), 7 days, "the setup's raise stands");
        assertEq(vault.timelock(IMorphoVaultV2.increaseTimelock.selector), 1 days, "the delay stands");
        assertEq(vault.timelock(IMorphoVaultV2.removeAdapter.selector), 0, "nothing else is raised");
    }

    function test_createVault_aDepositAfterAReceiveSharesGateThatRefusesItReverts() public {
        address gate = address(new ClosedGate());
        bytes[] memory setup = _two(
            abi.encodeCall(IMorphoVaultV2.setReceiveSharesGate, (gate)), abi.encodeCall(IERC4626.deposit, (SEED, DEAD))
        );

        vm.expectRevert(ErrorsLib.CannotReceiveShares.selector);
        adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);

        assertEq(token0.balanceOf(address(this)), 2 * SEED, "the seed stayed with the caller");
    }

    function test_createVault_aDepositAfterASendAssetsGateThatRefusesTheFactoryReverts() public {
        address gate = address(new ClosedGate());
        bytes[] memory setup = _two(
            abi.encodeCall(IMorphoVaultV2.setSendAssetsGate, (gate)), abi.encodeCall(IERC4626.deposit, (SEED, DEAD))
        );

        vm.expectRevert(ErrorsLib.CannotSendAssets.selector);
        adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
    }

    function test_createVault_aDepositBeforeTheGatesThatWouldRefuseItLandsAndTheGatesStand() public {
        address gate = address(new ClosedGate());
        bytes[] memory setup = new bytes[](3);
        setup[0] = abi.encodeCall(IERC4626.deposit, (SEED, DEAD));
        setup[1] = abi.encodeCall(IMorphoVaultV2.setReceiveSharesGate, (gate));
        setup[2] = abi.encodeCall(IMorphoVaultV2.setSendAssetsGate, (gate));

        (VaultV2 vault,) = _create(adapterFactory, setup);

        assertEq(vault.totalAssets(), SEED, "the seed deposit landed");
        assertEq(vault.balanceOf(DEAD), vault.totalSupply(), "its shares went to the named receiver");
        assertEq(vault.receiveSharesGate(), gate, "the receive-shares gate stands");
        assertEq(vault.sendAssetsGate(), gate, "the send-assets gate stands");
        assertEq(token0.balanceOf(address(adapterFactory)), 0, "the factory keeps nothing");
        assertEq(token0.allowance(address(adapterFactory), address(vault)), 0, "no allowance is left");
    }

    function test_createVault_revertsOnTheAddressAVaultMadeDirectlyAtMorphosFactoryAlreadyTook() public {
        bytes32 salt = bytes32(uint256(7));
        address stray = vaultFactory.createVaultV2(
            address(adapterFactory), address(token0), keccak256(abi.encode(address(this), salt))
        );

        try adapterFactory.createVault(address(token0), salt, vaultOwner, vaultCurator, new bytes[](0)) {
            assertTrue(false, "a vault was created at a taken address");
        } catch (bytes memory err) {
            assertEq(err.length, 0, "the collision reverts without data");
        }

        assertFalse(adapterFactory.isVault(stray), "the stray vault is not registered");
        assertEq(address(adapterFactory.getAdapter(IMorphoVaultV2(stray))), address(0), "it has no adapter here");
        assertEq(VaultV2(stray).owner(), address(adapterFactory), "its owner is the factory");
        assertEq(VaultV2(stray).curator(), address(0), "nobody curates it");
    }

    function test_createVault_afterACollisionAnotherSaltOrAnotherCallerStillCreatesAVault() public {
        bytes32 salt = bytes32(uint256(7));
        address stray = vaultFactory.createVaultV2(
            address(adapterFactory), address(token0), keccak256(abi.encode(address(this), salt))
        );

        (IMorphoVaultV2 next,) =
            adapterFactory.createVault(address(token0), bytes32(uint256(8)), vaultOwner, vaultCurator, new bytes[](0));
        vm.prank(address(0xBEEF));
        (IMorphoVaultV2 others,) =
            adapterFactory.createVault(address(token0), salt, vaultOwner, vaultCurator, new bytes[](0));

        assertTrue(address(next) != stray && address(others) != stray, "both landed elsewhere");
        assertTrue(adapterFactory.isVault(address(next)), "the next salt is registered");
        assertTrue(adapterFactory.isVault(address(others)), "another caller's same salt is registered");
    }
}
