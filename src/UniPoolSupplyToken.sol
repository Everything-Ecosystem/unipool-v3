// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC20Upgradeable } from "@openzeppelin-contracts-upgradeable-5/token/ERC20/ERC20Upgradeable.sol";
import {
    ERC20PermitUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { IUniPoolPair } from "./interfaces/IUniPoolPair.sol";
import { IUniPoolSupplyToken } from "./interfaces/IUniPoolSupplyToken.sol";
import { TokenMetadata } from "./libraries/TokenMetadata.sol";
import { UniPoolPairConstants as Constants } from "./libraries/UniPoolPairConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./libraries/UniPoolPairSupplyIndex.sol";

/// @title UniPoolSupplyToken
/// @notice The ERC-4626 face of one side's standalone supply positions; every satellite is a beacon proxy pointing
/// to this implementation, deployed by the factory next to its pair. It holds nothing: a balance IS the position's
/// shares, a transfer moves them on the pair, an ERC-4626 entry or exit runs the pair's supply door for its caller,
/// and the pair emits the mint / burn `Transfer`s through it.
contract UniPoolSupplyToken is ERC20PermitUpgradeable, IUniPoolSupplyToken {
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;

    /**
     * @notice The satellite's own state: which pair and which side it fronts, and the display decimals.
     * @param pair The pair whose supply positions this token fronts.
     * @param isToken0 Whether the fronted side is token0.
     * @param decimals The underlying token's decimals, so a balance reads as its underlying.
     * @custom:storage-location erc7201:UniPoolSupplyToken.storage.main
     */
    struct Storage {
        IUniPoolPair pair;
        bool isToken0;
        uint8 decimals;
    }

    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolSupplyToken.storage.main")) - 1)) &
    /// ~bytes32(uint256(0xff))`.
    bytes32 private constant STORAGE_MAIN = 0xf7adbbf7405cbd9754b1cae8f7fe7777de3dfb807793c4d2cd493d74c7030200;

    /// @dev keccak256("unipool-v3.transient.supply-token.payer") — the caller of the `deposit` / `mint` in flight,
    /// the
    /// one account {pullAssets} may draw on; zero outside one. EIP-1153: rolled back with a reverting entry.
    bytes32 private constant PAYER_TSLOT = 0x706403104b863d8668f96c9bf7a0fd5ac8928d8f8d8485f8224bb3f435cfd0da;

    modifier onlyPair() {
        require(msg.sender == address(_getStorage().pair), UniPoolSupplyTokenUnauthorized());
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IUniPoolSupplyToken
    function initialize(IUniPoolPair pair, bool isToken0) external initializer {
        require(address(pair) != address(0), UniPoolSupplyTokenZeroAddress());
        // the beacon is public: without this, anyone could deploy a satellite whose `getPair()` names a live pair
        require(msg.sender == address(pair.getFactory()), UniPoolSupplyTokenUnauthorized());
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        address underlying = address(isToken0 ? token0 : token1);

        // `ev<SYMBOL>` names the side, `Everything Supply (<TOKEN0>/<TOKEN1>)` names the pair: both sides of a pair
        // share the name and differ by symbol
        string memory symbol0 = TokenMetadata.symbolOf(address(token0));
        string memory symbol1 = TokenMetadata.symbolOf(address(token1));
        string memory name_ = string.concat("Everything Supply (", symbol0, "/", symbol1, ")");
        __ERC20_init(name_, string.concat("ev", isToken0 ? symbol0 : symbol1));
        __ERC20Permit_init(name_);

        Storage storage s = _getStorage();
        s.pair = pair;
        s.isToken0 = isToken0;
        s.decimals = TokenMetadata.decimalsOf(underlying);
    }

    /// @inheritdoc IERC4626
    function deposit(uint256 assets, address receiver) external returns (uint256 shares_) {
        require(receiver != address(0), UniPoolSupplyTokenZeroAddress());
        Storage storage s = _getStorage();
        _setPayer(msg.sender);
        (uint128 minted,) = s.pair.lendAssets(s.isToken0, assets.toUint128(), receiver);
        _setPayer(address(0));
        shares_ = minted;
        emit Deposit(msg.sender, receiver, assets, shares_);
    }

    /// @inheritdoc IERC4626
    function mint(uint256 shares, address receiver) external returns (uint256 assets_) {
        require(receiver != address(0), UniPoolSupplyTokenZeroAddress());
        Storage storage s = _getStorage();
        _setPayer(msg.sender);
        (uint128 paid,) = s.pair.lendShares(s.isToken0, shares.toUint128(), receiver);
        _setPayer(address(0));
        assets_ = paid;
        emit Deposit(msg.sender, receiver, assets_, shares);
    }

    /// @inheritdoc IERC4626
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares_) {
        require(receiver != address(0), UniPoolSupplyTokenZeroAddress());
        Storage storage s = _getStorage();
        (uint128 burned,) = s.pair.unlendAssetsFrom(s.isToken0, owner, assets.toUint128(), receiver);
        shares_ = burned;
        // the allowance pays for the shares the pair actually burned, so it is charged after: while the pair runs,
        // every move of `owner`'s shares re-enters its lock, so the uncharged allowance is unreachable meanwhile
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares_);
        emit Withdraw(msg.sender, receiver, owner, assets, shares_);
    }

    /// @inheritdoc IERC4626
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets_) {
        require(receiver != address(0), UniPoolSupplyTokenZeroAddress());
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        Storage storage s = _getStorage();
        (assets_,) = s.pair.unlendSharesFrom(s.isToken0, owner, shares.toUint128(), receiver);
        emit Withdraw(msg.sender, receiver, owner, assets_, shares);
    }

    /// @inheritdoc IUniPoolSupplyToken
    function onSupplied(address caller, address to, uint256 assets, uint128 shares) external onlyPair {
        emit Transfer(address(0), to, shares);
        // a re-home moves no asset, and this token's own `deposit` / `mint` emits its `Deposit` with its own caller
        if (assets != 0 && caller != address(this)) emit Deposit(caller, to, assets, shares);
    }

    /// @inheritdoc IUniPoolSupplyToken
    function onUnsupplied(address caller, address receiver, address owner, uint256 assets, uint128 shares)
        external
        onlyPair
    {
        emit Transfer(owner, address(0), shares);
        // this token's own `withdraw` / `redeem` emits its `Withdraw` with its own caller
        if (caller != address(this)) emit Withdraw(caller, receiver, owner, assets, shares);
    }

    /// @inheritdoc IUniPoolSupplyToken
    function pullAssets(uint128 assets) external onlyPair {
        address payer = _payer();
        // only within this token's own `deposit` / `mint`: the pair never draws an approval it was not handed
        require(payer != address(0), UniPoolSupplyTokenUnauthorized());
        Storage storage s = _getStorage();
        _asset(s).safeTransferFrom(payer, address(s.pair), assets);
    }

    /// @inheritdoc IERC4626
    function asset() external view returns (address asset_) {
        asset_ = address(_asset(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function totalAssets() external view returns (uint256 totalAssets_) {
        totalAssets_ = SupplyIndex._toUnderlying(totalSupply(), _index(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function convertToShares(uint256 assets) external view returns (uint256 shares_) {
        shares_ = SupplyIndex._toShares(assets, _index(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function convertToAssets(uint256 shares) external view returns (uint256 assets_) {
        assets_ = SupplyIndex._toUnderlying(shares, _index(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function maxDeposit(address) external view returns (uint256 maxAssets_) {
        Storage storage s = _getStorage();
        if (_isPaused(s, Constants.PAUSE_LEND_ASSETS)) return 0;
        maxAssets_ = _maxLendAssets(s);
    }

    /// @inheritdoc IERC4626
    function previewDeposit(uint256 assets) external view returns (uint256 shares_) {
        shares_ = SupplyIndex._toShares(assets, _index(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function maxMint(address) external view returns (uint256 maxShares_) {
        Storage storage s = _getStorage();
        if (_isPaused(s, Constants.PAUSE_LEND_SHARES)) return 0;
        // round DOWN: the minted shares' image stays inside the headroom the budget admits
        maxShares_ = SupplyIndex._toShares(_maxLendAssets(s), _index(s));
    }

    /// @inheritdoc IERC4626
    function previewMint(uint256 shares) external view returns (uint256 assets_) {
        assets_ = SupplyIndex._priceOfShares(shares, _index(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function maxWithdraw(address owner) external view returns (uint256 maxAssets_) {
        Storage storage s = _getStorage();
        if (_isPaused(s, Constants.PAUSE_UNLEND_ASSETS)) return 0;
        // ERC-4626 forbids a reverting `max*`: a pair that cannot quote admits nothing
        try s.pair.getMaxUnlendAssets(owner, s.isToken0) returns (uint128 assets) {
            maxAssets_ = assets;
        } catch { }
    }

    /// @inheritdoc IERC4626
    function previewWithdraw(uint256 assets) external view returns (uint256 shares_) {
        shares_ = SupplyIndex._sharesToBurnFor(assets, _index(_getStorage()));
    }

    /// @inheritdoc IERC4626
    function maxRedeem(address owner) external view returns (uint256 maxShares_) {
        Storage storage s = _getStorage();
        if (_isPaused(s, Constants.PAUSE_UNLEND_SHARES)) return 0;
        // ERC-4626 forbids a reverting `max*`: a pair that cannot quote admits nothing
        try s.pair.getMaxUnlendShares(owner, s.isToken0) returns (uint128 shares) {
            maxShares_ = shares;
        } catch { }
    }

    /// @inheritdoc IERC4626
    function previewRedeem(uint256 shares) external view returns (uint256 assets_) {
        assets_ = SupplyIndex._toUnderlying(shares, _index(_getStorage()));
    }

    /// @inheritdoc IUniPoolSupplyToken
    function getPair() external view returns (IUniPoolPair pair_) {
        pair_ = _getStorage().pair;
    }

    /// @inheritdoc IUniPoolSupplyToken
    function getIsToken0() external view returns (bool isToken0_) {
        isToken0_ = _getStorage().isToken0;
    }

    /// @inheritdoc IUniPoolSupplyToken
    function pricePerShare() external view returns (uint256 assets_) {
        Storage storage s = _getStorage();
        assets_ = SupplyIndex._toUnderlying(10 ** s.decimals, _index(s));
    }

    /// @inheritdoc IERC20Metadata
    /// @dev The underlying token's decimals, so a balance reads as its underlying.
    function decimals() public view override(ERC20Upgradeable, IERC20Metadata) returns (uint8 decimals_) {
        return _getStorage().decimals;
    }

    /// @inheritdoc IERC20
    /// @dev The shares held by every position of the fronted side — read off the pair, never stored here.
    function totalSupply() public view override(ERC20Upgradeable, IERC20) returns (uint256 totalSupply_) {
        Storage storage s = _getStorage();
        return s.pair.getSupplyPositionShares(s.isToken0);
    }

    /// @inheritdoc IERC20
    /// @dev `account`'s position shares on the fronted side — read off the pair, never stored here.
    function balanceOf(address account) public view override(ERC20Upgradeable, IERC20) returns (uint256 balance_) {
        Storage storage s = _getStorage();
        return s.pair.getSupplyPositionSharesOf(account, s.isToken0);
    }

    /// @dev Only `transfer` / `transferFrom` reach here (the ERC-4626 doors mint and burn on the pair, and
    /// {ERC20Upgradeable-_transfer} rejects a zero `from` / `to` first): the pair runs the sender's exit and the
    /// receiver's deposit of the shares in one step — then the standard event is emitted here, where indexers look
    /// for it. A zero value moves nothing on the pair but still emits, as the ERC-20 standard requires of a zero
    /// transfer.
    /// @param from The account the shares move from.
    /// @param to The account the shares move to.
    /// @param value The shares moved.
    function _update(address from, address to, uint256 value) internal override {
        Storage storage s = _getStorage();
        if (value != 0) s.pair.transferSupply(s.isToken0, from, to, value.toUint128());
        emit Transfer(from, to, value);
    }

    /// @notice Names the account {pullAssets} may draw on; zero clears it.
    /// @param payer The caller of the entry in flight, or zero.
    function _setPayer(address payer) private {
        assembly ("memory-safe") {
            tstore(PAYER_TSLOT, payer)
        }
    }

    /// @return payer_ The caller of the `deposit` / `mint` in flight, zero outside one.
    function _payer() private view returns (address payer_) {
        assembly ("memory-safe") {
            payer_ := tload(PAYER_TSLOT)
        }
    }

    /// @param s The satellite's storage.
    /// @return asset_ The fronted side's underlying.
    function _asset(Storage storage s) private view returns (IERC20 asset_) {
        // read off the pair, never stored: a beacon upgrade serves the proxies initialized before ERC-4626 shipped
        (IERC20 token0, IERC20 token1) = s.pair.getTokens();
        asset_ = s.isToken0 ? token0 : token1;
    }

    /// @param s The satellite's storage.
    /// @return index_ The fronted side's supply index projected to this block (RAY).
    function _index(Storage storage s) private view returns (uint256 index_) {
        // `previewYieldAccumulator(x)` names the index of the side collateralizing x's loans, i.e. the other
        // side's — hence the flip
        index_ = s.pair.previewYieldAccumulator(!s.isToken0);
    }

    /// @param s The satellite's storage.
    /// @param flag The door's `pausedMask` bit.
    /// @return paused_ Whether the pair's door is paused.
    function _isPaused(Storage storage s, uint64 flag) private view returns (bool paused_) {
        paused_ = s.pair.getPausedMask() & flag != 0;
    }

    /// @param s The satellite's storage.
    /// @return assets_ The pair's deposit headroom on the fronted side (0 when the pair cannot quote).
    function _maxLendAssets(Storage storage s) private view returns (uint256 assets_) {
        // ERC-4626 forbids a reverting `max*`: a pair that cannot quote admits nothing
        try s.pair.getMaxLendAssets(s.isToken0) returns (uint128 assets) {
            assets_ = assets;
        } catch { }
    }

    /// @notice Returns the satellite's storage at its fixed ERC-7201 slot.
    /// @return s_ The storage pointer.
    function _getStorage() private pure returns (Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := STORAGE_MAIN
        }
    }
}
