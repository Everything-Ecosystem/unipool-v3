// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ERC165, IERC165 } from "@openzeppelin-contracts-5/utils/introspection/ERC165.sol";

import "../UniPoolTypes.sol";
import { IUniPoolMintCallback } from "../interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../interfaces/IUniPoolModule.sol";
import { IUniPoolPairBorrowCallback } from "../interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairRepayCallback } from "../interfaces/IUniPoolPairRepayCallback.sol";
import { IUniPoolRouter } from "../interfaces/IUniPoolRouter.sol";
import { IUniPoolSwapCallback } from "../interfaces/IUniPoolSwapCallback.sol";
import { Path } from "../libraries/Path.sol";
import { RouterImmutables } from "./RouterImmutables.sol";
import { UniPoolLib } from "./libraries/UniPoolLib.sol";

/// @title UniPool Module
/// @notice The Router's pair-facing half: the four pair callbacks (mint / swap / borrow / repay), the liquidity and
/// swap forwarders, and ERC-165 for the callbacks; the factory and Permit2 are the implementation's immutables.
abstract contract UniPoolModule is IUniPoolModule, ERC165, RouterImmutables {
    using Path for bytes;

    modifier onlyValidPair() {
        _onlyValidPair();
        _;
    }

    /// @inheritdoc IUniPoolMintCallback
    function uniPoolMintCallback(MintCallbackData calldata callbackData) external onlyValidPair {
        UniPoolLib.handleMintCallback(PERMIT2, callbackData);
    }

    /// @inheritdoc IUniPoolSwapCallback
    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata data) external onlyValidPair {
        require(amount > 0, UniPoolModuleInvalidAmount());

        SwapCallbackData memory decodedData = abi.decode(data, (SwapCallbackData));

        (address tokenIn, address pair) = decodedData.path.decodeHop();
        // the registry names every pair of every couple: the hop the Router sent with its swap names the one it
        // called. Both swap commands drive exact-input pair swaps, so a pair asking for its OUTPUT token is not a
        // swap the Router started either
        require(msg.sender == pair && address(token) == tokenIn, UniPoolModuleUnexpectedCallback());

        UniPoolLib._pay(PERMIT2, token, decodedData.payer, msg.sender, amount, decodedData.payment);
    }

    /// @inheritdoc IUniPoolPairBorrowCallback
    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata data
    ) external onlyValidPair {
        UniPoolLib.handleBorrowCallback(PERMIT2, token, amount, to, loanFee, feeTo, data);
    }

    /// @inheritdoc IUniPoolPairRepayCallback
    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address to, bytes calldata data)
        external
        onlyValidPair
    {
        UniPoolLib.handleRepayCallback(PERMIT2, token, amount, to, data);
    }

    /// @inheritdoc ERC165
    function supportsInterface(bytes4 interfaceId) public view override(ERC165, IERC165) returns (bool supports_) {
        if (
            interfaceId == type(IUniPoolMintCallback).interfaceId
                || interfaceId == type(IUniPoolSwapCallback).interfaceId
                || interfaceId == type(IUniPoolPairBorrowCallback).interfaceId
                || interfaceId == type(IUniPoolPairRepayCallback).interfaceId
        ) {
            return true;
        }
        supports_ = super.supportsInterface(interfaceId);
    }

    /// @param params Liquidity addition params (pair, token addresses, desired/min amounts, vr deltas, recipient).
    /// @param payment The payment type to use when funding the mint callback.
    /// @param payer The address paying for the liquidity.
    function _addLiquidity(AddLiquidityParams memory params, PaymentType payment, address payer) internal {
        UniPoolLib.addLiquidity(FACTORY, params, payment, payer);
    }

    /// @param params Liquidity removal params (pair, token addresses, LP amount to burn, min amounts, recipient).
    /// @param payment The payment type to use when moving the locker's LP tokens into the router for burning.
    /// @param payer The address that owns the LP tokens.
    /// @return amountA_ Amount of token A the pair paid out (`burn`'s return).
    /// @return amountB_ Amount of token B the pair paid out (`burn`'s return).
    function _removeLiquidity(RemoveLiquidityParams memory params, PaymentType payment, address payer)
        internal
        returns (uint256 amountA_, uint256 amountB_)
    {
        return UniPoolLib.removeLiquidity(FACTORY, PERMIT2, params, payment, payer);
    }

    /// @param amountIn The amount of input tokens to send, or `CONTRACT_BALANCE` for the Router's whole balance.
    /// @param amountOutMin The minimum amount of output tokens that must be received.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
    /// @param to The address that will receive the output tokens.
    /// @param payment The payment type to use for the first hop.
    /// @param payer Address paying for the first hop.
    /// @param hints Hop `i`'s `kStar + 1` at bits `16·i` (0 ⇒ unhinted).
    /// @return amountOut_ The amount of output tokens received from the final hop.
    function _swapExactTokensForTokens(
        uint256 amountIn,
        uint128 amountOutMin,
        address[] memory path,
        address to,
        PaymentType payment,
        address payer,
        uint256 hints
    ) internal returns (uint128 amountOut_) {
        return UniPoolLib.swapExactTokensForTokens(FACTORY, amountIn, amountOutMin, path, to, payment, payer, hints);
    }

    /// @param amountIn The exact input amount pulled from `payer` for the first hop, or `CONTRACT_BALANCE`.
    /// @param amountOut The exact amount of output tokens `to` receives, and the final hop's floor.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
    /// @param to The address that will receive the output tokens.
    /// @param payment The payment type to use for the first hop.
    /// @param payer Address paying for the first hop.
    /// @param hints Hop `i`'s `kStar + 1` at bits `16·i` (0 ⇒ unhinted).
    /// @return delivered_ The total output the path delivered.
    function _swapTokensForExactTokens(
        uint256 amountIn,
        uint128 amountOut,
        address[] memory path,
        address to,
        PaymentType payment,
        address payer,
        uint256 hints
    ) internal returns (uint128 delivered_) {
        return UniPoolLib.swapTokensForExactTokens(FACTORY, amountIn, amountOut, path, to, payment, payer, hints);
    }

    function _onlyValidPair() private view {
        _validatePair(msg.sender);
    }

    /// @notice Requires `pair` to be a pair the factory created, any pair of its couple — the floor that keeps a
    /// foreign contract out of the UniPool callbacks; which pair exactly is bound by each callback.
    /// @param pair The pair address to check against the factory registry.
    function _validatePair(address pair) internal view {
        require(address(FACTORY) != address(0), IUniPoolRouter.RouterFactoryNotWired());
        require(FACTORY.isPair(pair), UniPoolModuleInvalidPair());
    }
}
