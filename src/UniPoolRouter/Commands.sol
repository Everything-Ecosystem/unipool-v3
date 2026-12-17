// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

/**
 * @title Commands Library
 * @notice Library defining command flags and masks for the UniPool Router.
 */
library Commands {
    /// @notice Flag indicating that a command is allowed to revert without failing the entire execution.
    bytes1 internal constant FLAG_ALLOW_REVERT = 0x80;

    /// @notice Mask to extract the command type from a command byte.
    bytes1 internal constant COMMAND_TYPE_MASK = 0x3f;

    // one band per family, contiguous from the band's first byte; dispatch walks consecutive if blocks, so
    // earlier bands (and earlier commands within a band) cost fewer comparisons

    // band 0: the pair's swaps and liquidity, decoded in the Dispatcher

    /// @notice Command type for exact input swaps on UniPool.
    uint256 constant UNIPOOL_SWAP_EXACT_IN = 0x00;
    /// @notice Command type for exact output swaps on UniPool.
    uint256 constant UNIPOOL_SWAP_EXACT_OUT = 0x01;
    /// @notice Command type for adding liquidity to a UniPool pair.
    uint256 constant UNIPOOL_ADD_LIQUIDITY = 0x02;
    /// @notice Command type for removing liquidity from a UniPool pair.
    uint256 constant UNIPOOL_REMOVE_LIQUIDITY = 0x03;
    /// @notice {UNIPOOL_SWAP_EXACT_IN} plus one trailing word of per-hop hints ({IUniPoolPairCore.swapWithHint}).
    uint256 constant UNIPOOL_SWAP_EXACT_IN_HINTED = 0x04;
    /// @notice {UNIPOOL_SWAP_EXACT_OUT} plus one trailing word of per-hop hints.
    uint256 constant UNIPOOL_SWAP_EXACT_OUT_HINTED = 0x05;
    // 0x06 to 0x0f unused

    /// @dev Boundary between dispatch if-blocks.
    uint256 constant FIRST_IF_BOUNDARY = 0x10;

    // band 1: the pair's loans, supply, orders and fills, decoded in {UniPoolLib.dispatchLoanCommand}

    /// @notice Command type for a multiple borrow or leverage position on a UniPool pair.
    uint256 constant UNIPOOL_BORROW_MULTIPLE = 0x10;
    /// @notice Command type for running a signed {Delegation} on a UniPool pair as the locker.
    uint256 constant UNIPOOL_EXECUTE_FOR = 0x11;
    /// @notice Command type to liquidate positions on a UniPool pair.
    uint256 constant UNIPOOL_LIQUIDATE = 0x12;
    /// @notice Command type to run a sub-batch inside a flashloan from a UniPool pair or from Morpho.
    uint256 constant UNIPOOL_FLASH = 0x13;
    /// @notice Command type to supply one token of a UniPool pair as standalone lending liquidity.
    uint256 constant UNIPOOL_LEND = 0x14;
    /// @notice Command type to place a limit order on a UniPool pair.
    uint256 constant UNIPOOL_PLACE_ORDER = 0x15;
    /// @notice Command type to deposit into a UniPool pair's two-sided liquidity cell at one tick.
    uint256 constant UNIPOOL_PLACE_LIQUIDITY = 0x16;
    /// @notice Command type to fill the order wall resting at one tick of a UniPool pair.
    uint256 constant UNIPOOL_FILL_TICK = 0x17;
    /// @notice Command type to place a batch of orders and liquidity deposits on a UniPool pair behind one preamble.
    uint256 constant UNIPOOL_PLACE_ORDERS = 0x18;
    /// @notice Command type to store capacity hints a UniPool pair's capacity model verifies on its next queries.
    uint256 constant UNIPOOL_CAPACITY_HINT = 0x19;
    /// @notice Command type to fill the order walls at several ticks of a UniPool pair in one pair call.
    uint256 constant UNIPOOL_FILL_TICKS = 0x1a;
    // 0x1b to 0x1f unused

    /// @dev Boundary between dispatch if-blocks.
    uint256 constant SECOND_IF_BOUNDARY = 0x20;

    // band 2: moving funds — off the Router, ETH <-> WETH9, Permit2

    /// @notice Command type to sweep token/ETH from the router.
    uint256 constant SWEEP = 0x20;
    /// @notice Command type to transfer ETH or a token amount.
    uint256 constant TRANSFER = 0x21;
    /// @notice Command type to wrap ETH.
    uint256 constant WRAP_ETH = 0x22;
    /// @notice Command type to unwrap WETH.
    uint256 constant UNWRAP_ETH = 0x23;
    /// @notice Command type to perform a `permit` with permit2.
    uint256 constant PERMIT2_PERMIT = 0x24;
    /// @notice Command type to perform a batch `permit` with permit2.
    uint256 constant PERMIT2_PERMIT_BATCH = 0x25;
    /// @notice Command type to perform a `transferFrom` with permit2.
    uint256 constant PERMIT2_TRANSFER_FROM = 0x26;
    /// @notice Command type to perform a batch `transferFrom` with permit2. Its `to` fields reach permit2 as given:
    /// `address(1)` and `address(2)` are not resolved there.
    uint256 constant PERMIT2_TRANSFER_FROM_BATCH = 0x27;
    /// @notice Command type to pull through permit2 what the Router lacks of a token to hold a target balance.
    uint256 constant PERMIT2_TOP_UP = 0x28;
    // 0x29 to 0x2f unused

    /// @dev Boundary between dispatch if-blocks.
    uint256 constant THIRD_IF_BOUNDARY = 0x30;

    // band 3: external venues

    /// @notice Command type to swap with Enso.
    uint256 constant ENSO_SWAP = 0x30;
    /// @notice Command type to swap with Nordstern.
    uint256 constant NORDSTERN_SWAP = 0x31;
    /// @notice Command type to swap with KyberSwap.
    uint256 constant KYBER_SWAP = 0x32;
    // 0x33 to 0x3f unused
}
