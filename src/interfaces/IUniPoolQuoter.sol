// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { FeeParams } from "../UniPoolTypes.sol";
import { CryptoSwapMath } from "../libraries/CryptoSwapMath.sol";
import { UniPoolPairSwap } from "../libraries/UniPoolPairSwap.sol";
import { IUniPoolFactory } from "./IUniPoolFactory.sol";

/// @title UniPool Quoter Interface
/// @notice Every quote names the pair it prices: a token couple may have several pairs, so the couple alone names
/// none. THREE quote contracts live here and they are NOT interchangeable. No `view` function is exact on both
/// axes, because the two exactness properties read different state:
///
/// - {getAmountOut} / {getAmountIn} / {getAmountsOut} / {getAmountsIn} price the Curve V2 residual on the reserves
///   the pair's entry preamble WILL leave ({IUniPoolPairViews.getReservesAndFees}, bounded by the same tick budget
///   {IUniPoolPairCore.swap} spends), BLIND to the resting order walls, and bounds whatever walls the swap fills:
///   `getAmountOut` a floor of the output, `getAmountIn` a ceiling of the input. Each gives up a margin for the walls'
///   rounding, so neither is exact, on a wall-free pool either ({UniPoolQuoterBounds}).
/// - {quoteAmountOut} / {quoteAmountOutBySalt} / {quoteAmountIn} are wall-aware and exact against a same-state swap,
///   walls included — the exact-in output to the wei, and, under a static fee rate, the exact-out input one wei
///   less than which falls short (under the dynamic fee or the utilization surcharge that input covers the output
///   and can top the smallest one) — but they quote the CURRENT state and do not settle a pending liquidation
///   backlog first.
/// - {simulateAmountOut} / {simulateAmountIn} are the only ones exact on both axes: they run the preamble, then
///   quote wall-aware, inside a call they revert ({settleThenQuote}), so they leave the pair as they found it: a
///   swap later in the same transaction runs the same preamble from the same state, settles exactly what they
///   settled, and delivers their quote, behind a backlog of more than one preamble's tick budget too.
///
/// An integrator that must price its swap to the wei in every state, in the same transaction or the next, wants the
/// `simulate*` pair; one settling in the same block against a wall-bearing pool may use the `quoteAmount*` pair.
///
/// Every quote that names a pair refuses where the next swap's preamble leaves the swap's OUT side parked
/// ({IUniPoolPairViews.previewSwapFenced}): it reverts {IUniPoolPairCore.UniPoolPairLiquidationParked}, as that swap
/// does, instead of announcing an amount; a path quote does so on any such hop.
interface IUniPoolQuoter {
    /**
     * @notice The quoter's state: the factory it checks pairs against, at a fixed ERC-7201 slot (append-only).
     * @param factory The UniPool factory.
     * @custom:storage-location erc7201:UniPoolQuoter.storage.main
     */
    struct Storage {
        IUniPoolFactory factory;
    }

    /// @dev The provided address is zero.
    error UniPoolQuoterZeroAddress();

    /// @dev {settleThenQuote} called by another address than the quoter itself.
    error UniPoolQuoterNotSelf();

    /// @dev {settleThenQuote}'s way out, carrying the quote it rolls back the preamble of.
    /// @param quote The pair quote's returned data.
    error UniPoolQuoterSettledQuote(bytes quote);

    /**
     * @notice Initializes the proxy with its owner and the factory.
     * @param owner The owner of the quoter (upgrades).
     * @param factory The UniPool factory. Must not be the zero address.
     */
    function initialize(address owner, IUniPoolFactory factory) external;

    /**
     * @notice Gets the factory address.
     * @return factory_ The address of the factory contract.
     */
    function getFactory() external view returns (IUniPoolFactory factory_);

    /**
     * @notice Curve-only output for an input against a caller-supplied Curve V2 state — walls excluded.
     * @dev A FLOOR of what a swap delivers, whatever walls it fills. Walls fill at their static price `B`, never
     * worse than the curve, but each fill rounds one raw unit the pool's way and the curve leg after them is a solve
     * of its own: the floor prices the net input less `MAX_WALL_FILLS` raw units, less `MAX_WALL_FILLS` raw output
     * units and the solve's reserve-scale noise. A swap filling no wall delivers at most what the first
     * `MAX_WALL_FILLS` input units buy, that allowance and one more noise term above it. Use
     * {getAmountOut}(pair, tokenIn, amountIn) to price a real swap.
     * @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
     * @param isToken0Out True if token0 is the output token, false if token1 is the output token.
     * @param amountIn The amount of input tokens.
     * @param fees The pair's swap-fee parameters.
     * @return amountOut_ The floor of the output for the given input.
     */
    function getAmountOut(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountIn,
        FeeParams memory fees
    ) external pure returns (uint128 amountOut_);

    /**
     * @notice Curve-only output for an exact input on the named pair, priced on the reserves the entry preamble
     * will leave — walls excluded.
     * @dev The FLOOR described on the `(curve, ...)` overload, on the previewed post-preamble state, so it holds
     * across a liquidation commit too. Use {quoteAmountOut} for the wall-aware same-state amount and
     * {simulateAmountOut} for the amount the next swap delivers.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountIn The gross amount of input tokens (the fee is charged on this whole amount).
     * @return amountOut_ The floor of the output for the given input.
     */
    function getAmountOut(address pair, address tokenIn, uint128 amountIn) external view returns (uint128 amountOut_);

    /**
     * @notice Curve-only input required for an output against a caller-supplied Curve V2 state — walls excluded.
     * @dev A CEILING of what a swap needs, whatever walls it fills: the curve's input for the output and the
     * floor's output allowance, plus `MAX_WALL_FILLS` raw input units, so the floor of that input covers the output
     * up to rounding dust on a nearly empty input side.
     * Use {quoteAmountIn} for the wall-aware same-state input, {simulateAmountIn} for the input the next swap
     * needs.
     * @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
     * @param isToken0Out True if token0 is the output token, false if token1 is the output token.
     * @param amountOut The desired amount of output tokens.
     * @param fees The pair's swap-fee parameters.
     * @return amountIn_ The ceiling of the input for the given output.
     */
    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external pure returns (uint128 amountIn_);

    /**
     * @notice Curve-only input required for an output on the named pair — walls excluded.
     * @dev The CEILING described on the `(curve, ...)` overload, resolved against the named pair; the
     * wall-aware exact-out is {quoteAmountIn}.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountOut The desired amount of output tokens.
     * @return amountIn_ The ceiling of the input for the given output.
     */
    function getAmountIn(address pair, address tokenIn, uint128 amountOut) external view returns (uint128 amountIn_);

    /**
     * @notice Curve-only output amounts for each step of a multi-hop path — walls excluded.
     * @dev The chained form of the {getAmountOut} floor, each hop on its pair's current previewed state: a
     * floor only for a path that visits each pair once. Nothing rejects a path that names a pair twice: its later hop
     * is priced without the earlier one's effect on that pair, so the result is no bound.
     * @param amountIn The amount of input tokens for the first swap.
     * @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
     * @return amountsOut_ The amount of each token on the route: `[0]` the input, then the output of each hop.
     */
    function getAmountsOut(uint128 amountIn, address[] memory path) external view returns (uint128[] memory amountsOut_);

    /**
     * @notice Curve-only input amounts for each step of a multi-hop path — walls excluded.
     * @dev The chained form of the {getAmountIn} ceiling, each hop on its pair's current previewed state: a
     * ceiling only for a path that visits each pair once, and no bound for one that names a pair twice
     * ({getAmountsOut}). The wall-aware exact-out is {quoteAmountIn}, per pair.
     * @param amountOut The desired amount of output tokens from the final swap.
     * @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
     * @return amountsIn_ The amount of each token on the route: the last the output, `[0]` the required input.
     */
    function getAmountsIn(uint128 amountOut, address[] memory path) external view returns (uint128[] memory amountsIn_);

    /**
     * @notice Retrieves swap-related information for a swap on the named pair.
     * @dev The assembled Curve V2 state behind the `(curve, ...)` overloads, with `D` re-solved for the previewed
     * reserves.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The input token for the swap, one of the pair's two tokens.
     * @return swapInfo_ Struct containing swap information.
     */
    function getSwapInfo(address pair, address tokenIn)
        external
        view
        returns (UniPoolPairSwap.SwapInfo memory swapInfo_);

    /**
     * @notice {getAmountOut}'s wall-aware quote with the wall/curve split broken out.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountIn The gross amount of input tokens (the fee is charged on this whole amount).
     * @return amountOut_ The total predicted taker output (wall fills at each `B` + curve residual output).
     * @return wallOut_ The wall-leg part of `amountOut_` (0 on a wall-free swap).
     * @return residualNetIn_ The net input that would move the pricing curve (0 when walls absorb all flow).
     * @return residualOut_ The curve-leg part of `amountOut_`.
     */
    function quoteAmountOut(address pair, address tokenIn, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_);

    /**
     * @notice {quoteAmountOut} with the pair named by its token couple and creation salt, and it reports which pair
     * answered.
     * @dev {IUniPoolFactory.getPairBySalt} and {quoteAmountOut} in one call. `salt` is the generation index: `0` is
     * the first pair of the token pair, then `1, 2, ...`.
     * @param tokenIn The address of the input token.
     * @param tokenOut The address of the output token.
     * @param salt The creation salt — the generation index of the token pair.
     * @param amountIn The gross amount of input tokens (the fee is charged on this whole amount).
     * @return pair_ The pair that answered, so the caller can settle against the same address it priced.
     * @return amountOut_ The total predicted taker output.
     * @return wallOut_ The wall-leg part of `amountOut_`.
     * @return residualNetIn_ The net input that would move the pricing curve.
     * @return residualOut_ The curve-leg part of `amountOut_`.
     */
    function quoteAmountOutBySalt(address tokenIn, address tokenOut, uint256 salt, uint128 amountIn)
        external
        view
        returns (address pair_, uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_);

    /**
     * @notice {getAmountIn}'s wall-aware twin on the named pair: a gross input for which a same-state swap
     * delivers at least `amountOut`, and the output that input delivers ({IUniPoolPairViews.quoteAmountIn}).
     * @dev The smallest such input under a static fee rate; under the dynamic fee or the utilization surcharge a
     * covering one, which can top the smallest.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountOut The amount of output tokens the swap must deliver.
     * @return amountIn_ The gross input whose swap delivers at least `amountOut` (the smallest under a static rate).
     * @return amountOutDelivered_ The exact output that input delivers (`>= amountOut`).
     */
    function quoteAmountIn(address pair, address tokenIn, uint128 amountOut)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_);

    /**
     * @notice {quoteAmountOut} for the NEXT swap: runs the pair's entry-point preamble ({IUniPoolPairCore.stabilize}
     * — accrual, then the plan-first liquidation settle) and quotes on the resulting state, so a pending liquidation
     * backlog is priced exactly as {IUniPoolPairCore.swap} will price it.
     * @dev The preamble and the quote run inside a call that reverts ({settleThenQuote}), so nothing it settles
     * persists: a swap later in the same transaction settles the same ticks and delivers this quote. The swap's
     * OUT-side parked fence is read before the preamble runs, on the state the next swap starts from: where it refuses
     * that swap, this reverts `UniPoolPairLiquidationParked` too. Quotes the pair's own
     * tick-fill cap, which `swap(params)` and every Router swap use; a `swap(params, maxFillTicks)` with a lower cap
     * can deliver another amount, which {IUniPoolPairViews.quoteAmountOut} with that cap prices, without the preamble.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountIn The gross amount of input tokens (the fee is charged on this whole amount).
     * @return amountOut_ The total taker output the next swap of `amountIn` delivers.
     * @return wallOut_ The wall-leg part of `amountOut_`.
     * @return residualNetIn_ The net input that moves the pricing curve.
     * @return residualOut_ The curve-leg part of `amountOut_`.
     */
    function simulateAmountOut(address pair, address tokenIn, uint128 amountIn)
        external
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_);

    /**
     * @notice {quoteAmountIn} for the NEXT swap: runs the pair's entry-point preamble ({IUniPoolPairCore.stabilize})
     * and quotes the exact-out input on the resulting state.
     * @dev Leaves the pair as it found it, refuses where the swap's OUT-side parked fence does, and quotes the pair's
     * own tick-fill cap, as {simulateAmountOut} does: a swap of the quoted input later in the same transaction
     * delivers `amountOutDelivered_`.
     * @param pair The address of the pair to quote on; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountOut The amount of output tokens the next swap must deliver.
     * @return amountIn_ The gross input whose next swap delivers at least `amountOut` (the smallest under a static
     * rate, as {quoteAmountIn}).
     * @return amountOutDelivered_ The exact output that input delivers (`>= amountOut`).
     */
    function simulateAmountIn(address pair, address tokenIn, uint128 amountOut)
        external
        returns (uint128 amountIn_, uint128 amountOutDelivered_);

    /**
     * @notice The hint of the NEXT swap of `amountIn` on `pair` ({IUniPoolPairCore.swapWithHint}): the in-path wall
     * count that swap fills, after the preamble the swap would run, which it leaves unsettled. A hint only moves
     * gas: any trade in between can make it stale, and the swap then searches from it at the cost of a few probes.
     * @dev Where the swap, hinted or not, reverts `UniPoolPairLiquidationParked` on its preamble's parked fence, this
     * reverts the same, as {simulateAmountOut} does.
     * @param pair The address of the pair; it must be one the factory created.
     * @param tokenIn The address of the input token, one of the pair's two tokens.
     * @param amountIn The gross amount of input tokens of the swap.
     * @return plan_ The `kStar` to pass to {IUniPoolPairCore.swapWithHint}.
     */
    function previewSwapPlan(address pair, address tokenIn, uint128 amountIn) external returns (uint16 plan_);

    /**
     * @notice Runs the pair's preamble then its quote `quoteCall`, and reverts with the quote.
     * @dev The simulations' sandbox: the revert rolls the preamble back; callable by the quoter only.
     * @param pair The pair to settle and quote on, already checked against the factory by the caller.
     * @param quoteCall The pair quote's calldata.
     */
    function settleThenQuote(address pair, bytes calldata quoteCall) external;
}
