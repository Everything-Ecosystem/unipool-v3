// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IUniPoolMintCallback } from "./IUniPoolMintCallback.sol";
import { IUniPoolPairBorrowCallback } from "./IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairRepayCallback } from "./IUniPoolPairRepayCallback.sol";
import { IUniPoolSwapCallback } from "./IUniPoolSwapCallback.sol";

/**
 * @title UniPool Module Interface
 * @notice Interface for the module that interacts with UniPool.
 */
interface IUniPoolModule is
    IUniPoolMintCallback,
    IUniPoolSwapCallback,
    IUniPoolPairBorrowCallback,
    IUniPoolPairRepayCallback
{
    /**
     * @notice Parameters for adding liquidity to a UniPool pair.
     * @param pair Address of the pair: a token couple may have several, so the couple alone names none.
     * @param tokenA Address of token A, one of the pair's two tokens: it says which amounts are token A's.
     * @param tokenB Address of token B, the pair's other token.
     * @param amountADesired Amount of token A to add, or `CONTRACT_BALANCE` for the Router's whole balance.
     * @param amountBDesired Amount of token B to add, or `CONTRACT_BALANCE` for the Router's whole balance.
     * @param amountAMin Minimum amount of token A to add.
     * @param amountBMin Minimum amount of token B to add.
     * @param vrAMaxDelta Maximum price slack (WAD, the lending band's `get_p · priceScale` orientation) the post-mint
     * marginal spot may sit beyond the band anchor on tokenA's over-supplied side, on top of the mint's own rounding,
     * which the guard allows for, so zero is a valid slack. It sees a displacement made earlier in the same block only:
     * a block's first operation on the pair advances the band onto the spot, so a displacement held across a block is
     * bounded by `amountAMin`/`amountBMin`. See {UniPoolLib._requireWithinBand}.
     * @param vrBMaxDelta As `vrAMaxDelta`, for tokenB.
     * @param to Address to send the LP tokens to; `address(1)` is the batch's initiator, `address(2)` the Router.
     */
    struct AddLiquidityParams {
        address pair;
        address tokenA;
        address tokenB;
        uint256 amountADesired;
        uint256 amountBDesired;
        uint128 amountAMin;
        uint128 amountBMin;
        uint256 vrAMaxDelta;
        uint256 vrBMaxDelta;
        address to;
    }

    /**
     * @notice Parameters for removing liquidity from a UniPool pair.
     * @param pair Address of the pair: a token couple may have several, so the couple alone names none.
     * @param tokenA Address of token A, one of the pair's two tokens: it says which amounts are token A's.
     * @param tokenB Address of token B, the pair's other token.
     * @param liquidity Amount of LP tokens to burn, or `CONTRACT_BALANCE` for all the Router holds.
     * @param amountAMin Minimum amount of token A the pair pays out: `burn`'s return, not a measured receipt, so a
     * fee-on-transfer token (which the pair does not support) delivers less.
     * @param amountBMin Minimum amount of token B the pair pays out, as `amountAMin`.
     * @param to Address to send the tokens to; `address(1)` is the batch's initiator, `address(2)` the Router.
     */
    struct RemoveLiquidityParams {
        address pair;
        address tokenA;
        address tokenB;
        uint256 liquidity;
        uint256 amountAMin;
        uint256 amountBMin;
        address to;
    }

    /**
     * @notice Indicates the type of payment in the UniPool protocol payment callbacks.
     * @param None Rejected by every payment path ({UniPoolModuleInvalidPaymentType}).
     * @param Transfer Transfer tokens from the router's balance.
     * @param TransferFrom Transfer from the user with standard approval/permit.
     * @param Permit2 Transfer from user with permit2.
     */
    enum PaymentType {
        None,
        Transfer,
        TransferFrom,
        Permit2
    }

    /**
     * @notice Callback data for swaps.
     * @param path The hop being paid, tightly packed: `tokenIn | pair | tokenOut`.
     * @param payer Address of the payer for the swap.
     * @param payment The payment type to use.
     */
    struct SwapCallbackData {
        bytes path;
        address payer;
        PaymentType payment;
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Errors                                   */
    /* -------------------------------------------------------------------------- */

    /// @dev The pair named, or the callback's caller, is not a pair the factory created.
    error UniPoolModuleInvalidPair();

    /// @dev The two tokens named are not the two tokens of the pair named.
    error UniPoolModuleInvalidTokens();

    /// @dev The given address is zero.
    error UniPoolModuleZeroAddress();

    /// @dev The slippage is too high.
    error UniPoolModuleSlippageTooHigh();

    /// @dev The spread after adding liquidity is too high.
    error UniPoolModuleSpreadTooHigh();

    /// @dev The payment type is not valid.
    error UniPoolModuleInvalidPaymentType();

    /// @dev The provided path is invalid.
    error UniPoolModuleInvalidPath();

    /// @dev The output token amount is insufficient.
    error UniPoolModuleInsufficientOutputAmount();

    /// @dev The amount passed to callback is not valid.
    error UniPoolModuleInvalidAmount();

    /// @dev A mint, borrow or repay callback from a pair the Router is not inside, or a swap callback from a pair
    /// other than its hop's, or for a token other than its hop's input.
    error UniPoolModuleUnexpectedCallback();

    /// @dev The payer is not the one its payment type requires: the Router for `Transfer`, else the locker.
    error UniPoolModuleInvalidPayer();
}
