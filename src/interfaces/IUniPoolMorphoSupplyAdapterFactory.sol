// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IMorphoVaultV2 } from "./IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "./IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "./IUniPoolFactory.sol";
import { IUniPoolMorphoSupplyAdapter } from "./IUniPoolMorphoSupplyAdapter.sol";

/// @title UniPool Morpho Supply Adapter Factory Interface
interface IUniPoolMorphoSupplyAdapterFactory {
    /**
     * @notice Emitted when an adapter is created for a parent vault.
     * @param parentVault The Morpho Vault V2 the adapter serves.
     * @param adapter The new adapter.
     */
    event CreateAdapter(address indexed parentVault, address indexed adapter);

    /**
     * @notice Emitted when the factory hands over a vault it created and locked to its own adapter.
     * @param vault The new Morpho Vault V2.
     * @param adapter The vault's adapter, the only one its adapter registry admits.
     * @param asset The vault's underlying asset.
     * @param owner The owner the vault was handed to.
     * @param curator The curator the vault was handed to.
     */
    event CreateVault(
        address indexed vault, address indexed adapter, address indexed asset, address owner, address curator
    );

    /// @dev The provided address is zero.
    error UniPoolMorphoSupplyAdapterFactoryZeroAddress();
    /**
     * @dev A setup call targets a vault function that {createVault} does not run.
     * @param selector The refused call's selector.
     */
    error UniPoolMorphoSupplyAdapterFactorySetupCallRefused(bytes4 selector);

    /**
     * @notice Creates the adapter of a parent vault at a deterministic address; reverts if it already exists.
     * @param parentVault The Morpho Vault V2 the adapter serves.
     * @return adapter_ The new adapter.
     */
    function createAdapter(IMorphoVaultV2 parentVault) external returns (IUniPoolMorphoSupplyAdapter adapter_);

    /**
     * @notice Creates a Morpho Vault V2 whose adapter registry is this factory forever, so the vault only ever holds
     * its own adapter, runs `setup` at timelock zero, raises the timelock floor on the vault and on its adapter, then
     * hands the vault over.
     * @param asset The vault's underlying asset.
     * @param salt The caller's salt; the vault address derives from it, the caller and the asset.
     * @param owner The vault owner after the handover.
     * @param curator The vault curator after the handover.
     * @param setup Vault calls run in order: `setIsSentinel`, `setName`, `setSymbol`; `setMaxRate`, run with the
     * factory as a passing allocator, so before any raise of `setIsAllocator`'s timelock; `deposit`, funded by the
     * caller through an allowance to this factory, so before any gate that refuses it; and the curator's
     * `setIsAllocator`, gates, `increaseTimelock`, fees, fee recipients, cap increases and `setForceDeallocatePenalty`.
     * @return vault_ The new vault.
     * @return adapter_ The vault's adapter.
     */
    function createVault(address asset, bytes32 salt, address owner, address curator, bytes[] calldata setup)
        external
        returns (IMorphoVaultV2 vault_, IUniPoolMorphoSupplyAdapter adapter_);

    /**
     * @notice Gets the UniPool factory every created adapter accepts pairs from.
     * @return unipoolFactory_ The UniPool factory.
     */
    function getUniPoolFactory() external view returns (IUniPoolFactory unipoolFactory_);

    /**
     * @notice Gets the Morpho factory {createVault} deploys vaults through.
     * @return vaultFactory_ The Morpho Vault V2 factory.
     */
    function getVaultFactory() external view returns (IMorphoVaultV2Factory vaultFactory_);

    /**
     * @notice Gets the shortest timelock a created vault and its adapter hand over on their floored functions.
     * @dev A starting value: the curator can lower a floored timelock after waiting it out. `increaseTimelock` is left
     * at zero, so the curator can raise any timelock at once, to a duration that closes the function for good
     * included. `addAdapter`, `setAdapterRegistry` (abdicated) and `decreaseTimelock` are outside the floor too.
     * @return minTimelock_ The floor, in seconds.
     */
    function getMinTimelock() external view returns (uint256 minTimelock_);

    /**
     * @notice Gets the adapter created for a parent vault.
     * @param parentVault The Morpho Vault V2.
     * @return adapter_ The adapter; zero when none was created.
     */
    function getAdapter(IMorphoVaultV2 parentVault) external view returns (IUniPoolMorphoSupplyAdapter adapter_);

    /**
     * @notice Gets whether this factory created `account`.
     * @param account The account to check.
     * @return isAdapter_ True when `account` is an adapter of this factory.
     */
    function isAdapter(address account) external view returns (bool isAdapter_);

    /**
     * @notice Gets whether {createVault} created `account`.
     * @param account The account to check.
     * @return isVault_ True when `account` is a vault this factory created and locked to its own adapter.
     */
    function isVault(address account) external view returns (bool isVault_);

    /**
     * @notice The Morpho adapter-registry check, answered for the calling vault.
     * @param account The adapter the calling vault holds or wants to add.
     * @return isInRegistry_ True when `account` is the adapter this factory created for `msg.sender`.
     */
    function isInRegistry(address account) external view returns (bool isInRegistry_);
}
