// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { Address } from "@openzeppelin-contracts-5/utils/Address.sol";

import { IMorphoVaultV2 } from "../../interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../interfaces/IUniPoolFactory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../../interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import { UniPoolMorphoSupplyAdapter } from "./UniPoolMorphoSupplyAdapter.sol";

/// @title UniPoolMorphoSupplyAdapterFactory
/// @notice Deploys one {UniPoolMorphoSupplyAdapter} per Morpho Vault V2 at a CREATE2 address derived from the vault.
/// Creates Vault V2s locked to their own adapter, and is the adapter registry of those vaults.
contract UniPoolMorphoSupplyAdapterFactory is IUniPoolMorphoSupplyAdapterFactory {
    using Address for address;
    using SafeERC20 for IERC20;

    uint256 private constant FLOORED_SELECTORS = 14;
    uint256 private constant FLOORED_ADAPTER_SELECTORS = 3;

    IUniPoolFactory internal immutable UNIPOOL_FACTORY;
    IMorphoVaultV2Factory internal immutable VAULT_FACTORY;
    uint256 internal immutable MIN_TIMELOCK;

    mapping(IMorphoVaultV2 parentVault => IUniPoolMorphoSupplyAdapter adapter) internal _adapterOf;
    mapping(address account => bool isAdapter) internal _isAdapter;
    mapping(address account => bool isVault) internal _isVault;

    /// @param unipoolFactory The UniPool factory every created adapter accepts pairs from.
    /// @param vaultFactory The Morpho factory {createVault} deploys vaults through.
    /// @param minTimelock The shortest timelock a created vault and its adapter hand over on their floored functions
    /// ({IUniPoolMorphoSupplyAdapterFactory.getMinTimelock}).
    constructor(IUniPoolFactory unipoolFactory, IMorphoVaultV2Factory vaultFactory, uint256 minTimelock) {
        require(
            address(unipoolFactory) != address(0) && address(vaultFactory) != address(0),
            UniPoolMorphoSupplyAdapterFactoryZeroAddress()
        );
        UNIPOOL_FACTORY = unipoolFactory;
        VAULT_FACTORY = vaultFactory;
        MIN_TIMELOCK = minTimelock;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function createAdapter(IMorphoVaultV2 parentVault) external returns (IUniPoolMorphoSupplyAdapter adapter_) {
        adapter_ = _createAdapter(parentVault);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function createVault(address asset, bytes32 salt, address owner, address curator, bytes[] calldata setup)
        external
        returns (IMorphoVaultV2 vault_, IUniPoolMorphoSupplyAdapter adapter_)
    {
        require(owner != address(0) && curator != address(0), UniPoolMorphoSupplyAdapterFactoryZeroAddress());
        vault_ =
            IMorphoVaultV2(VAULT_FACTORY.createVaultV2(address(this), asset, keccak256(abi.encode(msg.sender, salt))));
        adapter_ = _createAdapter(vault_);

        // a new vault has every timelock at zero: the factory, as curator, submits and executes in the same call
        vault_.setCurator(address(this));
        _execute(vault_, abi.encodeCall(IMorphoVaultV2.addAdapter, (address(adapter_))));
        _execute(vault_, abi.encodeCall(IMorphoVaultV2.setAdapterRegistry, (address(this))));
        _execute(vault_, abi.encodeCall(IMorphoVaultV2.abdicate, (IMorphoVaultV2.setAdapterRegistry.selector)));
        uint256 length = setup.length;
        for (uint256 i; i < length; ++i) {
            _runSetupCall(vault_, setup[i]);
        }
        _raiseTimelockFloor(vault_, adapter_);
        vault_.setCurator(curator);
        vault_.setOwner(owner);

        _isVault[address(vault_)] = true;
        emit CreateVault(address(vault_), address(adapter_), asset, owner, curator);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function getUniPoolFactory() external view returns (IUniPoolFactory unipoolFactory_) {
        unipoolFactory_ = UNIPOOL_FACTORY;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function getVaultFactory() external view returns (IMorphoVaultV2Factory vaultFactory_) {
        vaultFactory_ = VAULT_FACTORY;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function getMinTimelock() external view returns (uint256 minTimelock_) {
        minTimelock_ = MIN_TIMELOCK;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function getAdapter(IMorphoVaultV2 parentVault) external view returns (IUniPoolMorphoSupplyAdapter adapter_) {
        adapter_ = _adapterOf[parentVault];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function isAdapter(address account) external view returns (bool isAdapter_) {
        isAdapter_ = _isAdapter[account];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function isVault(address account) external view returns (bool isVault_) {
        isVault_ = _isVault[account];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapterFactory
    function isInRegistry(address account) external view returns (bool isInRegistry_) {
        // scoped to the caller: the vault sums `realAssets` over its adapters, so another vault's adapter would
        // count that vault's position as its own
        address adapter = address(_adapterOf[IMorphoVaultV2(msg.sender)]);
        isInRegistry_ = adapter != address(0) && adapter == account;
    }

    /// @param parentVault The Morpho Vault V2 the adapter serves.
    /// @return adapter_ The new adapter.
    function _createAdapter(IMorphoVaultV2 parentVault) private returns (IUniPoolMorphoSupplyAdapter adapter_) {
        adapter_ = new UniPoolMorphoSupplyAdapter{ salt: bytes32(0) }(parentVault, UNIPOOL_FACTORY);
        _adapterOf[parentVault] = adapter_;
        _isAdapter[address(adapter_)] = true;
        emit CreateAdapter(address(parentVault), address(adapter_));
    }

    /// @notice Runs one setup call: an owner call directly, `setMaxRate` as a passing allocator, `deposit` with the
    /// caller's assets, a curator call through submit-and-execute.
    /// @param vault The vault being set up.
    /// @param call The full calldata of the vault call.
    function _runSetupCall(IMorphoVaultV2 vault, bytes calldata call) private {
        // SAFETY: only the leading selector is wanted
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 selector = bytes4(call);
        if (_isOwnerSetup(selector)) {
            address(vault).functionCall(call);
        } else if (selector == IMorphoVaultV2.setMaxRate.selector) {
            // an allocator call: the factory holds the role for this call alone, granted and revoked while
            // `setIsAllocator` is still at timelock zero
            _execute(vault, abi.encodeCall(IMorphoVaultV2.setIsAllocator, (address(this), true)));
            address(vault).functionCall(call);
            _execute(vault, abi.encodeCall(IMorphoVaultV2.setIsAllocator, (address(this), false)));
        } else if (selector == IERC4626.deposit.selector) {
            (uint256 assets,) = abi.decode(call[4:], (uint256, address));
            IERC20 asset = IERC20(vault.asset());
            asset.safeTransferFrom(msg.sender, address(this), assets);
            // exact allowance: the deposit pulls all of it, so nothing stays approved to the vault
            asset.forceApprove(address(vault), assets);
            address(vault).functionCall(call);
        } else {
            require(_isCuratorSetup(selector), UniPoolMorphoSupplyAdapterFactorySetupCallRefused(selector));
            _execute(vault, call);
        }
    }

    /// @notice Submits and executes a timelocked vault call; executes only while the call's timelock is zero.
    /// @param vault The vault.
    /// @param data The full calldata of the call.
    function _execute(IMorphoVaultV2 vault, bytes memory data) private {
        vault.submit(data);
        address(vault).functionCall(data);
    }

    /// @notice Raises the timelock of every floored vault and adapter selector to the floor, unless setup already set
    /// it higher.
    /// @param vault The vault.
    /// @param adapter The vault's adapter, whose curator the factory still is.
    function _raiseTimelockFloor(IMorphoVaultV2 vault, IUniPoolMorphoSupplyAdapter adapter) private {
        bytes4[FLOORED_SELECTORS] memory selectors = _flooredSelectors();
        for (uint256 i; i < FLOORED_SELECTORS; ++i) {
            if (vault.timelock(selectors[i]) < MIN_TIMELOCK) {
                _execute(vault, abi.encodeCall(IMorphoVaultV2.increaseTimelock, (selectors[i], MIN_TIMELOCK)));
            }
        }
        bytes4[FLOORED_ADAPTER_SELECTORS] memory adapterSelectors = _flooredAdapterSelectors();
        for (uint256 i; i < FLOORED_ADAPTER_SELECTORS; ++i) {
            if (adapter.getTimelock(adapterSelectors[i]) < MIN_TIMELOCK) {
                bytes memory data =
                    abi.encodeCall(IUniPoolMorphoSupplyAdapter.increaseTimelock, (adapterSelectors[i], MIN_TIMELOCK));
                adapter.submit(data);
                address(adapter).functionCall(data);
            }
        }
    }

    /// @param selector The setup call's selector.
    /// @return isOwnerSetup_ True for an owner function setup may call.
    function _isOwnerSetup(bytes4 selector) private pure returns (bool isOwnerSetup_) {
        isOwnerSetup_ = selector == IMorphoVaultV2.setIsSentinel.selector || selector == IMorphoVaultV2.setName.selector
            || selector == IMorphoVaultV2.setSymbol.selector;
    }

    /// @param selector The setup call's selector.
    /// @return isCuratorSetup_ True for a curator function setup may call.
    function _isCuratorSetup(bytes4 selector) private pure returns (bool isCuratorSetup_) {
        // never `submit` or `multicall`, as a call left pending at timelock zero still executes once the floor is up;
        // never `removeAdapter` or `abdicate`, as the vault is handed over holding its adapter, with every function
        // still reachable
        if (selector == IMorphoVaultV2.increaseTimelock.selector) return true;
        if (selector == IMorphoVaultV2.removeAdapter.selector || selector == IMorphoVaultV2.abdicate.selector) {
            return false;
        }
        bytes4[FLOORED_SELECTORS] memory floored = _flooredSelectors();
        for (uint256 i; i < FLOORED_SELECTORS; ++i) {
            if (floored[i] == selector) return true;
        }
    }

    /// @return selectors_ The timelocked vault functions whose timelock starts at the floor.
    function _flooredSelectors() private pure returns (bytes4[FLOORED_SELECTORS] memory selectors_) {
        // every timelocked function that can cost a depositor. Left out: `increaseTimelock` (hardening stays
        // instant), `addAdapter` (the registry admits only the vault's own adapter), `setAdapterRegistry` (abdicated)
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

    /// @return selectors_ The timelocked adapter functions whose timelock starts at the floor.
    function _flooredAdapterSelectors() private pure returns (bytes4[FLOORED_ADAPTER_SELECTORS] memory selectors_) {
        // a write-off marks the vault down, a restore marks it back up under the performance fee, and abdication can
        // remove the write-off for good. Left out, as on the vault: `increaseTimelock` (hardening stays instant)
        selectors_ = [
            IUniPoolMorphoSupplyAdapter.writeOff.selector,
            IUniPoolMorphoSupplyAdapter.restore.selector,
            IUniPoolMorphoSupplyAdapter.abdicate.selector
        ];
    }
}
