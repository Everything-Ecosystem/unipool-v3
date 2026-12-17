// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

/**
 * @title Liquidity Transfer Callback
 * @notice Implemented by a contract that receives liquidity positions through `transferLiquidity`.
 * @dev Called only when the recipient reports this interface through ERC-165; otherwise it is never called.
 */
interface IUniPoolPairLiquidityTransferCallback is IERC165 {
    /**
     * @notice Called by the `UniPoolPair` on the recipient after it booked the shares received.
     * @dev Implementations must check that `msg.sender` is a genuine `UniPoolPair`; the pair's lock is held.
     * @param from The position debited.
     * @param tick The cell's tick.
     * @param shares The shares received.
     * @param data The sender's data, passed through.
     */
    function uniPoolPairLiquidityTransferCallback(address from, int24 tick, uint128 shares, bytes calldata data)
        external;
}
