// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { Ownable2StepUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/Ownable2StepUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";

import { FeeParams } from "./UniPoolTypes.sol";
import { IUniPoolFactory } from "./interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "./interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "./interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "./interfaces/IUniPoolPairViews.sol";
import { IUniPoolQuoter } from "./interfaces/IUniPoolQuoter.sol";
import { CryptoSwapMath } from "./libraries/CryptoSwapMath.sol";
import { UniPoolPairSwap } from "./libraries/UniPoolPairSwap.sol";
import { UniPoolQuoterBounds as Bounds } from "./libraries/UniPoolQuoterBounds.sol";
import { UniPoolQuoterUtils as Utils } from "./libraries/UniPoolQuoterUtils.sol";

/// @title UniPoolQuoter
/// @notice Stateless quoting helpers for UniPool, each on the pair the caller names: the curve-only math priced on
/// the previewed post-preamble reserves, the wall-aware quotes routed to the pair, and their salt-addressed twin.
/// {IUniPoolQuoter} states which of those three contracts each function honours — they are not
/// interchangeable, and no `view` function is exact on both the walls and the preamble. The wall-aware quotes
/// come in both directions: an exact-in output and an exact-out input.
/// @dev Scope rule: this contract quotes what a pair does NOT already expose. Reserves, curve parameters and the
/// per-pair registry lookups live on {IUniPoolPair} and {IUniPoolFactory} and are deliberately not mirrored here.
contract UniPoolQuoter is IUniPoolQuoter, UUPSUpgradeable, Ownable2StepUpgradeable {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IUniPoolQuoter
    function initialize(address owner, IUniPoolFactory factory) external initializer {
        __Ownable_init(owner);
        __Ownable2Step_init();
        __UUPSUpgradeable_init();

        require(address(factory) != address(0), UniPoolQuoterZeroAddress());
        Utils._getMainStorage().factory = factory;
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    /// @inheritdoc IUniPoolQuoter
    function getFactory() external view returns (IUniPoolFactory factory_) {
        factory_ = Utils._getMainStorage().factory;
    }

    /// @inheritdoc IUniPoolQuoter
    function getAmountOut(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountIn,
        FeeParams memory fees
    ) public pure returns (uint128 amountOut_) {
        return Bounds._amountOutFloor(curve, isToken0Out, amountIn, fees);
    }

    /// @inheritdoc IUniPoolQuoter
    function getAmountOut(address pair, address tokenIn, uint128 amountIn) external view returns (uint128 amountOut_) {
        UniPoolPairSwap.SwapInfo memory swapInfo =
            UniPoolPairSwap.getSwapInfo(address(Utils._getMainStorage().factory), pair, tokenIn);
        _requireSwapNotParked(pair, swapInfo.isToken0Out);
        return getAmountOut(swapInfo.curve, swapInfo.isToken0Out, amountIn, swapInfo.fees);
    }

    /// @inheritdoc IUniPoolQuoter
    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) public pure returns (uint128 amountIn_) {
        return Bounds._amountInCeiling(curve, isToken0Out, amountOut, fees);
    }

    /// @inheritdoc IUniPoolQuoter
    function getAmountIn(address pair, address tokenIn, uint128 amountOut) external view returns (uint128 amountIn_) {
        UniPoolPairSwap.SwapInfo memory swapInfo =
            UniPoolPairSwap.getSwapInfo(address(Utils._getMainStorage().factory), pair, tokenIn);
        _requireSwapNotParked(pair, swapInfo.isToken0Out);
        return getAmountIn(swapInfo.curve, swapInfo.isToken0Out, amountOut, swapInfo.fees);
    }

    /// @inheritdoc IUniPoolQuoter
    function getAmountsOut(uint128 amountIn, address[] memory path)
        external
        view
        returns (uint128[] memory amountsOut_)
    {
        return Bounds._amountsOutFloor(address(Utils._getMainStorage().factory), amountIn, path);
    }

    /// @inheritdoc IUniPoolQuoter
    function getAmountsIn(uint128 amountOut, address[] memory path)
        external
        view
        returns (uint128[] memory amountsIn_)
    {
        return Bounds._amountsInCeiling(address(Utils._getMainStorage().factory), amountOut, path);
    }

    /// @inheritdoc IUniPoolQuoter
    function getSwapInfo(address pair, address tokenIn)
        external
        view
        returns (UniPoolPairSwap.SwapInfo memory swapInfo_)
    {
        return UniPoolPairSwap.getSwapInfo(address(Utils._getMainStorage().factory), pair, tokenIn);
    }

    /// @inheritdoc IUniPoolQuoter
    function quoteAmountOut(address pair, address tokenIn, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        (amountOut_, wallOut_, residualNetIn_, residualOut_) =
            IUniPoolPair(pair).quoteAmountOut(_isToken0Out(pair, tokenIn), amountIn);
    }

    /// @inheritdoc IUniPoolQuoter
    function quoteAmountOutBySalt(address tokenIn, address tokenOut, uint256 salt, uint128 amountIn)
        external
        view
        returns (address pair_, uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        pair_ = Utils._getMainStorage().factory.getPairBySalt(tokenIn, tokenOut, salt);
        (amountOut_, wallOut_, residualNetIn_, residualOut_) =
            IUniPoolPair(pair_).quoteAmountOut(_isToken0Out(pair_, tokenIn), amountIn);
    }

    /// @inheritdoc IUniPoolQuoter
    function quoteAmountIn(address pair, address tokenIn, uint128 amountOut)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        (amountIn_, amountOutDelivered_) = IUniPoolPair(pair).quoteAmountIn(_isToken0Out(pair, tokenIn), amountOut);
    }

    /// @inheritdoc IUniPoolQuoter
    function simulateAmountOut(address pair, address tokenIn, uint128 amountIn)
        external
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        bool isToken0Out = _isToken0Out(pair, tokenIn);
        _requireNextSwapOpen(pair, isToken0Out, amountIn);
        (amountOut_, wallOut_, residualNetIn_, residualOut_) = abi.decode(
            _settledQuote(pair, abi.encodeWithSignature("quoteAmountOut(bool,uint128)", isToken0Out, amountIn)),
            (uint128, uint256, uint256, uint256)
        );
    }

    /// @inheritdoc IUniPoolQuoter
    function simulateAmountIn(address pair, address tokenIn, uint128 amountOut)
        external
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        bool isToken0Out = _isToken0Out(pair, tokenIn);
        _requireNextSwapOpen(pair, isToken0Out, amountOut);
        (amountIn_, amountOutDelivered_) = abi.decode(
            _settledQuote(pair, abi.encodeWithSignature("quoteAmountIn(bool,uint128)", isToken0Out, amountOut)),
            (uint128, uint128)
        );
    }

    /// @inheritdoc IUniPoolQuoter
    function previewSwapPlan(address pair, address tokenIn, uint128 amountIn) external returns (uint16 plan_) {
        bool isToken0Out = _isToken0Out(pair, tokenIn);
        _requireNextSwapOpen(pair, isToken0Out, amountIn);
        plan_ = abi.decode(
            _settledQuote(pair, abi.encodeCall(IUniPoolPairViews.quoteSwapPlan, (isToken0Out, amountIn))), (uint16)
        );
    }

    /// @inheritdoc IUniPoolQuoter
    function settleThenQuote(address pair, bytes calldata quoteCall) external {
        require(msg.sender == address(this), UniPoolQuoterNotSelf());
        IUniPoolPair(pair).stabilize();
        (bool ok, bytes memory quote) = pair.staticcall(quoteCall);
        if (!ok) _bubble(quote);
        revert UniPoolQuoterSettledQuote(quote);
    }

    /// @notice The quote `quoteCall` names on the state the pair's preamble leaves, which the call then rolls back.
    /// @param pair The pair to quote on.
    /// @param quoteCall The pair quote to run once the preamble has settled.
    /// @return quote_ The quote's returned data.
    function _settledQuote(address pair, bytes memory quoteCall) private returns (bytes memory quote_) {
        try this.settleThenQuote(pair, quoteCall) { }
        catch (bytes memory reason) {
            // SAFETY: the cast keeps the revert data's leading 4 bytes, its selector; a shorter reason is no carrier
            // forge-lint: disable-next-line(unsafe-typecast)
            if (bytes4(reason) != UniPoolQuoterSettledQuote.selector) _bubble(reason);
            // view the revert data past its 4-byte selector as `abi.encode(bytes quote)`: shift the pointer by 4 and
            // write the shortened length in the word it now starts at, inside the original allocation
            assembly ("memory-safe") {
                let length := mload(reason)
                reason := add(reason, 4)
                mstore(reason, sub(length, 4))
            }
            quote_ = abi.decode(reason, (bytes));
        }
    }

    /// @notice Reverts with `reason`, the revert data of a call this one made.
    /// @param reason The revert data to raise again.
    function _bubble(bytes memory reason) private pure {
        // revert with the bytes of `reason`, its length word skipped
        assembly ("memory-safe") {
            revert(add(reason, 0x20), mload(reason))
        }
    }

    /// @notice The direction of a swap of `tokenIn` on `pair`, a factory pair that must hold `tokenIn`.
    /// @param pair The pair to quote on.
    /// @param tokenIn The address of the input token.
    /// @return isToken0Out_ Whether token0 is the taker OUT token.
    function _isToken0Out(address pair, address tokenIn) private view returns (bool isToken0Out_) {
        (isToken0Out_,) = UniPoolPairSwap._swapDirection(address(Utils._getMainStorage().factory), pair, tokenIn);
    }

    /// @notice The next swap's first two refusals, in its order: a zero amount, then its preamble's parked fence.
    /// @param pair The pair the swap runs on.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amount The quote's amount: the input of an exact-in quote, the output of an exact-out one.
    function _requireNextSwapOpen(address pair, bool isToken0Out, uint128 amount) private view {
        require(amount > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        _requireSwapNotParked(pair, isToken0Out);
    }

    /// @notice Reverts as the next swap out of a side does where its preamble's parked fence refuses it.
    /// @param pair The pair the swap runs on.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    function _requireSwapNotParked(address pair, bool isToken0Out) private view {
        require(!IUniPoolPair(pair).previewSwapFenced(isToken0Out), IUniPoolPairCore.UniPoolPairLiquidationParked());
    }
}
