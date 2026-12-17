// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import {
    ERC20PermitUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/token/ERC20/extensions/ERC20PermitUpgradeable.sol";

import { IUniPoolLPToken } from "./interfaces/IUniPoolLPToken.sol";
import { IUniPoolPair } from "./interfaces/IUniPoolPair.sol";
import { TokenMetadata } from "./libraries/TokenMetadata.sol";

/// @title UniPoolLPToken
/// @notice The pair's liquidity-provider ERC-20; every LP token is a beacon proxy pointing to this implementation,
/// deployed by the factory next to its pair. It owns the balances, the pair owns the total supply: the pair mints on a
/// deposit and burns on a withdrawal, moving its supply in the same step, and nothing else can.
contract UniPoolLPToken is ERC20PermitUpgradeable, IUniPoolLPToken {
    /// @notice The LP token symbol, the same on every pair; the name carries the pair (`Everything LP (A/B)`).
    string internal constant LP_SYMBOL = "evLP";

    /**
     * @notice The token's own state: the pair it represents and the LP balances.
     * @param pair The pair whose liquidity this token represents.
     * @param balances Per account, its LP balance; their sum is the pair's LP supply.
     * @custom:storage-location erc7201:UniPoolLPToken.storage.main
     */
    struct Storage {
        IUniPoolPair pair;
        mapping(address account => uint256) balances;
    }

    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolLPToken.storage.main")) - 1)) &
    /// ~bytes32(uint256(0xff))`.
    bytes32 private constant STORAGE_MAIN = 0x264f58110ff8625e2a2185378517690eacd9881fc62eee12ecd6197be9c3ba00;

    modifier onlyPair() {
        require(msg.sender == address(_getStorage().pair), UniPoolLPTokenUnauthorized());
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IUniPoolLPToken
    function initialize(IUniPoolPair pair) external initializer {
        require(address(pair) != address(0), UniPoolLPTokenZeroAddress());
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        string memory name_ = string.concat(
            "Everything LP (",
            TokenMetadata.symbolOf(address(token0)),
            "/",
            TokenMetadata.symbolOf(address(token1)),
            ")"
        );
        __ERC20_init(name_, LP_SYMBOL);
        __ERC20Permit_init(name_);
        _getStorage().pair = pair;
    }

    /// @inheritdoc IUniPoolLPToken
    function mint(address to, uint256 amount) external onlyPair {
        _mint(to, amount);
    }

    /// @inheritdoc IUniPoolLPToken
    function burn(address from, uint256 amount) external onlyPair {
        _burn(from, amount);
    }

    /// @inheritdoc IUniPoolLPToken
    function getPair() external view returns (IUniPoolPair pair_) {
        pair_ = _getStorage().pair;
    }

    /// @inheritdoc IERC20
    /// @dev The pair's LP supply ({IUniPoolPairViews-getLPSupply}), never stored here.
    function totalSupply() public view override returns (uint256 totalSupply_) {
        totalSupply_ = _getStorage().pair.getLPSupply();
    }

    /// @inheritdoc IERC20
    function balanceOf(address account) public view override returns (uint256 balance_) {
        balance_ = _getStorage().balances[account];
    }

    /// @dev Moves balances only, without calling the pair: the pair moves its LP supply itself, with each mint / burn.
    /// @param from The account debited, zero on a mint.
    /// @param to The account credited, zero on a burn.
    /// @param value The amount moved.
    function _update(address from, address to, uint256 value) internal override {
        mapping(address account => uint256) storage balances = _getStorage().balances;
        if (from != address(0)) {
            uint256 fromBalance = balances[from];
            if (fromBalance < value) revert ERC20InsufficientBalance(from, fromBalance, value);
            unchecked {
                // SAFETY: `value <= fromBalance`, checked above
                balances[from] = fromBalance - value;
            }
        }
        if (to != address(0)) balances[to] += value;
        emit Transfer(from, to, value);
    }

    /// @notice Returns the token's storage at its fixed ERC-7201 slot.
    /// @return s_ The storage pointer.
    function _getStorage() private pure returns (Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := STORAGE_MAIN
        }
    }
}
