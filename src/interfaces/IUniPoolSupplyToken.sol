// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";

import { IUniPoolPair } from "./IUniPoolPair.sol";

/**
 * @title IUniPoolSupplyToken
 * @notice The ERC-4626 face of one token side's standalone supply positions ({IUniPoolPairCore.Storage.supply0} /
 * `supply1`): a beacon-proxied satellite per side, deployed by the factory with its pair, that holds nothing —
 * balances and total supply are read off the pair, a transfer moves the pair's positions
 * ({IUniPoolPairCore.transferSupply}), an ERC-4626 entry or exit runs the pair's supply door for its caller, and the
 * pair drives the mint / burn `Transfer`s from its own deposit, exit and re-home doors, and the `Deposit` / `Withdraw`
 * of the deposits and exits its own doors take directly.
 * @dev Not a pooled vault: one share IS one pair supply share, and each holder keeps its own position and its own
 * exit gates. The asset is the side's underlying, priced at the side's supply index projected to the block — the
 * index the pair's doors commit before they price, so every preview is exact. `deposit` / `mint` run
 * {IUniPoolPairCore.lendAssets} / {IUniPoolPairCore.lendShares} crediting `receiver`: the pair prices the entry and
 * calls back {pullAssets}, which moves the price from the caller (approve THIS contract) straight to the pair.
 * `withdraw` / `redeem` run {IUniPoolPairCore.unlendAssetsFrom} / {IUniPoolPairCore.unlendSharesFrom} on `owner`'s
 * position, charging a non-owner caller's share allowance. Exits are block-and-retry, so `maxWithdraw` /
 * `maxRedeem` are the pair's gate-exact quotes, not the balance; every `max*` reads 0 while its door's pause bit is
 * set, or when the pair cannot quote. A zero receiver reverts. A `transfer` / `transferFrom` is the sender's
 * `redeem` then the receiver's `mint` of the same shares in one step, with no token moving: it reverts wherever
 * either would, a pause of either door included.
 */
interface IUniPoolSupplyToken is IERC4626 {
    /// @dev The caller is not the pair this satellite fronts (at initialization: not that pair's factory).
    error UniPoolSupplyTokenUnauthorized();

    /// @dev The pair provided at initialization, or an ERC-4626 receiver, was the zero address.
    error UniPoolSupplyTokenZeroAddress();

    /**
     * @notice Initializes the satellite for one side of `pair`; only `pair`'s factory calls it, once, via the proxy.
     * @dev The symbol is `ev<SYMBOL>` of the fronted side's underlying, the name `Everything Supply
     * (<TOKEN0>/<TOKEN1>)` of the pair, decimals the underlying's (a `bytes32` symbol is read; the pair refuses a
     * token without a printable one).
     * @param pair The pair whose supply positions this token fronts.
     * @param isToken0 Whether the fronted side is token0.
     */
    function initialize(IUniPoolPair pair, bool isToken0) external;

    /**
     * @notice Emits the mint `Transfer` for shares the pair just credited to `to`'s position and, for a deposit
     * through the pair's own door, its ERC-4626 `Deposit` (pair only).
     * @dev No `Deposit` for a re-home (`assets == 0`: no asset entered) nor when `caller` is this token: its own
     * `deposit` / `mint` emits it with its own caller.
     * @param caller The caller of the pair's door.
     * @param to The position credited.
     * @param assets The underlying the pair pulled; 0 for a re-home.
     * @param shares The supply shares credited.
     */
    function onSupplied(address caller, address to, uint256 assets, uint128 shares) external;

    /**
     * @notice Emits the burn `Transfer` for shares the pair just debited from `owner`'s position and, for an exit
     * through the pair's own door, its ERC-4626 `Withdraw` (pair only).
     * @dev No `Withdraw` when `caller` is this token: its own `withdraw` / `redeem` emits it with its own caller.
     * @param caller The caller of the pair's door.
     * @param receiver The recipient of the underlying.
     * @param owner The position debited.
     * @param assets The underlying paid.
     * @param shares The supply shares debited.
     */
    function onUnsupplied(address caller, address receiver, address owner, uint256 assets, uint128 shares) external;

    /**
     * @notice Moves `assets` of the underlying from the caller of the `deposit` / `mint` in flight straight to the
     * pair (pair only): the pair's {IUniPoolPairCore.lendAssets} / {IUniPoolPairCore.lendShares} calls it back for
     * the price it computed. Reverts {UniPoolSupplyTokenUnauthorized} outside this token's own entry, so no other
     * approval can ever be drawn.
     * @param assets The underlying the pair's door charges.
     */
    function pullAssets(uint128 assets) external;

    /**
     * @notice The pair whose supply positions this token fronts.
     * @return pair_ The pair.
     */
    function getPair() external view returns (IUniPoolPair pair_);

    /**
     * @notice Whether the fronted side is token0.
     * @return isToken0_ True for the token0 side, false for the token1 side.
     */
    function getIsToken0() external view returns (bool isToken0_);

    /**
     * @notice What one whole token (`10 ** decimals()` shares) redeems for right now, interest accrued to this block
     * without a state update: `10 ** decimals · L / RAY`, `L` the fronted side's supply index projected to now.
     * @dev A display price for wallets and pricers (floored, so `balance · pricePerShare / 10 ** decimals` can sit a
     * few units under the exact redemption); `convertToAssets(10 ** decimals())` is the same figure.
     * @return assets_ The underlying value of one whole token, in the underlying's units.
     */
    function pricePerShare() external view returns (uint256 assets_);
}
