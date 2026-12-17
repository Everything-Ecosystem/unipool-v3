// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "./CryptoSwapConstants.sol";
import { WAD } from "./UniPoolConstants.sol";

/// @title Utils for the UniPool Pair
library UniPoolPairUtils {
    /// @notice The pair's main storage slot (ERC-7201).
    /// @dev `keccak256(abi.encode(uint256(keccak256("UniPoolPair.storage.main")) - 1)) & ~bytes32(uint256(0xff))`.
    // forgefmt: disable-next-line
    bytes32 private constant STORAGE_MAIN = 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00;

    /// @dev keccak256("unipool-v3.transient.flash-out-token") — the token currently out on a flash loan. EIP-1153:
    /// zero at tx start and rolled back with the frame, so a reverted flash leaves no residue.
    bytes32 private constant FLASH_OUT_TOKEN_TSLOT = 0xb7d6e234d3d358f91d306f88531b6bdf4a171468b86ef4fa4a3c4e36f8e71811;

    /// @dev keccak256("unipool-v3.transient.flash-out-amount") — the outstanding principal of
    /// {FLASH_OUT_TOKEN_TSLOT}. One slot pair suffices: {UniPoolPairFlash}'s self-lock forbids a nested flash, so at
    /// most one loan is ever outstanding.
    bytes32 private constant FLASH_OUT_AMOUNT_TSLOT =
        0xaff12ace7f9066b88446d5e81dcaf1559a82a01c58da536d5e1d571fb0cf09b7;

    /// @dev keccak256("unipool-v3.transient.actor") — the owner a signed delegation acts for
    /// ({UniPoolPairIntents.executeFor}); zero on a direct door, where the actor is the caller. EIP-1153: written
    /// before the batch's first action and cleared after its last, rolled back with a reverting batch.
    bytes32 private constant ACTOR_TSLOT = 0xaf3c9fe69c23d0f92ec301f63333c91f7d4ea0aa1cbc0e0fc66e4478b0c4f517;

    /// @dev keccak256("unipool-v3.transient.parked") — the preamble's parked verdict, bit 0 for token0 and bit 1 for
    /// token1. Rewritten by every {UniPoolPairLiquidate.liquidateUntilStable}, so it states the LAST walk of the
    /// transaction; EIP-1153: zero at tx start, so a view outside any preamble reads both sides as drained.
    bytes32 private constant PARKED_TSLOT = 0x106cb807160bd42772d02fc3dfbb1757368ebc923d9c5ea8c39e70863ec79b69;

    /// @dev keccak256("unipool-v3.transient.debt-booked") — bit 0 once token0 principal joins a tick, bit 1 token1.
    bytes32 private constant DEBT_BOOKED_TSLOT = 0xad760d8421cbb626ee392f8b27aa1936f82848051328f6650ec0e0da4557554d;

    /// @return s_ The pointer to the main storage structure.
    function _getMainStorage() internal pure returns (IUniPoolPairCore.Storage storage s_) {
        assembly ("memory-safe") {
            s_.slot := STORAGE_MAIN
        }
    }

    /// @notice Records the principal a flash loan has temporarily sent out of the pair.
    /// @param token The token now out on a flash loan.
    /// @param amount The outstanding principal (0 clears the record).
    function _setFlashOutstanding(address token, uint256 amount) internal {
        assembly ("memory-safe") {
            tstore(FLASH_OUT_TOKEN_TSLOT, token)
            tstore(FLASH_OUT_AMOUNT_TSLOT, amount)
        }
    }

    /// @param token The token side being valued.
    /// @return amount_ The principal of `token` currently out on a flash loan (0 when none is).
    function _flashOutstanding(address token) internal view returns (uint256 amount_) {
        address outToken;
        assembly ("memory-safe") {
            outToken := tload(FLASH_OUT_TOKEN_TSLOT)
        }
        if (outToken != token) return 0;
        assembly ("memory-safe") {
            amount_ := tload(FLASH_OUT_AMOUNT_TSLOT)
        }
    }

    /// @notice Reverts {IUniPoolPairCore.UniPoolPairPaused} when the entry point behind `flag` is paused.
    /// @param flag The entry point's `pausedMask` bit ({UniPoolPairConstants}).
    function _requireNotPaused(uint64 flag) internal view {
        require(_getMainStorage().pausedMask & flag == 0, IUniPoolPairCore.UniPoolPairPaused(flag));
    }

    /// @notice Records the preamble's parked verdict for the rest of the transaction.
    /// @param parked0 Whether the token0 walk stopped with a due tick still in hand.
    /// @param parked1 Whether the token1 walk stopped with a due tick still in hand.
    function _setParked(bool parked0, bool parked1) internal {
        uint256 verdict = (parked0 ? 1 : 0) | (parked1 ? 2 : 0);
        assembly ("memory-safe") {
            tstore(PARKED_TSLOT, verdict)
        }
    }

    /// @param isToken0 Whether to read the token0 side's verdict.
    /// @return parked_ Whether the last walk of this transaction left that side parked.
    function _parked(bool isToken0) internal view returns (bool parked_) {
        uint256 verdict;
        assembly ("memory-safe") {
            verdict := tload(PARKED_TSLOT)
        }
        parked_ = verdict & (isToken0 ? 1 : 2) != 0;
    }

    /// @notice Records that loan principal joined a tick of the pair in this transaction.
    /// @param isToken0 Whether the principal is token0.
    function _markDebtBooked(bool isToken0) internal {
        assembly ("memory-safe") {
            // set the side's bit (token0: 1, token1: 2), keep the other side's
            tstore(DEBT_BOOKED_TSLOT, or(tload(DEBT_BOOKED_TSLOT), add(1, iszero(isToken0))))
        }
    }

    /// @return booked_ Whether a borrow or a loan move booked principal on a tick earlier in this transaction.
    function _debtBooked() internal view returns (bool booked_) {
        assembly ("memory-safe") {
            booked_ := iszero(iszero(tload(DEBT_BOOKED_TSLOT)))
        }
    }

    /// @param isToken0 Whether to read the token0 side.
    /// @return booked_ Whether a borrow or a loan move booked that side's principal earlier in this transaction.
    function _debtBookedOn(bool isToken0) internal view returns (bool booked_) {
        assembly ("memory-safe") {
            // the side's bit (token0: 1, token1: 2)
            booked_ := iszero(iszero(and(tload(DEBT_BOOKED_TSLOT), add(1, iszero(isToken0)))))
        }
    }

    /// @param isToken0 Whether the lent capital is token0.
    /// @return closed_ Whether that side's lent capital stays: a loan of its token was sized on it in this transaction.
    function _lentExitAfterDebt(bool isToken0) internal view returns (bool closed_) {
        closed_ = _debtBookedOn(isToken0) && _getMainStorage().lendBorrowBps != 0;
    }

    /// @notice Whether the pair's balance of `token` rose by exactly `amount` from `before`; never panics.
    /// @param token The token pulled into the pair.
    /// @param before The pair's balance before the pull.
    /// @param amount The amount the pull must have delivered.
    /// @return exact_ True iff the balance now equals `before + amount`.
    function _receivedExactly(IERC20 token, uint256 before, uint256 amount) internal view returns (bool exact_) {
        uint256 balance = token.balanceOf(address(this));
        // never `before + amount`: the sum overflows on a saturated balance, and a balance that fell during the pull
        // must fail the compare rather than underflow
        unchecked {
            // SAFETY: `balance >= before` guards the subtraction
            exact_ = balance >= before && balance - before == amount;
        }
    }

    /// @notice Names the owner the current delegation acts for; zero clears it.
    /// @param actor The delegation's signer, or zero.
    function _setActor(address actor) internal {
        assembly ("memory-safe") {
            tstore(ACTOR_TSLOT, actor)
        }
    }

    /// @notice The owner the current door acts for: a delegation's signer, or the caller on a direct door.
    /// @return actor_ The acting owner.
    function _actor() internal view returns (address actor_) {
        assembly ("memory-safe") {
            actor_ := tload(ACTOR_TSLOT)
        }
        if (actor_ == address(0)) actor_ = msg.sender;
    }

    /// @notice Consumes one unordered delegation nonce of `owner`, or reverts when it was already used or
    /// invalidated (Permit2's bitmap: word `nonce >> 8`, bit `nonce & 0xff`).
    /// @param s The pair's main storage.
    /// @param owner The delegation's signer.
    /// @param nonce The delegation's nonce.
    function _useNonce(IUniPoolPairCore.Storage storage s, address owner, uint256 nonce) internal {
        // the word's bit at index `nonce & 0xff`: shifting the constant one is the intent
        // forge-lint: disable-next-line(incorrect-shift)
        uint256 bit = 1 << (nonce & 0xff);
        uint256 word = s.nonceBitmap[owner][nonce >> 8];
        require(word & bit == 0, IUniPoolPairCore.UniPoolPairInvalidNonce());
        s.nonceBitmap[owner][nonce >> 8] = word | bit;
    }

    /// @notice Whether one unordered delegation nonce of `owner` is still unused and not invalidated.
    /// @param s The pair's main storage.
    /// @param owner The delegation's signer.
    /// @param nonce The delegation's nonce.
    /// @return unused_ True iff the nonce's bit is clear.
    function _nonceUnused(IUniPoolPairCore.Storage storage s, address owner, uint256 nonce)
        internal
        view
        returns (bool unused_)
    {
        unused_ = ((s.nonceBitmap[owner][nonce >> 8] >> (nonce & 0xff)) & 1) == 0;
    }

    /// @notice Tick → 24-bit bitmap index, range-inverted so lower ticks get higher indices.
    /// @param tick The tick number; strictly decreasing map on `[-8_355_840, 8_388_607]`, wrapping below it.
    /// @return index_ The corresponding bitmap index.
    function _calcBitmapIndex(int24 tick) internal pure returns (uint256 index_) {
        assembly ("memory-safe") {
            // (0x807fff − tick) mod 2^24: ticks [-32_768, 32_767] fill {UniPoolBitmap.HOME_REGION} (0x80)
            index_ := and(sub(0x807fff, tick), 0xffffff)
        }
    }

    /// @notice Inverse of {_calcBitmapIndex} on its span: indices `[32_768, 0xffffff]`.
    /// @param bitmapIndex The bitmap index to convert.
    /// @return tick_ The corresponding tick number.
    function _calcTickFromIndex(uint256 bitmapIndex) internal pure returns (int24 tick_) {
        assembly ("memory-safe") {
            tick_ := sub(0x807fff, bitmapIndex)
        }
    }

    /// @notice The LP total supply, kept by the pair alone; the LP token's `totalSupply()` reads it back.
    /// @param s The pair's main storage.
    /// @return supply_ The LP total supply.
    function _lpSupply(IUniPoolPairCore.Storage storage s) internal view returns (uint256 supply_) {
        supply_ = s.lpSupply;
    }

    /// @notice The standing collateral-fold SCALE bound: a liquidation folds a side's ENTIRE collateral escrow into
    /// its pricing reserve, so the folded balances — not just the current reserves — must stay within the scale the
    /// curve can solve. Because the invariant `D` never exceeds the value-unit balance sum, capping the folded sum at
    /// `MAX_D` keeps every post-fold re-solve (`_tryGetD`'s `MAX_X` scale bound, `_getP`'s `MAX_D` bound) and the
    /// fold's checked uint128 add satisfiable — past it the fold would overflow, or park the walk on a scale that
    /// inflow only deepens. The balance RATIO is not bounded here: the liquidation walk's plan parks a fold that
    /// would leave the priceable domain on ratio. Reserves and escrow share this one budget. Every site that grows a
    /// `pricingReserve`, grows a `collateralBalance`, or raises `priceScale` must re-assert it.
    /// @param s The pair's main storage.
    /// @param priceScale The price scale (WAD, nonzero) valuing token1 — the candidate scale on a repeg step, the
    /// committed one everywhere else.
    /// @return ok_ Whether both sides' folded balances stay within the curve's scale bound.
    function _collateralFoldWithinDomain(IUniPoolPairCore.Storage storage s, uint256 priceScale)
        internal
        view
        returns (bool ok_)
    {
        ok_ = _collateralFoldWithinDomainAt(s, priceScale, s.token0.pricingReserve, s.token1.pricingReserve);
    }

    /// @notice {_collateralFoldWithinDomain} on caller-supplied pricing reserves — the seam a quote uses to assert
    /// the bound on the reserves a commit would leave.
    /// @param s The pair's main storage.
    /// @param priceScale The price scale (WAD, nonzero) valuing token1.
    /// @param reserve0 The token0 pricing reserve to fold.
    /// @param reserve1 The token1 pricing reserve to fold.
    /// @return ok_ Whether both sides' folded balances stay within the curve's scale bound.
    function _collateralFoldWithinDomainAt(
        IUniPoolPairCore.Storage storage s,
        uint256 priceScale,
        uint256 reserve0,
        uint256 reserve1
    ) internal view returns (bool ok_) {
        // no overflow: a hypothetical reserve is a uint128 grown by at most another uint128, the collateral term is
        // a uint128 and precision0 <= 1e18, so the product stays far below 2^256
        uint256 fold0 = (reserve0 + s.token0.collateralBalance) * s.precision0;
        if (fold0 > MAX_D) return false;
        uint256 fold1 = reserve1 + s.token1.collateralBalance;
        // token-unit fit checked separately: at a sub-WAD price scale the value-unit cap alone admits token1 sums
        // past uint128, and the liquidation fold lands in a checked uint128 add
        if (fold1 > type(uint128).max) return false;
        // cross-multiplied form of `fold1 · precision1 · priceScale / WAD <= MAX_D − fold0`: both sides are
        // overflow-free (`fold1 <= 2^128`, `precision1 <= 1e18`; `MAX_D · WAD == 1e51`) and the floored right-hand
        // side only errs toward rejecting a boundary-equal dust case
        ok_ = fold1 * s.precision1 <= (MAX_D - fold0) * WAD / priceScale;
    }

    /// @notice Reverts unless the folded domain still holds on the reserves a swap or fill commit would leave —
    /// the quote-side twin of the bound {UniPoolPairSwap._commitInLeg} and {UniPoolPairLimitOrder._applyFillFee}
    /// re-assert after their own move.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token (the credited side is the opposite one).
    /// @param reserveInDelta The in-side credit the commit would apply (zero when the commit withholds it).
    /// @param residualOut The out-side drain the commit would apply.
    function _requireFoldWithinDomainAfter(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        uint256 reserveInDelta,
        uint256 residualOut
    ) internal view {
        uint256 inReserve = uint256(isToken0Out ? s.token1.pricingReserve : s.token0.pricingReserve) + reserveInDelta;
        // no underflow: the free-reserve gate bounds `residualOut < pricingReserve` before this runs
        uint256 outReserve = uint256(isToken0Out ? s.token0.pricingReserve : s.token1.pricingReserve) - residualOut;
        (uint256 reserve0, uint256 reserve1) = isToken0Out ? (outReserve, inReserve) : (inReserve, outReserve);
        require(
            _collateralFoldWithinDomainAt(s, s.priceScale, reserve0, reserve1),
            IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );
    }
}
