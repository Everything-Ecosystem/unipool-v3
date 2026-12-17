// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";

/**
 * @title UniPool Pair Views Interface
 * @notice The pair's view surface, served through the pair's fallback by the {UniPoolPairViews}
 * satellite; joined with {IUniPoolPairCore} by {IUniPoolPair}.
 */
interface IUniPoolPairViews is IERC165 {
    /**
     * @notice EIP712 typehash of a signed {Delegation}: the signer's account, then the struct's fields (the
     * referenced {Action} type appended, per EIP712).
     * @return typehash_ The EIP712 {IUniPoolPairCore.executeFor} typehash.
     */
    function DELEGATION_TYPEHASH() external pure returns (bytes32 typehash_);

    /**
     * @notice EIP712 typehash of one {Action} of a {Delegation}.
     * @return typehash_ The EIP712 {Action} typehash.
     */
    function ACTION_TYPEHASH() external pure returns (bytes32 typehash_);

    /**
     * @notice One word of an owner's delegation nonce bitmap: bit `nonce & 0xff` of word `nonce >> 8` is set once
     * that nonce was consumed or invalidated.
     * @param owner The signer.
     * @param wordPos The word (`nonce >> 8`).
     * @return bitmap_ The word's used/invalidated bits.
     */
    function getNonceBitmap(address owner, uint256 wordPos) external view returns (uint256 bitmap_);

    /**
     * @notice Gets the address of the factory that created this pool.
     * @return factory_ Address of the UniPool factory.
     */
    function getFactory() external view returns (IUniPoolFactory factory_);

    /**
     * @notice Gets the pair's borrow-capacity model.
     * @return capacityModel_ The capacity model contract (borrow + lent-order legs).
     */
    function getCapacityModel() external view returns (ICapacityModel capacityModel_);

    /**
     * @notice Gets the address of the protocol fee collector.
     * @return feeCollector_ Address of the fee collector.
     */
    function getFeeCollector() external view returns (address feeCollector_);

    /**
     * @notice Gets both token0 and token1 addresses.
     * @return token0_ The token0 address.
     * @return token1_ The token1 address.
     */
    function getTokens() external view returns (IERC20 token0_, IERC20 token1_);

    /**
     * @notice Gets the value of the swap fee.
     * @return lpSwapFeePips_ Swap fee in pips going to liquidity providers.
     * @return protocolSwapFeePips_ Swap fee in pips going to the pool.
     * @return burnFeePips_ Fee in pips retained in reserves when burning liquidity.
     */
    function getFeesPips()
        external
        view
        returns (uint24 lpSwapFeePips_, uint24 protocolSwapFeePips_, uint24 burnFeePips_);

    /**
     * @notice Gets the realized protocol fee each side needs before mint and burn pay it out.
     * @return protocolFeeThreshold0_ The token0 threshold (raw token units); 0 pays any non-zero amount.
     * @return protocolFeeThreshold1_ The token1 threshold (raw token units); 0 pays any non-zero amount.
     */
    function getProtocolFeeThresholds()
        external
        view
        returns (uint256 protocolFeeThreshold0_, uint256 protocolFeeThreshold1_);

    /**
     * @notice Gets the dynamic-fee parameters (Curve V2 `out_fee` / `fee_gamma`; `swapFeeGamma_ == 0` means the
     * dynamic fee is disabled and the LP fee is the static `lpSwapFeePips`).
     * @return lpSwapOutFeePips_ The LP fee bound at deep pool imbalance in pips.
     * @return swapFeeGamma_ The dynamic-fee `fee_gamma` (WAD); LARGER is flatter, towards `mid_fee`.
     */
    function getDynamicFeeParams() external view returns (uint24 lpSwapOutFeePips_, uint64 swapFeeGamma_);

    /**
     * @notice Gets the per-lend-status maker-fee split (the share of a filled order's LP fee at the static mid rate
     * redirected to its maker; the LP reserve keeps the rest).
     * @return makerFeeLentPips_ The share for filled lent (yield-earning) orders in pips.
     * @return makerFeeNonLentPips_ The share for filled non-lent orders in pips.
     */
    function getMakerFeesPips() external view returns (uint24 makerFeeLentPips_, uint24 makerFeeNonLentPips_);

    /**
     * @notice Gets the utilization swap-fee surcharge parameters.
     * @return utilizationFeeMaxPips_ The LP surcharge at full depletion of the out-side pricing reserve in pips
     * (0 = disabled).
     * @return utilizationKinkBps_ The out-side borrow utilization where the surcharge ramp starts.
     */
    function getUtilizationFee() external view returns (uint24 utilizationFeeMaxPips_, uint16 utilizationKinkBps_);

    /**
     * @notice Gets the loan fees for each token side loans.
     * @return protocolLoanFee0_ The value, in pips, for the fees on new token0 loans.
     * @return protocolLoanFee1_ The value, in pips, for the fees on new token1 loans.
     */
    function getProtocolLoanFeesPips() external view returns (uint24 protocolLoanFee0_, uint24 protocolLoanFee1_);

    /**
     * @notice Gets the accumulated pool fees for token 0 and token 1.
     * @dev These fees are transferred to the `feeCollector` during mint and burn operations and by the standalone
     * {IUniPoolPairCore.distributeProtocolFees}; each transfer pays the REALIZED slice only and leaves the cut
     * booked on outstanding-but-unpaid interest accumulated. This is the GROSS pot: it includes that cut, whose
     * cash has not arrived — the distributable slice is {getRealizedFeeReserve}.
     * @return protocolFeeToken0_ The fees for token 0.
     * @return protocolFeeToken1_ The fees for token 1.
     */
    function getAccumulatedProtocolFees() external view returns (uint256 protocolFeeToken0_, uint256 protocolFeeToken1_);

    /**
     * @notice Gets one side's physically-present, distributable protocol-fee reserve: the accumulated pot netted
     * of the fee cut booked on outstanding-but-unpaid interest.
     * @dev What a fee distribution can actually pay out right now — the tracked booked-but-uncashed cut netted out,
     * the same basis `distributeProtocolFees` uses; {getAccumulatedProtocolFees} is the gross (phantom-inclusive) pot.
     * @param isToken0 Whether to read the token0 side (true) or the token1 side (false).
     * @return reserved_ The side's realized (distributable) fee reserve.
     */
    function getRealizedFeeReserve(bool isToken0) external view returns (uint256 reserved_);

    /// @notice Ownerless surplus of one side on the committed ledger, and the slice nobody is owed, a skim may take.
    /// @param isToken0 Whether to value the token0 side.
    /// @return ownerless_ Backing plus receivable minus every claim on the side, signed.
    /// @return skimmable_ `min(ownerless_, the escrow exit base − the prepaid credit)`, 0 when not positive; the skim
    /// re-reads it after its preamble and refuses while a side is parked or mid-flash.
    function getRoundingSurplus(bool isToken0) external view returns (int256 ownerless_, uint256 skimmable_);

    /**
     * @notice Gets the parameters for the interest rate model.
     * @return paramsToken0_ The parameters of the interest rate model for token 0.
     * @return paramsToken1_ The parameters of the interest rate model for token 1.
     */
    function getInterestParams()
        external
        view
        returns (InterestParams memory paramsToken0_, InterestParams memory paramsToken1_);

    /**
     * @notice Gets one token side's shared lend-budget factor.
     * @param isToken0 Whether to read the token0 side.
     * @return lendFactorBps_ The factor: the shared lendable budget caps at `lendFactorBps·pricingReserve/BPS`.
     */
    function getLendFactor(bool isToken0) external view returns (uint32 lendFactorBps_);

    /**
     * @notice Gets the borrowable fraction of the lent escrow (the lent bucket of the two-bucket borrow cap).
     * @return lendBorrowBps_ The lent escrow's borrowable fraction in basis points.
     */
    function getLendBorrowBps() external view returns (uint16 lendBorrowBps_);

    /**
     * @notice Gets the STORED interest multiplier for token0 loans — as of the last {updateState}, not projected
     * to now; the live value is {previewInterestMultiplier0} at `block.timestamp`.
     * @return multiplier0_ The stored token0 interest multiplier, in RAY (1e27).
     */
    function getInterestMultiplier0() external view returns (uint256 multiplier0_);

    /**
     * @notice Gets the STORED interest multiplier for token1 loans — as of the last {updateState}, not projected
     * to now; the live value is {previewInterestMultiplier1} at `block.timestamp`.
     * @return multiplier1_ The stored token1 interest multiplier, in RAY (1e27).
     */
    function getInterestMultiplier1() external view returns (uint256 multiplier1_);

    /**
     * @notice Previews the interest multiplier for token0 at a given timestamp, accounting for interests since the
     * last state update.
     * @param timestamp Future timestamp to preview interest at.
     * @return multiplier0_ Previewed interest multiplier for token0.
     */
    function previewInterestMultiplier0(uint256 timestamp) external view returns (uint256 multiplier0_);

    /**
     * @notice Previews the interest multiplier for token1 at a given timestamp, account for interests since the last
     * state update.
     * @param timestamp Future timestamp to preview interest at.
     * @return multiplier1_ Previewed interest multiplier for token1.
     */
    function previewInterestMultiplier1(uint256 timestamp) external view returns (uint256 multiplier1_);

    /**
     * @notice Calculates the current variable interest rate for token0: utilization is
     * `(totalBorrowed + max(frontedYield, 0)) / sideCap` — the outstanding front is priced like debt, the prepaid
     * credit is not.
     * @return rate0_ Current interest rate for token0 in RAY (1e27).
     */
    function calcVariableInterestRate0() external view returns (uint256 rate0_);

    /**
     * @notice Calculates the current variable interest rate for token1 (same utilization as
     * {calcVariableInterestRate0}).
     * @return rate1_ Current interest rate for token1 in RAY (1e27).
     */
    function calcVariableInterestRate1() external view returns (uint256 rate1_);

    /**
     * @notice Gets each token's supply index `L` at the timestamp of the last state update.
     * @dev The LEDGER index for share <-> underlying valuation only — {calcPriceAtTick}/{calcTickAtPrice} ignore it.
     * Ordered by the token whose shares each values, not by loan side as {previewYieldAccumulator} is: the committed
     * twin of `previewYieldAccumulator(true)` is `yieldAcc1_`, and of `previewYieldAccumulator(false)` `yieldAcc0_`.
     * @return yieldAcc0_ Token0's supply index `L` (the ledger index for token0-side shares).
     * @return yieldAcc1_ Token1's supply index `L` (the ledger index for token1-side shares).
     */
    function getLastYieldAccumulator() external view returns (uint256 yieldAcc0_, uint256 yieldAcc1_);

    /**
     * @notice Previews the collateral side's supply index `L` for a loan side.
     * @dev The LEDGER index (share valuation), NOT the tick-price `Y`: the tick price is pinned interest-only
     * (`Y == RAY`), so this no longer affects liquidation prices.
     * @param isToken0 Whether to preview the collateral supply index for token0 loans (token1's `L`) or token1 loans.
     * @return yieldAcc_ The collateral-side supply index `L` projected to `block.timestamp` — the value the next
     * state update commits and an exit in this block prices at. The committed one is the OTHER token's return of
     * {getLastYieldAccumulator}: `yieldAcc1_` for `isToken0`, `yieldAcc0_` otherwise.
     */
    function previewYieldAccumulator(bool isToken0) external view returns (uint256 yieldAcc_);

    /**
     * @notice Gets the timestamp of the last state update (see {updateState}).
     * @return timestamp_ The timestamp when the state was last updated.
     */
    function getLastUpdateTimestamp() external view returns (uint64 timestamp_);

    /**
     * @notice Gets the maximum ratio of all liquidity that can be borrowed.
     * @return borrowLimitBps_ Maximum ratio in basis points.
     */
    function getBorrowLimitBps() external view returns (uint16 borrowLimitBps_);

    /**
     * @notice Gets the liquidation penalty.
     * @return penaltyBps_ Liquidation penalty in basis points.
     */
    function getLiquidationPenaltyBps() external view returns (uint16 penaltyBps_);

    /**
     * @notice Gets the ratio of how much of the liquidity available on a single tick and tick range can be borrowed.
     * @dev This can be greater than 100%.
     * @return maxBorrowPerTickBps_ Maximum borrowable ratio per tick in basis points.
     * @return maxBorrowPerTickRangeBps_ Maximum borrowable ratio per tick range in basis points.
     */
    function getMaxBorrowPerTickAndRange()
        external
        view
        returns (uint32 maxBorrowPerTickBps_, uint32 maxBorrowPerTickRangeBps_);

    /**
     * @notice Gets the minimum tick gap required between the current tick and the liquidation tick.
     * @return tickBuffer_ The tick buffer value.
     */
    function getTickBuffer() external view returns (int16 tickBuffer_);

    /**
     * @notice Gets one side's TOTAL borrow capacity: the two-bucket cap
     * `borrowLimitBps·pricingReserve/BPS + lendBorrowBps·min(lentOrderTotal + lentCollatTotal + supplyBalance,
     * lendFactorBps·pricingReserve/BPS)/BPS` (the lent total counted up to the lend budget), floored, on the ledger
     * the borrow preamble leaves behind.
     * @dev `totalBorrowed` can legitimately exceed this (escrow or reserve left while debt stayed). This is a CAP, not
     * headroom: the borrow gate subtracts `totalBorrowed + max(frontedYield, 0)` — the FRONT included — and
     * neither term is exposed projected, so the headroom is not composable from here. Read {getAvailableBorrow}:
     * it applies this same side gate and returns the size `borrow`'s capacity gates accept.
     * @param isToken0 Whether to read the token0 side.
     * @return cap_ The side's total borrow capacity.
     */
    function getSideCap(bool isToken0) external view returns (uint256 cap_);

    /**
     * @notice Max raw lent principal the capacity gate alone lets exit one side now, on the exit preamble's ledger.
     * @dev Past the lend budget a unit costs its worst-case fronted yield, within it `lendBorrowBps` on top.
     * Zero after a borrow or a loan move of this token earlier in the transaction while `lendBorrowBps` is nonzero.
     * @param isToken0 Whether to read the token0 side.
     * @return maxPrincipal_ That principal: 0 over the cap, `type(uint256).max` when no exit can breach it.
     */
    function getLentExitCapacity(bool isToken0) external view returns (uint256 maxPrincipal_);

    /**
     * @notice The largest deposit `lendAssets` admits on one token side right now, less under one share price: the
     * shared lend budget's headroom (`lendFactorBps · pricingReserve / BPS` less order escrow, lent collateral and
     * supply), on the ledger the deposit's own preamble leaves behind.
     * @dev ERC-4626 `maxDeposit` for the supply side, which may understate: the door charges the budget the
     * deposit's floored share image, not the amount it pulls. 0 while that preamble would leave EITHER side parked
     * (the admission fence) or while the lend factor is zero. Ignores the pause mask: while `PAUSE_LEND_ASSETS` is set
     * the door refuses every deposit, so a 4626 facade must return 0 then ({getPausedMask}).
     * @param isToken0 Whether to read the token0 side.
     * @return assets_ The max underlying depositable right now.
     */
    function getMaxLendAssets(bool isToken0) external view returns (uint128 assets_);

    /**
     * @notice The largest share burn `unlendShares` accepts from `supplier` on one token side right now.
     * @dev ERC-4626 `maxRedeem` for the supply side; OpenZeppelin's default `maxRedeem == balanceOf(owner)` would
     * be a LIE here, because both exits are gated. Evaluates BOTH exit gates — the front admission and the
     * two-bucket capacity gate — on the post-debit ledger, through the same principal ceil the exit applies:
     * `shares_` is admitted and `shares_ + 1` is refused, by construction rather than by margin (inside a flash of
     * this token an admitted burn can still revert in the token's transfer). The asset door is keyed the other way
     * (it CEILS the burn) and is sized by {getMaxUnlendAssets}, which this does NOT bound:
     * `toUnderlying(shares_, L)` is a LOWER bound on it, not the answer. Priced on the PROJECTED ledger — the
     * accrual AND the exit's own tick-budgeted cascade, in the door's order — so no same-block `updateState` /
     * `liquidateUntilStable` is needed for the quote to be the figure the gate applies. Zero after a borrow or a loan
     * move of this token earlier in the transaction while `lendBorrowBps` is nonzero, where the door refuses every
     * burn. Ignores the pause mask: while
     * `PAUSE_UNLEND_SHARES` is set the door refuses every burn, so a 4626 facade must return 0 then ({getPausedMask}).
     * @param supplier The supply position's owner.
     * @param isToken0 Whether to read the token0 side.
     * @return shares_ The max supply shares redeemable right now (0 when the side can deliver none).
     */
    function getMaxUnlendShares(address supplier, bool isToken0) external view returns (uint128 shares_);

    /**
     * @notice The largest withdrawal `unlendAssets` accepts from `supplier` on one token side right now.
     * @dev ERC-4626 `maxWithdraw` for the supply side, and NOT `convertToAssets(getMaxUnlendShares(...))`: the two
     * doors are different operations. `unlendShares(s)` burns `s` and must pay `toUnderlying(s, L)`;
     * `unlendAssets(a)` pays `a` and burns `ceil(a·RAY/L)` — the same burn demands LESS cash here, so the
     * converted share quote is a LOWER BOUND on this one, and shipping it as `maxWithdraw` strands the difference
     * with no revert and no alarm.
     * `assets_` is admitted and `assets_ + 1` is refused, on the same projected ledger as {getMaxUnlendShares}, and
     * zero where it is.
     * Ignores the pause mask: while `PAUSE_UNLEND_ASSETS` is set the door refuses every withdrawal, so a 4626 facade
     * must return 0 then ({getPausedMask}).
     * @param supplier The supply position's owner.
     * @param isToken0 Whether to read the token0 side.
     * @return assets_ The max underlying withdrawable right now (0 when the side can deliver none).
     */
    function getMaxUnlendAssets(address supplier, bool isToken0) external view returns (uint128 assets_);

    /**
     * @notice Previews the amount currently borrowable at a liquidation tick and over its containing tick range.
     * @dev Priced on the ledger `borrow`'s own preamble leaves behind — the accrual, the advanced price band and
     * the bounded liquidation cascade are all modelled — and clamped by the SIDE gate the same call applies, so
     * `min` of the two legs is the size the capacity gates accept, not an upper bound with three checks still to clear.
     * A liquidation cascade left standing moves both legs: measured 1.64x on a 120-day backlog, in the
     * over-quoting direction. Both legs read zero at or below `borrow`'s own TICK-VALIDITY frontier (the STRICT
     * lending price plus `tickBuffer`), where the call reverts {UniPoolPairInvalidTick} before any capacity is
     * consulted — so a tick under that frontier answers zero here instead of reverting on the range domain check.
     * `borrow` additionally refuses outright while the cascade is `parked`, and while its pause bit is set
     * (`PAUSE_BORROW` / `PAUSE_BORROW_MULTIPLE`): this quote models neither, so read {getPausedMask} alongside it.
     * Nor does it model the borrow-cost floor ({UniPoolPairBorrowCostBelowSwap}, {UniPoolPairInvalidAmount} once
     * the amount reaches the pricing reserve) or the collateral fold-domain guard
     * ({UniPoolPairCollateralReserveOverflow}).
     * @param tick The tick number for the liquidation price.
     * @param isToken0 Whether token0 would be borrowed.
     * @return availableOnTick_ The max borrowable at `tick`.
     * @return availableInRange_ The max borrowable over the containing range.
     */
    function getAvailableBorrow(int24 tick, bool isToken0)
        external
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_);

    /**
     * @notice Previews the LENT limit-order principal currently placeable at an execution tick and over its
     * containing tick range.
     * @dev Priced on the ledger `placeOrder`'s own preamble leaves behind, and clamped by the GLOBAL lend-budget
     * admission the same call applies — the all-or-nothing gate the tick capacity model never sees, and the one a
     * caller cannot recover from a per-tick figure. The tick leg reads zero where `placeOrder` reverts
     * {UniPoolPairOrderWouldCross} (`B` at or past the post-preamble raw spot); the range leg still prices the
     * whole containing range. Both legs read zero when the gate admits nothing — a zero factor blocks LENT
     * placement outright, and is read before the cascade preview and any spot solve, so the zeroes come back on
     * an unpriceable curve too. NON-LENT placement is never gated and never previewed here.
     * A LENT placement additionally refuses outright while the cascade is `parked` or `PAUSE_PLACE_ORDER` is set —
     * fences this quote does not model ({getPausedMask}). With a nonzero factor, reverts {UniPoolPairInvalidTick}
     * outside the grid's `[minTick, maxTick)` ({getTickGrid}) — the one tick domain `placeOrder` enforces (the
     * zero-factor short-circuit above returns before the tick is resolved).
     * @param tick The execution tick the order would rest at, in the grid's `[minTick, maxTick)`.
     * @param inputIsToken0 Whether the maker input (sold) token is token0.
     * @return availableOnTick_ The lent principal placeable at `tick`; zero on a tick traversed at the spot.
     * @return availableInRange_ The lent principal placeable over the containing range.
     */
    function getAvailableLentOrder(int24 tick, bool inputIsToken0)
        external
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_);

    /// @notice One side's SIGNED net interest position: positive = cash the collective liquidity advanced to pay
    /// exits their grown value before borrowers repaid (a phantom addition to `totalBorrowed`); negative = cash
    /// held for future claims — borrower-prepaid interest and mint wedge-share cash (never added to capacity terms).
    /// @param isToken0 Whether to read the token0 side (true) or token1 (false).
    /// @return frontedYield_ The side's signed front ledger.
    function getFrontedYield(bool isToken0) external view returns (int128 frontedYield_);

    /// @notice One side's surplus advance: growth lent exits paid out of the backing surplus past their booking.
    /// @param isToken0 Whether to read the token0 side (true) or token1 (false).
    /// @return surplusAdvance_ The side's surplus advance.
    function getSurplusAdvance(bool isToken0) external view returns (uint128 surplusAdvance_);

    /**
     * @notice Gets the swap price spread tolerance.
     * @return toleranceBps_ Spread tolerance in basis points.
     */
    function getSwapPriceToleranceBps() external view returns (uint16 toleranceBps_);

    /**
     * @notice Gets the pair's `A`/`gamma` ramp state.
     * @return initialAnn_ The `ann` value the current (or most recent) ramp started from.
     * @return initialGamma_ The `gamma` value the current (or most recent) ramp started from.
     * @return futureAnn_ The `ann` value the ramp is moving toward (the resting value once complete).
     * @return futureGamma_ The `gamma` value the ramp is moving toward (the resting value once complete).
     * @return initialAGammaTime_ The timestamp the current (or most recent) ramp started at.
     * @return futureAGammaTime_ The timestamp the ramp completes at, doubling as the ramp re-baseline debt: `0`
     * means discharged; nonzero relaxes the virtual-price non-decrease gate, and every ramp start sets it, even one
     * that leaves `(ann, gamma)` unchanged, while a stop opens none. No ramp is active once it is at or below
     * `block.timestamp`.
     */
    function getAGammaRampState()
        external
        view
        returns (
            uint64 initialAnn_,
            uint64 initialGamma_,
            uint64 futureAnn_,
            uint64 futureGamma_,
            uint64 initialAGammaTime_,
            uint64 futureAGammaTime_
        );

    /**
     * @notice Gets the Curve V2 pricing-curve parameters and cached state.
     * @return ann_ The pre-scaled amplification `A·N^N·A_MULTIPLIER`, ramp-interpolated at call time.
     * @return gamma_ The gamma (WAD), ramp-interpolated at call time.
     * @return priceScale_ The price scale: coin0 per coin1 (WAD), the transformed-balance scale `x1 = value1 ·
     * priceScale / WAD`; seeded at the first mint as `value0 · WAD / value1`, re-centered by repeg toward the oracle.
     * @return invariantD_ The invariant `D` for the current reserves (WAD value unit): the cached checkpoint only
     * while its `(ann, gamma)` stamp matches, re-solved from the current reserves otherwise
     * ({IUniPoolPairCore.ReserveSync} always carries the cached one).
     * @return precision0_ `10^(18 - decimals0)` for token0.
     * @return precision1_ `10^(18 - decimals1)` for token1.
     */
    function getCurveParams()
        external
        view
        returns (
            uint64 ann_,
            uint64 gamma_,
            uint256 priceScale_,
            uint256 invariantD_,
            uint64 precision0_,
            uint64 precision1_
        );

    /**
     * @notice Classifies the committed reserves against the curve's priceable domain.
     * @return status_ 0 when priced, 1 when out of ratio (relative geometry), 2 when out of bounds (absolute scale).
     */
    function getCurveStatus() external view returns (uint8 status_);

    /**
     * @notice Gets the Curve V2 repeg-oracle state (initialized at the first mint; zeros before).
     * @return priceOracle_ The internal repeg oracle: the `maTime` EMA of `lastPrices_` (coin0 per coin1, WAD) that
     * the price scale chases.
     * @return lastPrices_ The stored post-trade marginal spot, `get_p · priceScale / WAD` on the post-trade
     * normalized balances (coin0 per coin1, WAD), at the `priceScale` the trade executed under: after a repeg in the
     * same call it stays on the pre-repeg scale, so it can differ from the current curve's spot. After a liquidation,
     * the post-seizure spot the commit re-anchored it to.
     * @return priceTimestamp_ The timestamp anchoring the oracle EMA's pending window.
     * @return xcpProfit_ The cumulative LP profit tracker (WAD; 1e18 == break-even).
     * @return virtualPrice_ The LP virtual price checkpoint (WAD).
     */
    function getOracleState()
        external
        view
        returns (
            uint256 priceOracle_,
            uint256 lastPrices_,
            uint64 priceTimestamp_,
            uint256 xcpProfit_,
            uint256 virtualPrice_
        );

    /**
     * @notice Gets the Curve V2 repeg parameters.
     * @return allowedExtraProfit_ The repeg buffer (WAD): profit reserved for LPs before a repeg may consume it.
     * @return adjustmentStep_ The minimum fractional step `price_scale` moves toward the oracle on a repeg (WAD).
     * @return maTime_ The price-oracle EMA time constant (seconds).
     */
    function getRepegParams() external view returns (uint64 allowedExtraProfit_, uint64 adjustmentStep_, uint64 maTime_);

    /**
     * @notice Prices the available repeg step: gate status, the LP cost if forced, the minimal one-sided donation.
     * @dev A donation shown commits and one wei less does not; `type(uint128).max` means no amount of that token alone
     * commits, except where it errs toward refusal: behind a due backlog its fold check counts the seized collateral
     * twice, on-chain it reads a park an earlier walk of the transaction recorded, which `liquidate` does not clear,
     * and a step that leaves the curve's domain at the undonated reserves reads as no step, though a donation of the
     * lighter token can bring it back into the domain and commit it.
     * @return repegAvailable_ Whether a candidate step exists and no side is parked (`forceRepeg` would commit it).
     * @return priceScaleCandidate_ The scale a repeg would commit to right now (0 if unavailable).
     * @return virtualPriceCandidate_ The virtual price at the candidate scale (0 if unavailable).
     * @return profitGatePassed_ Whether the block's step is open and the candidate clears the profit gate undonated.
     * @return valueLostIfForced_ The LP value `forceRepeg` would burn right now (0 if unavailable or profitable).
     * @return donationRequired0_ The minimal token0-only donation that commits; `type(uint128).max` if none found.
     * @return donationRequired1_ The minimal token1-only donation that commits; `type(uint128).max` if none found.
     */
    function previewRepeg()
        external
        view
        returns (
            bool repegAvailable_,
            uint256 priceScaleCandidate_,
            uint256 virtualPriceCandidate_,
            bool profitGatePassed_,
            uint256 valueLostIfForced_,
            uint256 donationRequired0_,
            uint256 donationRequired1_
        );

    /**
     * @notice Gets the lending price-band linear decay window.
     * @return priceDecay_ The decay window in seconds.
     */
    function getPriceDecay() external view returns (uint64 priceDecay_);

    /**
     * @notice Gets the lending oracle's price band anchors. SPOT-SPACE BAND: the anchors bracket the TRUE marginal
     * spot in the curve's own orientation (`get_p · priceScale`: token1 priced in token0, the same axis as
     * `priceScale`/`lastPrices`) on the NORMALIZED value axis (WAD; `value = reserve · 10^(18 − decimals)`, so the
     * same number means the same economic price on every decimal layout) — derived from the Curve V2 `get_p`, NOT a
     * balance ratio (they coincide only at the peg). A token1 loan prices on this axis directly, a token0 loan on
     * its WAD reciprocal ({UniPoolPairPriceEma._lendingPriceCore}); the lending consumers read the anchors directly
     * (no reserve reconstruction).
     * @dev Calculation: both anchors seed at the first mint as `get_p · priceScale / WAD`; on each state update
     * `priceBuy = max(decay(priceBuy → spot), spot)` and `priceSell = min(decay(priceSell → spot), spot)`. Each
     * update closes `elapsed / priceDecay` of the gap that is left, `elapsed` being the time since the previous
     * update: one update a full window after the last closes the band onto the spot, and updates in between compound,
     * so with one every block about 37% of the gap is left after a window. Anyone can update
     * ({IUniPoolPairCore.updateState}); the band can only be widened by manipulation. Example: 2,000,000 token0 /
     * 1,000 token1 → both anchors read `2000e18` on any decimals; a token1 loan then borrows at
     * `max(priceBuy, spot) = 2000e18` and a token0 loan at `WAD² / min(priceSell, spot) = 5e14` (0.0005 token1 per
     * token0).
     * @return priceBuy_ The band's upper anchor (WAD): ≥ the last pre-op marginal spot.
     * @return priceSell_ The band's lower anchor (WAD): ≤ the last pre-op marginal spot.
     */
    function getPriceBand() external view returns (uint256 priceBuy_, uint256 priceSell_);

    /**
     * @notice Gets the current actual reserves of the pair (not account for pending liquidations).
     * @return reserve0_ Current reserve of token0.
     * @return reserve1_ Current reserve of token1.
     */
    function getReserves() external view returns (uint256 reserve0_, uint256 reserve1_);

    /**
     * @notice Gets the STORED per-side LP mint basis (`ceil(reserveShares · supplyIndex / RAY) + reserveDust`) a
     * non-genesis mint prices and gates the deposit ratio on.
     * @dev The COMMITTED basis: exact only once this block's accrual and liquidation preamble has already run. A
     * caller that has not itself settled — the {UniPoolRouter} among them — quotes off {previewMintBasis} instead,
     * which projects the same bounded preamble a {IUniPoolPairCore.mint} runs, so the two agree without anyone
     * draining the cascade first.
     * @return basis0_ The token0 basis, in raw token units.
     * @return basis1_ The token1 basis, in raw token units.
     */
    function getMintBasis() external view returns (uint256 basis0_, uint256 basis1_);

    /**
     * @notice Previews {getMintBasis} as the mint's preamble leaves it: this block's accrual applied and the pending
     * liquidations settled within the mint's tick budget.
     * @dev Exact for a mint in the quoting block; a borrowed side's basis accrues every block.
     * @return basis0_ Previewed token0 basis, in raw token units.
     * @return basis1_ Previewed token1 basis, in raw token units.
     */
    function previewMintBasis() external view returns (uint256 basis0_, uint256 basis1_);

    /**
     * @notice Previews the reserves after the next entry-point preamble: the plan-first liquidation settle within
     * the preamble tick budget, which commits nothing (parks) when any of its projected commits leaves the curve's
     * priceable domain.
     * @dev Not timestamp-parametrized: the lending price-EMA does not affect the AMM's real reserves.
     * @return reserve0_ Previewed reserve for token0.
     * @return reserve1_ Previewed reserve for token1.
     */
    function previewReserves() external view returns (uint256 reserve0_, uint256 reserve1_);

    /**
     * @notice One-call quote bundle: the PREVIEWED reserves (pending liquidations applied, as {previewReserves})
     * plus the pair's swap-fee parameters.
     * @dev Composite convenience for off-chain quote engines — the same data as {previewReserves} plus the
     * {getFeesPips} / {getDynamicFeeParams} swap subset in one call. NOT the stored reserves ({getReserves}).
     * The free reserves in `fees_` are read on the same previewed ledger ({getFreeReserve}), so a pending backlog is
     * priced as the next swap's preamble will leave it; `fees_.priceBuy` / `fees_.priceSell` are the band anchors
     * that preamble advances to, not the stored ones ({getPriceBand}).
     * @return reserve0_ Previewed reserve for token0.
     * @return reserve1_ Previewed reserve for token1.
     * @return fees_ The pair's swap-fee parameters (static LP/pool split + the dynamic-fee bound/sharpness + the
     * utilization surcharge ramp and both sides' free reserves it prices a swap's drain on).
     */
    function getReservesAndFees() external view returns (uint128 reserve0_, uint128 reserve1_, FeeParams memory fees_);

    /**
     * @notice Gets the pair's per-token minimum limit-order inputs (the anti dust-grief floors).
     * @return minTokenAmount0_ The token0-grid floor in token0's raw native units.
     * @return minTokenAmount1_ The token1-grid floor in token1's raw native units.
     */
    function getMinTokenAmounts() external view returns (uint128 minTokenAmount0_, uint128 minTokenAmount1_);

    /**
     * @notice Gets the LENT limit-order capacity factor scaling the borrow tick-shape ratios into the order gate.
     * @dev Zero blocks LENT placement on this pair.
     * @return lentOrderFactorBps_ The factor in basis points (`BPS` = order ratios == borrow ratios).
     */
    function getLentOrderFactor() external view returns (uint32 lentOrderFactorBps_);

    /**
     * @notice Gets the EFFECTIVE maximum LENT limit-order ratios per execution tick and per tick range
     * (`lentOrderFactorBps · maxBorrowPerTick[Range]Bps / BPS`).
     * @dev Both zero means the gate admits NOTHING — a zero factor, or a base shape the factor scales to zero;
     * {getAvailableLentOrder} reads zero in the same states on a priceable curve. On an unpriceable one only a zero
     * factor short-circuits to zero: a shape the factor scales to zero reverts as the curve solve does, the verdict
     * a LENT {placeOrder} gets. The ratios also move when {setMaxBorrowPerTickAndRange} moves the base shape.
     * @return maxLentOrderPerTickBps_ Effective lent-order ratio per execution tick in basis points.
     * @return maxLentOrderPerTickRangeBps_ Effective lent-order ratio per tick range in basis points.
     */
    function getMaxLentOrderPerTickAndRange()
        external
        view
        returns (uint32 maxLentOrderPerTickBps_, uint32 maxLentOrderPerTickRangeBps_);

    /**
     * @notice Gets the pair's sweep tick-fill cap band.
     * @return minFillTicks_ The floor a caller-passed cap clamps up to.
     * @return maxFillTicks_ The default cap (no-arg swap) and upper clamp.
     */
    function getFillTicks() external view returns (uint16 minFillTicks_, uint16 maxFillTicks_);

    /**
     * @notice Gets the pair's mask of paused entry points ({IUniPoolPairCore.setPaused}).
     * @return pausedMask_ The mask; a set bit pauses that entry point.
     */
    function getPausedMask() external view returns (uint64 pausedMask_);

    /**
     * @notice Gets the ID that will be assigned to the next limit order.
     * @return id_ The next order ID.
     */
    function getNextOrderId() external view returns (uint256 id_);

    /**
     * @notice Gets a limit order from its batch detail.
     * Reverts {IUniPoolPairCore.UniPoolPairOrderBatchMismatch} on a detail that does not match its record.
     * @param batch The order's batch detail.
     * @param orderId The ID of the order.
     * @return order_ The order data (owner defaults to the zero address if the order does not exist or was removed).
     */
    function getOrder(bytes calldata batch, uint256 orderId) external view returns (Order memory order_);

    /**
     * @notice Gets an order batch's record: the hash of its detail, zero once it holds no open order.
     * @param key The record's key: the batch's first order id, or a moved-out order's id with the top bit set, both
     * tagged with bit 254.
     * @return hash_ The record.
     */
    function getOrderBatch(uint256 key) external view returns (bytes32 hash_);

    /**
     * @notice Gets what an order's exits pay in this block, off the exits' own legs and output reconstructions.
     * @param batch The order's batch detail.
     * @param orderId The ID of the order.
     * @return value_ The whole cancel's resting legs and the filled output (all zero for an unknown or pruned ID).
     */
    function getOrderValue(bytes calldata batch, uint256 orderId) external view returns (OrderValue memory value_);

    /**
     * @notice Gets one LENT execution sub-bucket (lent limit orders at a static price `B`; non-lent-first split).
     * @param tick The tick number.
     * @param isToken0 Whether to read the token0 execution grid (sells token0) or the token1 grid.
     * @return bucket_ The lent execution sub-bucket at the tick's current lent execution version.
     */
    function getExecBucket(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_);

    /**
     * @notice Gets one NON-LENT execution sub-bucket (dead-custody limit orders; non-lent-first split).
     * @param tick The tick number.
     * @param isToken0 Whether to read the token0 execution grid (sells token0) or the token1 grid.
     * @return bucket_ The non-lent execution sub-bucket at the tick's current non-lent execution version.
     */
    function getExecBucketDead(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_);

    /**
     * @notice Gets the current LENT execution-tick version for a tick (a bump mass-fills the lent sub-bucket).
     * @param tick The tick number.
     * @param isToken0 Whether to read the token0 execution grid or the token1 grid.
     * @return version_ The current lent execution-tick version.
     */
    function getExecTickVersion(int24 tick, bool isToken0) external view returns (uint232 version_);

    /**
     * @notice Gets the current NON-LENT execution-tick version for a tick (a bump mass-fills the non-lent sub-bucket).
     * @param tick The tick number.
     * @param isToken0 Whether to read the token0 execution grid or the token1 grid.
     * @return version_ The current non-lent execution-tick version.
     */
    function getExecTickVersionDead(int24 tick, bool isToken0) external view returns (uint232 version_);

    /**
     * @notice Gets a tick's liquidity cell; its pot norms are the dead buckets' `potNorm` ({getExecBucketDead}).
     * @param tick The tick number.
     * @return cell_ The flip cell (share supply, generation, idle legs).
     */
    function getFlipCell(int24 tick) external view returns (FlipCell memory cell_);

    /**
     * @notice Gets `owner`'s liquidity position at `tick`; its shares hold nothing when its `generation` is not the
     * cell's ({getFlipCell}).
     * @param owner The position's owner.
     * @param tick The cell's tick.
     * @return position_ The position.
     */
    function getLiquidityPosition(address owner, int24 tick) external view returns (LiquidityPosition memory position_);

    /**
     * @notice What {IUniPoolPairCore.placeLiquidity} would mint and pull, with the deposit planner's gates read at the
     * spot the deposit's preamble leaves once it settles the due liquidations ({previewReserves}). Reads neither the
     * pause bit ({getPausedMask}) nor `minShares`.
     * @param tick The cell's tick.
     * @param amount0Max The most token0 to pull.
     * @param amount1Max The most token1 to pull.
     * @return shares_ The shares minted.
     * @return amount0_ The token0 pulled.
     * @return amount1_ The token1 pulled.
     */
    function previewLiquidityDeposit(int24 tick, uint128 amount0Max, uint128 amount1Max)
        external
        view
        returns (uint256 shares_, uint256 amount0_, uint256 amount1_);

    /**
     * @notice What {IUniPoolPairCore.closeLiquidity} of `fractionWad` would pay `owner`; zero where the close reverts
     * on no live shares or on a fraction that floors to zero shares. Reverts {UniPoolPairInsufficientLiquidity} where
     * the close does: either side's order payout base, once its preamble settles the due liquidations
     * ({getEscrowPayoutBase}), under its leg.
     * @param owner The position's owner.
     * @param tick The cell's tick.
     * @param fractionWad The fraction closed, WAD-scaled (nonzero, at most `WAD`).
     * @return amount0_ The token0 paid.
     * @return amount1_ The token1 paid.
     */
    function previewLiquidityClose(address owner, int24 tick, uint256 fractionWad)
        external
        view
        returns (uint256 amount0_, uint256 amount1_);

    /**
     * @notice Gets the ID of the next loan that will be created.
     * @return id_ The next loan ID.
     */
    function getNextLoanId() external view returns (LoanId id_);

    /**
     * @notice Gets the total borrowed token0 PRINCIPAL — accrued unpaid interest excluded (the outstanding debt
     * additionally grows with the interest multiplier).
     * @return borrowed0_ Total borrowed token0 principal.
     */
    function getTotalBorrowed0() external view returns (uint256 borrowed0_);

    /**
     * @notice Gets the total borrowed token1 PRINCIPAL — accrued unpaid interest excluded (the outstanding debt
     * additionally grows with the interest multiplier).
     * @return borrowed1_ Total borrowed token1 principal.
     */
    function getTotalBorrowed1() external view returns (uint256 borrowed1_);

    /**
     * @notice Gets a loan from its batch detail, which must match the batch's record.
     * @dev Returned as recorded even after a liquidation (nothing in {LoanInfo} alone marks the loan dead) — check
     * {getIsLoanActive}, or compare `info_.tickVersion` against {getTickVersion} for the loan's tick and side.
     * Reverts {IUniPoolPairCore.UniPoolPairLoanBatchMismatch} on a detail that does not match its record.
     * @param batch The loan's batch detail.
     * @param loanId The unique identifier of the loan.
     * @return info_ Information about the loan (owner is the zero address if the loan never existed or was repaid).
     */
    function getLoan(bytes calldata batch, LoanId loanId) external view returns (LoanInfo memory info_);

    /**
     * @notice Gets a loan batch's record: the hash of its detail, zero once it holds no open loan.
     * @param key The record's key: the batch's first loan id, or a moved-out loan's id with the top bit set.
     * @return hash_ The record.
     */
    function getLoanBatch(uint256 key) external view returns (bytes32 hash_);

    /**
     * @notice Whether a loan is live: its record exists (not repaid) and its tick has not been liquidated from
     * under it.
     * @dev The version predicate (`loan.tickVersion >=` the tick's current version) plus the closed-entry check
     * (`owner != 0`) — the on-chain liveness signal {getLoan} alone cannot provide.
     * @param batch The loan's batch detail.
     * @param loanId The unique identifier of the loan.
     * @return active_ True when the loan is neither repaid nor liquidated.
     */
    function getIsLoanActive(bytes calldata batch, LoanId loanId) external view returns (bool active_);

    /**
     * @notice Gets the current version for a tick.
     * @param tick The tick number.
     * @param isToken0 Whether to look for token0 loans.
     * @return version_ The current tick version.
     */
    function getTickVersion(int24 tick, bool isToken0) external view returns (uint232 version_);

    /**
     * @notice Gets the information for a tick of token0 loans.
     * @param tick The tick number.
     * @param tickVersion The version of the tick.
     * @return data_ Information about the tick.
     */
    function getTickData0(int24 tick, uint232 tickVersion) external view returns (TickData memory data_);

    /**
     * @notice Gets the information for a tick of token1 loans.
     * @param tick The tick number.
     * @param tickVersion The version of the tick.
     * @return data_ Information about the tick.
     */
    function getTickData1(int24 tick, uint232 tickVersion) external view returns (TickData memory data_);

    /**
     * @notice Gets the lowest tick number which contains an active loan for token0.
     * @dev If there are pending liquidations, this tick could contain underwater positions until {liquidate} is called.
     * @return tick_ The lowest tick number for token0 loans.
     */
    function getLowestTick0() external view returns (int24 tick_);

    /**
     * @notice Gets the lowest tick number which contains an active loan for token1.
     * @dev If there are pending liquidations, this tick could contain underwater positions until {liquidate} is called.
     * @return tick_ The lowest tick number for token1 loans.
     */
    function getLowestTick1() external view returns (int24 tick_);

    /**
     * @notice Gets the pair's tick grid: tick `t` prices at `e^(t·lnBase)`; only its range size ever changes.
     * @return lnBase_ The grid's `ln(base)` (WAD).
     * @return minTick_ The grid's lowest tick.
     * @return maxTick_ The grid's highest tick, the saturating ceiling no position rests at.
     * @return rangeSize_ The grid's range size, in ticks.
     */
    function getTickGrid() external view returns (uint64 lnBase_, int24 minTick_, int24 maxTick_, uint16 rangeSize_);

    /**
     * @notice Convert a tick number into the corresponding liquidation price, taking into account the due interests.
     * @dev Prices are WAD on the normalized value axis (`value = reserve · 10^(18 − decimals)`, decimals-free), in
     * the loan's own orientation: `value1 / value0` (token1 per token0) for token0 loans — the WAD reciprocal of the
     * band — and `value0 / value1` for token1 loans — the band axis itself.
     * `price = e^(tick·lnBase) · RAY / interestMultiplier` on the pair's grid ({getTickGrid}; the collateral yield
     * term is pinned to RAY). Example on the 1% grid: tick −660 at `interestMultiplier = RAY` →
     * `1.01^−660 ≈ 1.405e15` (0.001405 token1 per token0); after 3% of
     * accrued interest the same tick reads `1.405e15 / 1.03`. The interest multipliers in storage are only updated when
     * action is performed on the pair. To preview the multiplier value now, use {previewInterestMultiplier0} and
     * {previewInterestMultiplier1} with the current timestamp.
     * @param tick The tick number.
     * @param interestMultiplier The interest multiplier on the side of the loan.
     * @param collatYieldAccumulator Ignored: the collateral yield term is pinned to RAY.
     * @param roundUp Whether to round up the multiplier adjustment result.
     * @return price_ The liquidation price corresponding to the tick.
     */
    function calcPriceAtTick(int24 tick, uint256 interestMultiplier, uint256 collatYieldAccumulator, bool roundUp)
        external
        view
        returns (uint256 price_);

    /**
     * @notice Convert a liquidation price (which takes into account accrued interests) into the corresponding tick
     * number.
     * @dev Prices are WAD on the normalized value axis (`value = reserve · 10^(18 − decimals)`, decimals-free), in
     * the loan's own orientation: `value1 / value0` (token1 per token0) for token0 loans — the WAD reciprocal of the
     * band — and `value0 / value1` for token1 loans — the band axis itself. `tick = ln(price · interestMultiplier
     * /
     * RAY) / lnBase` on the pair's grid, rounded per `roundUp`. Example on the 1% grid: the 2,000,000 / 1,000 pool's
     * token0 lending price
     * `5e14` → −764 rounded down, −763 rounded up; its token1 lending price `2000e18` → 763 / 764. The interest
     * multipliers in storage are only updated when action is performed on the pair. To preview the multiplier value
     * now, use {previewInterestMultiplier0} and {previewInterestMultiplier1} with the current timestamp.
     * @param price The liquidation price.
     * @param interestMultiplier The interest multiplier on the side of the loan.
     * @param collatYieldAccumulator Ignored: the collateral yield term is pinned to RAY.
     * @param roundUp Whether to round up the conversion result.
     * @return tick_ The tick number corresponding to the liquidation price; saturates to the grid's `maxTick` above
     * its price domain and to `minTick − 1` below it, instead of reverting.
     */
    function calcTickAtPrice(uint256 price, uint256 interestMultiplier, uint256 collatYieldAccumulator, bool roundUp)
        external
        view
        returns (int24 tick_);

    /**
     * @notice Gets one token side's raw custody ledger: the physical escrow balances, the admitted-lent weights and
     * the fill-claim IOU pot — the solvency-identity terms as stored, pre-attribution (the {getAvailableOrderEscrow}
     * family reports the same pools post-spill).
     * @param isToken0 Whether to read the token0 side (true) or the token1 side (false).
     * @return orderBalance_ The resting limit-order escrow (raw token units).
     * @return collateralBalance_ The loan-collateral escrow.
     * @return supplyBalance_ The standalone single-asset supply escrow.
     * @return lentOrderTotal_ The admitted-lent order underlying (the order lend weight).
     * @return lentCollatTotal_ The admitted-lent collateral underlying (the collateral lend weight).
     * @return fillClaimsOwed_ The aggregate fixed underlying owed on this side as fill-backed maker reservations.
     */
    function getSideLedger(bool isToken0)
        external
        view
        returns (
            uint128 orderBalance_,
            uint128 collateralBalance_,
            uint128 supplyBalance_,
            uint128 lentOrderTotal_,
            uint128 lentCollatTotal_,
            uint256 fillClaimsOwed_
        );

    /**
     * @notice Gets the pricing-reserve slice not attributed to debt on one side — the depth a curve swap residual
     * may draw (the swap's own liquidity gate), zero-floored.
     * @dev The swap reads this AFTER its own accrue-and-stabilize preamble, so the quote is projected onto that
     * ledger; a liquidation cascade left standing moves it (measured 3.6x on a 120-day backlog, over-quoting).
     * With the {getAvailableOrderEscrow} family it partitions that ledger: the two sum to
     * `pricingReserve + Σescrow − (totalBorrowed + max(frontedYield, 0))` only while `free_` has not floored
     * at zero. Above 100% utilization it shrinks but is not floored: the floor binds only once that debt exceeds
     * the pricing reserve plus the lendable escrow, so a swap residual can still draw it past 100%.
     * @param isToken0 Whether to read the token0 side.
     * @return free_ The unattributed pricing reserve.
     */
    function getFreeReserve(bool isToken0) external view returns (uint256 free_);

    /**
     * @notice Gets one side's order escrow under the two-bucket pro-rata attribution, on the ledger the escrow
     * gates' preambles leave behind; at least `orderBalance − lentOrderTotal`.
     * @dev A LEDGER split, not a spendable budget. What a non-lent cancel actually draws is
     * `orderEscrowPayoutBase` — {getEscrowPayoutBase}'s first return — which additionally nets `fillClaimsOwed`,
     * the realized protocol fee and the free reserve off the PHYSICAL balance. The two agree exactly at zero
     * backing surplus; above it this one under-states, below it (a pair short of its ledger claims) it over-states.
     * @param isToken0 Whether to read the token0 side.
     * @return available_ The order escrow's pro-rata share.
     */
    function getAvailableOrderEscrow(bool isToken0) external view returns (uint256 available_);

    /**
     * @notice Gets one side's collateral escrow under the pro-rata attribution, on the same projected ledger;
     * the full `collateralBalance` while `lentCollatTotal == 0` (the deploy default: collateral is never lent).
     * @dev A LEDGER split, not a spendable budget: a collateral return draws `_escrowExitPayoutBase`
     * ({getEscrowPayoutBase}'s second return), read POST-debit of the exiting principal.
     * @param isToken0 Whether to read the token0 side.
     * @return available_ The collateral escrow's pro-rata share.
     */
    function getAvailableCollateralEscrow(bool isToken0) external view returns (uint256 available_);

    /**
     * @notice Gets one side's standalone SUPPLY escrow under the pro-rata attribution, on the same projected
     * ledger; 0 with no supply, the full `supplyBalance` while nothing is borrowed out.
     * @dev A LEDGER split, not a spendable budget: {unlendShares} / {unlendAssets} draw `_escrowExitPayoutBase`
     * ({getEscrowPayoutBase}'s second return). The attainable size for a NAMED position is
     * {getMaxUnlendShares} / {getMaxUnlendAssets}, which price both exit gates against that position.
     * @param isToken0 Whether to read the token0 side.
     * @return available_ The supply escrow's pro-rata share.
     */
    function getAvailableSupplyEscrow(bool isToken0) external view returns (uint256 available_);

    /**
     * @notice Gets the two escrow payout budgets the pair's gates actually spend on one side, projected onto the
     * ledger their preambles leave behind.
     * @dev `orderBase_` is what a non-lent cancel draws — a class-level budget a caller can act on.
     * `exitBase_` is the single budget EVERY grown-value exit shares (supply unlend, lent cancel or fill, collateral
     * return, the LP burn interest leg), read here PRE-debit: an exit debits its principal before reading it and
     * the debit returns that principal to the base, so `exitBase_` prices the GROWTH leg's cash cover — an exit
     * paying `principal + yield` fronts `yield − exitBase_` and needs fronting headroom for the remainder.
     * @param isToken0 Whether to read the token0 side.
     * @return orderBase_ The order class's payout budget.
     * @return exitBase_ The grown-value exit classes' shared payout budget, pre-debit.
     */
    function getEscrowPayoutBase(bool isToken0) external view returns (uint256 orderBase_, uint256 exitBase_);

    /**
     * @notice Gets a supplier's standalone single-asset lending position on one token side.
     * @param supplier The lender address.
     * @param isToken0 Whether to read the token0 side.
     * @return raw_ The raw principal still supplied (its contribution to `supplyBalance` / capacity).
     * @return shares_ The supply shares (yield claim).
     * @return value_ The underlying value `toUnderlying(shares_, L)` at the PROJECTED index — what an exit in this
     * block is paid, since every exit door accrues before it prices.
     */
    function getSupplyPosition(address supplier, bool isToken0)
        external
        view
        returns (uint128 raw_, uint128 shares_, uint256 value_);

    /**
     * @notice Gets the two supply satellites ({IUniPoolSupplyToken}) — the ERC-20 faces of the sides' positions.
     * @return supplyToken0_ The token0-side satellite.
     * @return supplyToken1_ The token1-side satellite.
     */
    function getSupplyTokens() external view returns (address supplyToken0_, address supplyToken1_);

    /**
     * @notice Gets the LP token ({IUniPoolLPToken}) — the ERC-20 the pair mints and burns liquidity through.
     * @return lpToken_ The LP token.
     */
    function getLPToken() external view returns (address lpToken_);

    /**
     * @notice Gets the LP amount locked to the dead address at genesis; zero before the first mint.
     * @return lockedLiquidity_ The locked LP, never burned.
     */
    function getLockedLiquidity() external view returns (uint256 lockedLiquidity_);

    /**
     * @notice Gets the LP total supply, which the pair alone keeps — the LP token's `totalSupply`.
     * @return lpSupply_ The LP total supply, the locked LP included.
     */
    function getLPSupply() external view returns (uint256 lpSupply_);

    /**
     * @notice Gets the supply shares held by all of a side's positions — the side's satellite `totalSupply`.
     * @param isToken0 Whether to read the token0 side.
     * @return shares_ The aggregate position shares (`Σ SupplyPosition.shares`, a subset of `totalSupplyShares`).
     */
    function getSupplyPositionShares(bool isToken0) external view returns (uint128 shares_);

    /**
     * @notice Gets one supplier's position shares — the satellite `balanceOf`; {getSupplyPosition} without the
     * value projection.
     * @param supplier The lender address.
     * @param isToken0 Whether to read the token0 side.
     * @return shares_ The supply shares of the position.
     */
    function getSupplyPositionSharesOf(address supplier, bool isToken0) external view returns (uint128 shares_);

    /**
     * @notice Whether the next swap taking that token out reverts {UniPoolPairLiquidationParked} in its preamble.
     * @dev The walk that preamble runs is projected, budget stop included; every swap quote refuses where it is true.
     * @param isToken0Out Whether token0 is the taker OUT token (same direction convention as {swap}).
     * @return fenced_ Whether {swap} out of that side is refused, whatever its amount.
     */
    function previewSwapFenced(bool isToken0Out) external view returns (bool fenced_);

    /**
     * @notice Quotes an exact-in {swap} against the CURRENT state, WALL-AWARE: the resting
     * limit-order walls filled at their static price `B` (stale-priority, best price first, capped by
     * the escrow/collateral availability budgets) plus the Curve V2 residual, under the same fee model —
     * the exact total a same-state {swap} of `amountIn` would deliver, to the wei (quote and swap are bit-identical).
     * @dev Exact for a {swap} whose preamble moves nothing but the price band (no liquidatable loans, no accrual)
     * — the band advance it runs is projected — and reverts on the amount-affecting guards exactly where the
     * execution would, bar the commit's virtual-price non-decrease check ({UniPoolPairVirtualPriceDecreased}), which
     * only a dust trade fails, its fee of about 1 wei inside the rounding noise of the re-solved `D`. Unlike
     * {UniPoolQuoter.getAmountOut} (the curve-only lower bound) it includes
     * the resting wall fills. A pending liquidation backlog is NOT settled first — {IUniPoolQuoter.simulateAmountOut}
     * runs the preamble ({IUniPoolPairCore.stabilize}) and is exact for the next swap. Where that preamble leaves the
     * OUT side parked ({previewSwapFenced}), the quote reverts {UniPoolPairLiquidationParked}, as the swap does.
     * @param isToken0Out Whether token0 is the taker OUT token (same direction convention as {swap}).
     * @param amountIn The taker's GROSS IN-token amount (the fee is charged on this whole amount).
     * @return amountOut_ The total predicted taker output (wall fills at each `B` + curve residual output).
     * @return wallOut_ The wall-leg part of `amountOut_` (Σ filled maker input; 0 on a wall-free swap).
     * @return residualNetIn_ The NET IN-token that would move the pricing curve (0 when walls absorb all flow).
     * @return residualOut_ The curve-leg part of `amountOut_`.
     */
    function quoteAmountOut(bool isToken0Out, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_);

    /**
     * @notice {quoteAmountOut} capped at a caller-supplied number of order-bearing ticks, clamped to the pair's band
     * — bit-identical to the same-state {swap}(params, maxFillTicks).
     * @param isToken0Out Whether token0 is the taker OUT token.
     * @param amountIn The taker's GROSS IN-token amount.
     * @param maxFillTicks The caller's requested tick-fill cap (clamped to the pair's `[minFillTicks, maxFillTicks]`).
     * @return amountOut_ The total predicted taker output.
     * @return wallOut_ The wall-leg part of `amountOut_`.
     * @return residualNetIn_ The NET IN-token that would move the pricing curve.
     * @return residualOut_ The curve-leg part of `amountOut_`.
     */
    function quoteAmountOut(bool isToken0Out, uint128 amountIn, uint16 maxFillTicks)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_);

    /**
     * @notice The hint of {IUniPoolPairCore.swapWithHint} for a swap of `amountIn` on the CURRENT state: the in-path
     * wall count the same-state swap fills ({quoteAmountOut}'s quote contract). A hint only moves gas.
     * @param isToken0Out Whether token0 is the taker OUT token.
     * @param amountIn The taker's GROSS IN-token amount.
     * @return plan_ The in-path wall count the swap fills.
     */
    function quoteSwapPlan(bool isToken0Out, uint128 amountIn) external view returns (uint16 plan_);

    /**
     * @notice Quotes an exact-out {swap} against the CURRENT state, WALL-AWARE: a gross input for which a same-state
     * {swap} delivers at least `amountOut` — walls at their static `B` first, then the Curve V2 residual, under the
     * same fee model — and the output that input delivers. Under a static fee rate it is the smallest (one wei less
     * falls short); under the dynamic fee or the utilization surcharge the fee gross-up prices the rate at an upper
     * bound of the input rather than at the input, so the quote can top the smallest.
     * @dev Reachable outputs have gaps (a wall's min-residual clamp, its price step, one supply share): inside one
     * the quote names the smallest reachable output above `amountOut`, so `amountOutDelivered_` is what the swap
     * pays. Same exactness contract as {quoteAmountOut} (a preamble that moves only the price band;
     * {IUniPoolQuoter.simulateAmountIn} settles it first) and the same typed reverts, for the execution of the quoted
     * input. The curve leg's solve is not monotone below its own resolution (about 1e-17 of the reserve), so a cheaper
     * input may exist inside that band; the fee gross-up is exact under a static rate and sufficient under the dynamic
     * one. Unlike {UniPoolQuoter.getAmountIn} (the curve-only upper bound) it includes the resting wall fills.
     * @param isToken0Out Whether token0 is the taker OUT token (same direction convention as {swap}).
     * @param amountOut The OUT-token amount the swap must deliver.
     * @return amountIn_ The gross IN-token amount whose swap delivers at least `amountOut` (the smallest under a
     * static fee rate).
     * @return amountOutDelivered_ The exact output that input delivers (`>= amountOut`).
     */
    function quoteAmountIn(bool isToken0Out, uint128 amountOut)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_);

    /**
     * @notice {quoteAmountIn} capped at a caller-supplied number of order-bearing ticks, clamped to the pair's band
     * — the exact-out twin of the same-state {swap}(params, maxFillTicks).
     * @param isToken0Out Whether token0 is the taker OUT token.
     * @param amountOut The OUT-token amount the swap must deliver.
     * @param maxFillTicks The caller's requested tick-fill cap (clamped to the pair's `[minFillTicks, maxFillTicks]`).
     * @return amountIn_ The gross IN-token amount whose capped swap delivers at least `amountOut` (the smallest
     * under a static fee rate).
     * @return amountOutDelivered_ The exact output that input delivers (`>= amountOut`).
     */
    function quoteAmountIn(bool isToken0Out, uint128 amountOut, uint16 maxFillTicks)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_);

    /**
     * @notice Quotes {fillTick} against the CURRENT state (the view twin): the exact `(amountOut, amountInUsed)` a
     * same-state execution would return.
     * @dev Same quote contract as {quoteAmountOut}: exact whenever the execution-time preamble commits nothing
     * (same block, no liquidatable loans, or a walk the liquidation plan or gate refuses: the parked verdict that walk
     * records is projected). Reverts on the amount-affecting gates exactly where the execution would
     * ({UniPoolPairInvalidAmount}, {UniPoolPairInsufficientOutput}).
     * @param isToken0Out Whether token0 is the filler's OUT token (the maker-input grid being filled).
     * @param tick The exec tick to fill.
     * @param amountIn The maximum GROSS IN-token amount offered.
     * @return amountOut_ The predicted OUT-token delivery.
     * @return amountInUsed_ The predicted gross IN-token charge (`<= amountIn`).
     */
    function quoteFillTick(bool isToken0Out, int24 tick, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint128 amountInUsed_);
}
