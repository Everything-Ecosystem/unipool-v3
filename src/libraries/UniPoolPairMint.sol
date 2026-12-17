// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolLPToken } from "../interfaces/IUniPoolLPToken.sol";
import { IUniPoolMintCallback } from "../interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { MathUtils } from "./MathUtils.sol";
import { RAY, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairPayments as Payments } from "./UniPoolPairPayments.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "./UniPoolPairRepeg.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairSwap as Swap } from "./UniPoolPairSwap.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Functions for minting liquidity tokens
library UniPoolPairMint {
    using FixedPointMathLib for uint256;
    using MathUtils for uint128;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;

    /// @notice Adds liquidity to the pool.
    /// @param amount0 Amount of token0 to add.
    /// @param amount1 Amount of token1 to add.
    /// @param to Address receiving the LP tokens.
    /// @param data The additional data required to perform the token transfer with the callback.
    /// @return lpAmount_ Amount of LP tokens minted.
    function mint(uint128 amount0, uint128 amount1, address to, bytes calldata data)
        external
        returns (uint256 lpAmount_)
    {
        Utils._requireNotPaused(Constants.PAUSE_MINT);
        require(amount0 > 0 && amount1 > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        require(to != address(0), IUniPoolPairCore.UniPoolPairInvalidTo());
        uint256 totalSupply = Utils._lpSupply(s);

        lpAmount_ = totalSupply == 0
            ? _mintGenesis(s, amount0, amount1, data)
            : _mintNonGenesis(s, amount0, amount1, totalSupply, data);

        // standing fold-domain bound on the deposit-grown reserves (genesis and non-genesis alike): escrowed collateral
        // folds into the reserves at liquidation, so a mint may not consume the folded scale headroom the curve can
        // still solve ({UniPoolPairUtils._collateralFoldWithinDomain})
        require(
            Utils._collateralFoldWithinDomain(s, s.priceScale), IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );

        State._tagSync(State.SYNC_RESERVE | State.SYNC_SHARES0 | State.SYNC_SHARES1);
        _issueLiquidity(s, to, amount0, amount1, lpAmount_, totalSupply == 0);
        // the group-sync heartbeats are emitted by {UniPoolPair.mint} AFTER the LP mint, so the snapshots and
        // log order see the post-op LP supply
    }

    /// @notice The genesis branch in its own frame (keeps {mint} off stack-too-deep, legacy codegen).
    /// @param s The pair's main storage.
    /// @param amount0 The token0 deposited.
    /// @param amount1 The token1 deposited.
    /// @param data Callback data for the pull-payment path.
    /// @return lpAmount_ The LP amount minted to the depositor, the genesis lock excluded.
    function _mintGenesis(IUniPoolPairCore.Storage storage s, uint128 amount0, uint128 amount1, bytes calldata data)
        private
        returns (uint256 lpAmount_)
    {
        State.updateState();
        uint256 priceScale;
        uint256 d;
        uint256 lock;
        (priceScale, d, lpAmount_, lock) = _quoteGenesis(s, amount0, amount1);
        // ordering: pay first, write after — the payment (callback or token hook) reads the pair still unseeded
        _pullMintPayment(s, amount0, amount1, data);

        s.lockedLiquidity = lock.toUint96();
        s.priceScale = priceScale;
        Ramp._checkpointD(s, d);

        // oracle starts at the peg; WAD == 1.0: xcpProfit at break-even, virtual price exact
        s.priceOracle = priceScale;
        s.lastPrices = priceScale;
        s.priceTimestamp = block.timestamp.toUint40();
        s.xcpProfit = WAD;
        s.virtualPrice = WAD;
        // a re-seeded pool books its break-even virtual price at the current shape, settling any ramp
        // re-baseline debt a completed ramp left behind
        Ramp._dischargeRampDebt(s);

        s.token0.pricingReserve = amount0;
        s.token1.pricingReserve = amount1;

        // ledger genesis: pin `supplyIndex` to RAY BEFORE any share conversion so
        // `reserveShares == amount` exactly and the solvency wedge starts at 0; the index is monotone, so
        // re-affirming RAY is a no-op on an already-initialized side
        s.token0.supplyIndex = RAY;
        s.token1.supplyIndex = RAY;
        s.token0.reserveShares = SupplyIndex._toShares(amount0, RAY).toUint128();
        s.token1.reserveShares = SupplyIndex._toShares(amount1, RAY).toUint128();
        s.token0.totalSupplyShares += s.token0.reserveShares;
        s.token1.totalSupplyShares += s.token1.reserveShares;

        // band initialized closed at the marginal spot (WAD, the curve's `get_p · priceScale` orientation on the
        // normalized axis); at the first-mint peg this equals the normalized ratio value0/value1 exactly
        s.priceBuy = PriceEma.spotWad(s, false);
        s.priceSell = s.priceBuy;
        // genesis writes the oracle/accrual/fee fields inside the same-block fast-path window, so tag
        // explicitly — every new pair gets its complete t0 baseline in one tx
        State._tagSync(State.SYNC_ORACLE | State.SYNC_ACCRUAL | State.SYNC_FEE);
    }

    /// @notice The non-genesis branch in its own frame (keeps {mint} off stack-too-deep, legacy codegen).
    /// @param s The pair's main storage.
    /// @param amount0 The token0 deposited.
    /// @param amount1 The token1 deposited.
    /// @param totalSupply The LP supply before this mint.
    /// @param data Callback data for the pull-payment path.
    /// @return lpAmount_ The LP amount to mint.
    function _mintNonGenesis(
        IUniPoolPairCore.Storage storage s,
        uint128 amount0,
        uint128 amount1,
        uint256 totalSupply,
        bytes calldata data
    ) private returns (uint256 lpAmount_) {
        // execute all liquidations, looping until cascades are settled, then use the new reserves for calculating
        // the amount to mint. Parked fence, {UniPoolPairBurn}'s twin: the entrant would buy the parked write-down at
        // an overstated basis
        Liquidate.stabilizeEntryFenced(true);
        (uint128 reserve0, uint128 reserve1) = (s.token0.pricingReserve, s.token1.pricingReserve);
        // BOUND: the reserve ledgers are uint128, so a deposit they cannot hold is refused typed, before the pull
        require(
            uint256(reserve0) + amount0 <= type(uint128).max && uint256(reserve1) + amount1 <= type(uint128).max,
            IUniPoolPairCore.UniPoolPairInvalidAmount()
        );
        // no reseed backstop: an unpriceable curve is healed by retire+replace. The
        // proportional branch below is homogeneous degree 1 — it scales `D` with the reserves, leaves the x/D
        // band ratio INVARIANT (it can restore absolute scale but never a ratio), and reverts at
        // {Swap._recomputeD} when the post-state is still unpriceable.
        lpAmount_ = _quoteNonGenesis(s, amount0, amount1, totalSupply);
        // ordering: pay first, write after — the payment (callback or token hook) reads the pre-mint reserves, share
        // ledger, curve and LP supply, which still agree
        _pullMintPayment(s, amount0, amount1, data);

        // supply-proportional curve credit + full-deposit ledger mirror, per side (follow-through:
        // keeps the proportional mint virtual-price-neutral so no phantom `xcpProfit` is folded on the next
        // swap; the wedge-share leg parks as cash booked on the front ledger — see {_applyMintToSide}).
        _applyMintToSide(s.token0, true, reserve0, amount0, lpAmount_, totalSupply);
        _applyMintToSide(s.token1, false, reserve1, amount1, lpAmount_, totalSupply);

        // re-solve the Curve V2 invariant for the grown (proportional) reserves
        uint256 d = Swap._recomputeD(s);
        Ramp._checkpointD(s, d);
        Repeg._capVirtualPrice(s, d, totalSupply + lpAmount_);
    }

    /// @notice Pulls the deposit through {IUniPoolMintCallback} when the caller supports it, else `transferFrom`.
    /// @param s The pair's main storage.
    /// @param amount0 The token0 owed.
    /// @param amount1 The token1 owed.
    /// @param data Callback data for the pull-payment path.
    function _pullMintPayment(IUniPoolPairCore.Storage storage s, uint128 amount0, uint128 amount1, bytes calldata data)
        private
    {
        (IERC20 token0, IERC20 token1) = (s.token0.tokenAddress, s.token1.tokenAddress);
        uint256 balance0 = token0.balanceOf(address(this));
        uint256 balance1 = token1.balanceOf(address(this));
        if (ERC165Checker.supportsInterface(msg.sender, type(IUniPoolMintCallback).interfaceId)) {
            Payments._mintPayment(token0, token1, amount0, amount1, data);
        } else {
            token0.safeTransferFrom(msg.sender, address(this), amount0);
            token1.safeTransferFrom(msg.sender, address(this), amount1);
        }
        require(Utils._receivedExactly(token0, balance0, amount0), IUniPoolPairCore.UniPoolPairInsufficientPayment());
        require(Utils._receivedExactly(token1, balance1, amount1), IUniPoolPairCore.UniPoolPairInsufficientPayment());
    }

    /// @notice The {IUniPoolPairCore.Mint} emit, the LP mint and the fee payout in their own frame (keeps {mint} off
    /// stack-too-deep, legacy codegen).
    /// @param s The pair's main storage.
    /// @param to The LP-token recipient.
    /// @param amount0 The token0 deposited.
    /// @param amount1 The token1 deposited.
    /// @param lpAmount The LP amount minted to `to`.
    /// @param isGenesis Whether this was the pool's first deposit.
    function _issueLiquidity(
        IUniPoolPairCore.Storage storage s,
        address to,
        uint128 amount0,
        uint128 amount1,
        uint256 lpAmount,
        bool isGenesis
    ) private {
        emit IUniPoolPairCore.Mint(msg.sender, to, amount0, amount1, lpAmount, isGenesis);
        // the LP is minted only once the payment arrived and the deposit is booked, so no read ever sees the new
        // supply without the reserves behind it
        if (isGenesis) {
            uint256 lock = s.lockedLiquidity;
            emit IUniPoolPairCore.LiquidityLocked(lock);
            s.lpSupply += lock;
            IUniPoolLPToken(s.lpToken).mint(address(0xdead), lock);
        }
        s.lpSupply += lpAmount;
        IUniPoolLPToken(s.lpToken).mint(to, lpAmount);
        // ordering: the fee payout is a token transfer too, so it waits until the reserves and the LP supply agree
        Payments._distributeProtocolFees(true);
    }

    /// @notice Credits the curve only the supply-proportional deposit leg; the full deposit mirrors into the ledger
    /// and the wedge-share remainder books onto the signed front ledger ({_bookWedgeCash}).
    /// @param token Storage pointer to the token side being credited.
    /// @param isToken0 Whether `token` is the token0 side.
    /// @param pricingReserve The side's post-liquidation pricing reserve (the pre-mint curve balance).
    /// @param amount The deposit on this side (fully mirrored into the share ledger).
    /// @param lpAmount The LP amount being minted (the claim-basis two-side min).
    /// @param totalSupply The LP total supply before minting (nonzero — the genesis branch never routes here).
    function _applyMintToSide(
        TokenStorage storage token,
        bool isToken0,
        uint128 pricingReserve,
        uint128 amount,
        uint256 lpAmount,
        uint256 totalSupply
    ) private {
        // dual of {UniPoolPairBurn._applyBurnToSide}: a proportional mint stays
        // virtual-price-neutral. round UP, capped at the deposit — the reserve factor never lags the supply factor
        // (virtual-price floor) and the curve never claims undelivered tokens; the remainder is wedge-share cash
        uint128 credit = FixedPointMathLib.min(
                uint256(amount), uint256(pricingReserve).fullMulDivUp(lpAmount, totalSupply)
            ).toUint128();
        token.pricingReserve = pricingReserve + credit;
        State._creditReserveInflow(token, amount, 0);
        _bookWedgeCash(token, isToken0, amount - credit);
    }

    /// @notice Books a mint's wedge share onto the signed front ledger as arriving supplier cash, the way
    /// {UniPoolPairRepay} books repaid interest: it reimburses an outstanding front first and accrues the prepaid
    /// credit past zero. Emits {IUniPoolPairCore.FrontingUnwound} when the ledger decreased.
    /// @param token Storage pointer to the token side being credited.
    /// @param isToken0 Whether `token` is the token0 side.
    /// @param wedgeCash The deposit leg the curve credit left out (`amount − credit`).
    function _bookWedgeCash(TokenStorage storage token, bool isToken0, uint256 wedgeCash) private {
        if (wedgeCash == 0) return;
        // the burn that pays this cash back out books it as an interest leg ({UniPoolPairBurn._frontBurnInterest});
        // unbooked here, a mint → burn round trip would record the entrant's own cash as a collective advance
        int128 frontedBefore = token.frontedYield;
        // SAFETY: `wedgeCash <= amount <= uint128.max`, far inside int256
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 frontedAfter = int256(frontedBefore) - int256(wedgeCash);
        // saturate, never revert: mirrors {UniPoolPairRepay._unwindFront}
        if (frontedAfter < type(int128).min) frontedAfter = type(int128).min;
        // SAFETY: saturated above, and `frontedAfter <= frontedBefore <= int128.max`
        // forge-lint: disable-next-line(unsafe-typecast)
        token.frontedYield = int128(frontedAfter);
        if (frontedAfter < frontedBefore) {
            // SAFETY: `0 < frontedBefore − frontedAfter <= wedgeCash <= uint128.max`
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128 unwound = uint128(uint256(int256(frontedBefore) - frontedAfter));
            // forge-lint: disable-next-line(unsafe-typecast)
            emit IUniPoolPairCore.FrontingUnwound(isToken0, unwound, int128(frontedAfter), false);
        }
    }

    /// @notice Prices the genesis deposit without writing: the peg, the invariant solved at it and the LP it issues.
    /// @param s The pair's main storage.
    /// @param amount0 The token0 deposited.
    /// @param amount1 The token1 deposited.
    /// @return priceScale_ The genesis peg `value0 / value1` (WAD).
    /// @return d_ The invariant solved on the deposit at that peg.
    /// @return lpAmount_ The LP amount minted to the depositor, the genesis lock excluded.
    /// @return lock_ The LP amount locked to the dead address.
    function _quoteGenesis(IUniPoolPairCore.Storage storage s, uint128 amount0, uint128 amount1)
        private
        view
        returns (uint256 priceScale_, uint256 d_, uint256 lpAmount_, uint256 lock_)
    {
        // genesis peg: `priceScale = value0/value1` (WAD); the initial LP is valued off `xcp` so the LP virtual
        // price starts at exactly 1.0 (required by repeg accounting)
        uint256 value0 = uint256(amount0) * s.precision0;
        uint256 value1 = uint256(amount1) * s.precision1;
        priceScale_ = value0.fullMulDiv(WAD, value1);
        // below {UniPoolPairConstants.MIN_PRICE_SCALE} an accepted curve can floor its post-scale spot to zero
        require(priceScale_ >= Constants.MIN_PRICE_SCALE, IUniPoolPairCore.UniPoolPairPriceTooSmall());
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        d_ = CryptoSwapMath._getD(ann, gamma, value0, value1.fullMulDiv(priceScale_, WAD));

        uint256 lpTotal = CryptoSwapMath._getXcp(d_, priceScale_);
        // round up: the lock's pro-rata slice of each genesis amount is at least LOCK_RAW_UNITS raw units, so the
        // last LP exit always leaves both sides a nonzero basis to price a re-entry against
        lock_ = FixedPointMathLib.max(
            lpTotal.fullMulDivUp(Constants.LOCK_RAW_UNITS, amount0),
            lpTotal.fullMulDivUp(Constants.LOCK_RAW_UNITS, amount1)
        );
        require(lpTotal > lock_, IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity());
        unchecked {
            // SAFETY: lock_ < lpTotal, checked above
            lpAmount_ = lpTotal - lock_;
        }
    }

    /// @notice Prices the proportional mint on the claim+dust basis without writing, and gates the deposit ratio.
    /// @param s The pair's main storage.
    /// @param amount0 The token0 deposited.
    /// @param amount1 The token1 deposited.
    /// @param totalSupply The LP supply before this mint.
    /// @return lpAmount_ The LP amount to mint.
    function _quoteNonGenesis(IUniPoolPairCore.Storage storage s, uint128 amount0, uint128 amount1, uint256 totalSupply)
        private
        view
        returns (uint256 lpAmount_)
    {
        // price AND gate on the claim+dust basis the reserve folds keep ({UniPoolPairBurn} pays the larger of the
        // share claim, which leaves the dust out, and the pricing-reserve slice): it is the only ratio at which the
        // two-side min is neutral (on the raw reserve ratio the min binds on the higher-claim side whenever
        // `supplyIndex0 != supplyIndex1`); dust is in it because the inflow fold turns it into shared claim. The
        // curve price is kept by the supply-proportional credit ({_applyMintToSide}), not by this gate.
        // round UP the share claim: the minter's redeemable claim never exceeds its deposit on either side
        uint256 basis0 = State._lpMintBasis(s.token0);
        uint256 basis1 = State._lpMintBasis(s.token1);
        // a fully written-off side carries NO claim basis to price a deposit against: a typed refusal rather
        // than a raw division panic — such a pool is healed by retire+replace
        require(basis0 > 0 && basis1 > 0, IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity());
        lpAmount_ =
            FixedPointMathLib.min(amount0.fullMulDiv(totalSupply, basis0), amount1.fullMulDiv(totalSupply, basis1));
        require(lpAmount_ > 0, IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity());

        // the deposit ratio must equal the basis ratio to within one raw unit of each side: the leg a caller
        // solves from the other ({UniPoolLib.addLiquidity} solves whichever budget binds) floors by up to a unit
        require(
            FixedPointMathLib.dist(basis1 * amount0, basis0 * amount1) <= basis0 + basis1,
            IUniPoolPairCore.UniPoolPairMintNotProportional()
        );
    }
}
