// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { IMorphoVaultV2 } from "../../interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Adapter } from "../../interfaces/IMorphoVaultV2Adapter.sol";
import { IUniPoolFactory } from "../../interfaces/IUniPoolFactory.sol";
import { AdapterPairInfo, IUniPoolMorphoSupplyAdapter } from "../../interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants as Constants } from "../../libraries/UniPoolPairConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../libraries/UniPoolPairSupplyIndex.sol";

/// @title UniPoolMorphoSupplyAdapter
/// @notice Morpho Vault V2 adapter over UniPool standalone supply. The adapter values only the supply shares it
/// minted itself, so a position given to it never reaches the vault; the supply index is up-only, so `realAssets`
/// never falls except through {deallocate} or a curator's {writeOff}, while a pair can DEFER an exit —
/// {deliverableAssets} is the honest companion.
contract UniPoolMorphoSupplyAdapter is IUniPoolMorphoSupplyAdapter {
    using SafeERC20 for IERC20;
    using SafeCastLib for uint256;

    uint256 internal constant MAX_PAIRS = 250;

    address internal immutable FACTORY;
    IMorphoVaultV2 internal immutable PARENT_VAULT;
    IERC20 internal immutable ASSET;
    IUniPoolFactory internal immutable UNIPOOL_FACTORY;
    bytes32 internal immutable ADAPTER_ID;

    mapping(bytes4 selector => uint256 duration) internal _timelock;
    mapping(bytes4 selector => bool abdicated) internal _abdicated;
    mapping(bytes data => uint256 executableAt) internal _executableAt;
    IUniPoolPair[] internal _pairs;
    mapping(IUniPoolPair pair => AdapterPairInfo info) internal _pairInfo;
    mapping(IUniPoolPair pair => uint128 shares) internal _supplyShares;
    mapping(IUniPoolPair pair => uint128 shares) internal _writtenOffShares;

    /// @param parentVault The Morpho Vault V2 this adapter serves.
    /// @param unipoolFactory The UniPool factory whose pairs the adapter accepts.
    constructor(IMorphoVaultV2 parentVault, IUniPoolFactory unipoolFactory) {
        require(
            address(parentVault) != address(0) && address(unipoolFactory) != address(0),
            UniPoolMorphoSupplyAdapterZeroAddress()
        );
        FACTORY = msg.sender;
        PARENT_VAULT = parentVault;
        UNIPOOL_FACTORY = unipoolFactory;
        ASSET = IERC20(parentVault.asset());
        ADAPTER_ID = keccak256(abi.encode("this", address(this)));
        // the vault pulls every deallocation back with `transferFrom`
        ASSET.forceApprove(address(parentVault), type(uint256).max);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function submit(bytes calldata data) external {
        require(msg.sender == PARENT_VAULT.curator(), UniPoolMorphoSupplyAdapterUnauthorized());
        require(_executableAt[data] == 0, UniPoolMorphoSupplyAdapterDataAlreadyPending());
        // SAFETY: only the leading selector is wanted
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 selector = bytes4(data);
        // `decreaseTimelock` waits for the timelock of the selector it shortens, never its own
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 duration = selector == IUniPoolMorphoSupplyAdapter.decreaseTimelock.selector
            ? _timelock[bytes4(data[4:8])]
            : _timelock[selector];
        _executableAt[data] = block.timestamp + duration;
        emit Submit(selector, data, _executableAt[data]);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function revoke(bytes calldata data) external {
        require(
            msg.sender == PARENT_VAULT.curator() || PARENT_VAULT.isSentinel(msg.sender),
            UniPoolMorphoSupplyAdapterUnauthorized()
        );
        require(_executableAt[data] != 0, UniPoolMorphoSupplyAdapterDataNotTimelocked());
        _executableAt[data] = 0;
        // SAFETY: only the leading selector is wanted
        // forge-lint: disable-next-line(unsafe-typecast)
        emit Revoke(msg.sender, bytes4(data), data);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function increaseTimelock(bytes4 selector, uint256 newDuration) external {
        _timelocked();
        require(
            selector != IUniPoolMorphoSupplyAdapter.decreaseTimelock.selector,
            UniPoolMorphoSupplyAdapterAutomaticallyTimelocked()
        );
        require(newDuration >= _timelock[selector], UniPoolMorphoSupplyAdapterTimelockNotIncreasing());
        _timelock[selector] = newDuration;
        emit IncreaseTimelock(selector, newDuration);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function decreaseTimelock(bytes4 selector, uint256 newDuration) external {
        _timelocked();
        require(
            selector != IUniPoolMorphoSupplyAdapter.decreaseTimelock.selector,
            UniPoolMorphoSupplyAdapterAutomaticallyTimelocked()
        );
        require(newDuration <= _timelock[selector], UniPoolMorphoSupplyAdapterTimelockNotDecreasing());
        _timelock[selector] = newDuration;
        emit DecreaseTimelock(selector, newDuration);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function abdicate(bytes4 selector) external {
        _timelocked();
        _abdicated[selector] = true;
        emit Abdicate(selector);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function writeOff(IUniPoolPair pair, uint128 shares) external {
        _timelocked();
        uint128 own = _supplyShares[pair];
        // capped at the count, never refused past it: an exit during the timelock lowers the count, and one wei of
        // anyone's `forceDeallocate` would otherwise make a pending write-off of every share revert
        if (shares > own) shares = own;
        // the shares stay at the pair, out of the count: {realAssets} drops them at once, and once every share is
        // written off it no longer calls the pair, which is what frees the vault from a pair whose views revert
        _supplyShares[pair] = own - shares;
        _writtenOffShares[pair] += shares;
        emit WriteOff(pair, shares);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function restore(IUniPoolPair pair, uint128 shares) external {
        _timelocked();
        uint128 writtenOff = _writtenOffShares[pair];
        require(shares <= writtenOff, UniPoolMorphoSupplyAdapterSharesExceeded());
        _writtenOffShares[pair] = writtenOff - shares;
        _supplyShares[pair] += shares;
        emit Restore(pair, shares);
    }

    /// @inheritdoc IMorphoVaultV2Adapter
    function allocate(bytes memory data, uint256 assets, bytes4 selector, address)
        external
        returns (bytes32[] memory ids_, int256 change_)
    {
        require(msg.sender == address(PARENT_VAULT), UniPoolMorphoSupplyAdapterUnauthorized());
        _requireAllocatorPath(selector);
        IUniPoolPair pair = abi.decode(data, (IUniPoolPair));
        bool isToken0 = _admit(pair);
        if (assets > 0) {
            // exact allowance: `lendAssets` pulls the whole offer, so nothing stays approved to the pair
            ASSET.forceApprove(address(pair), assets);
            (uint128 minted,) = pair.lendAssets(isToken0, assets.toUint128(), address(this));
            _supplyShares[pair] += minted;
        }
        uint256 newAllocation;
        (ids_, change_, newAllocation) = _settle(pair, isToken0);
        emit Allocate(pair, newAllocation, assets);
    }

    /// @inheritdoc IMorphoVaultV2Adapter
    function deallocate(bytes memory data, uint256 assets, bytes4 selector, address)
        external
        returns (bytes32[] memory ids_, int256 change_)
    {
        require(msg.sender == address(PARENT_VAULT), UniPoolMorphoSupplyAdapterUnauthorized());
        _requireAllocatorPath(selector);
        IUniPoolPair pair = abi.decode(data, (IUniPoolPair));
        bool isToken0 = _admit(pair);
        if (assets > 0) {
            (uint128 burned,) = pair.unlendAssets(isToken0, assets.toUint128(), address(this));
            uint128 own = _supplyShares[pair];
            // the pair burns from the whole position: a burn past the shares the adapter minted would pay out
            // shares given to it, which were never the vault's
            require(burned <= own, UniPoolMorphoSupplyAdapterSharesExceeded());
            _supplyShares[pair] = own - burned;
        }
        uint256 newAllocation;
        (ids_, change_, newAllocation) = _settle(pair, isToken0);
        emit Deallocate(pair, newAllocation, assets);
    }

    /// @inheritdoc IMorphoVaultV2Adapter
    function realAssets() external view returns (uint256 assets_) {
        uint256 length = _pairs.length;
        for (uint256 i; i < length; ++i) {
            IUniPoolPair pair = _pairs[i];
            assets_ += _positionValue(pair, _pairInfo[pair].isToken0);
        }
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function deliverableAssets() external view returns (uint256 assets_) {
        uint256 length = _pairs.length;
        for (uint256 i; i < length; ++i) {
            IUniPoolPair pair = _pairs[i];
            assets_ += _deliverable(pair, _pairInfo[pair].isToken0);
        }
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function deliverableAssets(IUniPoolPair pair) external view returns (uint256 assets_) {
        AdapterPairInfo storage info = _pairInfo[pair];
        if (!info.known) return 0;
        assets_ = _deliverable(pair, info.isToken0);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getFactory() external view returns (address factory_) {
        factory_ = FACTORY;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getParentVault() external view returns (IMorphoVaultV2 parentVault_) {
        parentVault_ = PARENT_VAULT;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getAsset() external view returns (IERC20 asset_) {
        asset_ = ASSET;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getUniPoolFactory() external view returns (IUniPoolFactory unipoolFactory_) {
        unipoolFactory_ = UNIPOOL_FACTORY;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getAdapterId() external view returns (bytes32 adapterId_) {
        adapterId_ = ADAPTER_ID;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getTimelock(bytes4 selector) external view returns (uint256 duration_) {
        duration_ = _timelock[selector];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function isAbdicated(bytes4 selector) external view returns (bool abdicated_) {
        abdicated_ = _abdicated[selector];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getExecutableAt(bytes calldata data) external view returns (uint256 executableAt_) {
        executableAt_ = _executableAt[data];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getPairs() external view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = _pairs;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getMaxPairs() external pure returns (uint256 maxPairs_) {
        maxPairs_ = MAX_PAIRS;
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getPairInfo(IUniPoolPair pair) external view returns (AdapterPairInfo memory info_) {
        info_ = _pairInfo[pair];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getSupplyShares(IUniPoolPair pair) external view returns (uint128 shares_) {
        shares_ = _supplyShares[pair];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getWrittenOffShares(IUniPoolPair pair) external view returns (uint128 shares_) {
        shares_ = _writtenOffShares[pair];
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getPairId(IUniPoolPair pair) external view returns (bytes32 pairId_) {
        pairId_ = _pairId(pair);
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getAllocation(IUniPoolPair pair) external view returns (uint256 allocation_) {
        allocation_ = PARENT_VAULT.allocation(_pairId(pair));
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getIds(IUniPoolPair pair) external view returns (bytes32[] memory ids_) {
        ids_ = _ids(pair, _counterToken(pair));
    }

    /// @inheritdoc IUniPoolMorphoSupplyAdapter
    function getIdData(IUniPoolPair pair) external view returns (bytes[] memory idData_) {
        idData_ = new bytes[](3);
        idData_[0] = abi.encode("this", address(this));
        idData_[1] = abi.encode("collateralToken", _counterToken(pair));
        idData_[2] = abi.encode("this/pair", address(this), pair);
    }

    /// @notice Consumes the pending timelock entry of the current calldata, or reverts.
    function _timelocked() private {
        // SAFETY: only the leading selector is wanted
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 selector = bytes4(msg.data);
        require(_executableAt[msg.data] != 0, UniPoolMorphoSupplyAdapterDataNotTimelocked());
        require(block.timestamp >= _executableAt[msg.data], UniPoolMorphoSupplyAdapterTimelockNotExpired());
        require(!_abdicated[selector], UniPoolMorphoSupplyAdapterAbdicated());
        _executableAt[msg.data] = 0;
        emit Accept(selector, msg.data);
    }

    /// @notice Admits a pair on first sight: it must hold the vault asset and come from the UniPool factory.
    /// @param pair The pair to admit.
    /// @return isToken0_ Whether the vault asset is the pair's token0.
    function _admit(IUniPoolPair pair) private returns (bool isToken0_) {
        AdapterPairInfo storage info = _pairInfo[pair];
        if (info.known) return info.isToken0;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        require(
            address(token0) == address(ASSET) || address(token1) == address(ASSET),
            UniPoolMorphoSupplyAdapterAssetMismatch()
        );
        require(_isFactoryPair(pair, token0, token1), UniPoolMorphoSupplyAdapterUnknownPair());
        isToken0_ = address(token0) == address(ASSET);
        _pairInfo[pair] =
            AdapterPairInfo({ known: true, isToken0: isToken0_, counterToken: isToken0_ ? token1 : token0 });
    }

    /// @notice Reports a pair's position against the vault's recorded allocation and keeps the pair list in step.
    /// @param pair The pair just supplied or withdrawn from.
    /// @param isToken0 Whether the vault asset is the pair's token0.
    /// @return ids_ The cap ids of the pair.
    /// @return change_ The position value minus the vault's recorded allocation.
    /// @return newAllocation_ The position value after the call.
    function _settle(IUniPoolPair pair, bool isToken0)
        private
        returns (bytes32[] memory ids_, int256 change_, uint256 newAllocation_)
    {
        uint256 oldAllocation = PARENT_VAULT.allocation(_pairId(pair));
        newAllocation_ = _positionValue(pair, isToken0);
        _updateList(pair, oldAllocation, newAllocation_);
        ids_ = _ids(pair, _pairInfo[pair].counterToken);
        // SAFETY: both terms are supply-position values bounded by the pair's uint128 ledger
        // forge-lint: disable-next-line(unsafe-typecast)
        change_ = int256(newAllocation_) - int256(oldAllocation);
    }

    /// @notice Adds a pair whose position opens and drops a pair whose position closes.
    /// @param pair The pair.
    /// @param oldAllocation The vault's recorded allocation before the call.
    /// @param newAllocation The position value after the call.
    function _updateList(IUniPoolPair pair, uint256 oldAllocation, uint256 newAllocation) private {
        if (oldAllocation > 0 && newAllocation == 0) {
            uint256 length = _pairs.length;
            for (uint256 i; i < length; ++i) {
                if (address(_pairs[i]) == address(pair)) {
                    _pairs[i] = _pairs[length - 1];
                    _pairs.pop();
                    break;
                }
            }
        } else if (oldAllocation == 0 && newAllocation > 0) {
            // every vault interaction values each listed pair, so the list length bounds the vault's gas
            require(_pairs.length < MAX_PAIRS, UniPoolMorphoSupplyAdapterPairLimitReached());
            _pairs.push(pair);
        }
    }

    /// @notice Refuses the vault's liquidity-adapter path; the allocator and force-deallocate paths stay open.
    /// @param selector The vault entry point that triggered the call.
    function _requireAllocatorPath(bytes4 selector) private pure {
        // a user deposit or withdrawal is routed here only when the adapter is the vault's liquidity adapter, and
        // the pair's all-or-nothing admission, parked fence and exit gates would then fail that user's own call
        require(
            selector != IERC4626.deposit.selector && selector != IERC4626.mint.selector
                && selector != IERC4626.withdraw.selector && selector != IERC4626.redeem.selector,
            UniPoolMorphoSupplyAdapterLiquidityPathRefused()
        );
    }

    /// @param pair The pair to check.
    /// @param token0 The pair's reported token0.
    /// @param token1 The pair's reported token1.
    /// @return isFactoryPair_ True when the UniPool factory lists `pair` for the token pair.
    function _isFactoryPair(IUniPoolPair pair, IERC20 token0, IERC20 token1)
        private
        view
        returns (bool isFactoryPair_)
    {
        address[] memory pairs = UNIPOOL_FACTORY.getPairsOf(address(token0), address(token1));
        uint256 length = pairs.length;
        for (uint256 i; i < length; ++i) {
            if (pairs[i] == address(pair)) return true;
        }
    }

    /// @param pair The pair.
    /// @param isToken0 Whether the vault asset is the pair's token0.
    /// @return value_ The value of the shares the adapter minted on `pair`, at the projected index, in underlying.
    function _positionValue(IUniPoolPair pair, bool isToken0) private view returns (uint256 value_) {
        uint256 shares = _supplyShares[pair];
        if (shares == 0) return 0;
        // `previewYieldAccumulator(x)` names the index of the side collateralizing x's loans, i.e. the other
        // side's — hence the flip
        value_ = SupplyIndex._toUnderlying(shares, pair.previewYieldAccumulator(!isToken0));
    }

    /// @param pair The pair.
    /// @param isToken0 Whether the vault asset is the pair's token0.
    /// @return assets_ The largest withdrawal `pair` admits now, capped at {_positionValue}; zero while its
    /// `unlendAssets` door is paused.
    function _deliverable(IUniPoolPair pair, bool isToken0) private view returns (uint256 assets_) {
        uint256 value = _positionValue(pair, isToken0);
        if (value == 0) return 0;
        // the pair's quote ignores the pause mask, which `unlendAssets` checks before anything else
        if (pair.getPausedMask() & Constants.PAUSE_UNLEND_ASSETS != 0) return 0;
        // the pair quotes the whole position, given shares included; withdrawing the value of the own shares
        // burns at most those shares, as the value floors and the burn ceils at the same index
        assets_ = FixedPointMathLib.min(pair.getMaxUnlendAssets(address(this), isToken0), value);
    }

    /// @param pair The pair.
    /// @return counterToken_ The pair's token that is not the vault asset; cached once the pair is admitted.
    function _counterToken(IUniPoolPair pair) private view returns (IERC20 counterToken_) {
        AdapterPairInfo storage info = _pairInfo[pair];
        if (info.known) return info.counterToken;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        counterToken_ = address(token0) == address(ASSET) ? token1 : token0;
    }

    /// @param pair The pair.
    /// @return pairId_ `keccak256(abi.encode("this/pair", address(this), pair))`.
    function _pairId(IUniPoolPair pair) private view returns (bytes32 pairId_) {
        pairId_ = keccak256(abi.encode("this/pair", address(this), pair));
    }

    /// @param pair The pair.
    /// @param counterToken The pair's token that is not the vault asset.
    /// @return ids_ The adapter id, the counter-token id, and the pair id.
    function _ids(IUniPoolPair pair, IERC20 counterToken) private view returns (bytes32[] memory ids_) {
        ids_ = new bytes32[](3);
        ids_[0] = ADAPTER_ID;
        ids_[1] = keccak256(abi.encode("collateralToken", counterToken));
        ids_[2] = _pairId(pair);
    }
}
