// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { Locker } from "@uniswap-universal-router-2/contracts/libraries/Locker.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../../UniPoolTypes.sol";
import { IMorpho } from "../../interfaces/IMorpho.sol";
import { IUniPoolCapacityModelCurve } from "../../interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolFactory } from "../../interfaces/IUniPoolFactory.sol";
import { IUniPoolMintCallback } from "../../interfaces/IUniPoolMintCallback.sol";
import { IUniPoolModule } from "../../interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../interfaces/IUniPoolPair.sol";
import { IUniPoolRouter } from "../../interfaces/IUniPoolRouter.sol";
import { CryptoSwapMath } from "../../libraries/CryptoSwapMath.sol";
import { Path } from "../../libraries/Path.sol";
import { WAD } from "../../libraries/UniPoolConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../libraries/UniPoolPairPriceEma.sol";
import { Commands } from "../Commands.sol";
import { UniPoolRouterUtils as Utils } from "./UniPoolRouterUtils.sol";

/// @title UniPool Library
library UniPoolLib {
    using Path for address[];
    using SafeERC20 for IERC20;
    using SafeCastLib for uint256;
    using FixedPointMathLib for uint256;

    /// @dev `keccak256("unipool-v3.transient.router-pair-call")` — the pair the Router is currently inside, written
    /// right before a loan command's or a liquidity deposit's pair call and cleared right after it returns. EIP-1153:
    /// zero at tx start and rolled back with the frame. It is what binds the mint, borrow and repay callbacks to THAT
    /// pair instead of to the factory registry, which names every pair of every couple and would admit any of them.
    bytes32 private constant PAIR_CALL_TSLOT = 0xf016a70bb6b510f386c271ce5575037c726359bf96bd719adb529957afedc996;

    /// @dev `keccak256("unipool-v3.transient.router-flash-marker")` — the in-flight `UNIPOOL_FLASH` commitment,
    /// `keccak256(source, token, amount)` of the loan the command just asked for. EIP-1153: zero at tx start and
    /// rolled back with the frame. CONSUMED AT CALLBACK ENTRY, which is what makes ONE slot enough for nested
    /// flashes and what rejects a re-entrant or foreign callback — mid-sub-batch the slot is already zero.
    bytes32 private constant FLASH_MARKER_TSLOT = 0x30b103997b9953cf1e0dbf4861310f6523e0ec78db9dc1b059e21a73f501f283;

    /* -------------------------------------------------------------------------- */
    /*                              Public functions                              */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Adds liquidity to a UniPool pair on behalf of the locker.
     * @param factory The UniPool factory the pair is checked against.
     * @param params Liquidity addition params (pair, token addresses, desired/min amounts, vr deltas, recipient).
     * @param payment The payment type to use when funding the mint callback.
     * @param payer The address paying for the liquidity.
     */
    function addLiquidity(
        IUniPoolFactory factory,
        IUniPoolModule.AddLiquidityParams memory params,
        IUniPoolModule.PaymentType payment,
        address payer
    ) external {
        require(params.to != address(0), IUniPoolModule.UniPoolModuleZeroAddress());
        _validatePair(factory, params.pair);
        IUniPoolPair pair = IUniPoolPair(params.pair);
        bool isOrdered = _isToken0(pair, params.tokenA, params.tokenB);
        uint128 amountADesired = _resolveAmount(IERC20(params.tokenA), params.amountADesired, payment).toUint128();
        uint128 amountBDesired = _resolveAmount(IERC20(params.tokenB), params.amountBDesired, payment).toUint128();

        {
            // the pair prices and gates a non-genesis mint on its LP claim basis, not on the raw reserves — read the
            // PROJECTED one. {UniPoolPairMint} re-reads its basis after its OWN bounded preamble
            // ({UniPoolPairLiquidate.liquidateUntilStable}), and {previewMintBasis} projects that same
            // `PREAMBLE_LIQUIDATION_ITER` × `PREAMBLE_LIQUIDATION_PASSES` budget, so the router's ratio and the
            // mint's gate agree without the router settling anything first. Draining to convergence here instead —
            // the unbounded `liquidate(type(uint256).max)` this replaces — handed an attacker a gas DoS on every
            // routed mint: a seeded dust-tick backlog forced each one to walk the WHOLE cascade, which is the exact
            // failure the preamble budget exists to bound (see {UniPoolPairConstants})
            (uint256 basis0, uint256 basis1) = pair.previewMintBasis();

            // BOTH sides, not just token0: the divisor below is `basisA`, which is `basis1` when the caller passes
            // the tokens unordered — gating on `basis0` alone divides by zero on a written-off token1 side
            if (basis0 != 0 && basis1 != 0) {
                (uint256 basisA, uint256 basisB) = isOrdered ? (basis0, basis1) : (basis1, basis0);

                uint128 amountBOptimal = uint256(amountADesired).fullMulDiv(basisB, basisA).toUint128();
                if (amountBOptimal <= amountBDesired) {
                    amountBDesired = amountBOptimal;
                } else {
                    uint128 amountAOptimal = uint256(amountBDesired).fullMulDiv(basisA, basisB).toUint128();
                    require(amountAOptimal <= amountADesired, IUniPoolModule.UniPoolModuleSlippageTooHigh());
                    amountADesired = amountAOptimal;
                }
            }
        }
        // both floors on the amounts deposited (Uniswap V3 `LiquidityManagement`), not only on the side the ratio
        // cut (V2): the side deposited whole and a zero-basis deposit are held to their floors too
        require(
            amountADesired >= params.amountAMin && amountBDesired >= params.amountBMin,
            IUniPoolModule.UniPoolModuleSlippageTooHigh()
        );

        (uint128 amount0, uint128 amount1, uint256 vr0MaxDelta, uint256 vr1MaxDelta) = isOrdered
            ? (amountADesired, amountBDesired, params.vrAMaxDelta, params.vrBMaxDelta)
            : (amountBDesired, amountADesired, params.vrBMaxDelta, params.vrAMaxDelta);
        _enterPairCall(params.pair);
        pair.mint(amount0, amount1, params.to, abi.encode(payment, payer));
        _exitPairCall();

        // the curve is credited only the supply-proportional leg of the deposit: read the committed reserves back
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        // the mint's preamble already advanced the band onto the pre-mint spot unless the pair was touched earlier in
        // the block: this refuses a same-block displacement only, the amount floors one held across a block
        _requireWithinBand(pair, reserve0, reserve1, vr0MaxDelta, vr1MaxDelta);
    }

    /// @notice Post-mint band guard: reverts unless the post-mint marginal spot sits within
    /// `[priceSell − vr1MaxDelta − rounding, priceBuy + vr0MaxDelta + rounding]` (WAD, the band's
    /// `get_p · priceScale` orientation), `rounding` bounding the mint's own move of the spot.
    /// @param pair The pair whose price band is checked.
    /// @param reserve0 The post-mint token0 reserve, in raw token units.
    /// @param reserve1 The post-mint token1 reserve, in raw token units.
    /// @param vr0MaxDelta The allowed price slack above `priceBuy` (WAD) — the token0-over-supplied side.
    /// @param vr1MaxDelta The allowed price slack below `priceSell` (WAD) — the token1-over-supplied side.
    function _requireWithinBand(
        IUniPoolPair pair,
        uint256 reserve0,
        uint256 reserve1,
        uint256 vr0MaxDelta,
        uint256 vr1MaxDelta
    ) private view {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        (uint256 spot, uint256 priceScale) = _postMintSpot(pair, reserve0, reserve1);
        // round up: each side's curve credit rounds up by under one raw unit, which moves the spot by at most the
        // curve's elasticity (<= 1.2 over the A/gamma domain) times spot/reserve, and get_p floors by one unit
        // (priceScale/WAD of spot); both doubled
        uint256 rounding = 2 * (spot.divUp(reserve0) + spot.divUp(reserve1) + priceScale.divUp(WAD));
        require(
            spot + vr1MaxDelta + rounding >= priceSell && spot <= priceBuy + vr0MaxDelta + rounding,
            IUniPoolModule.UniPoolModuleSpreadTooHigh()
        );
    }

    /// @notice The marginal spot on the post-mint reserves (WAD), as {UniPoolPairPriceEma._spotPriceWad} prices it.
    /// @param pair The pair that just minted.
    /// @param reserve0 The post-mint token0 reserve, in raw token units.
    /// @param reserve1 The post-mint token1 reserve, in raw token units.
    /// @return spot_ The marginal spot, in the band's `get_p · priceScale` orientation.
    /// @return priceScale_ The price scale the spot is read at (WAD).
    function _postMintSpot(IUniPoolPair pair, uint256 reserve0, uint256 reserve1)
        private
        view
        returns (uint256 spot_, uint256 priceScale_)
    {
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 d, uint256 precision0, uint256 precision1) =
            pair.getCurveParams();
        priceScale_ = priceScale;
        // `d` is the checkpoint the mint just solved from these same reserves under this same (ann, gamma)
        uint256 value0 = reserve0 * precision0;
        uint256 value1 = (reserve1 * precision1).fullMulDiv(priceScale, WAD);
        spot_ = PriceEma._spotFromGetP(CryptoSwapMath._getP(ann, gamma, value0, value1, d), priceScale, false);
    }

    /**
     * @notice Removes liquidity from a UniPool pair on behalf of the locker.
     * @param factory The UniPool factory the pair is checked against.
     * @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
     * @param params Liquidity removal params (pair, token addresses, LP amount to burn, min amounts, recipient).
     * @param payment The payment type to use when moving the locker's LP tokens into the router for burning.
     * @param payer The address that owns the LP tokens.
     * @return amountA_ Amount of token A the pair paid out (`burn`'s return).
     * @return amountB_ Amount of token B the pair paid out (`burn`'s return).
     */
    function removeLiquidity(
        IUniPoolFactory factory,
        IAllowanceTransfer permit2,
        IUniPoolModule.RemoveLiquidityParams memory params,
        IUniPoolModule.PaymentType payment,
        address payer
    ) external returns (uint256 amountA_, uint256 amountB_) {
        require(params.to != address(0), IUniPoolModule.UniPoolModuleZeroAddress());
        _validatePair(factory, params.pair);
        IUniPoolPair pair = IUniPoolPair(params.pair);
        bool isOrdered = _isToken0(pair, params.tokenA, params.tokenB);

        IERC20 lpToken = IERC20(pair.getLPToken());
        params.liquidity = _resolveAmount(lpToken, params.liquidity, payment);
        // the pair burns its caller's LP: `Transfer` spends LP the router already holds, the others pull it in first
        if (payment != IUniPoolModule.PaymentType.Transfer) {
            _pay(permit2, lpToken, payer, address(this), params.liquidity, payment);
        }
        (uint256 amount0, uint256 amount1) = pair.burn(params.liquidity, params.to);

        (amountA_, amountB_) = isOrdered ? (amount0, amount1) : (amount1, amount0);

        require(amountA_ >= params.amountAMin, IUniPoolModule.UniPoolModuleSlippageTooHigh());
        require(amountB_ >= params.amountBMin, IUniPoolModule.UniPoolModuleSlippageTooHigh());
    }

    /**
     * @notice Swaps an exact amount of input tokens for as many output tokens as possible.
     * @dev The first hop is funded via `payment`/`payer`; subsequent hops are paid from the Router's own balance
     * (intermediate outputs are custodied by the Router).
     * @param factory The UniPool factory each pair on the path is checked against.
     * @param amountIn The amount of input tokens to send, or `CONTRACT_BALANCE` for the Router's whole balance.
     * @param amountOutMin The minimum amount of output tokens that must be received.
     * @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
     * @param to The address that will receive the output tokens.
     * @param payment The payment type to use for the first hop.
     * @param payer Address paying for the first hop.
     * @param hints Hop `i`'s `kStar + 1` at bits `16·i` ({IUniPoolPairCore.swapWithHint}; 0 ⇒ unhinted).
     * @return amountOut_ The amount of output tokens received from the final hop.
     */
    function swapExactTokensForTokens(
        IUniPoolFactory factory,
        uint256 amountIn,
        uint128 amountOutMin,
        address[] memory path,
        address to,
        IUniPoolModule.PaymentType payment,
        address payer,
        uint256 hints
    ) external returns (uint128 amountOut_) {
        // no `amountIn > 0` here: {IUniPoolPairCore.swap} opens with that exact check and raises the typed
        // {IUniPoolPairCore.UniPoolPairInvalidAmount} on the FIRST hop, before a token moves
        require(to != address(0), IUniPoolModule.UniPoolModuleZeroAddress());
        require(path.isWellFormed(), IUniPoolModule.UniPoolModuleInvalidPath());

        uint128 hopAmount = _resolveAmount(IERC20(path[0]), amountIn, payment).toUint128();
        uint256 lastHop = path.length - 3;

        for (uint256 hop; hop <= lastHop; hop += 2) {
            hopAmount = _swapExactIn(
                factory, hopAmount, 0, hop == lastHop ? to : address(this), path, hop, payer, payment, hints
            );
            payer = address(this);
            payment = IUniPoolModule.PaymentType.Transfer;
        }
        amountOut_ = hopAmount;
        require(amountOut_ >= amountOutMin, IUniPoolModule.UniPoolModuleInsufficientOutputAmount());
    }

    /**
     * @notice Swaps exactly `amountIn` along `path` and pays `to` exactly `amountOut`, the rest going to the locker.
     * @dev The caller sizes `amountIn` off-chain; the Router quotes nothing, threads `amountOut` into the LAST hop's
     * swap and enforces it again on the measured output, so a short delivery reverts. The first hop is funded via
     * `payment`/`payer`, the rest from the Router's own balance.
     * @param factory The UniPool factory each pair on the path is checked against.
     * @param amountIn The exact input amount pulled from `payer` for the first hop, or `CONTRACT_BALANCE`.
     * @param amountOut The exact amount of output tokens `to` receives, and the final hop's floor.
     * @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
     * @param to The address that will receive the output tokens.
     * @param payment The payment type to use for the first hop.
     * @param payer Address paying for the first hop.
     * @param hints Hop `i`'s `kStar + 1` at bits `16·i` ({IUniPoolPairCore.swapWithHint}; 0 ⇒ unhinted).
     * @return delivered_ The total output the path delivered (`amountOut` plus the locker's refund).
     */
    function swapTokensForExactTokens(
        IUniPoolFactory factory,
        uint256 amountIn,
        uint128 amountOut,
        address[] memory path,
        address to,
        IUniPoolModule.PaymentType payment,
        address payer,
        uint256 hints
    ) external returns (uint128 delivered_) {
        // `amountIn > 0` is the pair's own first check ({IUniPoolPairCore.UniPoolPairInvalidAmount}); `amountOut`
        // has no downstream guard at all — a zero request would pay `to` nothing and hand the locker the lot
        require(amountOut > 0, IUniPoolModule.UniPoolModuleInvalidAmount());
        require(to != address(0), IUniPoolModule.UniPoolModuleZeroAddress());
        require(path.isWellFormed(), IUniPoolModule.UniPoolModuleInvalidPath());

        uint128 hopAmount = _resolveAmount(IERC20(path[0]), amountIn, payment).toUint128();
        uint256 lastHop = path.length - 3;

        for (uint256 hop; hop <= lastHop; hop += 2) {
            // only the LAST hop carries a floor, and it is the caller's own `amountOut`: an intermediate floor
            // would be a quote, and the Router does not quote — the hops forward whatever they deliver
            hopAmount = _swapExactIn(
                factory, hopAmount, hop == lastHop ? amountOut : 0, address(this), path, hop, payer, payment, hints
            );
            payer = address(this);
            payment = IUniPoolModule.PaymentType.Transfer;
        }
        delivered_ = hopAmount;
        // the pair's floor binds what it SENDS; a token that delivers less passes it, and paying `to` anyway would
        // fund the gap from whatever else the Router holds of the output token
        require(delivered_ >= amountOut, IUniPoolModule.UniPoolModuleInsufficientOutputAmount());

        // the whole path landed on the Router so the split is exact: `to` is paid the request and the locker takes
        // the rest — it must neither inflate a third-party recipient nor strand SWEEP-able on the Router
        IERC20 tokenOut = IERC20(path[path.length - 1]);
        if (to != address(this)) tokenOut.safeTransfer(to, amountOut);
        if (delivered_ > amountOut) tokenOut.safeTransfer(Locker.get(), delivered_ - amountOut);
    }

    /**
     * @notice Body of {UniPoolModule.uniPoolMintCallback}. The Router checks the caller is a factory pair
     * (`onlyValidPair`) then forwards here, where it is bound to the exact pair the liquidity deposit is inside.
     * @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
     * @param callbackData Decoded callback parameters from the pair.
     */
    function handleMintCallback(IAllowanceTransfer permit2, IUniPoolMintCallback.MintCallbackData calldata callbackData)
        external
    {
        _requirePairCall();
        (IUniPoolModule.PaymentType payment, address payer) =
            abi.decode(callbackData.data, (IUniPoolModule.PaymentType, address));

        if (payment == IUniPoolModule.PaymentType.Transfer) {
            require(payer == address(this), IUniPoolModule.UniPoolModuleInvalidPayer());
            IERC20(callbackData.token0).safeTransfer(msg.sender, callbackData.amount0);
            IERC20(callbackData.token1).safeTransfer(msg.sender, callbackData.amount1);
        } else if (payment == IUniPoolModule.PaymentType.TransferFrom) {
            require(payer == Locker.get(), IUniPoolModule.UniPoolModuleInvalidPayer());
            IERC20(callbackData.token0).safeTransferFrom(payer, msg.sender, callbackData.amount0);
            IERC20(callbackData.token1).safeTransferFrom(payer, msg.sender, callbackData.amount1);
        } else if (payment == IUniPoolModule.PaymentType.Permit2) {
            require(payer == Locker.get(), IUniPoolModule.UniPoolModuleInvalidPayer());
            IAllowanceTransfer.AllowanceTransferDetails[] memory transferDetails =
                new IAllowanceTransfer.AllowanceTransferDetails[](2);
            transferDetails[0] = IAllowanceTransfer.AllowanceTransferDetails({
                from: payer, to: msg.sender, amount: callbackData.amount0.toUint160(), token: callbackData.token0
            });
            transferDetails[1] = IAllowanceTransfer.AllowanceTransferDetails({
                from: payer, to: msg.sender, amount: callbackData.amount1.toUint160(), token: callbackData.token1
            });
            permit2.transferFrom(transferDetails);
        } else {
            revert IUniPoolModule.UniPoolModuleInvalidPaymentType();
        }
    }

    /**
     * @notice Body of {UniPoolModule.uniPoolPairBorrowCallback}. The Router checks the caller is a factory pair
     * (`onlyValidPair`) then forwards here, where it is bound to the exact pair the loan command is inside.
     * @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
     * @param token The collateral token to transfer to the pair / fee collector.
     * @param amount The collateral amount required for the loan.
     * @param to The recipient for `amount` (the calling pair, which self-custodies the collateral).
     * @param loanFee The loan fee in collateral; 0 sends nothing to `feeTo`.
     * @param feeTo The recipient for `loanFee` (typically the pair).
     * @param data Encoded `(payment, payer)`.
     */
    function handleBorrowCallback(
        IAllowanceTransfer permit2,
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata data
    ) external {
        _requirePairCall();
        (IUniPoolModule.PaymentType payment, address payer) = abi.decode(data, (IUniPoolModule.PaymentType, address));
        // a zero fee moves no fee leg in any mode: a collateral token that rejects a zero amount would otherwise
        // revert every routed borrow on a zero-fee pair, which the pair's own direct pull accepts
        if (payment == IUniPoolModule.PaymentType.Transfer) {
            require(payer == address(this), IUniPoolModule.UniPoolModuleInvalidPayer());
            token.safeTransfer(to, amount);
            if (loanFee != 0) token.safeTransfer(feeTo, loanFee);
        } else if (payment == IUniPoolModule.PaymentType.TransferFrom) {
            require(payer == Locker.get(), IUniPoolModule.UniPoolModuleInvalidPayer());
            token.safeTransferFrom(payer, to, amount);
            if (loanFee != 0) token.safeTransferFrom(payer, feeTo, loanFee);
        } else if (payment == IUniPoolModule.PaymentType.Permit2) {
            require(payer == Locker.get(), IUniPoolModule.UniPoolModuleInvalidPayer());
            IAllowanceTransfer.AllowanceTransferDetails[] memory transferDetails =
                new IAllowanceTransfer.AllowanceTransferDetails[](loanFee != 0 ? 2 : 1);
            transferDetails[0] = IAllowanceTransfer.AllowanceTransferDetails({
                from: payer, to: to, amount: amount.toUint160(), token: address(token)
            });
            if (loanFee != 0) {
                transferDetails[1] = IAllowanceTransfer.AllowanceTransferDetails({
                    from: payer, to: feeTo, amount: loanFee.toUint160(), token: address(token)
                });
            }
            permit2.transferFrom(transferDetails);
        } else {
            revert IUniPoolModule.UniPoolModuleInvalidPaymentType();
        }
    }

    /**
     * @notice Body of {UniPoolModule.uniPoolPairRepayCallback}. The Router checks the caller is a factory pair
     * (`onlyValidPair`) then forwards here, where it is bound to the exact pair the loan command is inside.
     * @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
     * @param token The borrowed token to transfer back to the pair.
     * @param amount The amount to transfer.
     * @param to The recipient (typically the pair).
     * @param data Encoded `(payment, payer)`.
     */
    function handleRepayCallback(
        IAllowanceTransfer permit2,
        IERC20 token,
        uint256 amount,
        address to,
        bytes calldata data
    ) external {
        _requirePairCall();
        (IUniPoolModule.PaymentType payment, address payer) = abi.decode(data, (IUniPoolModule.PaymentType, address));
        _pay(permit2, token, payer, to, amount, payment);
    }

    /* -------------------------------------------------------------------------- */
    /*                              Internal functions                            */
    /* -------------------------------------------------------------------------- */

    /// @notice Routes a payment from `payer` to `to` according to `payment`. For `TransferFrom`/`Permit2` the payer
    /// must be the locker (the original `execute()` caller) — otherwise an attacker could name an unrelated payer.
    /// @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
    /// @param token The token to pay with.
    /// @param payer The address the funds are pulled from.
    /// @param to The payment recipient.
    /// @param value The amount to pay, in raw token units.
    /// @param payment The payment type routing the transfer.
    function _pay(
        IAllowanceTransfer permit2,
        IERC20 token,
        address payer,
        address to,
        uint256 value,
        IUniPoolModule.PaymentType payment
    ) internal {
        if (payment == IUniPoolModule.PaymentType.Transfer) {
            require(payer == address(this), IUniPoolModule.UniPoolModuleInvalidPayer());
            token.safeTransfer(to, value);
        } else if (payment == IUniPoolModule.PaymentType.TransferFrom) {
            require(payer == Locker.get(), IUniPoolModule.UniPoolModuleInvalidPayer());
            token.safeTransferFrom(payer, to, value);
        } else if (payment == IUniPoolModule.PaymentType.Permit2) {
            require(payer == Locker.get(), IUniPoolModule.UniPoolModuleInvalidPayer());
            permit2.transferFrom(payer, to, value.toUint160(), address(token));
        } else {
            revert IUniPoolModule.UniPoolModuleInvalidPaymentType();
        }
    }

    /// @notice Executes an exact-input swap of one hop of `path`, on the pair that hop names.
    /// @param factory The UniPool factory the hop's pair is checked against.
    /// @param amountIn The exact input amount for this hop.
    /// @param amountOutMin The output floor the pair enforces on this hop (0 for none).
    /// @param to The recipient of the output tokens.
    /// @param path The swap route, tokens and pairs interleaved.
    /// @param hop The index of the hop's input token in `path`.
    /// @param payer The address paying this hop's input.
    /// @param payment The payment type the swap callback pays this hop's input with.
    /// @param hints Hop `i`'s `kStar + 1` at bits `16·i` (0 ⇒ unhinted).
    /// @return amountOut_ The output actually delivered to `to` (balance delta, includes wall fills).
    function _swapExactIn(
        IUniPoolFactory factory,
        uint128 amountIn,
        uint128 amountOutMin,
        address to,
        address[] memory path,
        uint256 hop,
        address payer,
        IUniPoolModule.PaymentType payment,
        uint256 hints
    ) internal returns (uint128 amountOut_) {
        (address tokenIn, address pair, address tokenOut) = path.hopAt(hop);
        _validatePair(factory, pair);

        // `amountOutMin` is only ever a floor the CALLER set, never one the Router derived: a quote threaded here
        // would be a hard PRECONDITION — it re-solves `D` and reverts on a one-sided terminal reserve, so the
        // router could not reach the stale-wall harvests the pair settles with zero curve residual — and being
        // wall-blind it would floor BELOW what the fills deliver. The exact-input path passes 0 and enforces the
        // caller's `amountOutMin` on the measured path output; the exact-output path passes the caller's
        // `amountOut` on its LAST hop and enforces it again on the measured path output, so a short delivery
        // reverts instead of being topped up from a balance the Router already holds
        SwapParams memory params = SwapParams({
            amountIn: amountIn,
            amountOut: amountOutMin,
            isToken0Out: _isToken0(IUniPoolPair(pair), tokenOut, tokenIn),
            to: to,
            callBackData: abi.encode(
                IUniPoolModule.SwapCallbackData({
                    path: Path.encodeHop(tokenIn, pair, tokenOut), payer: payer, payment: payment
                })
            )
        });

        // measure the actual delivered output: the pair transfers the full sweep amount, wall fills included, so
        // threading any estimate forward would strand the surplus in the router (SWEEP-drainable) on multi-hop paths
        uint256 balanceBefore = IERC20(tokenOut).balanceOf(to);
        // `hop` steps by 2 through the path: hop `hop / 2`'s field sits at bits `16·(hop / 2) = 8·hop`
        _pairSwap(pair, params, (hints >> (hop << 3)) & 0xffff);
        amountOut_ = (IERC20(tokenOut).balanceOf(to) - balanceBefore).toUint128();
    }

    /// @notice One hop's pair call: {IUniPoolPairCore.swap}, or {IUniPoolPairCore.swapWithHint} on a hinted hop.
    /// @param pair The hop's pair (validated by the caller).
    /// @param params The hop's swap parameters.
    /// @param hint The hop's `kStar + 1` (0 ⇒ unhinted).
    function _pairSwap(address pair, SwapParams memory params, uint256 hint) private {
        if (hint == 0) {
            IUniPoolPair(pair).swap(params);
        } else {
            // SAFETY: `hint` is a 16-bit field, so `hint - 1` fits a uint16
            // forge-lint: disable-next-line(unsafe-typecast)
            IUniPoolPair(pair).swapWithHint(params, uint16(hint - 1));
        }
    }

    /// @notice Whether `token` is `pair`'s token0; reverts unless `token` and `other` are the pair's two tokens.
    /// @param pair The pair, checked against the factory.
    /// @param token The token whose side is asked.
    /// @param other The token named as the pair's other one.
    /// @return isToken0_ True when `token` is the pair's token0.
    function _isToken0(IUniPoolPair pair, address token, address other) internal view returns (bool isToken0_) {
        // read from the pair: its creator orders the tokens ({IUniPoolFactory.createPairWithConfig}), so address
        // order says nothing about token0; and the pair is named by address, so only this read ties the two tokens
        // to it
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        isToken0_ = address(token0) == token;
        require(
            isToken0_ ? address(token1) == other : (address(token1) == token && address(token0) == other),
            IUniPoolModule.UniPoolModuleInvalidTokens()
        );
    }

    /// @notice Runs one band-1 command (a pair or flash source named by address): decodes the inputs, validates the
    /// target against the factory, resolves the recipient/owner sentinels against the locker, and calls it — the
    /// Dispatcher's band-1 block behind one DELEGATECALL seam.
    /// @param factory The UniPool factory used to validate the target pair.
    /// @param command The command byte (already masked to its type).
    /// @param inputs ABI-encoded arguments for the command.
    /// @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
    /// @return success_ Whether the command succeeded.
    /// @return output_ The command output, or the error data when `success_` is false.
    function dispatchLoanCommand(
        IUniPoolFactory factory,
        uint256 command,
        bytes calldata inputs,
        IAllowanceTransfer permit2
    ) external returns (bool success_, bytes memory output_) {
        success_ = true;
        if (command == Commands.UNIPOOL_BORROW_MULTIPLE) {
            (address pair, BorrowMultipleParams memory params, IUniPoolModule.PaymentType payment) =
                abi.decode(inputs, (address, BorrowMultipleParams, IUniPoolModule.PaymentType));

            _validatePair(factory, pair);
            params.to = _mapLocker(params.to);
            params.owner = _mapLockerOwner(params.owner);
            address payer = _payerFor(payment);
            params.callbackData = abi.encode(payment, payer); // will be retrieved in the callback
            _enterPairCall(pair);
            IUniPoolPair(pair).borrow(params);
            _exitPairCall();
        } else if (command == Commands.UNIPOOL_EXECUTE_FOR) {
            // a low-level call so a batch refused by the pair (a loan liquidated meanwhile, a stale nonce) reports
            // `success_ == false` under FLAG_ALLOW_REVERT instead of unwinding the whole execute
            (address pair, Delegation memory delegation, bytes memory signature, bytes[] memory batches) =
                abi.decode(inputs, (address, Delegation, bytes, bytes[]));
            _validatePair(factory, pair);
            // an unpinned delegation is valid on the pair for ANY caller: the signature this batch publishes could
            // be replayed there directly, paying the Router a balance anyone sweeps — only a Router-pinned one runs
            require(delegation.executor == address(this), IUniPoolRouter.RouterInvalidExecutor());
            // the pair sees `msg.sender == address(this)` for every router caller, so a Router-pinned delegation is
            // a bearer authorization among router users; the signer is the locker — the real caller — never an
            // input, so a leaked signature cannot be executed by anyone else here
            _enterPairCall(pair);
            (success_, output_) =
                pair.call(abi.encodeCall(IUniPoolPairCore.executeFor, (Locker.get(), delegation, signature, batches)));
            // a refused delegation rolls back its OWN frame only, so the marker this frame wrote must be cleared
            // here whatever the call returned
            _exitPairCall();
        } else if (command == Commands.UNIPOOL_LIQUIDATE) {
            (address pair) = abi.decode(inputs, (address));
            _validatePair(factory, pair);
            IUniPoolPair(pair).liquidate();
        } else if (command == Commands.UNIPOOL_FLASH) {
            (address source, address token, uint256 amount, bytes memory subCommands, bytes[] memory subInputs) =
                abi.decode(inputs, (address, address, uint256, bytes, bytes[]));
            _flash(factory, source, token, amount, abi.encode(token, amount, subCommands, subInputs));
        } else if (command == Commands.UNIPOOL_LEND) {
            (address pair, bool isToken0, uint256 assets, address to, IUniPoolModule.PaymentType payment) =
                abi.decode(inputs, (address, bool, uint256, address, IUniPoolModule.PaymentType));
            _validatePair(factory, pair);
            to = _mapLockerOwner(to);
            (IERC20 token, uint128 amount) = _fundPairDoor(permit2, pair, isToken0, assets, payment);
            IUniPoolPair(pair).lendAssets(isToken0, amount, to);
            token.forceApprove(pair, 0);
        } else if (command == Commands.UNIPOOL_PLACE_ORDER) {
            (
                address pair,
                bool inputIsToken0,
                int24 tick,
                uint256 inputAmount,
                bool isLent,
                address owner,
                IUniPoolModule.PaymentType payment
            ) = abi.decode(inputs, (address, bool, int24, uint256, bool, address, IUniPoolModule.PaymentType));
            _validatePair(factory, pair);
            owner = _mapLockerOwner(owner);
            (IERC20 token, uint128 amount) = _fundPairDoor(permit2, pair, inputIsToken0, inputAmount, payment);
            IUniPoolPair(pair).placeOrder(inputIsToken0, tick, amount, isLent, owner);
            token.forceApprove(pair, 0);
        } else if (command == Commands.UNIPOOL_PLACE_LIQUIDITY) {
            (
                address pair,
                int24 tick,
                uint256 amount0Max,
                uint256 amount1Max,
                uint128 minShares,
                address owner,
                IUniPoolModule.PaymentType payment
            ) = abi.decode(inputs, (address, int24, uint256, uint256, uint128, address, IUniPoolModule.PaymentType));
            _validatePair(factory, pair);
            owner = _mapLockerOwner(owner);
            IERC20 token0;
            IERC20 token1;
            uint128 amount0;
            uint128 amount1;
            // an unnamed token is never pulled: a zero Permit2 pull still checks the allowance's expiry
            if (amount0Max != 0) (token0, amount0) = _fundPairDoor(permit2, pair, true, amount0Max, payment);
            if (amount1Max != 0) (token1, amount1) = _fundPairDoor(permit2, pair, false, amount1Max, payment);
            // a cell with shares may take less than its maximum: the rest stays on the Router for the batch's SWEEP
            IUniPoolPair(pair).placeLiquidity(tick, amount0, amount1, minShares, owner);
            if (amount0Max != 0) token0.forceApprove(pair, 0);
            if (amount1Max != 0) token1.forceApprove(pair, 0);
        } else if (command == Commands.UNIPOOL_PLACE_ORDERS) {
            (address pair, OrderPlacement[] memory orders, address owner, IUniPoolModule.PaymentType payment) =
                abi.decode(inputs, (address, OrderPlacement[], address, IUniPoolModule.PaymentType));
            _validatePair(factory, pair);
            owner = _mapLockerOwner(owner);
            _placeOrders(permit2, pair, orders, owner, payment);
        } else if (command == Commands.UNIPOOL_FILL_TICK) {
            // the inline `FillTickParams` tuple, its `amountIn` widened to hold `CONTRACT_BALANCE`
            (
                address pair,
                bool isToken0Out,
                int24 tick,
                uint256 amountIn,
                uint128 amountOut,
                address to,
                IUniPoolModule.PaymentType payment
            ) = abi.decode(inputs, (address, bool, int24, uint256, uint128, address, IUniPoolModule.PaymentType));
            _validatePair(factory, pair);
            FillTickParams memory params = FillTickParams({
                isToken0Out: isToken0Out, tick: tick, amountIn: 0, amountOut: amountOut, to: _mapLocker(to)
            });
            IERC20 token;
            (token, params.amountIn) = _fundPairDoor(permit2, pair, !isToken0Out, amountIn, payment);
            IUniPoolPair(pair).fillTick(params);
            // the tick may use less than `amountIn`: the unused input stays on the Router for the batch's own SWEEP
            token.forceApprove(pair, 0);
        } else if (command == Commands.UNIPOOL_CAPACITY_HINT) {
            // `inputs` is the model door's own `(pair, hints)` tuple, forwarded whole behind its selector; only the
            // pair is read here, to validate it before any call reaches its model. The model verifies every hint on
            // the pair's own query, so a wrong, stale or misrouted hint costs this call and nothing else; a low-level
            // call so a model without the door reports `success_ == false` (the batch goes on unhinted under
            // FLAG_ALLOW_REVERT) instead of unwinding the whole execute
            address pair = abi.decode(inputs[:32], (address));
            _validatePair(factory, pair);
            (success_, output_) = address(IUniPoolPair(pair).getCapacityModel())
                .call(abi.encodePacked(IUniPoolCapacityModelCurve.setCapacityHints.selector, inputs));
        } else if (command == Commands.UNIPOOL_FILL_TICKS) {
            (
                address pair,
                bool isToken0Out,
                uint256 amountIn,
                TickFill[] memory fills,
                address to,
                IUniPoolModule.PaymentType payment
            ) = abi.decode(inputs, (address, bool, uint256, TickFill[], address, IUniPoolModule.PaymentType));
            _validatePair(factory, pair);
            (IERC20 token, uint128 amount) = _fundPairDoor(permit2, pair, !isToken0Out, amountIn, payment);
            IUniPoolPair(pair).fillTicks(isToken0Out, amount, fills, _mapLocker(to));
            // the walls may use less than `amountIn`: the unused input stays on the Router for the batch's own SWEEP
            token.forceApprove(pair, 0);
        } else {
            revert IUniPoolRouter.InvalidCommandType(command);
        }
    }

    /**
     * @notice Body of {FlashModule.onUniPoolFlashLoan}: binds the callback to the in-flight `UNIPOOL_FLASH`, runs
     * its sub-batch and approves the pair's `amount + fee` pull. Auth lives here — the DELEGATECALL keeps
     * `msg.sender`, so the source the marker recorded is the one checked.
     * @param token The loaned token, as the source reports it.
     * @param amount The loaned amount, as the source reports it.
     * @param fee The amount owed on top of the principal (0 on a zero-fee source).
     * @param data The `(token, amount, subCommands, subInputs)` blob the command sent to the source.
     */
    function handlePairFlashCallback(address token, uint256 amount, uint256 fee, bytes calldata data) external {
        _consumeFlashMarker(token, amount);
        (,, bytes memory subCommands, bytes[] memory subInputs) = abi.decode(data, (address, uint256, bytes, bytes[]));
        _runFlashSubBatch(token, amount + fee, subCommands, subInputs);
    }

    /**
     * @notice Body of {FlashModule.onMorphoFlashLoan}: the twin of {handlePairFlashCallback} for a callback that
     * carries no token, so the token and the amount are read back from the blob the command itself encoded. Morpho
     * Blue charges no fee and the callback reports none: the approval covers the amount exactly.
     * @param assets The amount Morpho reports having lent.
     * @param data The `(token, amount, subCommands, subInputs)` blob the command sent to Morpho.
     */
    function handleMorphoFlashCallback(uint256 assets, bytes calldata data) external {
        (address token, uint256 amount, bytes memory subCommands, bytes[] memory subInputs) =
            abi.decode(data, (address, uint256, bytes, bytes[]));
        _consumeFlashMarker(token, amount);
        // the approval below is sized on the RECORDED amount, so a source that lent another one would leave the
        // difference standing as an allowance after its pull
        require(assets == amount, IUniPoolRouter.RouterFlashAmountMismatch());
        _runFlashSubBatch(token, amount, subCommands, subInputs);
    }

    /// @notice Validates the source, records the loan in the transient marker, emits {IUniPoolRouter.FlashTaken} and
    /// calls the source. The Router never lends to itself and never holds the loan: the source pulls its due back
    /// before this returns.
    /// @param factory The UniPool factory registry.
    /// @param source The flash source the command names.
    /// @param token The token to flash.
    /// @param amount The amount to flash.
    /// @param data The blob forwarded to the source and back through the callback.
    function _flash(IUniPoolFactory factory, address source, address token, uint256 amount, bytes memory data) private {
        bool isMorpho = _validateFlashSource(factory, source);
        bytes32 marker = keccak256(abi.encode(source, token, amount));
        assembly ("memory-safe") {
            tstore(FLASH_MARKER_TSLOT, marker)
        }
        emit IUniPoolRouter.FlashTaken(Locker.get(), source, token, amount);
        if (isMorpho) {
            IMorpho(source).flashLoan(token, amount, data);
        } else {
            IUniPoolPair(source).flashLoan(token, amount, data);
        }
    }

    /// @notice The flash-source gate: the owner-wired Morpho, or a pair this factory created, any of a couple.
    /// Anything else reverts before the Router hands an unvalidated address a call frame with its balance in reach.
    /// @param factory The UniPool factory registry.
    /// @param source The flash source the command names.
    /// @return isMorpho_ True when the source is the wired Morpho.
    function _validateFlashSource(IUniPoolFactory factory, address source) private view returns (bool isMorpho_) {
        // an unwired Morpho is zero, so the zero address never passes as Morpho
        if (source != address(0) && source == address(Utils._getMainStorage().morpho)) return true;
        require(factory.isPair(source), IUniPoolRouter.RouterInvalidFlashSource(source));
    }

    /// @notice Requires the in-flight marker to name this exact `(msg.sender, token, amount)` loan and clears it.
    /// @param token The loaned token.
    /// @param amount The loaned amount.
    function _consumeFlashMarker(address token, uint256 amount) private {
        bytes32 expected = keccak256(abi.encode(msg.sender, token, amount));
        bytes32 marker;
        assembly ("memory-safe") {
            marker := tload(FLASH_MARKER_TSLOT)
            tstore(FLASH_MARKER_TSLOT, 0)
        }
        require(marker == expected, IUniPoolRouter.RouterUnexpectedFlashCallback());
    }

    /// @notice Runs the flash's sub-batch through the Router's own `execute` — the self-call `Lock` admits, so the
    /// locker survives and the sub-batch acts for the same initiator — then approves the source's pull. The Router
    /// keeps nothing and refunds nothing here: whatever the sub-batch leaves is the batch's own to sweep.
    /// @param token The loaned token, and the token the source pulls back.
    /// @param due The amount the source pulls back (`amount + fee`).
    /// @param subCommands The sub-batch's command bytes.
    /// @param subInputs The sub-batch's per-command inputs.
    function _runFlashSubBatch(address token, uint256 due, bytes memory subCommands, bytes[] memory subInputs) private {
        IUniPoolRouter(address(this)).execute(subCommands, subInputs);
        IERC20(token).forceApprove(msg.sender, due);
    }

    /// @notice Requires `pair` to be a pair this factory created — any pair of its token couple.
    /// @param factory The UniPool factory registry.
    /// @param pair The pair address to check.
    function _validatePair(IUniPoolFactory factory, address pair) private view {
        require(factory.isPair(pair), IUniPoolModule.UniPoolModuleInvalidPair());
    }

    /// @notice Funds each side the batch draws on, places the batch, then clears the approvals.
    /// @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
    /// @param pair The validated pair.
    /// @param orders The batch to place.
    /// @param owner The resolved owner of every order and position.
    /// @param payment How the inputs reach the Router.
    function _placeOrders(
        IAllowanceTransfer permit2,
        address pair,
        OrderPlacement[] memory orders,
        address owner,
        IUniPoolModule.PaymentType payment
    ) private {
        uint256 total0;
        uint256 total1;
        for (uint256 i; i < orders.length; ++i) {
            OrderPlacement memory order = orders[i];
            if (order.isLiquidity) {
                total0 += order.amount0Max;
                total1 += order.amount1Max;
            } else if (order.inputIsToken0) {
                total0 += order.inputAmount;
            } else {
                total1 += order.inputAmount;
            }
        }
        // an unfunded side is skipped whole: a Permit2 pull of zero still checks the allowance's expiry. The sums
        // stay uint256, as the batch door pulls them: only an entry is uint128
        (IERC20 token0, IERC20 token1) = IUniPoolPair(pair).getTokens();
        if (total0 != 0) _fund(permit2, pair, token0, total0, payment);
        if (total1 != 0) _fund(permit2, pair, token1, total1, payment);
        IUniPoolPair(pair).placeOrders(orders, owner);
        if (total0 != 0) token0.forceApprove(pair, 0);
        if (total1 != 0) token1.forceApprove(pair, 0);
    }

    /// @notice Resolves a single door's input, narrows it to the door's uint128, then funds it ({_fund}).
    /// @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
    /// @param pair The pair whose door pulls the input from the Router.
    /// @param isToken0 Whether the input is the pair's token0.
    /// @param amount The most the door pulls, or `CONTRACT_BALANCE` for the Router's whole balance.
    /// @param payment How the input reaches the Router.
    /// @return token_ The input token, whose allowance to `pair` the caller zeroes once the door returns.
    /// @return amount_ The resolved input amount the door is called with.
    function _fundPairDoor(
        IAllowanceTransfer permit2,
        address pair,
        bool isToken0,
        uint256 amount,
        IUniPoolModule.PaymentType payment
    ) private returns (IERC20 token_, uint128 amount_) {
        (IERC20 token0, IERC20 token1) = IUniPoolPair(pair).getTokens();
        token_ = isToken0 ? token0 : token1;
        amount_ = _resolveAmount(token_, amount, payment).toUint128();
        _fund(permit2, pair, token_, amount_, payment);
    }

    /// @notice Approves `pair` for `amount` of `token`, pulled from the locker first unless `payment` is `Transfer`.
    /// @param permit2 The Permit2 contract the `Permit2` payment type pulls through.
    /// @param pair The pair whose door pulls the input from the Router.
    /// @param token The input token.
    /// @param amount The amount pulled and approved.
    /// @param payment How the input reaches the Router.
    function _fund(
        IAllowanceTransfer permit2,
        address pair,
        IERC20 token,
        uint256 amount,
        IUniPoolModule.PaymentType payment
    ) private {
        if (payment != IUniPoolModule.PaymentType.Transfer) {
            _pay(permit2, token, Locker.get(), address(this), amount, payment);
        }
        token.forceApprove(pair, amount);
    }

    /// @notice Resolves `CONTRACT_BALANCE` to the Router's whole `token` balance, which only `Transfer` may spend.
    /// @param token The input token the Router pays.
    /// @param amount The encoded amount, or {ActionConstants.CONTRACT_BALANCE}.
    /// @param payment How the input reaches the pair.
    /// @return amount_ The concrete amount.
    function _resolveAmount(IERC20 token, uint256 amount, IUniPoolModule.PaymentType payment)
        private
        view
        returns (uint256 amount_)
    {
        if (amount != ActionConstants.CONTRACT_BALANCE) return amount;
        require(payment == IUniPoolModule.PaymentType.Transfer, IUniPoolRouter.RouterContractBalanceRequiresTransfer());
        amount_ = token.balanceOf(address(this));
    }

    /// @notice Records the pair the Router is about to call, so that pair's callbacks can be bound to it exactly.
    /// @param pair The pair being called.
    function _enterPairCall(address pair) private {
        assembly ("memory-safe") {
            tstore(PAIR_CALL_TSLOT, pair)
        }
    }

    /// @notice Clears the in-flight pair marker, so no callback is admitted outside a pair call.
    function _exitPairCall() private {
        assembly ("memory-safe") {
            tstore(PAIR_CALL_TSLOT, 0)
        }
    }

    /// @notice Requires the callback's `msg.sender` to be the pair the Router is currently inside.
    function _requirePairCall() private view {
        address expected;
        assembly ("memory-safe") {
            expected := tload(PAIR_CALL_TSLOT)
        }
        require(msg.sender == expected, IUniPoolModule.UniPoolModuleUnexpectedCallback());
    }

    /// @notice Resolves the {ActionConstants} recipient sentinels against the locker (the Router's original caller).
    /// @param recipient The recipient address, or an {ActionConstants} sentinel.
    /// @return recipient_ The resolved concrete address.
    function _mapLocker(address recipient) private view returns (address recipient_) {
        if (recipient == ActionConstants.MSG_SENDER) {
            return Locker.get();
        } else if (recipient == ActionConstants.ADDRESS_THIS) {
            return address(this);
        }
        recipient_ = recipient;
    }

    /// @notice {_mapLocker} for a durable-position owner (loan, supply, order), rejecting anything that resolves to
    /// the Router: the pair authorizes owner-only actions by `msg.sender == owner` and the Router is the shared
    /// `msg.sender` for every caller, so a Router-owned position would be closable by any Router user.
    /// @param owner The owner address, or an {ActionConstants} sentinel.
    /// @return owner_ The resolved owner; never the Router itself, never zero.
    function _mapLockerOwner(address owner) private view returns (address owner_) {
        owner_ = _mapLocker(owner);
        // zero too: the supply and order doors credit `address(0)` to their caller, which is the Router
        require(owner_ != address(this) && owner_ != address(0), IUniPoolRouter.RouterInvalidOwner());
    }

    /// @notice The payer for a payment type: the router itself for `Transfer`, else the locker.
    /// @param payment The payment type of the pending action.
    /// @return payer_ The resolved payer address.
    function _payerFor(IUniPoolModule.PaymentType payment) private view returns (address payer_) {
        payer_ = payment == IUniPoolModule.PaymentType.Transfer ? address(this) : Locker.get();
    }
}
