// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

/**
 * @title IMorphoVaultV2
 * @notice The Morpho Vault V2 surface the adapter reads (the asset, the roles that govern the adapter's timelocks, the
 * allocation per cap id) and the adapter factory drives while it sets up a vault it created.
 */
interface IMorphoVaultV2 {
    /**
     * @notice Transfers the owner role; only the owner.
     * @param newOwner The new owner.
     */
    function setOwner(address newOwner) external;

    /**
     * @notice Sets the curator; only the owner.
     * @param newCurator The new curator.
     */
    function setCurator(address newCurator) external;

    /**
     * @notice Grants or revokes the sentinel role; only the owner.
     * @param account The account.
     * @param newIsSentinel Whether `account` becomes a sentinel.
     */
    function setIsSentinel(address account, bool newIsSentinel) external;

    /**
     * @notice Sets the share token name; only the owner.
     * @param newName The new name.
     */
    function setName(string memory newName) external;

    /**
     * @notice Sets the share token symbol; only the owner.
     * @param newSymbol The new symbol.
     */
    function setSymbol(string memory newSymbol) external;

    /**
     * @notice Submits a timelocked call; only the curator.
     * @param data The full calldata of the call to execute after its timelock.
     */
    function submit(bytes calldata data) external;

    /**
     * @notice Grants or revokes the allocator role; timelocked.
     * @param account The account.
     * @param newIsAllocator Whether `account` becomes an allocator.
     */
    function setIsAllocator(address account, bool newIsAllocator) external;

    /**
     * @notice Sets the gate on receiving shares; timelocked.
     * @param newReceiveSharesGate The new gate; zero disables it.
     */
    function setReceiveSharesGate(address newReceiveSharesGate) external;

    /**
     * @notice Sets the gate on sending shares; timelocked.
     * @param newSendSharesGate The new gate; zero disables it.
     */
    function setSendSharesGate(address newSendSharesGate) external;

    /**
     * @notice Sets the gate on receiving assets out of the vault; timelocked.
     * @param newReceiveAssetsGate The new gate; zero disables it.
     */
    function setReceiveAssetsGate(address newReceiveAssetsGate) external;

    /**
     * @notice Sets the gate on sending assets into the vault; timelocked.
     * @param newSendAssetsGate The new gate; zero disables it.
     */
    function setSendAssetsGate(address newSendAssetsGate) external;

    /**
     * @notice Sets the registry every adapter must be listed in; timelocked.
     * @param newAdapterRegistry The new registry; zero lifts the constraint.
     */
    function setAdapterRegistry(address newAdapterRegistry) external;

    /**
     * @notice Adds an adapter; timelocked, and the adapter registry must list it.
     * @param account The adapter.
     */
    function addAdapter(address account) external;

    /**
     * @notice Removes an adapter; timelocked.
     * @param account The adapter.
     */
    function removeAdapter(address account) external;

    /**
     * @notice Increases a selector's timelock; timelocked.
     * @param selector The selector.
     * @param newDuration The new duration, in seconds; at least the current one.
     */
    function increaseTimelock(bytes4 selector, uint256 newDuration) external;

    /**
     * @notice Irreversibly disables a timelocked selector; timelocked.
     * @param selector The selector to abdicate.
     */
    function abdicate(bytes4 selector) external;

    /**
     * @notice Sets the performance fee; timelocked.
     * @param newPerformanceFee The new fee, in WAD.
     */
    function setPerformanceFee(uint256 newPerformanceFee) external;

    /**
     * @notice Sets the management fee; timelocked.
     * @param newManagementFee The new fee, in WAD per second.
     */
    function setManagementFee(uint256 newManagementFee) external;

    /**
     * @notice Sets the performance fee recipient; timelocked.
     * @param newPerformanceFeeRecipient The new recipient.
     */
    function setPerformanceFeeRecipient(address newPerformanceFeeRecipient) external;

    /**
     * @notice Sets the management fee recipient; timelocked.
     * @param newManagementFeeRecipient The new recipient.
     */
    function setManagementFeeRecipient(address newManagementFeeRecipient) external;

    /**
     * @notice Increases the absolute cap of an id; timelocked.
     * @param idData The preimage of the cap id.
     * @param newAbsoluteCap The new cap, in underlying.
     */
    function increaseAbsoluteCap(bytes memory idData, uint256 newAbsoluteCap) external;

    /**
     * @notice Increases the relative cap of an id; timelocked.
     * @param idData The preimage of the cap id.
     * @param newRelativeCap The new cap, in WAD of the vault's total assets.
     */
    function increaseRelativeCap(bytes memory idData, uint256 newRelativeCap) external;

    /**
     * @notice Sets the penalty a force deallocation through an adapter pays; timelocked.
     * @param adapter The adapter.
     * @param newForceDeallocatePenalty The new penalty, in WAD.
     */
    function setForceDeallocatePenalty(address adapter, uint256 newForceDeallocatePenalty) external;

    /**
     * @notice Sets the fastest rate at which the vault's total assets grow; only an allocator.
     * @param newMaxRate The new rate, in WAD per second.
     */
    function setMaxRate(uint256 newMaxRate) external;

    /**
     * @notice Gets the vault's underlying asset.
     * @return asset_ The asset address.
     */
    function asset() external view returns (address asset_);

    /**
     * @notice Gets the vault's curator.
     * @return curator_ The curator address.
     */
    function curator() external view returns (address curator_);

    /**
     * @notice Gets whether `account` is a vault sentinel.
     * @param account The account to check.
     * @return isSentinel_ True when `account` holds the sentinel role.
     */
    function isSentinel(address account) external view returns (bool isSentinel_);

    /**
     * @notice Gets the allocation the vault records against a cap id.
     * @param id The cap id.
     * @return allocation_ The recorded allocation, in underlying.
     */
    function allocation(bytes32 id) external view returns (uint256 allocation_);

    /**
     * @notice Gets a selector's timelock.
     * @param selector The selector.
     * @return duration_ The timelock duration, in seconds.
     */
    function timelock(bytes4 selector) external view returns (uint256 duration_);
}
