// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { ISignatureTransfer } from "permit2/src/interfaces/ISignatureTransfer.sol";

import { IMorpho } from "../../../../src/interfaces/IMorpho.sol";
import { IMorphoFlashLoanCallback } from "../../../../src/interfaces/IMorphoFlashLoanCallback.sol";
import { IUniPoolFlashBorrower } from "../../../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolMintCallback } from "../../../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPairBorrowCallback } from "../../../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairRepayCallback } from "../../../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { IUniPoolSwapCallback } from "../../../../src/interfaces/IUniPoolSwapCallback.sol";

/**
 * @title MockPermit2
 * @notice Minimal stand-in for the Permit2 singleton's `permitWitnessTransferFrom`. The signature is
 * NOT verified — fork tests cover the real EIP-712 sig path; here we trust the test setup and exercise
 * the macro's business logic (loop, swap, repay) + the Router-side witness guards (which run before
 * Permit2 is ever called).
 * @dev Requires the `owner` to have granted an ERC20 allowance to this mock for the pulled token.
 */
contract MockPermit2 {
    using SafeERC20 for IERC20;

    struct Permitted {
        address token;
        uint160 amount;
        uint48 expiration;
        uint48 nonce;
        address spender;
        uint256 sigDeadline;
        bytes signature;
    }

    mapping(address => Permitted) public lastPermit;
    mapping(address => bytes) public lastPermitBatch;

    function permit(address owner, IAllowanceTransfer.PermitSingle calldata permitSingle, bytes calldata signature)
        external
    {
        lastPermit[owner] = Permitted({
            token: permitSingle.details.token,
            amount: permitSingle.details.amount,
            expiration: permitSingle.details.expiration,
            nonce: permitSingle.details.nonce,
            spender: permitSingle.spender,
            sigDeadline: permitSingle.sigDeadline,
            signature: signature
        });
    }

    function permit(address owner, IAllowanceTransfer.PermitBatch calldata permitBatch, bytes calldata signature)
        external
    {
        lastPermitBatch[owner] = abi.encode(permitBatch, signature);
    }

    function transferFrom(address from, address to, uint160 amount, address token) external {
        IERC20(token).safeTransferFrom(from, to, amount);
    }

    function transferFrom(IAllowanceTransfer.AllowanceTransferDetails[] calldata transferDetails) external {
        for (uint256 i; i < transferDetails.length; ++i) {
            IAllowanceTransfer.AllowanceTransferDetails calldata details = transferDetails[i];
            IERC20(details.token).safeTransferFrom(details.from, details.to, details.amount);
        }
    }

    function permitWitnessTransferFrom(
        ISignatureTransfer.PermitTransferFrom memory permitted,
        ISignatureTransfer.SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32, /* witness */
        string calldata, /* witnessTypeString */
        bytes calldata /* signature */
    ) external {
        IERC20(permitted.permitted.token).safeTransferFrom(owner, transferDetails.to, transferDetails.requestedAmount);
    }
}

/**
 * @title MockAggregator
 * @notice Stand-in for a swap aggregator during tests — used for both Enso and Nordstern. The {AggregatorLib}
 * treats the calldata as opaque and forwards it via `call` with an optional `value`, so any of the public
 * functions below can be encoded as the aggregator calldata argument. The mock must be pre-funded with
 * `tokenOut` for ERC20-out paths.
 */
contract MockAggregator {
    using SafeERC20 for IERC20;

    /// @dev Custom error used by the {revertCustom} entry point to verify revert-bubble behavior.
    error MockAggregatorCustomError();

    /**
     * @notice ERC20-in / ERC20-out swap. Pulls `amountIn` of `tokenIn` from the caller and sends `amountOut`
     * of `tokenOut` to `recipient`. Payable so calldata can include a non-zero `value` (ignored here).
     * @dev Caller must have granted at least `amountIn` allowance and the mock must hold `tokenOut`.
     */
    function mockSwap(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut, address recipient)
        external
        payable
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(recipient, amountOut);
    }

    /**
     * @notice Native-in / ERC20-out swap. No `transferFrom` since native is forwarded via `msg.value`.
     * The mock must hold `tokenOut`.
     */
    function mockSwapNativeIn(address tokenOut, uint256 amountOut, address recipient) external payable {
        IERC20(tokenOut).safeTransfer(recipient, amountOut);
    }

    /**
     * @notice Cross-chain bridge mock: pulls `tokenIn` from the caller, retains the attached `msg.value`
     * (modeling LayerZero / Stargate fees). No source-side `tokenOut` is delivered.
     */
    function mockBridge(address tokenIn, uint256 amountIn) external payable {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
    }

    /**
     * @notice Native-out payout: sends `amountOut` of native ETH to `recipient`, quoted with `from = recipient`.
     * Re-reverts with `recipient`'s own revert data verbatim on a rejected transfer, so a payout the recipient
     * cannot accept (e.g. the Router's `receive` guard) surfaces its exact typed error through
     * {AggregatorLib.AggregatorLibSwapFailed} rather than a generic failure.
     * @dev The mock must hold at least `amountOut` of native ETH.
     */
    function mockSwapNativeOut(address recipient, uint256 amountOut) external {
        (bool ok, bytes memory returnData) = recipient.call{ value: amountOut }("");
        if (!ok) {
            // bubble recipient's exact revert bytes: skip the length word, revert with the data itself
            assembly ("memory-safe") {
                revert(add(returnData, 32), mload(returnData))
            }
        }
    }

    /// @notice Reverts with the supplied string so the bubbled-up message can be asserted against.
    function revertWithMessage(string calldata reason) external pure {
        revert(reason);
    }

    /// @notice Reverts with `MockAggregatorCustomError` so the bubbled-up custom error selector can be asserted.
    function revertCustom() external pure {
        revert MockAggregatorCustomError();
    }

    /// @notice Returns without performing any token transfer.
    function noopSwap() external pure { }
}

/**
 * @title MockMorpho
 * @notice Minimal Morpho Blue stand-in: transfer the asset to the caller, invoke `onMorphoFlashLoan`, then pull
 * the principal back via `safeTransferFrom`. Must be pre-funded with the asset to flashloan.
 * @dev `calls` counts the `flashLoan` entries so a test can assert the Router never reached the source at all.
 */
contract MockMorpho is IMorpho {
    using SafeERC20 for IERC20;

    uint256 public calls;
    uint256 public lentAssets;

    /// @inheritdoc IMorpho
    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        ++calls;
        IERC20(token).safeTransfer(msg.sender, lentAssets == 0 ? assets : lentAssets);
        IMorphoFlashLoanCallback(msg.sender).onMorphoFlashLoan(lentAssets == 0 ? assets : lentAssets, data);
        IERC20(token).safeTransferFrom(msg.sender, address(this), assets);
    }

    /// @notice Makes the next callback report `assets` other than the amount asked for.
    /// @param assets The amount the callback will report.
    function setLentAssets(uint256 assets) external {
        lentAssets = assets;
    }
}

/**
 * @title MockFlashSource
 * @notice A UniPool-pair-shaped flash lender with a settable fee: it answers `getTokens` so the Router's source
 * gate can be satisfied with a `vm.mockCall` on the factory, and it records the allowance standing at pull time so
 * a test can prove the Router approved `amount + fee` and not a wei more. Must be pre-funded with the token.
 */
contract MockFlashSource {
    using SafeERC20 for IERC20;

    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;

    uint256 public fee;
    uint256 public calls;
    uint256 public allowanceAtPull;

    constructor(IERC20 token0, IERC20 token1, uint256 flashFee) {
        TOKEN0 = token0;
        TOKEN1 = token1;
        fee = flashFee;
    }

    /// @notice The token couple the Router asks the factory about.
    /// @return token0_ The first token.
    /// @return token1_ The second token.
    function getTokens() external view returns (IERC20 token0_, IERC20 token1_) {
        return (TOKEN0, TOKEN1);
    }

    /// @notice Sets the fee charged on top of the principal.
    /// @param flashFee The new fee.
    function setFee(uint256 flashFee) external {
        fee = flashFee;
    }

    /// @notice Lends `amount`, fires the UniPool borrower callback, then pulls `amount + fee` back.
    /// @param token The token to lend.
    /// @param amount The principal to lend.
    /// @param data Opaque data forwarded to the callback.
    function flashLoan(address token, uint256 amount, bytes calldata data) external {
        ++calls;
        IERC20(token).safeTransfer(msg.sender, amount);
        IUniPoolFlashBorrower(msg.sender).onUniPoolFlashLoan(token, amount, fee, data);
        allowanceAtPull = IERC20(token).allowance(msg.sender, address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount + fee);
    }
}

/**
 * @title MaliciousAggregator
 * @notice A hostile aggregator target: reached through {AggregatorLib.swap} exactly like {MockAggregator}, its
 * `attack` entry point tries every re-entry surface a compromised aggregator could reach mid-swap — a top-level
 * `execute`, both flash callbacks, the four pair callbacks, and a `transferFrom` on a token it was never
 * approved for — and records each attempt's outcome instead of asserting inline, so the test can pin every one.
 * @dev `msg.sender` inside {attack} is the Router: {AggregatorLib.swap} reaches this contract through the
 * Router's own DELEGATECALL context, which preserves it.
 */
contract MaliciousAggregator {
    address public router;
    address public otherToken;
    address public attacker;

    bytes4 public executeError;
    bytes4 public flashCallbackError;
    bytes4 public morphoCallbackError;
    bytes4 public mintCallbackError;
    bytes4 public borrowCallbackError;
    bytes4 public repayCallbackError;
    bytes4 public swapCallbackError;
    bool public stoleOtherBalance;

    /// @notice Points the attack at `router_`, with `otherToken_` as the balance it has no allowance over.
    /// @param router_ The Router under attack.
    /// @param otherToken_ A token distinct from the swap's own `tokenIn`.
    /// @param attacker_ The address every stolen payout would have to land on.
    function arm(address router_, address otherToken_, address attacker_) external {
        router = router_;
        otherToken = otherToken_;
        attacker = attacker_;
    }

    /// @notice Runs every re-entry attempt against `router` and records each one's revert selector (zero if it
    /// unexpectedly succeeded).
    function attack() external {
        executeError = _tryOnRouter(abi.encodeWithSignature("execute(bytes,bytes[])", bytes(""), new bytes[](0)));
        flashCallbackError = _tryOnRouter(
            abi.encodeCall(IUniPoolFlashBorrower.onUniPoolFlashLoan, (otherToken, uint256(1), uint256(0), bytes("")))
        );
        morphoCallbackError = _tryOnRouter(
            abi.encodeCall(
                IMorphoFlashLoanCallback.onMorphoFlashLoan,
                (uint256(1), abi.encode(otherToken, uint256(1), bytes(""), new bytes[](0)))
            )
        );
        mintCallbackError = _tryOnRouter(
            abi.encodeCall(
                IUniPoolMintCallback.uniPoolMintCallback,
                (IUniPoolMintCallback.MintCallbackData({
                        token0: otherToken, token1: otherToken, amount0: 0, amount1: 0, data: ""
                    }))
            )
        );
        borrowCallbackError = _tryOnRouter(
            abi.encodeCall(
                IUniPoolPairBorrowCallback.uniPoolPairBorrowCallback,
                (IERC20(otherToken), uint256(1), attacker, uint256(0), attacker, bytes(""))
            )
        );
        repayCallbackError = _tryOnRouter(
            abi.encodeCall(
                IUniPoolPairRepayCallback.uniPoolPairRepayCallback,
                (IERC20(otherToken), uint256(1), attacker, bytes(""))
            )
        );
        swapCallbackError = _tryOnRouter(
            abi.encodeCall(
                IUniPoolSwapCallback.uniPoolSwapCallback,
                (
                    IERC20(otherToken),
                    uint128(1),
                    abi.encode(
                        IUniPoolModule.SwapCallbackData({
                            path: new bytes(60), payer: attacker, payment: IUniPoolModule.PaymentType.Transfer
                        })
                    )
                )
            )
        );

        try IERC20(otherToken).transferFrom(router, attacker, 1) returns (bool ok) {
            stoleOtherBalance = ok;
        } catch {
            stoleOtherBalance = false;
        }
    }

    /// @param data The calldata to run against {router}.
    /// @return errorSelector_ The revert selector, or zero when the call unexpectedly succeeded.
    function _tryOnRouter(bytes memory data) private returns (bytes4 errorSelector_) {
        (bool ok, bytes memory ret) = router.call(data);
        if (!ok && ret.length >= 4) {
            errorSelector_ = bytes4(ret);
        }
    }
}
