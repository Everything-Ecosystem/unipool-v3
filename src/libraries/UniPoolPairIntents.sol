// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { MessageHashUtils } from "@openzeppelin-contracts-5/utils/cryptography/MessageHashUtils.sol";
import { SignatureCheckerLib } from "solady-0.1/utils/SignatureCheckerLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { UniPoolPairBurn as Burn } from "./UniPoolPairBurn.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairFlip as Flip } from "./UniPoolPairFlip.sol";
import { UniPoolPairLend as Lend } from "./UniPoolPairLend.sol";
import { UniPoolPairLimitOrderExit as LimitOrderExit } from "./UniPoolPairLimitOrderExit.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairMoveLoan as MoveLoan } from "./UniPoolPairMoveLoan.sol";
import { UniPoolPairOrderBatch as OrderBatch } from "./UniPoolPairOrderBatch.sol";
import { UniPoolPairRepay as Repay } from "./UniPoolPairRepay.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupply as Supply } from "./UniPoolPairSupply.sol";
import { UniPoolPairTransferLoan as TransferLoan } from "./UniPoolPairTransferLoan.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title The pair's signed delegation: one EIP712 {Delegation} runs a list of owner-gated doors as its signer.
/// @notice The signer rides the transient actor slot ({UniPoolPairUtils._actor}) every delegable door reads in
/// place of `msg.sender` for its owner check and its unnamed recipient; `msg.sender` — the executor — stays the
/// payer of every pull. The slot is written before the first action and cleared after the last; a revert anywhere
/// rolls the whole batch back, slot included (EIP-1153).
library UniPoolPairIntents {
    /// @notice Runs `delegation.actions` in order as `signer` — after the signed admission, unless the caller
    /// batches its own actions (`signer == msg.sender`, empty `signature`).
    /// @param signer The owner the actions run as.
    /// @param delegation The actions, executor, nonce, deadline and reuse rule.
    /// @param signature The signer's EIP712 signature over `signer` and `delegation`, or empty for the caller's own
    /// batch.
    /// @param batches The batch details of the loans and orders the actions touch, each once; unsigned, as each door
    /// checks its own against its record.
    /// @param domainSeparator The pair's EIP712 domain separator (v4).
    /// @return batches_ The same details after the actions, then the record of each loan or order a transfer moved
    /// out.
    function executeFor(
        address signer,
        Delegation calldata delegation,
        bytes calldata signature,
        bytes[] memory batches,
        bytes32 domainSeparator
    ) external returns (bytes[] memory batches_) {
        Utils._requireNotPaused(Constants.PAUSE_EXECUTE_FOR);
        address payee;
        if (signer != msg.sender || signature.length != 0) {
            _admit(Utils._getMainStorage(), signer, delegation, signature, domainSeparator);
            // an unpinned delegation runs for whoever submits it, so a recipient it names could be the submitter's
            // own collection point (a shared Router anyone sweeps): it may pay no one but its signer
            if (delegation.executor == address(0)) payee = signer;
        }
        Utils._setActor(signer);
        bool carried;
        for (uint256 i; i < delegation.actions.length; ++i) {
            (batches, carried) = _run(delegation.actions[i], payee, batches, carried);
        }
        Utils._setActor(address(0));
        batches_ = batches;
    }

    /// @notice The EIP712 digest of `signer`'s `delegation` under `domainSeparator`.
    /// @param signer The account the delegation runs as.
    /// @param delegation The delegation to hash.
    /// @param domainSeparator The pair's EIP712 domain separator (v4).
    /// @return digest_ The typed-data digest the signer signs.
    function hashDelegation(address signer, Delegation calldata delegation, bytes32 domainSeparator)
        external
        pure
        returns (bytes32 digest_)
    {
        digest_ = MessageHashUtils.toTypedDataHash(domainSeparator, _hashDelegation(signer, delegation));
    }

    /// @notice The signed admission: deadline, executor pin, nonce (consumed, or required unused when reusable)
    /// and the signer's signature (EOA or ERC-1271).
    /// @param s The pair's main storage.
    /// @param signer The required signer.
    /// @param delegation The delegation submitted.
    /// @param signature The signer's EIP712 signature over `signer` and `delegation`.
    /// @param domainSeparator The pair's EIP712 domain separator (v4).
    function _admit(
        IUniPoolPairCore.Storage storage s,
        address signer,
        Delegation calldata delegation,
        bytes calldata signature,
        bytes32 domainSeparator
    ) private {
        // forge-lint: disable-next-line(block-timestamp)
        require(block.timestamp <= delegation.deadline, IUniPoolPairCore.UniPoolPairDeadline());
        require(
            delegation.executor == address(0) || delegation.executor == msg.sender,
            IUniPoolPairCore.UniPoolPairUnauthorized()
        );
        if (delegation.reusable) {
            // a standing authorization anyone could submit would be a bearer instrument: pin it to its executor
            require(delegation.executor != address(0), IUniPoolPairCore.UniPoolPairDelegationUnpinned());
            require(Utils._nonceUnused(s, signer, delegation.nonce), IUniPoolPairCore.UniPoolPairInvalidNonce());
        } else {
            Utils._useNonce(s, signer, delegation.nonce);
        }
        bytes32 digest = MessageHashUtils.toTypedDataHash(domainSeparator, _hashDelegation(signer, delegation));
        require(
            SignatureCheckerLib.isValidSignatureNowCalldata(signer, digest, signature),
            IUniPoolPairCore.UniPoolPairUnauthorized()
        );
    }

    /// @notice Dispatches one action to its door, `data` decoded as that door's parameters.
    /// @param action The action to run.
    /// @param payee The only non-zero recipient the action may name, or zero when any recipient is allowed.
    /// @param batches The loans' and orders' batch details, a door's own replaced by the detail it returns.
    /// @param carried Whether the previous action is a loan door that moved no input of the liquidation walk.
    /// @return batches_ The details after the action, with the record a transfer moved a loan or order into appended.
    /// @return carried_ Whether this action is a loan door that moved no input of the liquidation walk.
    function _run(Action calldata action, address payee, bytes[] memory batches, bool carried)
        private
        returns (bytes[] memory batches_, bool carried_)
    {
        batches_ = batches;
        uint8 kind = action.kind;
        if (kind == uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER)) {
            _cancelOrder(action.data, payee, batches);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER)) {
            (uint256 orderId, address to) = abi.decode(action.data, (uint256, address));
            _requirePayee(to, payee);
            uint256 found = OrderBatch._find(batches, orderId);
            (,, bytes memory batch) = LimitOrderExit.collectOrder(orderId, to, _at(batches, found));
            _keep(batches, found, batch);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES)) {
            (bool isToken0, uint128 shares, address to) = abi.decode(action.data, (bool, uint128, address));
            _requirePayee(to, payee);
            Supply.unlendShares(isToken0, shares, to);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.UNLEND_ASSETS)) {
            (bool isToken0, uint128 assets, address to) = abi.decode(action.data, (bool, uint128, address));
            _requirePayee(to, payee);
            Supply.unlendAssets(isToken0, assets, to);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.REPAY)) {
            RepayParams memory params = abi.decode(action.data, (RepayParams));
            _requirePayee(params.to, payee);
            // ORDER: the repay door's first check, ahead of its preamble as {UniPoolPairRepay.repay} runs it
            Utils._requireNotPaused(Constants.PAUSE_REPAY);
            uint256 found = LoanBatch._find(batches, params.loanId);
            bool success;
            bytes memory batch;
            (success, carried_, batch) =
                Repay.repayInBatch(params, _settled(carried), Utils._actor(), _at(batches, found));
            // a signed lot never executes halfway in silence: the direct door's liquidated-loan REPORT is a revert
            // inside a batch
            require(success, IUniPoolPairCore.UniPoolPairLoanLiquidated());
            _keep(batches, found, batch);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN)) {
            (LoanId loanId, address to) = abi.decode(action.data, (LoanId, address));
            _requirePayee(to, payee);
            uint256 found = LoanBatch._find(batches, loanId);
            (bytes memory batch, bytes memory moved) =
                TransferLoan.transferLoan(loanId, to, _at(batches, found), _settled(carried));
            _keep(batches, found, batch);
            if (moved.length != 0) batches_ = _append(batches, moved);
            // a transfer writes the owner alone, and its callback runs under the pair's lock
            carried_ = true;
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL)) {
            LoanId loanId = abi.decode(action.data, (LoanId));
            uint256 found = LoanBatch._find(batches, loanId);
            _keep(batches, found, Lend.toggleInBatch(loanId, false, _settled(carried), _at(batches, found)));
            carried_ = true;
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL)) {
            LoanId loanId = abi.decode(action.data, (LoanId));
            uint256 found = LoanBatch._find(batches, loanId);
            _keep(batches, found, Lend.toggleInBatch(loanId, true, _settled(carried), _at(batches, found)));
            carried_ = true;
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.BURN)) {
            (uint256 lpAmount, address to) = abi.decode(action.data, (uint256, address));
            _requirePayee(to, payee);
            Burn.burn(lpAmount, to);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) {
            (int24 tick, uint256 fractionWad, address to) = abi.decode(action.data, (int24, uint256, address));
            _requirePayee(to, payee);
            Flip.closeLiquidity(tick, fractionWad, to);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS)) {
            (OrderExit[] memory exits, address to) = abi.decode(action.data, (OrderExit[], address));
            _requirePayee(to, payee);
            _keepAll(batches, LimitOrderExit.exitOrders(exits, to, batches));
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK)) {
            MoveLoanTickParams memory params = abi.decode(action.data, (MoveLoanTickParams));
            _requirePayee(params.to, payee);
            uint256 found = LoanBatch._find(batches, params.loanId);
            (, bytes memory batch) = MoveLoan.moveLoanTick(params, _at(batches, found), _settled(carried));
            _keep(batches, found, batch);
            // the destination clears the borrow gate's strict tick plus a non-negative buffer, or sits above the
            // source: above the threshold the last preamble found every loan tick above, so it is not due
            carried_ = true;
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.TRANSFER_LIQUIDITY)) {
            (int24 tick, uint128 shares, address to, bytes memory data) =
                abi.decode(action.data, (int24, uint128, address, bytes));
            _requirePayee(to, payee);
            Flip.transferLiquidity(tick, shares, to, data);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER)) {
            batches_ = _transferOrder(action.data, payee, batches);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS)) {
            _keepAll(
                batches, Lend.togglesInBatch(abi.decode(action.data, (LoanId[])), false, _settled(carried), batches)
            );
            carried_ = true;
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERALS)) {
            _keepAll(
                batches, Lend.togglesInBatch(abi.decode(action.data, (LoanId[])), true, _settled(carried), batches)
            );
            carried_ = true;
        } else {
            revert IUniPoolPairCore.UniPoolPairInvalidActionKind();
        }
    }

    /// @notice The {IUniPoolPairCore.ActionKind.CANCEL_ORDER} action (its own frame, legacy codegen).
    /// @param data The action's `(orderId, amountOut, requireCash, to)`.
    /// @param payee The only non-zero recipient the action may name, or zero when any recipient is allowed.
    /// @param batches The loans' and orders' batch details, the order's own replaced by the detail the door returns.
    function _cancelOrder(bytes calldata data, address payee, bytes[] memory batches) private {
        (uint256 orderId, uint256 amountOut, bool requireCash, address to) =
            abi.decode(data, (uint256, uint256, bool, address));
        _requirePayee(to, payee);
        uint256 found = OrderBatch._find(batches, orderId);
        (, bytes memory batch) = LimitOrderExit.cancelOrder(orderId, amountOut, requireCash, to, _at(batches, found));
        _keep(batches, found, batch);
    }

    /// @notice The {IUniPoolPairCore.ActionKind.TRANSFER_ORDER} action (its own frame, legacy codegen).
    /// @param data The action's `(orderId, to, data)`.
    /// @param payee The only non-zero recipient the action may name, or zero when any recipient is allowed.
    /// @param batches The loans' and orders' batch details, the order's own replaced by the detail the door returns.
    /// @return batches_ The details, with the record the order moved into appended when it left a batch of several.
    function _transferOrder(bytes calldata data, address payee, bytes[] memory batches)
        private
        returns (bytes[] memory batches_)
    {
        (uint256 orderId, address to, bytes memory callbackData) = abi.decode(data, (uint256, address, bytes));
        _requirePayee(to, payee);
        uint256 found = OrderBatch._find(batches, orderId);
        (bytes memory batch, bytes memory moved) =
            LimitOrderExit.transferOrder(orderId, to, callbackData, _at(batches, found));
        _keep(batches, found, batch);
        batches_ = moved.length != 0 ? _append(batches, moved) : batches;
    }

    /// @param batches The loans' and orders' batch details.
    /// @param found A detail's position, `batches.length` when none holds the loan or order.
    /// @return batch_ The detail, empty past the end (an absent loan or order).
    function _at(bytes[] memory batches, uint256 found) private pure returns (bytes memory batch_) {
        if (found < batches.length) batch_ = batches[found];
    }

    /// @param batches The loans' batch details.
    /// @param found The position of the detail a door read, `batches.length` when none.
    /// @param batch The detail the door returned.
    function _keep(bytes[] memory batches, uint256 found, bytes memory batch) private pure {
        if (found < batches.length) batches[found] = batch;
    }

    /// @param batches The loans' batch details.
    /// @param batch A detail to add.
    /// @return batches_ The details, `batch` last.
    function _append(bytes[] memory batches, bytes memory batch) private pure returns (bytes[] memory batches_) {
        batches_ = new bytes[](batches.length + 1);
        for (uint256 i; i < batches.length; ++i) {
            batches_[i] = batches[i];
        }
        batches_[batches.length] = batch;
    }

    /// @param batches The loans' batch details.
    /// @param returned The same details as a multi-loan door returned them.
    function _keepAll(bytes[] memory batches, bytes[] memory returned) private pure {
        for (uint256 i; i < batches.length; ++i) {
            batches[i] = returned[i];
        }
    }

    /// @param carried Whether the previous action is a loan door that moved no input of the liquidation walk.
    /// @return settled_ Whether a same-block re-run of the entry preamble would change nothing (a loan door skips it).
    function _settled(bool carried) private view returns (bool settled_) {
        // the last preamble found no tick due and parked nothing, and the loan doors since moved no walk input: a
        // re-run is idle unless it owes a multiplier reset (a side's last debt repaid or liquidated)
        settled_ = carried && State._preambleSettled(Utils._getMainStorage());
    }

    /// @notice Reverts when an unpinned delegation's action names a recipient other than its signer.
    /// @param to The recipient the action names; zero is the signer (a transfer's door refuses it).
    /// @param payee The signer of an unpinned delegation, or zero when any recipient is allowed.
    function _requirePayee(address to, address payee) private pure {
        require(
            payee == address(0) || to == address(0) || to == payee, IUniPoolPairCore.UniPoolPairDelegationUnpinned()
        );
    }

    /// @notice The EIP712 struct hash of `signer`'s `delegation`: the signer, a hash of {Action} struct hashes for
    /// the array, then the flat fields.
    /// @param signer The account the delegation runs as.
    /// @param delegation The delegation to hash.
    /// @return hash_ The struct hash to wrap in the EIP712 domain.
    function _hashDelegation(address signer, Delegation calldata delegation) private pure returns (bytes32 hash_) {
        bytes32[] memory leaves = new bytes32[](delegation.actions.length);
        for (uint256 i; i < leaves.length; ++i) {
            leaves[i] = keccak256(
                abi.encode(Constants.ACTION_TYPEHASH, delegation.actions[i].kind, keccak256(delegation.actions[i].data))
            );
        }
        // the signer is part of what it signs: an ERC-1271 account that validates its owner's key on the digest it is
        // handed accepts no delegation that key signed for another account
        hash_ = keccak256(
            abi.encode(
                Constants.DELEGATION_TYPEHASH,
                signer,
                keccak256(abi.encodePacked(leaves)),
                delegation.executor,
                delegation.nonce,
                delegation.deadline,
                delegation.reusable
            )
        );
    }
}
