// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IUniPoolPair } from "./IUniPoolPair.sol";

/**
 * @title IUniPoolLPToken
 * @notice The pair's liquidity-provider token: a beacon-proxied ERC-20 with permit, deployed by the factory with
 * its pair, that owns the LP balances; the total supply is the pair's ({IUniPoolPairViews.getLPSupply}). The pair
 * mints on {IUniPoolPairCore.mint} and burns on {IUniPoolPairCore.burn}, moving its supply by the same amount.
 */
interface IUniPoolLPToken {
    /// @dev The caller is not the pair this token belongs to.
    error UniPoolLPTokenUnauthorized();

    /// @dev The pair provided at initialization was the zero address.
    error UniPoolLPTokenZeroAddress();

    /**
     * @notice Initializes the token for `pair`; the factory calls it once, through the proxy.
     * @dev The symbol is `evLP` on every pair, the name `Everything LP (<TOKEN0>/<TOKEN1>)` from the tokens' symbols
     * (a `bytes32` one is read; the pair refuses a token without a printable one); decimals are 18.
     * @param pair The pair whose liquidity this token represents.
     */
    function initialize(IUniPoolPair pair) external;

    /**
     * @notice Mints `amount` LP tokens to `to` (pair only).
     * @param to The recipient.
     * @param amount The amount minted.
     */
    function mint(address to, uint256 amount) external;

    /**
     * @notice Burns `amount` LP tokens from `from` (pair only).
     * @param from The holder debited.
     * @param amount The amount burned.
     */
    function burn(address from, uint256 amount) external;

    /**
     * @notice The pair whose liquidity this token represents.
     * @return pair_ The pair.
     */
    function getPair() external view returns (IUniPoolPair pair_);
}
