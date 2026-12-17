// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC721Metadata } from "@openzeppelin-contracts-5/token/ERC721/extensions/IERC721Metadata.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IUniPoolFactory } from "./IUniPoolFactory.sol";
import { IUniPoolPairLiquidityTransferCallback } from "./IUniPoolPairLiquidityTransferCallback.sol";

/**
 * @title UniPool Liquidity Position Manager Interface
 * @notice ERC-721 wrapper of liquidity positions: each token holds legs (tick, shares) of one pair's cells.
 */
interface IUniPoolLiquidityPositionManager is IERC721Metadata, IUniPoolPairLiquidityTransferCallback {
    /**
     * @notice The manager's state, at a fixed ERC-7201 slot (append-only).
     * @param factory The UniPool factory: the registry every pair is checked against.
     * @param permit2 The Permit2 contract deposits are pulled through.
     * @param lastTokenId The last token id minted.
     * @param positions Each token's position.
     * @param tickShares Per pair and tick, the shares the tokens' live legs hold in sum; the rest is no token's.
     * @custom:storage-location erc7201:UniPoolLiquidityPositionManager.storage.main
     */
    struct Storage {
        IUniPoolFactory factory;
        IAllowanceTransfer permit2;
        uint256 lastTokenId;
        mapping(uint256 tokenId => Position) positions;
        mapping(address pair => mapping(int24 tick => TickShares)) tickShares;
    }

    /**
     * @notice A token's position: its pair and its legs.
     * @param pair The pair every leg belongs to, fixed at mint.
     * @param ticks The ticks of the legs.
     * @param legs Each tick's leg.
     */
    struct Position {
        address pair;
        int24[] ticks;
        mapping(int24 tick => Leg) legs;
    }

    /**
     * @notice A token's leg: a part of the manager's position at one tick.
     * @param shares The cell shares the leg holds.
     * @param generation The cell generation the shares belong to; a mismatch means they hold nothing.
     * @param index The leg's 1-based slot in the position's `ticks` (0 = no leg).
     */
    struct Leg {
        uint128 shares;
        uint64 generation;
        uint32 index;
    }

    /**
     * @notice The sum of the tokens' live legs at one pair and tick.
     * @param shares The shares the legs of `generation` hold.
     * @param generation The cell generation the sum belongs to; a mismatch means it is zero.
     */
    struct TickShares {
        uint128 shares;
        uint64 generation;
    }

    /**
     * @notice One deposit into a cell, as {IUniPoolPairCore.placeLiquidity} takes it.
     * @param tick The cell's tick.
     * @param amount0Max The most token0 the deposit takes.
     * @param amount1Max The most token1 the deposit takes.
     * @param minShares The fewest shares to accept.
     */
    struct LegDeposit {
        int24 tick;
        uint128 amount0Max;
        uint128 amount1Max;
        uint128 minShares;
    }

    /**
     * @notice One leg's close.
     * @param tick The leg's tick.
     * @param fractionWad The fraction of the leg to close, WAD-scaled (nonzero, at most `WAD`).
     */
    struct LegClose {
        int24 tick;
        uint256 fractionWad;
    }

    /**
     * @notice An exact number of a leg's shares.
     * @param tick The leg's tick.
     * @param shares The shares.
     */
    struct LegShares {
        int24 tick;
        uint128 shares;
    }

    /**
     * @notice A leg as {getPosition} lists it.
     * @param tick The leg's tick.
     * @param shares The cell shares the leg holds.
     * @param generation The cell generation the shares belong to.
     */
    struct LegView {
        int24 tick;
        uint128 shares;
        uint64 generation;
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Events                                   */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Emitted when a token is created, by {mint} or by a wrap into a new token.
     * @param tokenId The token.
     * @param pair The pair the token is bound to.
     */
    event PositionCreated(uint256 indexed tokenId, address indexed pair);

    /**
     * @notice Emitted when a deposit credits a token's leg ({mint}, {increase}).
     * @param tokenId The token.
     * @param pair The token's pair.
     * @param tick The leg's tick.
     * @param shares The shares the deposit minted.
     * @param legShares The leg's shares after the credit.
     * @param generation The cell generation of the leg.
     */
    event LiquidityAdded(
        uint256 indexed tokenId,
        address indexed pair,
        int24 indexed tick,
        uint128 shares,
        uint128 legShares,
        uint64 generation
    );

    /**
     * @notice Emitted when shares moved to the manager through `transferLiquidity` credit a token's leg.
     * @param tokenId The token.
     * @param pair The token's pair.
     * @param tick The leg's tick.
     * @param from The position the shares came from.
     * @param shares The shares received.
     * @param legShares The leg's shares after the credit.
     * @param generation The cell generation of the leg.
     */
    event LiquidityWrapped(
        uint256 indexed tokenId,
        address indexed pair,
        int24 indexed tick,
        address from,
        uint128 shares,
        uint128 legShares,
        uint64 generation
    );

    /**
     * @notice Emitted when a leg is closed ({close}).
     * @param tokenId The token.
     * @param pair The token's pair.
     * @param tick The leg's tick.
     * @param shares The shares debited from the leg.
     * @param legShares The leg's shares after the close.
     * @param amount0 The token0 paid.
     * @param amount1 The token1 paid.
     */
    event LiquidityClosed(
        uint256 indexed tokenId,
        address indexed pair,
        int24 indexed tick,
        uint128 shares,
        uint128 legShares,
        uint256 amount0,
        uint256 amount1
    );

    /**
     * @notice Emitted when a leg's shares move out of the manager ({unwrap}).
     * @param tokenId The token.
     * @param pair The token's pair.
     * @param tick The leg's tick.
     * @param to The position credited.
     * @param shares The shares moved.
     * @param legShares The leg's shares after the move.
     */
    event LiquidityUnwrapped(
        uint256 indexed tokenId, address indexed pair, int24 indexed tick, address to, uint128 shares, uint128 legShares
    );

    /**
     * @notice Emitted when a leg of an older cell generation, which holds nothing, is dropped.
     * @param tokenId The token.
     * @param pair The token's pair.
     * @param tick The leg's tick.
     * @param shares The leg's shares, of no value.
     * @param generation The leg's cell generation.
     */
    event LegPruned(
        uint256 indexed tokenId, address indexed pair, int24 indexed tick, uint128 shares, uint64 generation
    );

    /**
     * @notice Emitted when a token is burned ({burn}).
     * @param tokenId The token.
     * @param pair The token's pair.
     */
    event PositionBurned(uint256 indexed tokenId, address indexed pair);

    /* -------------------------------------------------------------------------- */
    /*                                   Errors                                   */
    /* -------------------------------------------------------------------------- */

    /// @notice A required address is zero.
    error PositionManagerZeroAddress();

    /// @notice The recipient is the manager itself.
    error PositionManagerSelfRecipient();

    /// @notice The deadline has passed.
    error PositionManagerDeadlinePassed();

    /// @notice The address is not a pair of the factory.
    error PositionManagerInvalidPair();

    /// @notice The token is bound to another pair.
    error PositionManagerPairMismatch();

    /// @notice The token has no leg at the tick.
    /// @param tick The tick.
    error PositionManagerLegNotFound(int24 tick);

    /// @notice An amount, a fraction or a list is zero or out of range, or a close takes no share of its leg.
    error PositionManagerInvalidAmount();

    /// @notice The token still has a live leg.
    /// @param tick The live leg's tick.
    error PositionManagerNotEmpty(int24 tick);

    /// @notice A token cannot change hands while a manager operation runs.
    error PositionManagerTransferLocked();

    /// @notice A forwarded permit failed without revert data; returned by `permit` / `permitBatch`, never raised.
    error PositionManagerPermitFailed();

    /* -------------------------------------------------------------------------- */
    /*                                  Lifecycle                                 */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Initializes the proxy with its owner, the factory and Permit2.
     * @param owner The owner of the manager (upgrades).
     * @param factory The UniPool factory. Must not be the zero address.
     * @param permit2 The Permit2 contract. Must not be the zero address.
     */
    function initialize(address owner, IUniPoolFactory factory, IAllowanceTransfer permit2) external;

    /* -------------------------------------------------------------------------- */
    /*                                  Positions                                 */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Mints a token bound to `pair` holding the shares of each deposit, pulled through Permit2.
     * @param pair The pair, a pair of the factory.
     * @param deposits The deposits (at least one); the unused part of the maxima is refunded.
     * @param recipient The token's holder.
     * @param deadline The latest timestamp the call may run at.
     * @return tokenId_ The token minted.
     * @return amount0_ The token0 deposited.
     * @return amount1_ The token1 deposited.
     */
    function mint(address pair, LegDeposit[] calldata deposits, address recipient, uint256 deadline)
        external
        returns (uint256 tokenId_, uint256 amount0_, uint256 amount1_);

    /**
     * @notice Adds the shares of each deposit to a token (holder or approved only), pulled through Permit2.
     * @param tokenId The token.
     * @param deposits The deposits (at least one); the unused part of the maxima is refunded.
     * @param deadline The latest timestamp the call may run at.
     * @return amount0_ The token0 deposited.
     * @return amount1_ The token1 deposited.
     */
    function increase(uint256 tokenId, LegDeposit[] calldata deposits, uint256 deadline)
        external
        returns (uint256 amount0_, uint256 amount1_);

    /**
     * @notice Closes a fraction of each listed leg (holder or approved only); a stale leg is pruned.
     * @dev A fraction that takes no share of its leg reverts; a close that burns no core share pays 0.
     * @param tokenId The token.
     * @param closes The legs and fractions (at least one).
     * @param to The recipient of both tokens (neither zero nor the manager).
     * @param deadline The latest timestamp the call may run at.
     * @return amount0_ The token0 paid.
     * @return amount1_ The token1 paid.
     */
    function close(uint256 tokenId, LegClose[] calldata closes, address to, uint256 deadline)
        external
        returns (uint256 amount0_, uint256 amount1_);

    /**
     * @notice Moves exact shares of each listed leg to `to` (holder or approved only); a stale leg is pruned.
     * @param tokenId The token.
     * @param moves The legs and shares (at least one).
     * @param to The position credited (neither zero nor the manager).
     */
    function unwrap(uint256 tokenId, LegShares[] calldata moves, address to) external;

    /**
     * @notice Burns a token whose legs all hold nothing (holder or approved only).
     * @param tokenId The token.
     */
    function burn(uint256 tokenId) external;

    /* -------------------------------------------------------------------------- */
    /*                                   Permit2                                  */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Forwards a Permit2 single permit; a failure is returned, not raised, so a front-run cannot sink a batch.
     * @param owner The signer of the permit.
     * @param permitSingle The permit.
     * @param signature The signature.
     * @return err_ Empty only on success; else the revert data, or `PositionManagerPermitFailed` if there was none.
     */
    function permit(address owner, IAllowanceTransfer.PermitSingle calldata permitSingle, bytes calldata signature)
        external
        returns (bytes memory err_);

    /**
     * @notice Forwards a Permit2 batch permit; a failure is returned, not raised, so a front-run cannot sink a batch.
     * @param owner The signer of the permit.
     * @param batch The permit.
     * @param signature The signature.
     * @return err_ Empty only on success; else the revert data, or `PositionManagerPermitFailed` if there was none.
     */
    function permitBatch(address owner, IAllowanceTransfer.PermitBatch calldata batch, bytes calldata signature)
        external
        returns (bytes memory err_);

    /* -------------------------------------------------------------------------- */
    /*                                   Getters                                  */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Gets the UniPool factory.
     * @return factory_ The factory.
     */
    function getFactory() external view returns (IUniPoolFactory factory_);

    /**
     * @notice Gets the Permit2 contract.
     * @return permit2_ The Permit2 contract.
     */
    function getPermit2() external view returns (IAllowanceTransfer permit2_);

    /**
     * @notice Gets a token's pair and legs.
     * @param tokenId The token.
     * @return pair_ The token's pair.
     * @return legs_ The legs, stale ones included.
     */
    function getPosition(uint256 tokenId) external view returns (address pair_, LegView[] memory legs_);

    /**
     * @notice Gets the sum of the tokens' live legs at a pair and tick.
     * @param pair The pair.
     * @param tick The tick.
     * @return shares_ The shares, live when `generation_` is the cell's.
     * @return generation_ The cell generation the sum belongs to.
     */
    function getTickShares(address pair, int24 tick) external view returns (uint128 shares_, uint64 generation_);

    /**
     * @notice What closing every leg of a token whole would pay, on the current state.
     * @dev The pair's close pause bit is not read: a paused pair still values the token.
     * @param tokenId The token.
     * @return amount0_ The token0.
     * @return amount1_ The token1.
     */
    function positionAmounts(uint256 tokenId) external view returns (uint256 amount0_, uint256 amount1_);

    /**
     * @notice What {close} would pay, each leg read on the current state; 0 for a close that burns no core share.
     * @dev Each entry is valued on the current state, independently of the others; {close} applies them in order.
     * An entry whose fraction takes no share of its live leg counts 0, and an empty list previews 0, where {close}
     * reverts {PositionManagerInvalidAmount}. The pair's close pause bit is not read.
     * @param tokenId The token.
     * @param closes The legs and fractions.
     * @return amount0_ The token0.
     * @return amount1_ The token1.
     */
    function previewClose(uint256 tokenId, LegClose[] calldata closes)
        external
        view
        returns (uint256 amount0_, uint256 amount1_);
}
