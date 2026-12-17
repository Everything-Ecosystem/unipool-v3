// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { SafeCast } from "@openzeppelin-contracts-5/utils/math/SafeCast.sol";
import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FeeParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    RepayParams,
    SwapParams
} from "../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../src/libraries/CryptoSwapMath.sol";
import { BPS, RAY, WAD } from "../src/libraries/UniPoolConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../src/libraries/UniPoolPairPriceEma.sol";

/**
 * @title LiveActions
 * @notice End-user actions against a live pair, one entry point per action kind, selected with `--sig`.
 * Every entry broadcasts as the caller, performs its own approvals and logs the outcome, so runs can be
 * chained. The caller must hold the tokens involved. Ticks are read on the pair's own grid: an action works on a
 * pair of any tick tier, and a tick offset counts ticks of that grid.
 */
contract LiveActions is Script {
    using SafeERC20 for IERC20;
    using FixedPointMathLib for uint256;

    /// @notice How far under the spot the journey's order rests, in bps of the spot price.
    uint256 internal constant JOURNEY_ORDER_DISTANCE_BPS = 2000;

    /// @notice How far past its lending price the journey's loan liquidates, in bps, before the pair's tick buffer.
    uint256 internal constant JOURNEY_LOAN_DISTANCE_BPS = 1000;

    /**
     * @notice Adds liquidity at the pair's mint-basis ratio ({IUniPoolPairViews.previewMintBasis}) and mints the LP
     * position to the caller. The quote is exact in its own block only: on a pool with outstanding borrows a
     * later-landing broadcast may be refused (`UniPoolPairMintNotProportional`) — re-run, or use the router.
     * @param pair The pair to act on.
     * @param amount0 The maximum token0 amount to add.
     * @param amount1 The maximum token1 amount to add.
     * @return liquidity_ The LP tokens minted.
     */
    function mintLiquidity(IUniPoolPair pair, uint128 amount0, uint128 amount1) external returns (uint256 liquidity_) {
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        vm.startBroadcast(msg.sender);
        (uint128 use0, uint128 use1) = _proportional(pair, amount0, amount1);
        token0.forceApprove(address(pair), use0);
        token1.forceApprove(address(pair), use1);
        liquidity_ = pair.mint(use0, use1, msg.sender, "");
        vm.stopBroadcast();
        console2.log("lp minted:", liquidity_);
    }

    /**
     * @notice Burns LP tokens and returns the underlying to the caller.
     * @param pair The pair to act on.
     * @param lpAmount The LP amount to burn.
     * @return amount0_ The token0 amount returned.
     * @return amount1_ The token1 amount returned.
     */
    function burnLiquidity(IUniPoolPair pair, uint256 lpAmount) external returns (uint128 amount0_, uint128 amount1_) {
        vm.startBroadcast(msg.sender);
        (amount0_, amount1_) = pair.burn(lpAmount, msg.sender);
        vm.stopBroadcast();
        console2.log("token0 returned:", amount0_);
        console2.log("token1 returned:", amount1_);
    }

    /**
     * @notice Swaps an exact input amount for the other token.
     * @param pair The pair to act on.
     * @param isToken0Out Whether token0 is the output token.
     * @param amountIn The exact input amount.
     * @param minAmountOut The minimum acceptable output, else reverts.
     */
    function swap(IUniPoolPair pair, bool isToken0Out, uint128 amountIn, uint128 minAmountOut) external {
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        IERC20 tokenIn = isToken0Out ? token1 : token0;
        vm.startBroadcast(msg.sender);
        tokenIn.forceApprove(address(pair), amountIn);
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: minAmountOut, isToken0Out: isToken0Out, to: msg.sender, callBackData: ""
            })
        );
        vm.stopBroadcast();
        console2.log("swapped in:", amountIn);
    }

    /**
     * @notice Supplies single-sided lending liquidity.
     * @param pair The pair to act on.
     * @param isToken0 Whether to supply token0.
     * @param amount The underlying amount to supply.
     * @return shares_ The supply shares minted.
     * @return amount_ The underlying actually pulled (`amount` quantized DOWN to the shares' exact image).
     */
    function lend(IUniPoolPair pair, bool isToken0, uint128 amount)
        external
        returns (uint128 shares_, uint128 amount_)
    {
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        vm.startBroadcast(msg.sender);
        (isToken0 ? token0 : token1).forceApprove(address(pair), amount);
        (shares_, amount_) = pair.lendAssets(isToken0, amount, address(0));
        vm.stopBroadcast();
        console2.log("supply shares minted:", shares_);
        console2.log("underlying actually supplied:", amount_);
    }

    /**
     * @notice Withdraws single-sided lending principal plus earned yield.
     * @param pair The pair to act on.
     * @param isToken0 Whether to withdraw token0.
     * @param shares The supply shares to redeem.
     * @return withdrawn_ The underlying paid out (principal + yield).
     * @return amount_ The principal removed from the position.
     */
    function unlend(IUniPoolPair pair, bool isToken0, uint128 shares)
        external
        returns (uint256 withdrawn_, uint128 amount_)
    {
        vm.startBroadcast(msg.sender);
        (withdrawn_, amount_) = pair.unlendShares(isToken0, shares, address(0));
        vm.stopBroadcast();
        console2.log("withdrawn:", withdrawn_);
        console2.log("principal debited:", amount_);
    }

    /**
     * @notice Borrows one token against the other as collateral.
     * @param pair The pair to act on.
     * @param isToken0 Whether to borrow token0.
     * @param amount The amount to borrow.
     * @param tickOffset The liquidation tick's distance past the lending tick plus the pair's buffer, at least 1.
     * @return loanId_ The created loan's id.
     * @return collateral_ The collateral pulled.
     * @return batch_ The loan's batch detail, which every later loan action on it takes.
     */
    function borrow(IUniPoolPair pair, bool isToken0, uint128 amount, int24 tickOffset)
        external
        returns (uint256 loanId_, uint128 collateral_, bytes memory batch_)
    {
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        IERC20 collateralToken = isToken0 ? token1 : token0;

        vm.startBroadcast(msg.sender);
        int24 liquidationTick = _lendingTick(pair, isToken0, 0) + pair.getTickBuffer() + tickOffset;

        collateralToken.forceApprove(address(pair), type(uint256).max);
        LoanId loanId;
        (loanId, collateral_, batch_) = pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: msg.sender,
                to: msg.sender,
                callbackData: ""
            })
        );
        collateralToken.forceApprove(address(pair), 0);
        vm.stopBroadcast();

        loanId_ = LoanId.unwrap(loanId);
        console2.log("loan id:", loanId_);
        console2.log("liquidation tick:", liquidationTick);
        console2.log("collateral pulled:", collateral_);
        console2.log("loan batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Repays a loan (fully when `amount` equals the borrowed amount).
     * @param pair The pair to act on.
     * @param loanId The loan id (from borrow).
     * @param amount The borrowed principal to pay back (interest is pulled on top).
     * @param batch The loan's batch detail (from borrow, or the last action on its batch).
     * @return success_ True if repaid, false if the loan was liquidated instead.
     * @return remainingAmount_ The remaining loan size.
     * @return batch_ The batch's detail after the repay.
     */
    function repay(IUniPoolPair pair, uint256 loanId, uint128 amount, bytes calldata batch)
        external
        returns (bool success_, uint256 remainingAmount_, bytes memory batch_)
    {
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        IERC20 borrowed = pair.getLoan(batch, LoanId.wrap(loanId)).isToken0 ? token0 : token1;

        vm.startBroadcast(msg.sender);
        // approve open-ended: the pull includes the accrued interest, unknowable exactly in advance
        borrowed.forceApprove(address(pair), type(uint256).max);
        (success_, remainingAmount_, batch_) = pair.repay(
            RepayParams({
                loanId: LoanId.wrap(loanId),
                amount: amount,
                to: address(0),
                deadline: uint40(block.timestamp + 1 hours),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );
        borrowed.forceApprove(address(pair), 0);
        vm.stopBroadcast();

        console2.log("repaid:", success_);
        console2.log("remaining:", remainingAmount_);
        console2.log("loan batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Opts an open loan's collateral into the lend budget.
     * @param pair The pair to act on.
     * @param loanId The loan id.
     * @param batch The loan's batch detail.
     * @return batch_ The batch's detail after the opt-in.
     */
    function lendCollateral(IUniPoolPair pair, uint256 loanId, bytes calldata batch)
        external
        returns (bytes memory batch_)
    {
        vm.startBroadcast(msg.sender);
        batch_ = pair.lendCollateral(LoanId.wrap(loanId), batch);
        vm.stopBroadcast();
        console2.log("collateral lent for loan:", loanId);
        console2.log("loan batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Opts an open loan's collateral out of the lend budget.
     * @param pair The pair to act on.
     * @param loanId The loan id.
     * @param batch The loan's batch detail.
     * @return batch_ The batch's detail after the opt-out.
     */
    function unlendCollateral(IUniPoolPair pair, uint256 loanId, bytes calldata batch)
        external
        returns (bytes memory batch_)
    {
        vm.startBroadcast(msg.sender);
        batch_ = pair.unlendCollateral(LoanId.wrap(loanId), batch);
        vm.stopBroadcast();
        console2.log("collateral unlent for loan:", loanId);
        console2.log("loan batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Places a limit order resting away from the current spot on the shared tick axis.
     * @param pair The pair to act on.
     * @param inputIsToken0 Whether the sold input is token0.
     * @param tickOffset The distance from the spot tick, at least 1: below it for token0 input, above for token1.
     * @param amount The input amount to rest.
     * @param wantsLent Whether the resting input joins the lend budget (earns yield).
     * @return orderId_ The created order's id.
     * @return inputAmount_ The input actually pulled and rested (`amount` on a non-lent order; on a LENT one
     * `amount` quantized DOWN to the minted shares' exact image).
     * @return batch_ The order's batch detail, which every later order action on it takes.
     */
    function placeOrder(IUniPoolPair pair, bool inputIsToken0, int24 tickOffset, uint128 amount, bool wantsLent)
        external
        returns (uint256 orderId_, uint128 inputAmount_, bytes memory batch_)
    {
        (IERC20 token0, IERC20 token1) = pair.getTokens();

        vm.startBroadcast(msg.sender);
        // the anti-crossed gate: token0 input rests below the raw spot tick, token1 input above it
        int24 current = _tickAtOrBelow(pair, _spot(pair, true, false));
        int24 tick = inputIsToken0 ? current - tickOffset : current + tickOffset;

        (inputIsToken0 ? token0 : token1).forceApprove(address(pair), amount);
        (orderId_, inputAmount_, batch_) = pair.placeOrder(inputIsToken0, tick, amount, wantsLent, address(0));
        vm.stopBroadcast();

        console2.log("order id:", orderId_);
        console2.log("order tick:", tick);
        console2.log("input actually rested:", inputAmount_);
        console2.log("order batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Cancels a resting order whole and pays its resting input back.
     * @param pair The pair to act on.
     * @param orderId The order id (from placeOrder).
     * @param batch The order's batch detail (from placeOrder, or the last action on its batch).
     * @return cancelled_ The resting input paid back this call.
     * @return batch_ The batch's detail after the cancel.
     */
    function cancelOrder(IUniPoolPair pair, uint256 orderId, bytes calldata batch)
        external
        returns (uint256 cancelled_, bytes memory batch_)
    {
        vm.startBroadcast(msg.sender);
        (cancelled_, batch_) = pair.cancelOrder(orderId, 0, false, address(0), batch);
        vm.stopBroadcast();
        console2.log("cancelled:", cancelled_);
        console2.log("order batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Collects the filled output of a (partially) filled order.
     * @param pair The pair to act on.
     * @param orderId The order id (from placeOrder).
     * @param batch The order's batch detail (from placeOrder, or the last action on its batch).
     * @return collected_ The output paid real.
     * @return claimed_ The output recorded as a claim (0 on the real path).
     * @return batch_ The batch's detail after the collect.
     */
    function collectOrder(IUniPoolPair pair, uint256 orderId, bytes calldata batch)
        external
        returns (uint256 collected_, uint256 claimed_, bytes memory batch_)
    {
        vm.startBroadcast(msg.sender);
        (collected_, claimed_, batch_) = pair.collectOrder(orderId, address(0), batch);
        vm.stopBroadcast();
        console2.log("collected:", collected_);
        console2.log("claimed:", claimed_);
        console2.log("order batch detail:");
        console2.logBytes(batch_);
    }

    /**
     * @notice Pokes the pair's standalone liquidation pass (permissionless, safe no-op when nothing is due).
     * @param pair The pair to act on.
     */
    function liquidate(IUniPoolPair pair) external {
        vm.startBroadcast(msg.sender);
        LiquidationResult memory result = pair.liquidate();
        vm.stopBroadcast();
        console2.log("liquidated token0 positions:", result.totalPositions0);
        console2.log("liquidated token1 positions:", result.totalPositions1);
    }

    /**
     * @notice Runs a full user flow with small fractions of the given budgets: add liquidity, lend, swap,
     * place an order, burn, withdraw, borrow, exercise collateral lending and repay, then a liquidation poke.
     * The placed order is left resting: cancel it with the standalone action. The mint leg is quoted like
     * {mintLiquidity}. The order and the loan sit at a price distance converted on the pair's grid, each sized within
     * what the pair admits at its tick.
     * @param pair The pair to act on.
     * @param amount0 The token0 budget the caller holds for the run.
     * @param amount1 The token1 budget the caller holds for the run.
     */
    function journey(IUniPoolPair pair, uint128 amount0, uint128 amount1) external {
        (IERC20 token0, IERC20 token1) = pair.getTokens();

        vm.startBroadcast(msg.sender);

        token0.forceApprove(address(pair), type(uint256).max);
        token1.forceApprove(address(pair), type(uint256).max);

        (uint128 use0, uint128 use1) = _proportional(pair, amount0 / 2, amount1 / 2);
        uint256 lp = pair.mint(use0, use1, msg.sender, "");
        console2.log("journey lp minted:", lp);

        (uint128 journeyShares,) = pair.lendAssets(true, amount0 / 8, address(0));
        console2.log("journey supply shares:", journeyShares);

        pair.swap(
            SwapParams({ amountIn: amount1 / 8, amountOut: 0, isToken0Out: true, to: msg.sender, callBackData: "" })
        );
        console2.log("journey swapped token1 in:", amount1 / 8);

        _journeyOrder(pair, amount0 / 8);

        // ORDER: before the loan, as the pair refuses a burn later in a transaction that booked debt, and a forge
        // script simulates its broadcasts as one
        {
            (uint128 out0, uint128 out1) = pair.burn(lp / 4, msg.sender);
            console2.log("journey burned for token0:", out0);
            console2.log("journey burned for token1:", out1);
        }

        // ORDER: before the token0 loan, as the pair refuses a token0 unlend later in a transaction that booked token0
        // debt, as it refuses the burn
        (, uint128 journeyHeld,) = pair.getSupplyPosition(msg.sender, true);
        (uint256 journeyUnlent,) = pair.unlendShares(true, journeyHeld / 2, address(0));
        console2.log("journey unlent:", journeyUnlent);

        _journeyLoan(pair, amount0 / 16);

        pair.liquidate();

        token0.forceApprove(address(pair), 0);
        token1.forceApprove(address(pair), 0);
        vm.stopBroadcast();
    }

    /// @notice The journey's order leg: a lent token0 order resting `JOURNEY_ORDER_DISTANCE_BPS` under the spot.
    /// @param pair The pair to act on.
    /// @param budget The most token0 to rest.
    function _journeyOrder(IUniPoolPair pair, uint128 budget) private {
        int24 tick = _tickAtOrBelow(pair, _spot(pair, true, false).fullMulDiv(BPS - JOURNEY_ORDER_DISTANCE_BPS, BPS));
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(tick, true);
        // half of what the pair's own gate admits at the tick: a tick of a fine grid backs a thin slice of the
        // curve, and the capacity moves before the broadcast lands
        uint256 amount = FixedPointMathLib.min(budget, FixedPointMathLib.min(onTick, inRange) / 2);
        (uint256 orderId,,) = pair.placeOrder(true, tick, SafeCast.toUint128(amount), true, address(0));
        console2.log("journey order id (left resting):", orderId);
        console2.log("journey order tick:", tick);
    }

    /// @notice The journey's loan leg: borrow token0 `JOURNEY_LOAN_DISTANCE_BPS` past the lending price, exercise
    /// collateral lending both ways, repay in full.
    /// @param pair The pair to act on.
    /// @param budget The most token0 to borrow.
    function _journeyLoan(IUniPoolPair pair, uint128 budget) private {
        // one tick past the distance: the borrow gate is strict, and on a coarse grid the distance can round to none
        int24 liquidationTick = _lendingTick(pair, true, JOURNEY_LOAN_DISTANCE_BPS) + pair.getTickBuffer() + 1;
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(liquidationTick, true);
        // half of what the pair's own gate admits at the tick, as for the order
        uint128 amount = SafeCast.toUint128(FixedPointMathLib.min(budget, FixedPointMathLib.min(onTick, inRange) / 2));
        (LoanId loanId, uint128 collateral, bytes memory batch) = pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: msg.sender,
                to: msg.sender,
                callbackData: ""
            })
        );
        console2.log("journey loan id:", LoanId.unwrap(loanId));
        console2.log("journey liquidation tick:", liquidationTick);
        console2.log("journey collateral:", collateral);

        batch = pair.lendCollateral(loanId, batch);
        batch = pair.unlendCollateral(loanId, batch);

        (bool success,,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(block.timestamp + 1 hours),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );
        console2.log("journey repaid:", success);
    }

    /// @notice The largest deposit within both budgets on the pair's previewed mint-basis ratio (the gate tolerates a
    /// wei of skew).
    /// @param pair The pair to read.
    /// @param amount0 The maximum token0 amount.
    /// @param amount1 The maximum token1 amount.
    /// @return use0_ The token0 amount to deposit.
    /// @return use1_ The token1 amount to deposit.
    function _proportional(IUniPoolPair pair, uint128 amount0, uint128 amount1)
        private
        view
        returns (uint128 use0_, uint128 use1_)
    {
        (uint256 basis0, uint256 basis1) = pair.previewMintBasis();
        use0_ = amount0;
        // round down: stays inside the gate's one-wei tolerance
        use1_ = uint128(uint256(use0_).fullMulDiv(basis1, basis0));
        if (use1_ > amount1) {
            use1_ = amount1;
            use0_ = uint128(uint256(use1_).fullMulDiv(basis0, basis1));
        }
    }

    /// @notice The pair's marginal spot on its previewed reserves (WAD, coin0 per coin1 on the normalized value axis):
    /// `get_p` scaled back by the price scale ({UniPoolPairPriceEma._spotFromGetP}).
    /// @param pair The pair to read.
    /// @param cachedD True for the cached `D` the order gate prices on, false for the fresh solve of the borrow gate.
    /// @param roundUp Whether to round the spot up.
    /// @return spot_ The spot.
    function _spot(IUniPoolPair pair, bool cachedD, bool roundUp) private view returns (uint256 spot_) {
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 d, uint256 x0, uint256 x1) = _curve(pair);
        if (!cachedD) d = CryptoSwapMath._getD(ann, gamma, x0, x1);
        spot_ = PriceEma._spotFromGetP(CryptoSwapMath._getP(ann, gamma, x0, x1, d), priceScale, roundUp);
    }

    /// @notice The pair's curve parameters and its previewed reserves as the curve's value balances.
    /// @param pair The pair to read.
    /// @return ann_ The pre-scaled amplification, ramp-interpolated.
    /// @return gamma_ The gamma (WAD), ramp-interpolated.
    /// @return priceScale_ The price scale (WAD).
    /// @return d_ The cached invariant `D`.
    /// @return x0_ The previewed token0 reserve in value units.
    /// @return x1_ The previewed token1 reserve in value units, at the price scale.
    function _curve(IUniPoolPair pair)
        private
        view
        returns (uint256 ann_, uint256 gamma_, uint256 priceScale_, uint256 d_, uint256 x0_, uint256 x1_)
    {
        uint256 precision0;
        uint256 precision1;
        (ann_, gamma_, priceScale_, d_, precision0, precision1) = pair.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pair.previewReserves();
        x0_ = reserve0 * precision0;
        x1_ = (reserve1 * precision1).fullMulDiv(priceScale_, WAD);
    }

    /// @param pair The pair whose grid converts the price.
    /// @param price The price on the order grids' shared coin0/coin1 axis (WAD).
    /// @return tick_ The highest tick priced at or below `price`.
    function _tickAtOrBelow(IUniPoolPair pair, uint256 price) private view returns (int24 tick_) {
        tick_ = pair.calcTickAtPrice(price, RAY, RAY, false);
    }

    /// @notice The tick the pair's borrow gate reads `distanceBps` past its lending price: the protocol-favouring pick
    /// of the advanced band and the live spot, on the accrued multiplier ({UniPoolPairBorrow._borrowGate}).
    /// @param pair The pair to read.
    /// @param isToken0 Whether token0 is the borrowed side.
    /// @param distanceBps The price distance past the lending price, in bps; zero reads the lending tick itself.
    /// @return tick_ The tick, rounded up as the gate rounds.
    function _lendingTick(IUniPoolPair pair, bool isToken0, uint256 distanceBps) private view returns (int24 tick_) {
        (,, FeeParams memory fees) = pair.getReservesAndFees();
        // the gate rounds the live spot toward the higher loan price: up for a token1 loan, down for a token0 one
        uint256 price =
            PriceEma._lendingPriceCore(_spot(pair, false, !isToken0), fees.priceBuy, fees.priceSell, isToken0, false);
        uint256 multiplier = isToken0
            ? pair.previewInterestMultiplier0(block.timestamp)
            : pair.previewInterestMultiplier1(block.timestamp);
        tick_ = pair.calcTickAtPrice(price.fullMulDivUp(BPS + distanceBps, BPS), multiplier, RAY, true);
    }
}
