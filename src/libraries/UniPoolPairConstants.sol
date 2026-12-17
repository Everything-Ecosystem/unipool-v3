// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { MIN_X_RATIO } from "./CryptoSwapConstants.sol";
import { WAD } from "./UniPoolConstants.sol";

/// @title Constants for the UniPool Pair
library UniPoolPairConstants {
    /// @dev Raw units of each token the genesis lock leaves on the curve after the last LP exit.
    uint256 internal constant LOCK_RAW_UNITS = 10_000;

    /// @dev Floor on `priceScale` (WAD) at genesis and on every repeg: every curve state `_tryGetD` accepts then has a
    /// nonzero post-scale spot.
    uint256 internal constant MIN_PRICE_SCALE = 2 * WAD / MIN_X_RATIO;

    /// @dev Max ticks liquidated per standalone liquidation call, per side; keeps partial liquidation gas-viable.
    uint256 internal constant STANDALONE_LIQUIDATION_ITER = 10;

    /// @dev Tick budget an entry-point preamble may spend settling the backlog; whatever outlives it stays
    /// unsettled (`LiquidationResult.parked`), never a revert. Granted PER SIDE on each
    /// {UniPoolPairLiquidate.liquidateUntilStable} pass, then held against the SUMMED spend so far: at or past it
    /// both sides park and no further pass runs, else the next pass gets the remainder per side — so the
    /// preamble's liquidation work is bounded at 2·this many ticks: ~5.7M gas with both sides due (measured at one
    /// loan per tick, ~44k gas/tick with the plan dry-run and the pass overhead), paid even when the parked fence
    /// then refuses the entry. An UNBOUNDED settle lets an attacker-seeded dust-tick backlog gas-DoS every core op;
    /// a backlog past the budget drains through the bounded standalone `liquidate(iter)` keeper path.
    uint256 internal constant PREAMBLE_LIQUIDATION_ITER = 64;

    /// @notice The preamble's PASS bound, the second axis of the same gas ceiling.
    /// @dev The tick budget alone does not bound the preamble: each pass carries a fixed overhead the ticks do not
    /// pay for — both sides' entry thresholds, the storage commit, and
    /// {UniPoolPairLiquidate._refreshCurveCheckpoint}'s
    /// `D` re-solve. A pass that admits ONE tick pays that overhead in full, so a walk bounded only by ticks admits
    /// up to `PREAMBLE_LIQUIDATION_ITER` passes of it. More than one pass is needed because the absorption gate
    /// budgets dead interest GROSS against a walk-entry reserve ({UniPoolPairLiquidate._gateAdmitsTick}) — a
    /// deliberate choice that keeps the admitted prefix independent of the caller's `maxIter` — so a pass reserves
    /// more than it spends and the next re-based pass admits what it refused. That gross-minus-senior gap is the
    /// main relaxation between passes (on a two-sided backlog the other side's seizure inflow and the re-priced
    /// domain ratio are the others): a one-sided, LP-only side with no fronted interest converges in ONE pass
    /// whatever this is set to. Three independent sweeps measured convergence at 1, at most 3, and at most 6 passes;
    /// this covers the observed maximum with margin. The loop breaks as soon as a pass admits nothing, so a state
    /// that converges early pays one confirmation pass, not this many. A backlog that outlives the bound drains on
    /// the next call, exactly as after a spent tick budget: the LAST walk's own `parked` flags stand, and a tick
    /// armed only by that final pass's commit parks its side through the committed-threshold re-check.
    uint256 internal constant PREAMBLE_LIQUIDATION_PASSES = 8;

    /// @dev Upper bound accepted by `setLendFactor` — anti-fat-finger guard (100x the reserve). The factor is a
    /// MULTIPLE of the reserve, so values above BPS are legitimate; `MAX·max(pricingReserve)` stays within uint256.
    uint32 internal constant MAX_LEND_FACTOR_BPS = 1_000_000;

    /// @dev Governance ceiling for the per-pair sweep tick-fill cap, validated at `setFillTicks` and at
    /// `initialize`. Bounds the tick COUNT, not the swap's gas. NOT the runtime clamp (that is `maxFillTicks`).
    uint16 internal constant HARD_MAX_FILL_TICKS = 64;

    /// @dev Largest digit of a protocol fee threshold: the low 7 bits of its 12-bit word.
    uint8 internal constant MAX_PROTOCOL_FEE_THRESHOLD_DIGIT = 127;

    /// @dev Largest power of ten of a protocol fee threshold: the high 5 bits of its 12-bit word.
    uint8 internal constant MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT = 31;

    /// @notice EIP712 typehash of one {Action} of a {Delegation}.
    bytes32 internal constant ACTION_TYPEHASH = keccak256("Action(uint8 kind,bytes data)");

    /// @notice EIP712 typehash of a signed {Delegation}: the signer's account, then the struct's fields — the
    /// referenced {Action} type appended, per EIP712.
    bytes32 internal constant DELEGATION_TYPEHASH = keccak256(
        abi.encodePacked(
            "Delegation(address signer,Action[] actions,address executor,uint256 nonce,uint40 deadline,bool reusable)",
            "Action(uint8 kind,bytes data)"
        )
    );

    /// @dev `pausedMask` bit: both `swap` overloads and `swapWithHint` (one swap entry, with a cap or a hint).
    uint64 internal constant PAUSE_SWAP = 1 << 0;

    /// @dev `pausedMask` bit: `fillTick`.
    uint64 internal constant PAUSE_FILL_TICK = 1 << 1;

    /// @dev `pausedMask` bit: `mint`.
    uint64 internal constant PAUSE_MINT = 1 << 2;

    /// @dev `pausedMask` bit: `borrow(BorrowParams)`.
    uint64 internal constant PAUSE_BORROW = 1 << 3;

    /// @dev `pausedMask` bit: `borrow(BorrowMultipleParams)`.
    uint64 internal constant PAUSE_BORROW_MULTIPLE = 1 << 4;

    /// @dev `pausedMask` bit: `lendAssets`.
    uint64 internal constant PAUSE_LEND_ASSETS = 1 << 5;

    /// @dev `pausedMask` bit: `lendShares`.
    uint64 internal constant PAUSE_LEND_SHARES = 1 << 6;

    /// @dev `pausedMask` bit: `lendCollateral`.
    uint64 internal constant PAUSE_LEND_COLLATERAL = 1 << 7;

    /// @dev `pausedMask` bit: `placeOrder`.
    uint64 internal constant PAUSE_PLACE_ORDER = 1 << 8;

    /// @dev `pausedMask` bit: `placeLiquidity`.
    uint64 internal constant PAUSE_PLACE_LIQUIDITY = 1 << 9;

    /// @dev `pausedMask` bit: `flashLoan`, which also zeroes `maxFlashLoan`.
    uint64 internal constant PAUSE_FLASH_LOAN = 1 << 10;

    /// @dev `pausedMask` bit: `burn`.
    uint64 internal constant PAUSE_BURN = 1 << 11;

    /// @dev `pausedMask` bit: `unlendAssets`.
    uint64 internal constant PAUSE_UNLEND_ASSETS = 1 << 12;

    /// @dev `pausedMask` bit: `unlendShares`.
    uint64 internal constant PAUSE_UNLEND_SHARES = 1 << 13;

    /// @dev `pausedMask` bit: `unlendCollateral`.
    uint64 internal constant PAUSE_UNLEND_COLLATERAL = 1 << 14;

    /// @dev `pausedMask` bit: `cancelOrder`, whole and sliced alike.
    uint64 internal constant PAUSE_CANCEL_ORDER = 1 << 15;

    /// @dev `pausedMask` bit: `collectOrder`.
    uint64 internal constant PAUSE_COLLECT_ORDER = 1 << 16;

    /// @dev `pausedMask` bit: `repay`.
    uint64 internal constant PAUSE_REPAY = 1 << 17;

    /// @dev `pausedMask` bit: `transferLoan`.
    uint64 internal constant PAUSE_TRANSFER_LOAN = 1 << 18;

    /// @dev `pausedMask` bit: `executeFor` — the delegation door itself; each action it runs also checks its own bit.
    uint64 internal constant PAUSE_EXECUTE_FOR = 1 << 19;

    /// @dev `pausedMask` bit: both `liquidate` overloads (the bare one is the same entry with the default budget).
    uint64 internal constant PAUSE_LIQUIDATE = 1 << 20;

    /// @dev `pausedMask` bit: `stabilize`.
    uint64 internal constant PAUSE_STABILIZE = 1 << 21;

    /// @dev `pausedMask` bit: `distributeProtocolFees`; `mint` and `burn` skip their fee payout while it is set.
    uint64 internal constant PAUSE_DISTRIBUTE_PROTOCOL_FEES = 1 << 22;

    /// @dev `pausedMask` bit: `closeLiquidity`.
    uint64 internal constant PAUSE_CLOSE_LIQUIDITY = 1 << 23;

    /// @dev `pausedMask` bit: `placeOrders`; each entry also checks the bit of its single door.
    uint64 internal constant PAUSE_PLACE_ORDERS = 1 << 24;

    /// @dev `pausedMask` bit: `exitOrders`; each exit also checks the bit of its single door.
    uint64 internal constant PAUSE_EXIT_ORDERS = 1 << 25;

    /// @dev `pausedMask` bit: `moveLoanTick` to a higher tick, which adds margin.
    uint64 internal constant PAUSE_MOVE_LOAN_UP = 1 << 26;

    /// @dev `pausedMask` bit: `moveLoanTick` to a lower tick, which frees margin, and a higher tick's hand-back of an
    /// excess.
    uint64 internal constant PAUSE_MOVE_LOAN_DOWN = 1 << 27;

    /// @dev `pausedMask` bit: `repegDonate`.
    uint64 internal constant PAUSE_REPEG_DONATE = 1 << 28;

    /// @dev `pausedMask` bit: `transferLiquidity`.
    uint64 internal constant PAUSE_TRANSFER_LIQUIDITY = 1 << 29;

    /// @dev `pausedMask` bit: `transferOrder`.
    uint64 internal constant PAUSE_TRANSFER_ORDER = 1 << 30;

    /// @dev Every trade against the pool, and every door that runs the repeg: both `swap`, `fillTick`, `repegDonate`.
    uint64 internal constant PAUSE_TRADE_GROUP = PAUSE_SWAP | PAUSE_FILL_TICK | PAUSE_REPEG_DONATE;

    /// @dev Every way to open a loan.
    uint64 internal constant PAUSE_BORROW_GROUP = PAUSE_BORROW | PAUSE_BORROW_MULTIPLE;

    /// @dev Every supply-ledger deposit. A LENT order adds lendable supply too, but answers to {PAUSE_PLACE_ORDER}
    /// only: stopping new lending sets both.
    uint64 internal constant PAUSE_LEND_GROUP = PAUSE_LEND_ASSETS | PAUSE_LEND_SHARES | PAUSE_LEND_COLLATERAL;

    /// @dev Every way to rest a new order or deposit liquidity.
    uint64 internal constant PAUSE_ORDER_PLACE_GROUP = PAUSE_PLACE_ORDER | PAUSE_PLACE_LIQUIDITY | PAUSE_PLACE_ORDERS;

    /// @dev Every supply-ledger withdrawal. A LENT order's cash cancel withdraws lent supply too, but answers to the
    /// order-exit bits only ({PAUSE_ORDER_EXIT_GROUP}).
    uint64 internal constant PAUSE_UNLEND_GROUP = PAUSE_UNLEND_ASSETS | PAUSE_UNLEND_SHARES | PAUSE_UNLEND_COLLATERAL;

    /// @dev Every way to leave an order or a liquidity position, a transfer of either included.
    uint64 internal constant PAUSE_ORDER_EXIT_GROUP = PAUSE_CANCEL_ORDER | PAUSE_COLLECT_ORDER | PAUSE_CLOSE_LIQUIDITY
        | PAUSE_EXIT_ORDERS | PAUSE_TRANSFER_LIQUIDITY | PAUSE_TRANSFER_ORDER;

    /// @dev The standalone liquidation entries; settable only within `PAUSE_ALL`, since every entry point settles
    /// liquidations first.
    uint64 internal constant PAUSE_LIQUIDATION_GROUP = PAUSE_LIQUIDATE | PAUSE_STABILIZE;

    /// @dev Everything that opens or grows a position: withdraw-only mode.
    uint64 internal constant PAUSE_ENTRY = PAUSE_TRADE_GROUP | PAUSE_MINT | PAUSE_BORROW_GROUP | PAUSE_LEND_GROUP
        | PAUSE_ORDER_PLACE_GROUP | PAUSE_FLASH_LOAN | PAUSE_MOVE_LOAN_DOWN;

    /// @dev Everything that closes or transfers a position, or moves a loan to a safer tick.
    uint64 internal constant PAUSE_EXIT = PAUSE_BURN | PAUSE_UNLEND_GROUP | PAUSE_ORDER_EXIT_GROUP | PAUSE_REPAY
        | PAUSE_TRANSFER_LOAN | PAUSE_EXECUTE_FOR | PAUSE_MOVE_LOAN_UP;

    /// @dev Every bit, including those an upgrade may assign later.
    uint64 internal constant PAUSE_ALL = type(uint64).max;
}
