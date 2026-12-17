// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";

import { IUniPoolMintCallback } from "../interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Payments for the UniPool Pair
library UniPoolPairPayments {
    using SafeERC20 for IERC20;

    /// @notice Requests the mint payment from the caller via {IUniPoolMintCallback}.
    /// @param token0 The address of the first token of the pair.
    /// @param token1 The address of the second token of the pair.
    /// @param amount0 The amount of token0 to transfer.
    /// @param amount1 The amount of token1 to transfer.
    /// @param data The additional data required to perform the token transfer.
    function _mintPayment(IERC20 token0, IERC20 token1, uint256 amount0, uint256 amount1, bytes calldata data)
        internal
    {
        IUniPoolMintCallback(msg.sender)
            .uniPoolMintCallback(
                IUniPoolMintCallback.MintCallbackData({
                token0: address(token0), token1: address(token1), amount0: amount0, amount1: amount1, data: data
            })
            );
    }

    /// @notice Transfers the REALIZED slice of the accumulated protocol fees to the fee collector; a no-op while
    /// `PAUSE_DISTRIBUTE_PROTOCOL_FEES` is set.
    /// @param holdBelowThreshold Whether a side whose slice is below its threshold keeps it (mint and burn).
    function _distributeProtocolFees(bool holdBelowThreshold) internal {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // skip, never revert: the bit holds the pot without freezing mint/burn (the external entry reverts on it
        // first); a held pot stays reserved in every payout base ({UniPoolPairClaim._realizedFeeReserve})
        if (s.pausedMask & Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES != 0) return;
        // clamp to the REALIZED reserve (load-bearing for the backing identity): {UniPoolPairState._accrueSupplyIndex}
        // books the protocol cut before the cash arrives, and this runs permissionlessly — unclamped it would pull
        // that phantom out of the balance {UniPoolPairClaim._fillPayoutBase} counts; the unrealized remainder stays
        // booked and realizes as borrowers repay
        // SAFETY: realizedFeeReserve <= protocolFeesAccumulated by construction — casts and decrements cannot
        // underflow
        uint128 feesToken0 = uint128(Claim._realizedFeeReserve(s.token0));
        uint128 feesToken1 = uint128(Claim._realizedFeeReserve(s.token1));
        if (feesToken0 == 0 && feesToken1 == 0) return;
        address feeCollector = s.feeCollector;
        uint24 thresholds = s.protocolFeeThresholds;
        // a side held below its threshold is a held pot too, reserved in every payout base like the paused one
        if (holdBelowThreshold && thresholds != 0) {
            if (feesToken0 < _protocolFeeThreshold(thresholds, true)) feesToken0 = 0;
            if (feesToken1 < _protocolFeeThreshold(thresholds, false)) feesToken1 = 0;
        }

        // debit each side before paying it; every caller holds the pair's reentrancy lock, so a token's transfer hook
        // cannot re-enter a state-changing entry between the two sides
        if (feesToken0 > 0) {
            s.token0.protocolFeesAccumulated -= feesToken0;
            s.token0.tokenAddress.safeTransfer(feeCollector, feesToken0);
        }
        if (feesToken1 > 0) {
            s.token1.protocolFeesAccumulated -= feesToken1;
            s.token1.tokenAddress.safeTransfer(feeCollector, feesToken1);
        }
        if (feesToken0 > 0 || feesToken1 > 0) {
            State._tagSync(State.SYNC_FEE);
            emit IUniPoolPairCore.ProtocolFeesDistributed(
                feeCollector, feesToken0, feesToken1, s.token0.protocolFeesAccumulated, s.token1.protocolFeesAccumulated
            );
        }
    }

    /// @notice Packs both sides' protocol fee thresholds, each a digit times a power of ten, into one 24-bit word.
    /// @param digit0 The token0 threshold's digit, at most 127.
    /// @param exponent0 The token0 threshold's power of ten, at most 31.
    /// @param digit1 The token1 threshold's digit, at most 127.
    /// @param exponent1 The token1 threshold's power of ten, at most 31.
    /// @return thresholds_ Token0's word `exponent0 << 7 | digit0` in bits 0-11, token1's in bits 12-23.
    function _encodeProtocolFeeThresholds(uint8 digit0, uint8 exponent0, uint8 digit1, uint8 exponent1)
        internal
        pure
        returns (uint24 thresholds_)
    {
        require(
            digit0 <= Constants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT && digit1 <= Constants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT
                && exponent0 <= Constants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT
                && exponent1 <= Constants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT,
            IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold()
        );
        thresholds_ = (uint24(exponent1) << 19) | (uint24(digit1) << 12) | (uint24(exponent0) << 7) | digit0;
    }

    /// @param thresholds The pair's packed thresholds ({_encodeProtocolFeeThresholds}).
    /// @param isToken0 Whether to decode the token0 side.
    /// @return threshold_ The side's protocol fee threshold in raw token units: its digit times 10^exponent.
    function _protocolFeeThreshold(uint24 thresholds, bool isToken0) internal pure returns (uint256 threshold_) {
        uint256 word = isToken0 ? thresholds & 0xfff : thresholds >> 12;
        unchecked {
            // SAFETY: digit <= 127 and exponent <= 31, so at most 1.27e33
            threshold_ = (word & 0x7f) * 10 ** (word >> 7);
        }
    }
}
