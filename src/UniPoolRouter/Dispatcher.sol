// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { Lock } from "@uniswap-universal-router-2/contracts/base/Lock.sol";
import { BytesLib } from "@uniswap-universal-router-2/contracts/modules/uniswap/v3/BytesLib.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { CalldataDecoder } from "@uniswap/v4-periphery/src/libraries/CalldataDecoder.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import "../UniPoolTypes.sol";
import { IUniPoolRouter } from "../interfaces/IUniPoolRouter.sol";
import { Commands } from "./Commands.sol";
import { FlashModule } from "./FlashModule.sol";
import { RouterPayments } from "./RouterPayments.sol";
import { SweepModule } from "./SweepModule.sol";
import { UniPoolModule } from "./UniPoolModule.sol";
import { AggregatorLib } from "./libraries/AggregatorLib.sol";
import { UniPoolLib } from "./libraries/UniPoolLib.sol";
import { UniPoolRouterUtils as Utils } from "./libraries/UniPoolRouterUtils.sol";

/**
 * @title Dispatcher for the UniPool Router
 * @notice Abstract contract responsible for dispatching commands in the UniPool Router.
 */
abstract contract Dispatcher is Lock, RouterPayments, UniPoolModule, FlashModule {
    using BytesLib for bytes;
    using CalldataDecoder for bytes;

    /// @notice Decodes and executes one command against its encoded inputs; `output_` carries the error data when
    /// `success_` is false.
    /// @param commandType The command byte (type + flags).
    /// @param inputs ABI-encoded arguments for the command.
    /// @return success_ Whether the command succeeded.
    /// @return output_ The command output, or the error data when `success_` is false.
    function _dispatch(bytes1 commandType, bytes calldata inputs)
        internal
        returns (bool success_, bytes memory output_)
    {
        uint256 command = uint8(commandType & Commands.COMMAND_TYPE_MASK);
        success_ = true;
        IUniPoolRouter.Storage storage s = Utils._getMainStorage();

        if (command < Commands.FIRST_IF_BOUNDARY) {
            // undefined bytes keep reverting InvalidCommandType, which aborts the batch even under FLAG_ALLOW_REVERT
            if (address(FACTORY) == address(0)) {
                require(command <= Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED, IUniPoolRouter.InvalidCommandType(command));
                revert IUniPoolRouter.RouterFactoryNotWired();
            }
            if (command == Commands.UNIPOOL_SWAP_EXACT_IN) {
                (uint256 amountIn, uint128 amountOutMin, address[] memory path, address to, PaymentType payment) =
                    abi.decode(inputs, (uint256, uint128, address[], address, PaymentType));

                address payer = _getPayer(payment);
                _swapExactTokensForTokens(amountIn, amountOutMin, path, _map(to), payment, payer, 0);
            } else if (command == Commands.UNIPOOL_SWAP_EXACT_OUT) {
                (uint256 amountIn, uint128 amountOut, address[] memory path, address to, PaymentType payment) =
                    abi.decode(inputs, (uint256, uint128, address[], address, PaymentType));

                address payer = _getPayer(payment);
                _swapTokensForExactTokens(amountIn, amountOut, path, _map(to), payment, payer, 0);
            } else if (command == Commands.UNIPOOL_ADD_LIQUIDITY) {
                (AddLiquidityParams memory params, PaymentType payment) =
                    abi.decode(inputs, (AddLiquidityParams, PaymentType));

                params.to = _map(params.to);
                address payer = _getPayer(payment);
                _addLiquidity(params, payment, payer);
            } else if (command == Commands.UNIPOOL_REMOVE_LIQUIDITY) {
                (RemoveLiquidityParams memory params, PaymentType payment) =
                    abi.decode(inputs, (RemoveLiquidityParams, PaymentType));

                params.to = _map(params.to);
                address payer = _getPayer(payment);
                _removeLiquidity(params, payment, payer);
            } else if (command == Commands.UNIPOOL_SWAP_EXACT_IN_HINTED) {
                // {UNIPOOL_SWAP_EXACT_IN}'s encoding, then one word: hop `i`'s `kStar + 1` at bits `16·i` (0 ⇒
                // unhinted); a hint moves the pair's gas and nothing it books ({IUniPoolPairCore.swapWithHint})
                (uint256 amountIn, uint128 amountOutMin, address[] memory path, address to, PaymentType payment) =
                    abi.decode(inputs, (uint256, uint128, address[], address, PaymentType));
                uint256 hints = uint256(bytes32(inputs[inputs.length - 32:]));

                address payer = _getPayer(payment);
                _swapExactTokensForTokens(amountIn, amountOutMin, path, _map(to), payment, payer, hints);
            } else if (command == Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED) {
                (uint256 amountIn, uint128 amountOut, address[] memory path, address to, PaymentType payment) =
                    abi.decode(inputs, (uint256, uint128, address[], address, PaymentType));
                uint256 hints = uint256(bytes32(inputs[inputs.length - 32:]));

                address payer = _getPayer(payment);
                _swapTokensForExactTokens(amountIn, amountOut, path, _map(to), payment, payer, hints);
            } else {
                revert IUniPoolRouter.InvalidCommandType(command);
            }
        } else if (command < Commands.SECOND_IF_BOUNDARY) {
            if (address(FACTORY) == address(0)) {
                require(command <= Commands.UNIPOOL_FILL_TICKS, IUniPoolRouter.InvalidCommandType(command));
                revert IUniPoolRouter.RouterFactoryNotWired();
            }
            // decode + validation + pair call live in {UniPoolLib.dispatchLoanCommand} (DELEGATECALL'd once,
            // keeping the loan-command decode bytecode out of the Router's EIP-170 budget); the flash source's
            // own storage read happens there too, so the other loan commands pay no SLOAD for it
            (success_, output_) = UniPoolLib.dispatchLoanCommand(FACTORY, command, inputs, PERMIT2);
        } else if (command < Commands.THIRD_IF_BOUNDARY) {
            if (command == Commands.SWEEP) {
                (address token, address recipient, uint256 amountOutMin, uint256 amountOutThreshold) =
                    abi.decode(inputs, (address, address, uint256, uint256));

                SweepModule.sweep(token, _map(recipient), amountOutMin, amountOutThreshold);
            } else if (command == Commands.TRANSFER) {
                (address token, address recipient, uint256 value) = abi.decode(inputs, (address, address, uint256));
                _pay(token, _map(recipient), value);
            } else if (command == Commands.WRAP_ETH) {
                (address recipient, uint256 amount) = abi.decode(inputs, (address, uint256));

                _wrapETH(_map(recipient), amount);
            } else if (command == Commands.UNWRAP_ETH) {
                (address recipient, uint256 amountMinimum) = abi.decode(inputs, (address, uint256));

                _unwrapWETH9(_map(recipient), amountMinimum);
            } else if (command == Commands.PERMIT2_PERMIT) {
                IAllowanceTransfer.PermitSingle calldata permitSingle;
                assembly ("memory-safe") {
                    permitSingle := inputs.offset
                }
                bytes calldata data = inputs.toBytes(6); // struct above takes the first 6 slots
                (success_, output_) = address(PERMIT2)
                    .call(
                        abi.encodeWithSignature(
                            "permit(address,((address,uint160,uint48,uint48),address,uint256),bytes)",
                            _initiator(),
                            permitSingle,
                            data
                        )
                    );
            } else if (command == Commands.PERMIT2_PERMIT_BATCH) {
                IAllowanceTransfer.PermitBatch calldata permitBatch;
                assembly ("memory-safe") {
                    // this is a variable length struct, so calldataload(inputs.offset) contains the
                    // offset from inputs.offset at which the struct begins
                    permitBatch := add(inputs.offset, calldataload(inputs.offset))
                }
                bytes calldata data = inputs.toBytes(1);
                (success_, output_) = address(PERMIT2)
                    .call(
                        abi.encodeWithSignature(
                            "permit(address,((address,uint160,uint48,uint48)[],address,uint256),bytes)",
                            _initiator(),
                            permitBatch,
                            data
                        )
                    );
            } else if (command == Commands.PERMIT2_TRANSFER_FROM) {
                (address token, address recipient, uint160 amount) = abi.decode(inputs, (address, address, uint160));
                _permit2TransferFrom(token, _initiator(), _map(recipient), amount);
            } else if (command == Commands.PERMIT2_TRANSFER_FROM_BATCH) {
                IAllowanceTransfer.AllowanceTransferDetails[] calldata batchDetails;
                (uint256 length, uint256 offset) = inputs.toLengthOffset(0);
                assembly ("memory-safe") {
                    batchDetails.length := length
                    batchDetails.offset := offset
                }
                _permit2TransferFrom(batchDetails, _initiator());
            } else if (command == Commands.PERMIT2_TOP_UP) {
                (address token, uint256 target, uint160 maxAmount) = abi.decode(inputs, (address, uint256, uint160));
                _permit2TopUp(token, _initiator(), target, maxAmount);
            } else {
                revert IUniPoolRouter.InvalidCommandType(command);
            }
        } else {
            if (command == Commands.ENSO_SWAP) {
                AggregatorLib.swapFromInputs(inputs, s.enso);
            } else if (command == Commands.NORDSTERN_SWAP) {
                require(s.nordstern != address(0), IUniPoolRouter.RouterNordsternNotWired());
                AggregatorLib.swapFromInputs(inputs, s.nordstern);
            } else if (command == Commands.KYBER_SWAP) {
                require(s.kyber != address(0), IUniPoolRouter.RouterKyberNotWired());
                AggregatorLib.swapFromInputs(inputs, s.kyber);
            } else {
                revert IUniPoolRouter.InvalidCommandType(command);
            }
        }
    }

    /// @notice Used instead of msg.sender: the router self-reenters (msg.sender may be the router itself), so the
    /// original caller is the lock initiator. Distinct from OpenZeppelin's `_msgSender`, which `onlyOwner` reads.
    /// @return initiator_ The original caller (the lock initiator).
    function _initiator() internal view returns (address initiator_) {
        return _getLocker();
    }

    /// @notice The payer for a payment type: the router itself for `Transfer`, else the locker.
    /// @param payment The payment type of the pending action.
    /// @return payer_ The resolved payer address.
    function _getPayer(PaymentType payment) internal view returns (address payer_) {
        payer_ = payment == PaymentType.Transfer ? address(this) : _getLocker();
    }

    /// @notice Resolves the {ActionConstants} recipient flags to concrete addresses.
    /// @param recipient The recipient address, or an {ActionConstants} sentinel.
    /// @return recipient_ The resolved concrete address.
    function _map(address recipient) internal view returns (address recipient_) {
        if (recipient == ActionConstants.MSG_SENDER) {
            return _getLocker();
        } else if (recipient == ActionConstants.ADDRESS_THIS) {
            return address(this);
        } else {
            return recipient;
        }
    }
}
