// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolSupplyToken } from "../interfaces/IUniPoolSupplyToken.sol";
import { BPS } from "./UniPoolConstants.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Standalone single-asset lending — supply ONE token for supplier yield + borrow capacity; no order, no loan.
/// @notice The 3rd member of the lent-escrow family (order escrow, loan collateral, pure supply). Supply is
/// 100%-lent, so a side's `supplyBalance` is BOTH its custody aggregate and its lendable weight. The deposits mirror
/// {UniPoolPairLend.lendCollateral}; the exits are pay-or-revert, unlike {UniPoolPairRepay}'s lent-collateral exit,
/// which re-homes whole instead of reverting ({UniPoolPairClaim.lentExitPaysCash}).
library UniPoolPairSupply {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;

    /// @notice Deposits `assets` as standalone lending liquidity, minting the shares they are worth.
    /// @param isToken0 Whether the supplied token is token0.
    /// @param assets The underlying offered; pulled IN FULL.
    /// @param to The position credited (0 = the caller): the pull is from the caller, or the satellite's caller.
    /// @return shares_ The yield-earning supply shares minted (floored).
    /// @return amount_ The underlying the shares redeem for — what is BOOKED, `<= assets`.
    function lendAssets(bool isToken0, uint128 assets, address to) external returns (uint128 shares_, uint128 amount_) {
        Utils._requireNotPaused(Constants.PAUSE_LEND_ASSETS);
        require(assets > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        _stabilizeForAdmission();
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;

        // round DOWN, favour solvency; L >= RAY ⇒ shares <= assets, so the uint128 cast is safe
        shares_ = SupplyIndex._toShares(assets, side.supplyIndex).toUint128();
        // reject a sub-share dust deposit outright: booking raw with zero backing shares strands it (an exit needs
        // shares > 0) and inflates supplyBalance. Mirrors the exit and lent-collateral admission guards.
        require(shares_ > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        // BOOK the shares' exact image, never the offer: the exits price off the shares alone, so principal booked
        // beyond what they redeem would be a claim the ledger keeps but no one can ever draw
        amount_ = SupplyIndex._toUnderlying(shares_, side.supplyIndex).toUint128();
        _admitDeposit(s, side, isToken0, shares_, amount_, assets, to);
    }

    /// @notice Mints exactly `shares` of standalone lending liquidity, charging what they cost.
    /// @param isToken0 Whether the supplied token is token0.
    /// @param shares The supply shares to mint.
    /// @param to The position credited (0 = the caller): the pull is from the caller, or the satellite's caller.
    /// @return assets_ The underlying pulled — the shares' price, ceiled, so the caller never underpays.
    /// @return amount_ The underlying the shares redeem for — what is BOOKED, `>= assets_ - 1`.
    function lendShares(bool isToken0, uint128 shares, address to) external returns (uint128 assets_, uint128 amount_) {
        Utils._requireNotPaused(Constants.PAUSE_LEND_SHARES);
        require(shares > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        _stabilizeForAdmission();
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;

        // round UP: the caller named the shares, so it pays their exact price and never less
        assets_ = SupplyIndex._priceOfShares(shares, side.supplyIndex).toUint128();
        // BOOK the image all the same — `assets_ - amount_` is at most one wei and has no share behind it, so
        // booking the price would strand raw the exits could never redeem. Same trade as {lendAssets}, bounded by
        // ONE WEI instead of one share price: naming the shares is how a caller buys the exact round trip
        amount_ = SupplyIndex._toUnderlying(shares, side.supplyIndex).toUint128();
        _admitDeposit(s, side, isToken0, shares, amount_, assets_, to);
    }

    /// @notice Redeems exactly `shares`, paid the underlying they redeem for.
    /// @param isToken0 Whether the withdrawn token is token0.
    /// @param shares The supply shares to burn.
    /// @param to The recipient of the payout (0 = the actor); the position drawn down is always the actor's.
    /// @return withdrawn_ The grown value paid out (`toUnderlying(shares, L)`).
    /// @return amount_ The principal removed from the position.
    function unlendShares(bool isToken0, uint128 shares, address to)
        public
        returns (uint256 withdrawn_, uint128 amount_)
    {
        Utils._requireNotPaused(Constants.PAUSE_UNLEND_SHARES);
        // a loan of this token booked earlier in this transaction was sized on capacity this supply adds: it stays
        require(!Utils._lentExitAfterDebt(isToken0), IUniPoolPairCore.UniPoolPairLentExitAfterDebt());
        require(shares > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        Liquidate.stabilizeEntry();
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        address actor = Utils._actor();
        SupplyPosition storage pos = isToken0 ? s.supply0[actor] : s.supply1[actor];

        require(shares <= pos.shares, IUniPoolPairCore.UniPoolPairInvalidAmount());
        amount_ = _principalFollowing(pos.raw, pos.shares, shares);
        withdrawn_ = SupplyIndex._toUnderlying(shares, side.supplyIndex);
        _settleExit(side, pos, isToken0, shares, amount_, withdrawn_, to);
    }

    /// @notice Withdraws exactly `assets`, burning the shares that cover them.
    /// @param isToken0 Whether the withdrawn token is token0.
    /// @param assets The underlying to receive; paid EXACTLY.
    /// @param to The recipient of the payout (0 = the actor); the position drawn down is always the actor's.
    /// @return shares_ The supply shares burned — ceiled, so the burn covers the payout.
    /// @return amount_ The principal removed from the position.
    function unlendAssets(bool isToken0, uint128 assets, address to) public returns (uint128 shares_, uint128 amount_) {
        Utils._requireNotPaused(Constants.PAUSE_UNLEND_ASSETS);
        // a loan of this token booked earlier in this transaction was sized on capacity this supply adds: it stays
        require(!Utils._lentExitAfterDebt(isToken0), IUniPoolPairCore.UniPoolPairLentExitAfterDebt());
        require(assets > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        Liquidate.stabilizeEntry();
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        address actor = Utils._actor();
        SupplyPosition storage pos = isToken0 ? s.supply0[actor] : s.supply1[actor];

        // round UP: burn at least what the payout is worth. The caller receives `assets` EXACTLY and forfeits the
        // sub-share overshoot, which is the ERC-4626 `withdraw` trade and the mirror of {lendAssets}'s deposit
        // remainder — a caller wanting the whole value of its shares names the shares ({unlendShares}) instead
        shares_ = SupplyIndex._sharesToBurnFor(assets, side.supplyIndex).toUint128();
        require(shares_ > 0 && shares_ <= pos.shares, IUniPoolPairCore.UniPoolPairInvalidAmount());
        amount_ = _principalFollowing(pos.raw, pos.shares, shares_);
        _settleExit(side, pos, isToken0, shares_, amount_, assets, to);
    }

    /// @notice Moves `shares` from `from`'s position to `to`'s as `from`'s {unlendShares} exit then `to`'s
    /// {lendShares} deposit of the same shares, in one step and with no token moving — the side's supply satellite
    /// ERC-20 transfer ({IUniPoolSupplyToken}), and that satellite is the only caller.
    /// @param isToken0 Whether the moved position is on the token0 side.
    /// @param from The position debited.
    /// @param to The position credited.
    /// @param shares The supply shares moved.
    function transferSupply(bool isToken0, address from, address to, uint128 shares) external {
        // a transfer runs only where the exit and the deposit it nets both run: either door's pause stops it
        Utils._requireNotPaused(Constants.PAUSE_UNLEND_SHARES | Constants.PAUSE_LEND_SHARES);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        _requireSupplyToken(s, isToken0);
        require(to != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        // the exit's debt fence ({unlendShares}): a loan booked earlier in this transaction was sized on this supply
        require(!Utils._lentExitAfterDebt(isToken0), IUniPoolPairCore.UniPoolPairLentExitAfterDebt());
        Liquidate.stabilizeEntry();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        SupplyPosition storage fromPos = isToken0 ? s.supply0[from] : s.supply1[from];
        require(shares > 0 && shares <= fromPos.shares, IUniPoolPairCore.UniPoolPairInvalidAmount());

        uint128 principal = _principalFollowing(fromPos.raw, fromPos.shares, shares);
        uint256 value = SupplyIndex._toUnderlying(shares, side.supplyIndex);
        emit IUniPoolPairCore.SupplyTransferred(from, to, isToken0, principal, shares);
        fromPos.shares -= shares;
        // ordering: the exit's gates read the ledger its debit leaves, before the deposit credits anything
        _releaseExitPrincipal(side, fromPos, principal, value);
        _stabilizeForAdmission();
        // round DOWN: `to` books the shares' image, as {lendShares} does; an image a rounding unit below the
        // principal keeps the principal, which `SupplyTransferred` carries to `to`
        uint256 credited = FixedPointMathLib.max(principal, value);
        _requireLendBudget(side, credited);
        side.supplyBalance += credited.toUint128();
        SupplyPosition storage toPos = isToken0 ? s.supply0[to] : s.supply1[to];
        toPos.raw += credited.toUint128();
        toPos.shares += shares;
        if (credited > principal) emit IUniPoolPairCore.Supplied(to, isToken0, (credited - principal).toUint128(), 0);
        State.emitSync();
    }

    /// @notice {unlendShares} with `owner` as the actor — the side's supply satellite ERC-4626 `redeem`, and that
    /// satellite is the only caller.
    /// @param isToken0 Whether the withdrawn token is token0.
    /// @param owner The position drawn down.
    /// @param shares The supply shares to burn.
    /// @param to The recipient of the payout (0 = `owner`).
    /// @return withdrawn_ The grown value paid out (`toUnderlying(shares, L)`).
    /// @return amount_ The principal removed from the position.
    function unlendSharesFrom(bool isToken0, address owner, uint128 shares, address to)
        external
        returns (uint256 withdrawn_, uint128 amount_)
    {
        Utils._requireNotPaused(Constants.PAUSE_UNLEND_SHARES);
        _requireSupplyToken(Utils._getMainStorage(), isToken0);
        // `owner` acts, as a delegation's signer does ({UniPoolPairIntents.executeFor}): the exit debits and pays it
        // exactly as its own door would. Cleared after, rolled back with a reverting exit
        Utils._setActor(owner);
        (withdrawn_, amount_) = unlendShares(isToken0, shares, to);
        Utils._setActor(address(0));
    }

    /// @notice {unlendAssets} with `owner` as the actor — the side's supply satellite ERC-4626 `withdraw`, and that
    /// satellite is the only caller.
    /// @param isToken0 Whether the withdrawn token is token0.
    /// @param owner The position drawn down.
    /// @param assets The underlying to receive; paid EXACTLY.
    /// @param to The recipient of the payout (0 = `owner`).
    /// @return shares_ The supply shares burned — ceiled, so the burn covers the payout.
    /// @return amount_ The principal removed from the position.
    function unlendAssetsFrom(bool isToken0, address owner, uint128 assets, address to)
        external
        returns (uint128 shares_, uint128 amount_)
    {
        Utils._requireNotPaused(Constants.PAUSE_UNLEND_ASSETS);
        _requireSupplyToken(Utils._getMainStorage(), isToken0);
        // `owner` acts, as in {unlendSharesFrom}
        Utils._setActor(owner);
        (shares_, amount_) = unlendAssets(isToken0, assets, to);
        Utils._setActor(address(0));
    }

    /// @notice Accrues and settles pending liquidations, then fences ADMISSION on the parked state.
    function _stabilizeForAdmission() private {
        // parked fence, {UniPoolPairMint}'s twin: the budget below is a GROSS `pricingReserve` function — no
        // `totalBorrowed` netting offsets the pending write-down — so admission would breach the senior cap it
        // enforces. ADMISSION ONLY: an exit stays open on its own availability discipline
        Liquidate.stabilizeEntryFenced(true);
    }

    /// @notice The principal a share burn takes with it: the whole booked raw on a full exit, else pro-rata UP.
    /// @dev `internal` so {UniPoolPairGetters.getMaxUnlendShares} sizes an exit through the SAME conversion the
    /// exit performs, instead of mirroring it.
    /// @param posRaw The position's booked principal (read BEFORE the burn).
    /// @param posShares The position's share balance (read BEFORE the burn).
    /// @param sharesOut The shares leaving the position.
    /// @return principal_ The principal to remove (`<= posRaw`).
    function _principalFollowing(uint128 posRaw, uint128 posShares, uint128 sharesOut)
        internal
        pure
        returns (uint128 principal_)
    {
        // round UP: debiting less strands raw with no shares behind it — budget occupancy and side capacity nobody
        // can ever withdraw, since every later burn floors to zero against the share-less remainder
        principal_ = sharesOut == posShares ? posRaw : uint256(sharesOut).fullMulDivUp(posRaw, posShares).toUint128();
    }

    /// @notice The shared admission tail: budget gate, the pull, then the share mint and the position credit.
    /// @param s The pair's main storage.
    /// @param side Storage pointer to the supplied token side.
    /// @param isToken0 Whether the supplied token is token0.
    /// @param shares The supply shares minted.
    /// @param booked The principal booked into `supplyBalance` and the position.
    /// @param pull The underlying actually taken from the caller, or from the satellite's depositor (`>= booked`).
    /// @param to The position credited (0 = the caller).
    function _admitDeposit(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage side,
        bool isToken0,
        uint128 shares,
        uint128 booked,
        uint128 pull,
        address to
    ) private {
        _requireLendBudget(side, booked);

        // ordering: pull first, credit after — a hook on the pull reads no shares, position or budget occupancy for
        // a deposit that has not arrived yet. Pull the PRICE, book the IMAGE: the `pull - booked` remainder becomes
        // un-reserved backing surplus. It is not lost to the pool — it raises {UniPoolPairClaim._backingBalance}
        // above every ledger claim, so it funds other exits — but no one owns it until the admin skim takes it out,
        // and the LP price reads shares + dust, never `balanceOf`
        uint256 balanceBefore = side.tokenAddress.balanceOf(address(this));
        if (msg.sender == (isToken0 ? s.supplyToken0 : s.supplyToken1)) {
            // the side's ERC-4626 face: its depositor approved the satellite, not the pair, so the satellite moves
            // the price straight from its depositor to here — one transfer, still checked to the wei below
            IUniPoolSupplyToken(msg.sender).pullAssets(pull);
        } else {
            side.tokenAddress.safeTransferFrom(msg.sender, address(this), pull);
        }
        require(
            Utils._receivedExactly(side.tokenAddress, balanceBefore, pull),
            IUniPoolPairCore.UniPoolPairInsufficientPayment()
        );

        side.totalSupplyShares += shares;
        State._tagSharesSync(isToken0);
        // a deposit can only be GIVEN to its recipient, so naming one needs no consent
        _creditSupplyPosition(s, to == address(0) ? msg.sender : to, isToken0, booked, shares, pull);
        State.emitSync();
    }

    /// @notice The shared exit tail: burn, debit, the two block-and-retry gates, and the payout.
    /// @param side Storage pointer to the withdrawn token side.
    /// @param pos The supply position being drawn down.
    /// @param isToken0 Whether the withdrawn token is token0.
    /// @param sharesOut The shares burned.
    /// @param principalOut The principal removed from the position.
    /// @param payout The underlying transferred to `to`.
    /// @param to The recipient of the payout (0 = the actor).
    function _settleExit(
        TokenStorage storage side,
        SupplyPosition storage pos,
        bool isToken0,
        uint128 sharesOut,
        uint128 principalOut,
        uint256 payout,
        address to
    ) private {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // release principal + burn owned shares (mirrors {UniPoolPairRepay}'s release), THEN gate on
        // {Claim._escrowExitPayoutBase} read post-debit: principal not borrowed out AND yield realized as cash —
        // else revert with the position untouched (block-and-retry)
        State._burnSupplyShares(side, sharesOut);
        State._tagSharesSync(isToken0);
        side.supplyPositionShares = uint128(uint256(side.supplyPositionShares).zeroFloorSub(sharesOut));
        pos.shares -= sharesOut;
        uint128 fronted = _releaseExitPrincipal(side, pos, principalOut, payout);
        address actor = Utils._actor();
        address receiver = to == address(0) ? actor : to;
        side.tokenAddress.safeTransfer(receiver, payout);
        // the side's ERC-20 face burns: the shares leave the actor's balance, with the exit's `Withdraw`
        IUniPoolSupplyToken(isToken0 ? s.supplyToken0 : s.supplyToken1)
            .onUnsupplied(msg.sender, receiver, actor, payout, sharesOut);
        emit IUniPoolPairCore.Unsupplied(actor, isToken0, principalOut, payout, sharesOut, fronted);
        State.emitSync();
    }

    /// @notice An exit's principal release and its two block-and-retry gates, shared by {_settleExit} and
    /// {transferSupply}: the debit, the payout's admission with its growth leg booked, the side's capacity.
    /// @param side Storage pointer to the withdrawn token side.
    /// @param pos The supply position drawn down.
    /// @param principalOut The principal removed from the position.
    /// @param payout The underlying the exit pays for its shares.
    /// @return fronted_ The growth leg booked onto `frontedYield`.
    function _releaseExitPrincipal(
        TokenStorage storage side,
        SupplyPosition storage pos,
        uint128 principalOut,
        uint256 payout
    ) private returns (uint128 fronted_) {
        side.supplyBalance = uint128(uint256(side.supplyBalance).zeroFloorSub(principalOut));
        pos.raw -= principalOut;
        fronted_ = Claim._admitFrontOrRevert(
            side,
            payout,
            Claim._escrowExitPayoutBase(side),
            payout.zeroFloorSub(principalOut),
            FrontReason.UNLEND_SUPPLY
        );
        // two-bucket capacity gate, post-debit AND post-front so `grossBorrowed` includes the just-booked
        // advance: a partial exit that fits the headroom passes
        Claim._requireLentExitCapacity(side);
    }

    /// @notice The credit site for a supply position's ledger (`supplyBalance`, `pos.raw`, `pos.shares` and the
    /// {IUniPoolPairCore.Supplied} disclosure), shared by {lendAssets} / {lendShares} and the two capacity re-homes
    /// (the lent-collateral repay in {UniPoolPairRepay}, the lent cancel in {UniPoolPairLimitOrderExit}); the
    /// credited shares are already outstanding — the caller owns any mint. A zero-share credit books nothing.
    /// {transferSupply} credits its recipient itself: its shares never leave a position and no satellite hook runs.
    /// @param s The pair's main storage.
    /// @param supplier The position owner receiving the credit.
    /// @param isToken0 Whether the credited side is token0.
    /// @param principal The raw underlying offered as principal; booked up to what `shares` redeem.
    /// @param shares The already-outstanding supply shares backing the credit.
    /// @param assets The underlying a deposit pulled (its ERC-4626 `Deposit`); 0 for a re-home, which moves none.
    function _creditSupplyPosition(
        IUniPoolPairCore.Storage storage s,
        address supplier,
        bool isToken0,
        uint128 principal,
        uint128 shares,
        uint256 assets
    ) internal {
        // every exit burns at least one share, so raw booked without one would occupy the lend budget for good
        if (shares == 0) return;
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        // round DOWN: book at most the shares' image, as a deposit does ({lendAssets}) — the exits price off the
        // shares alone, so raw past it is principal no exit can draw
        uint128 amount =
            FixedPointMathLib.min(principal, SupplyIndex._toUnderlying(shares, side.supplyIndex)).toUint128();
        SupplyPosition storage pos = isToken0 ? s.supply0[supplier] : s.supply1[supplier];
        side.supplyBalance += amount;
        side.supplyPositionShares += shares;
        pos.raw += amount;
        pos.shares += shares;
        // the side's ERC-20 face mints: the shares enter a balance here, whichever door credited them, with the
        // deposit's `Deposit`
        IUniPoolSupplyToken(isToken0 ? s.supplyToken0 : s.supplyToken1).onSupplied(msg.sender, supplier, assets, shares);
        emit IUniPoolPairCore.Supplied(supplier, isToken0, amount, shares);
    }

    /// @param side Storage pointer to the supplied token side.
    /// @param booked The principal joining `supplyBalance`.
    function _requireLendBudget(TokenStorage storage side, uint256 booked) private view {
        // first-come-first-served admission against the ONE shared per-token budget (order escrow + collateral +
        // supply). ALL-OR-NOTHING: a supply the budget can't admit in full REVERTS — the lender opts in fully or
        // not at all
        uint256 lendBudget = uint256(side.lendFactorBps).fullMulDiv(side.pricingReserve, BPS);
        require(
            uint256(side.lentOrderTotal) + side.lentCollatTotal + side.supplyBalance + booked <= lendBudget,
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted()
        );
    }

    /// @notice Reverts unless the caller is the side's wired supply satellite.
    /// @param s The pair's main storage.
    /// @param isToken0 Whether the side is token0.
    function _requireSupplyToken(IUniPoolPairCore.Storage storage s, bool isToken0) private view {
        require(msg.sender == (isToken0 ? s.supplyToken0 : s.supplyToken1), IUniPoolPairCore.UniPoolPairUnauthorized());
    }
}
