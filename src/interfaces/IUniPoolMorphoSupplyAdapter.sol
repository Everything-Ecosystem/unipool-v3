// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IMorphoVaultV2 } from "./IMorphoVaultV2.sol";
import { IMorphoVaultV2Adapter } from "./IMorphoVaultV2Adapter.sol";
import { IUniPoolFactory } from "./IUniPoolFactory.sol";
import { IUniPoolPair } from "./IUniPoolPair.sol";

/**
 * @notice The cached admission record of a pair the adapter lends into.
 * @param known Whether the pair passed admission: it holds the vault asset and the UniPool factory created it.
 * @param isToken0 Whether the vault asset is the pair's token0.
 * @param counterToken The pair's other token — the collateral borrowers post against the vault asset.
 */
struct AdapterPairInfo {
    bool known;
    bool isToken0;
    IERC20 counterToken;
}

/**
 * @title UniPool Morpho Supply Adapter Interface
 * @notice A Morpho Vault V2 adapter over UniPool standalone supply. One adapter serves one parent vault and lends the
 * vault's asset into up to {getMaxPairs} factory pairs that hold it on either side; the allocation `data` is the
 * ABI-encoded pair. It values only the supply shares it minted itself ({getSupplyShares}): a position lent to it or
 * transferred to it is ignored, and can never be withdrawn through the vault. The curator realizes a loss the pair
 * does not book with a timelocked {writeOff}, and takes it back with {restore}.
 */
interface IUniPoolMorphoSupplyAdapter is IMorphoVaultV2Adapter {
    /**
     * @notice Emitted when the curator submits a timelocked call.
     * @param selector The function selector of the submitted call.
     * @param data The full calldata of the submitted call.
     * @param executableAt The timestamp from which the call can be executed.
     */
    event Submit(bytes4 indexed selector, bytes data, uint256 executableAt);

    /**
     * @notice Emitted when a pending timelocked call is revoked.
     * @param sender The curator or sentinel that revoked it.
     * @param selector The function selector of the revoked call.
     * @param data The full calldata of the revoked call.
     */
    event Revoke(address indexed sender, bytes4 indexed selector, bytes data);

    /**
     * @notice Emitted when a timelocked call is executed.
     * @param selector The function selector of the executed call.
     * @param data The full calldata of the executed call.
     */
    event Accept(bytes4 indexed selector, bytes data);

    /**
     * @notice Emitted when a selector is abdicated: its timelocked calls can never be executed again.
     * @param selector The abdicated selector.
     */
    event Abdicate(bytes4 indexed selector);

    /**
     * @notice Emitted when a selector's timelock is increased.
     * @param selector The selector.
     * @param newDuration The new timelock duration, in seconds.
     */
    event IncreaseTimelock(bytes4 indexed selector, uint256 newDuration);

    /**
     * @notice Emitted when a selector's timelock is decreased.
     * @param selector The selector.
     * @param newDuration The new timelock duration, in seconds.
     */
    event DecreaseTimelock(bytes4 indexed selector, uint256 newDuration);

    /**
     * @notice Emitted when supply shares on a pair are written off.
     * @param pair The pair.
     * @param shares The shares moved out of {realAssets}.
     */
    event WriteOff(IUniPoolPair indexed pair, uint128 shares);

    /**
     * @notice Emitted when written-off supply shares on a pair are restored.
     * @param pair The pair.
     * @param shares The shares moved back into {realAssets}.
     */
    event Restore(IUniPoolPair indexed pair, uint128 shares);

    /**
     * @notice Emitted after an allocation into a pair.
     * @param pair The pair supplied.
     * @param newAllocation The value of the adapter's own shares on the pair after the call, in underlying.
     * @param assets The underlying lent by this call.
     */
    event Allocate(IUniPoolPair indexed pair, uint256 newAllocation, uint256 assets);

    /**
     * @notice Emitted after a deallocation from a pair.
     * @param pair The pair withdrawn from.
     * @param newAllocation The value of the adapter's own shares on the pair after the call, in underlying.
     * @param assets The underlying withdrawn by this call.
     */
    event Deallocate(IUniPoolPair indexed pair, uint256 newAllocation, uint256 assets);

    /// @dev The caller lacks the role the call requires.
    error UniPoolMorphoSupplyAdapterUnauthorized();
    /// @dev A required address is zero.
    error UniPoolMorphoSupplyAdapterZeroAddress();
    /// @dev The submitted calldata is already pending.
    error UniPoolMorphoSupplyAdapterDataAlreadyPending();
    /// @dev The calldata was never submitted, or was already executed or revoked.
    error UniPoolMorphoSupplyAdapterDataNotTimelocked();
    /// @dev The calldata's timelock has not elapsed.
    error UniPoolMorphoSupplyAdapterTimelockNotExpired();
    /// @dev The selector was abdicated.
    error UniPoolMorphoSupplyAdapterAbdicated();
    /// @dev The timelock of `decreaseTimelock` follows the target selector and cannot be set directly.
    error UniPoolMorphoSupplyAdapterAutomaticallyTimelocked();
    /// @dev The new timelock is shorter than the current one.
    error UniPoolMorphoSupplyAdapterTimelockNotIncreasing();
    /// @dev The new timelock is longer than the current one.
    error UniPoolMorphoSupplyAdapterTimelockNotDecreasing();
    /// @dev Neither side of the pair is the vault asset.
    error UniPoolMorphoSupplyAdapterAssetMismatch();
    /// @dev The UniPool factory did not create the pair.
    error UniPoolMorphoSupplyAdapterUnknownPair();
    /// @dev The vault reached the adapter through its liquidity-adapter path (`deposit`, `mint`, `withdraw`,
    /// `redeem`): a user's own transaction must never meet the pair's admission and exit gates.
    error UniPoolMorphoSupplyAdapterLiquidityPathRefused();
    /// @dev A withdrawal would take more supply shares than the adapter counts on the pair, or a restore more than
    /// were written off.
    error UniPoolMorphoSupplyAdapterSharesExceeded();
    /// @dev An allocation would open a position in a new pair while {getMaxPairs} pairs are already held.
    error UniPoolMorphoSupplyAdapterPairLimitReached();

    /**
     * @notice Submits a timelocked call; only the parent vault's curator.
     * @param data The full calldata of the call to execute after its timelock.
     */
    function submit(bytes calldata data) external;

    /**
     * @notice Revokes a pending timelocked call; the parent vault's curator or a sentinel.
     * @param data The full calldata of the pending call.
     */
    function revoke(bytes calldata data) external;

    /**
     * @notice Increases a selector's timelock; timelocked. Calls already pending keep the wait set at their submission.
     * @param selector The selector.
     * @param newDuration The new duration, in seconds; at least the current one.
     */
    function increaseTimelock(bytes4 selector, uint256 newDuration) external;

    /**
     * @notice Decreases a selector's timelock; timelocked by the target selector's duration at submission.
     * @param selector The selector.
     * @param newDuration The new duration, in seconds; at most the current one.
     */
    function decreaseTimelock(bytes4 selector, uint256 newDuration) external;

    /**
     * @notice Irreversibly disables a selector's timelocked calls; timelocked. Calls that are not timelocked stay open.
     * @param selector The selector to abdicate.
     */
    function abdicate(bytes4 selector) external;

    /**
     * @notice Moves supply shares on a pair out of {realAssets}, so the vault realizes their value as a loss;
     * timelocked. The shares stay at the pair and can be withdrawn only after {restore}. Writing off every share
     * stops {realAssets} calling the pair, and a later `deallocate` of zero clears the vault's allocation for it.
     * A write-off that leaves the vault's `totalAssets` at zero cannot be undone.
     * @param pair The pair.
     * @param shares The shares to write off; capped at {getSupplyShares} when the call runs, so no exit blocks it.
     */
    function writeOff(IUniPoolPair pair, uint128 shares) external;

    /**
     * @notice Moves written-off supply shares on a pair back into {realAssets}; timelocked. The vault takes their value
     * back as interest, growing its `totalAssets` by at most `maxRate` of itself and under its performance fee: slowly
     * from a small remainder, never from zero. A pair the vault no longer records counts again from the allocator's
     * next `allocate` on it.
     * @param pair The pair.
     * @param shares The shares to restore; at most {getWrittenOffShares}.
     */
    function restore(IUniPoolPair pair, uint128 shares) external;

    /**
     * @notice Gets the underlying the adapter can withdraw from its pairs RIGHT NOW, exit gates and pause mask applied.
     * Runs every listed pair's exit quote, so its gas grows with {getPairs}: with many pairs, query them one by one.
     * @return assets_ The sum over the supplied pairs of {deliverableAssets}.
     */
    function deliverableAssets() external view returns (uint256 assets_);

    /**
     * @notice Gets the underlying the adapter can withdraw from one pair RIGHT NOW, exit gates and pause mask applied.
     * @param pair The pair to size.
     * @return assets_ The largest single withdrawal the pair admits, capped at the value of the adapter's own shares;
     * zero when unsupplied or `unlendAssets` is paused.
     */
    function deliverableAssets(IUniPoolPair pair) external view returns (uint256 assets_);

    /**
     * @notice Gets the adapter factory that deployed this adapter.
     * @return factory_ The factory address.
     */
    function getFactory() external view returns (address factory_);

    /**
     * @notice Gets the parent vault.
     * @return parentVault_ The vault this adapter serves.
     */
    function getParentVault() external view returns (IMorphoVaultV2 parentVault_);

    /**
     * @notice Gets the vault asset the adapter lends.
     * @return asset_ The asset.
     */
    function getAsset() external view returns (IERC20 asset_);

    /**
     * @notice Gets the UniPool factory whose pairs the adapter accepts.
     * @return unipoolFactory_ The UniPool factory.
     */
    function getUniPoolFactory() external view returns (IUniPoolFactory unipoolFactory_);

    /**
     * @notice Gets the cap id shared by every allocation of this adapter.
     * @return adapterId_ `keccak256(abi.encode("this", address(this)))`.
     */
    function getAdapterId() external view returns (bytes32 adapterId_);

    /**
     * @notice Gets a selector's timelock.
     * @param selector The selector.
     * @return duration_ The timelock duration, in seconds.
     */
    function getTimelock(bytes4 selector) external view returns (uint256 duration_);

    /**
     * @notice Gets whether a selector was abdicated.
     * @param selector The selector.
     * @return abdicated_ True when the selector's timelocked calls can never be executed again.
     */
    function isAbdicated(bytes4 selector) external view returns (bool abdicated_);

    /**
     * @notice Gets when a submitted call becomes executable.
     * @param data The full calldata of the call.
     * @return executableAt_ The timestamp; zero when the call is not pending.
     */
    function getExecutableAt(bytes calldata data) external view returns (uint256 executableAt_);

    /**
     * @notice Gets the pairs whose own supply shares the adapter values in {realAssets}.
     * @return pairs_ The pairs, in list order.
     */
    function getPairs() external view returns (IUniPoolPair[] memory pairs_);

    /**
     * @notice Gets the most pairs the adapter holds positions in at once; each one adds a pair read to every vault
     * interaction.
     * @return maxPairs_ The limit on {getPairs}' length.
     */
    function getMaxPairs() external pure returns (uint256 maxPairs_);

    /**
     * @notice Gets the cached admission record of a pair.
     * @param pair The pair.
     * @return info_ The record; `known` is false for a pair never allocated to.
     */
    function getPairInfo(IUniPoolPair pair) external view returns (AdapterPairInfo memory info_);

    /**
     * @notice Gets the supply shares the adapter minted on a pair and has neither burned nor written off; shares
     * given to it are not counted.
     * @param pair The pair.
     * @return shares_ The shares {realAssets} values.
     */
    function getSupplyShares(IUniPoolPair pair) external view returns (uint128 shares_);

    /**
     * @notice Gets the supply shares on a pair that {writeOff} moved out of {realAssets} and {restore} has not moved
     * back.
     * @param pair The pair.
     * @return shares_ The written-off shares, still held at the pair.
     */
    function getWrittenOffShares(IUniPoolPair pair) external view returns (uint128 shares_);

    /**
     * @notice Gets the cap id specific to one pair under this adapter.
     * @param pair The pair.
     * @return pairId_ `keccak256(abi.encode("this/pair", address(this), pair))`.
     */
    function getPairId(IUniPoolPair pair) external view returns (bytes32 pairId_);

    /**
     * @notice Gets the allocation the parent vault records for a pair.
     * @param pair The pair.
     * @return allocation_ The recorded allocation, in underlying.
     */
    function getAllocation(IUniPoolPair pair) external view returns (uint256 allocation_);

    /**
     * @notice Gets the cap ids an allocation into a pair is charged against.
     * @param pair The pair.
     * @return ids_ The adapter id, the counter-token id `keccak256(abi.encode("collateralToken", token))`, and the
     * pair id.
     */
    function getIds(IUniPoolPair pair) external view returns (bytes32[] memory ids_);

    /**
     * @notice Gets the raw cap-id data of a pair: the `idData` Vault V2's `increaseAbsoluteCap` and
     * `increaseRelativeCap` take, each hashing to the matching {getIds} entry.
     * @param pair The pair.
     * @return idData_ `abi.encode("this", adapter)`, `abi.encode("collateralToken", token)` and
     * `abi.encode("this/pair", adapter, pair)`.
     */
    function getIdData(IUniPoolPair pair) external view returns (bytes[] memory idData_);
}
