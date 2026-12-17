// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IMorpho } from "./IMorpho.sol";
import { IMorphoFlashLoanCallback } from "./IMorphoFlashLoanCallback.sol";
import { IUniPoolFactory } from "./IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "./IUniPoolFlashBorrower.sol";
import { IUniPoolModule } from "./IUniPoolModule.sol";

/**
 * @title UniPool Router Interface
 * @notice Interface for the UniPool router: a UUPS-upgradeable command interpreter executing a series of commands
 * with specified inputs, built against the factory, Permit2 and WETH9 and wired to the external venues through its
 * own storage.
 */
interface IUniPoolRouter is IUniPoolModule, IUniPoolFlashBorrower, IMorphoFlashLoanCallback {
    /**
     * @notice The Router's state: the four venues it is wired to, at a fixed ERC-7201 slot (append-only).
     * @param morpho The only non-pair `UNIPOOL_FLASH` source; zero until {setMorpho} wires it, and nothing else.
     * @param enso The Enso v2 router of the swap leg; never taken per call, since it receives arbitrary calldata.
     * @param nordstern The Nordstern Guard of the swap leg; zero until wired, never taken per call, like `enso`.
     * @param kyber The KyberSwap router: {initializeWithKyber} wires it at deployment, {setKyber} on an older Router.
     * @custom:storage-location erc7201:UniPoolRouter.storage.main
     */
    struct Storage {
        IMorpho morpho;
        address enso;
        address nordstern;
        address kyber;
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Events                                   */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Emitted when the Morpho flash source is set (at initialization when non-zero, and by {setMorpho}).
     * @param morpho The Morpho Blue contract.
     */
    event MorphoUpdated(address indexed morpho);

    /**
     * @notice Emitted when the Enso router is set (at initialization and by {setEnso}).
     * @param enso The Enso v2 router.
     */
    event EnsoUpdated(address indexed enso);

    /**
     * @notice Emitted when the Nordstern Guard is set (at initialization when non-zero, and by {setNordstern}).
     * @param nordstern The Nordstern Guard.
     */
    event NordsternUpdated(address indexed nordstern);

    /**
     * @notice Emitted when the KyberSwap router is set by {setKyber}.
     * @param kyber The KyberSwap MetaAggregationRouterV2.
     */
    event KyberUpdated(address indexed kyber);

    /**
     * @notice Emitted by `ENSO_SWAP` / `NORDSTERN_SWAP` / `KYBER_SWAP` with the swap measured on the Router's own
     * balances; the amounts are the initiator's own report (INV-AGGREGATORLIB-5).
     * @param initiator The batch's initiator, the locker.
     * @param tokenIn The token the route pulled, or the native pseudo-address `0xEeee…EEeE`.
     * @param tokenOut The token the route delivered, or the native pseudo-address `0xEeee…EEeE`.
     * @param aggregator The wired venue the route ran on.
     * @param amountIn The `tokenIn` that left the Router.
     * @param amountOut The `tokenOut` that reached the Router, net of the `ethValue` forwarded when it is native.
     */
    event AggregatorSwap(
        address indexed initiator,
        address indexed tokenIn,
        address indexed tokenOut,
        address aggregator,
        uint256 amountIn,
        uint256 amountOut
    );

    /**
     * @notice Emitted by `UNIPOOL_FLASH` once the source is validated, before it is called (INV-UPLIB-29).
     * @param initiator The batch's initiator, the locker.
     * @param source The flash source: a pair of the factory, or the wired Morpho.
     * @param token The flashed token.
     * @param amount The flashed amount.
     */
    event FlashTaken(address indexed initiator, address indexed source, address indexed token, uint256 amount);

    /* -------------------------------------------------------------------------- */
    /*                                   Errors                                   */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Thrown when a command execution fails and the command requires success.
     * @param commandIndex The index of the command that failed.
     * @param message The error message returned from the failed command.
     */
    error RouterExecutionFailed(uint256 commandIndex, bytes message);

    /// @notice Thrown when the transaction deadline has passed.
    error RouterTransactionDeadlinePassed();

    /// @notice Thrown when the lengths of commands and inputs do not match.
    error RouterLengthMismatch();

    /// @notice Thrown when ETH is sent to the contract by an invalid sender.
    error RouterInvalidEthSender();

    /// @notice Thrown when a durable-position owner (loan/order) would resolve to the router itself.
    error RouterInvalidOwner();

    /// @notice Thrown when an `UNIPOOL_EXECUTE_FOR` delegation is not pinned to the Router as its executor.
    error RouterInvalidExecutor();

    /// @notice Thrown when a Permit2 batch transfer names a `from` other than the batch's own initiator.
    error RouterInvalidPermit2From();

    /**
     * @notice Thrown when `PERMIT2_TOP_UP` would have to pull more than the bound the batch set for it.
     * @param shortfall The amount the Router lacks to hold the target balance.
     * @param maxAmount The most the command may pull.
     */
    error RouterTopUpExceedsMax(uint256 shortfall, uint256 maxAmount);

    /// @notice Thrown when the Router's ETH balance cannot cover a wrap, or its WETH9 balance an unwrap minimum.
    error RouterInsufficientETH();

    /// @notice Thrown when a wired address is set to zero, or a payment command names a zero recipient.
    error RouterZeroAddress();

    /// @notice Thrown when a pool command or a pair callback reaches a Router built without a factory.
    error RouterFactoryNotWired();

    /**
     * @notice Thrown when an upgrade's implementation drops or replaces the factory the Router already has.
     * @param factory The Router's factory.
     * @param next The factory the new implementation is built against.
     */
    error RouterUpgradeRepointsFactory(address factory, address next);

    /**
     * @notice Thrown when an upgrade's implementation is built against another Permit2 than the Router's.
     * @param permit2 The Router's Permit2.
     * @param next The Permit2 the new implementation is built against.
     */
    error RouterUpgradeRepointsPermit2(address permit2, address next);

    /**
     * @notice Thrown when an upgrade's implementation is built against another WETH9 than the Router's.
     * @param weth9 The Router's WETH9.
     * @param next The WETH9 the new implementation is built against.
     */
    error RouterUpgradeRepointsWeth9(address weth9, address next);

    /**
     * @notice Thrown when a `UNIPOOL_FLASH` source is neither the wired Morpho nor a factory pair.
     * @param source The rejected flash source.
     */
    error RouterInvalidFlashSource(address source);

    /// @notice Thrown when a flash callback does not match the loan the in-flight `UNIPOOL_FLASH` asked for.
    error RouterUnexpectedFlashCallback();

    /// @notice Thrown when Morpho's callback reports an amount other than the one `UNIPOOL_FLASH` asked for.
    error RouterFlashAmountMismatch();

    /// @notice Thrown when `NORDSTERN_SWAP` runs before the owner has wired a Nordstern Guard with {setNordstern}.
    error RouterNordsternNotWired();

    /// @notice Thrown when `KYBER_SWAP` is unwired: set at deployment by {initializeWithKyber}, or {setKyber} if older.
    error RouterKyberNotWired();

    /// @notice Thrown when an input amount is `CONTRACT_BALANCE` but its payment type is not `Transfer`.
    error RouterContractBalanceRequiresTransfer();

    /// @notice Thrown when the per-command dispatch entry point is called by anyone other than the router itself.
    error RouterInvalidSelfCall();

    /**
     * @notice Indicates that the command type is invalid.
     * @param commandType The command type.
     */
    error InvalidCommandType(uint256 commandType);

    /* -------------------------------------------------------------------------- */
    /*                                  Lifecycle                                 */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Initializes the proxy with its owner, the Enso router a batch cannot run without, and optionally the
     * two venues a batch can also run without.
     * @param owner The owner of the Router (upgrades, {setMorpho}, {setEnso}, {setNordstern}, {setKyber}).
     * @param enso The Enso v2 router used for external swaps.
     * @param morpho The Morpho Blue contract; zero leaves it unwired for {setMorpho}, like never calling it.
     * @param nordstern The Nordstern Guard; zero leaves it unwired for {setNordstern}, like never calling it.
     */
    function initialize(address owner, address enso, IMorpho morpho, address nordstern) external;

    /**
     * @notice Initializes the proxy as {initialize} does, and wires the `KYBER_SWAP` leg in the same call.
     * @param owner The owner of the Router (upgrades, {setMorpho}, {setEnso}, {setNordstern}, {setKyber}).
     * @param enso The Enso v2 router used for external swaps.
     * @param morpho The Morpho Blue contract; zero leaves it unwired for {setMorpho}, like never calling it.
     * @param nordstern The Nordstern Guard; zero leaves it unwired for {setNordstern}, like never calling it.
     * @param kyber The KyberSwap MetaAggregationRouterV2. Must not be the zero address.
     */
    function initializeWithKyber(address owner, address enso, IMorpho morpho, address nordstern, address kyber) external;

    /**
     * @notice Points the `UNIPOOL_FLASH` non-pair source at Morpho Blue (owner only).
     * @param morpho The Morpho Blue contract. Must not be the zero address.
     */
    function setMorpho(address morpho) external;

    /**
     * @notice Points the swap leg at a new Enso router (owner only).
     * @param enso The Enso v2 router. Must not be the zero address.
     */
    function setEnso(address enso) external;

    /**
     * @notice Points the `NORDSTERN_SWAP` leg at a Nordstern Guard (owner only).
     * @param nordstern The Nordstern Guard. Must not be the zero address.
     */
    function setNordstern(address nordstern) external;

    /**
     * @notice Points the `KYBER_SWAP` leg at a KyberSwap router (owner only).
     * @param kyber The KyberSwap MetaAggregationRouterV2. Must not be the zero address.
     */
    function setKyber(address kyber) external;

    /* -------------------------------------------------------------------------- */
    /*                                   Getters                                  */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Gets the UniPool factory the Router is wired to; zero on a chain without one.
     * @return factory_ The factory.
     */
    function getFactory() external view returns (IUniPoolFactory factory_);

    /**
     * @notice Gets the Permit2 contract the Router pulls through.
     * @return permit2_ The Permit2 contract.
     */
    function getPermit2() external view returns (IAllowanceTransfer permit2_);

    /**
     * @notice Gets the WETH9 contract the Router wraps and unwraps.
     * @return weth9_ The WETH9 contract.
     */
    function getWeth9() external view returns (IWETH9 weth9_);

    /**
     * @notice Gets the Morpho contract `UNIPOOL_FLASH` accepts as a source; zero while none is wired.
     * @return morpho_ The Morpho Blue contract.
     */
    function getMorpho() external view returns (IMorpho morpho_);

    /**
     * @notice Gets the Enso router of the swap leg.
     * @return enso_ The Enso v2 router.
     */
    function getEnso() external view returns (address enso_);

    /**
     * @notice Gets the Nordstern Guard `NORDSTERN_SWAP` accepts as its aggregator; zero while none is wired.
     * @return nordstern_ The Nordstern Guard.
     */
    function getNordstern() external view returns (address nordstern_);

    /**
     * @notice Gets the KyberSwap router `KYBER_SWAP` accepts as its aggregator; zero while none is wired.
     * @return kyber_ The KyberSwap MetaAggregationRouterV2.
     */
    function getKyber() external view returns (address kyber_);

    /* -------------------------------------------------------------------------- */
    /*                                  Functions                                 */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Executes a sequence of commands with the provided inputs.
     * @param commands A set of commands to execute.
     * @param inputs The inputs corresponding to each command.
     * @dev The commands are represented as a bytes array, where each byte corresponds to a specific command. A
     * recipient of `address(1)` resolves to the caller and `address(2)` to the Router, whose balance any later batch
     * can sweep; an owner of `address(2)` reverts {RouterInvalidOwner}. The `to` fields of
     * `PERMIT2_TRANSFER_FROM_BATCH` are the exception: they reach Permit2 as given, so a sentinel there is paid as the
     * literal address and the tokens are lost.
     */
    function execute(bytes calldata commands, bytes[] calldata inputs) external payable;

    /**
     * @notice Executes a sequence of commands with the provided inputs, enforcing a deadline.
     * @param commands A set of commands to execute.
     * @param inputs The inputs corresponding to each command.
     * @param deadline The timestamp by which the transaction must be executed.
     * @dev The commands are represented as a bytes array, where each byte corresponds to a specific command. A
     * recipient of `address(1)` resolves to the caller and `address(2)` to the Router, whose balance any later batch
     * can sweep; an owner of `address(2)` reverts {RouterInvalidOwner}. The `to` fields of
     * `PERMIT2_TRANSFER_FROM_BATCH` are the exception: they reach Permit2 as given, so a sentinel there is paid as the
     * literal address and the tokens are lost.
     */
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;

    /**
     * @notice Runs one command; callable only by the router itself ({RouterInvalidSelfCall} otherwise), as the
     * isolation frame of a {Commands.FLAG_ALLOW_REVERT} command.
     * @param command The command byte (type + flags).
     * @param input ABI-encoded arguments for the command.
     * @return success_ Whether the command succeeded.
     * @return output_ The command output, or the error data when `success_` is false.
     */
    function dispatch(bytes1 command, bytes calldata input) external returns (bool success_, bytes memory output_);
}
