// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { TickMath } from "./TickMath.sol";
import { TokenMetadata } from "./TokenMetadata.sol";
import { PIPS, RAY } from "./UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "./UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairPayments as Payments } from "./UniPoolPairPayments.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Setter functions for the pair
library UniPoolPairSetters {
    using SafeCastLib for uint256;

    /// @notice Initializes the pair with the given parameters and returns its EIP-712 domain name.
    /// @param params The parameters for initializing the pair.
    /// @return lpName_ The LP token's name, `Everything LP (<TOKEN0>/<TOKEN1>)` — the pair's EIP-712 domain name.
    function initialize(InitPairParams calldata params) external returns (string memory lpName_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        PairCreationConfig calldata config = params.config;

        require(address(params.capacityModel) != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        // a zero `maTime` bricks the repeg oracle's EMA alpha ({UniPoolPairRepeg}); `priceDecay` is never a divisor
        // — a zero silently deletes the band's protective lag, snapping both anchors to spot on every advance
        require(config.curve.maTime != 0 && config.curve.priceDecay != 0, IUniPoolPairCore.UniPoolPairZeroTimeWindow());
        // duplicated from the factory: this door is `initializer`-guarded but not factory-guarded
        require(
            config.orders.maxFillTicks != 0 && config.orders.maxFillTicks <= Constants.HARD_MAX_FILL_TICKS,
            IUniPoolPairCore.UniPoolPairInvalidFillTicks()
        );

        s.factory = params.factory;
        s.capacityModel = params.capacityModel;
        s.feeCollector = params.feeCollector;
        s.lpSwapFeePips = config.fees.lpSwapFeePips;
        s.protocolSwapFeePips = config.fees.protocolSwapFeePips;
        s.burnFeePips = config.fees.burnFeePips;
        s.lpSwapOutFeePips = config.fees.lpSwapOutFeePips;
        s.swapFeeGamma = config.fees.swapFeeGamma;
        s.makerFeeLentPips = config.fees.makerFeeLentPips;
        s.makerFeeNonLentPips = config.fees.makerFeeNonLentPips;
        s.protocolFeeThresholds = Payments._encodeProtocolFeeThresholds(
            config.fees.protocolFeeThresholdDigit0,
            config.fees.protocolFeeThresholdExponent0,
            config.fees.protocolFeeThresholdDigit1,
            config.fees.protocolFeeThresholdExponent1
        );
        s.utilizationFeeMaxPips = config.fees.utilizationFeeMaxPips;
        s.utilizationKinkBps = config.fees.utilizationKinkBps;
        s.borrowLimitBps = config.borrowRisk.borrowLimitBps;
        s.lendBorrowBps = config.borrowRisk.lendBorrowBps;
        s.liquidationPenaltyBps = config.borrowRisk.liquidationPenaltyBps;
        s.swapPriceToleranceBps = config.curve.swapPriceToleranceBps;
        s.maxBorrowPerTickBps = config.borrowRisk.maxBorrowPerTickBps;
        s.maxBorrowPerTickRangeBps = config.borrowRisk.maxBorrowPerTickRangeBps;
        // seeded from the factory constants, NOT from `config`: the slot is append-only, so a pre-gate pair
        // upgraded into this layout reads zero and BLOCKS lent placement until governance sets it
        s.lentOrderFactorBps = FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS;
        s.tickBuffer = config.borrowRisk.tickBuffer;
        s.lastUpdateTimestamp = block.timestamp.toUint64();
        s.tickGrid = TickMath._buildGrid(TickMath._calcLnBase(params.tier), config.borrowRisk.tickRangeSize);
        s.nextLoanId = LoanId.wrap(1); // loan id 0 is the unset-default sentinel
        s.nextOrderId = 1; // order id 0 is the unset-default sentinel

        // the Curve V2 pricing-curve parameters; `priceScale`/`invariantD` stay zero until the first mint (the first
        // deposit defines the peg). Genesis A/gamma ramp state is resting (initial == future) with NO ramp
        // re-baseline debt: `futureAGammaTime == 0` is the discharged sentinel, and the first mint books the
        // virtual price at these very parameters, so the non-decrease gate is armed from the first swap on
        s.initialAnn = config.curve.ann;
        s.initialGamma = config.curve.gamma;
        s.futureAnn = config.curve.ann;
        s.futureGamma = config.curve.gamma;
        s.initialAGammaTime = block.timestamp.toUint64();
        s.futureAGammaTime = 0;
        uint8 decimals0 = TokenMetadata.decimalsOf(address(params.token0));
        uint8 decimals1 = TokenMetadata.decimalsOf(address(params.token1));
        // decimals band: `minTokenAmount = minTokenAmountValue / 10^(18 − decimals)`, so a sub-6-decimal token
        // seeds a floor at or near the 1-raw-unit clamp, where one raw unit of rounding is a whole minimum
        // position. The upper bound keeps the precision exponent from underflowing. An unreadable `decimals()`
        // reads as 0: refused
        require(
            decimals0 >= FactoryConstants.MIN_TOKEN_DECIMALS && decimals0 <= FactoryConstants.MAX_TOKEN_DECIMALS
                && decimals1 >= FactoryConstants.MIN_TOKEN_DECIMALS && decimals1 <= FactoryConstants.MAX_TOKEN_DECIMALS,
            IUniPoolPairCore.UniPoolPairTokenDecimalsOutOfBand()
        );
        s.precision0 = (10 ** (18 - decimals0)).toUint64();
        s.precision1 = (10 ** (18 - decimals1)).toUint64();

        // the Curve V2 repeg parameters; `priceOracle`/`xcpProfit`/`virtualPrice` init at the first mint
        s.allowedExtraProfit = config.curve.allowedExtraProfit;
        s.adjustmentStep = config.curve.adjustmentStep;
        // duplicated from the factory (this door is not factory-guarded): the field is 48 bits wide
        require(config.curve.maTime <= FactoryConstants.MAX_MA_TIME, IUniPoolPairCore.UniPoolPairInvalidRepegParams());
        s.maTime = uint256(config.curve.maTime).toUint48();

        // lending price-band decay window; the anchors `priceBuy`/`priceSell` init at the first mint
        s.priceDecay = config.curve.priceDecay;

        // per-pair sweep tick-fill cap: the no-arg swap fills up to maxFillTicks; a caller-passed cap clamps to
        // [minFillTicks, maxFillTicks]. minFillTicks stays 0 — a caller may still ask for a pure-curve swap
        s.maxFillTicks = config.orders.maxFillTicks;

        // the config value arrives in the 18-decimal VALUE unit and is scaled here into RAW native units per side
        // (per-pair adjustable via `setMinTokenAmount`). This is the SECOND door onto the same storage and it runs
        // the SAME predicate: the factory's `minTokenAmountValue >= MIN_TOKEN_AMOUNT_VALUE_FLOOR` is a value-domain
        // check made before decimals are known, so it cannot see the raw count a low-decimals token seeds
        uint256 def0 = config.orders.minTokenAmountValue / s.precision0;
        uint256 def1 = config.orders.minTokenAmountValue / s.precision1;
        _requireMinTokenAmountFloors(def0, s.precision0);
        _requireMinTokenAmountFloors(def1, s.precision1);
        // the floors are `minTokenAmountValue / precision` with a uint128 numerator and `precision >= 1`
        // forge-lint: disable-next-line(unsafe-typecast)
        s.minTokenAmount0 = uint128(def0);
        // forge-lint: disable-next-line(unsafe-typecast)
        s.minTokenAmount1 = uint128(def1);

        // per-token state, token1 mirroring token0; supply index genesis = RAY (monotonic, never resets): the
        // share↔underlying rate, which is also the rate the OTHER side's loans convert their collateral at
        // ({UniPoolPairState.UpdatedState}; D3 keeps it out of the tick price, {UniPoolPairTicks}) — a fresh pool
        // has `shares == underlying`. The interest multiplier starts at RAY too, but IS reset to RAY whenever the
        // side's `totalBorrowed` reaches zero ({UniPoolPairState._calcInterestMultiplier}), a step that also wipes
        // `scaledBorrow` and the tracked interest cut
        _initializeTokenSide(s.token0, params.token0, config);
        _initializeTokenSide(s.token1, params.token1, config);

        string memory symbol0 = TokenMetadata.symbolOf(address(params.token0));
        string memory symbol1 = TokenMetadata.symbolOf(address(params.token1));
        require(
            bytes(symbol0).length != 0 && bytes(symbol1).length != 0,
            IUniPoolPairCore.UniPoolPairTokenSymbolUnreadable()
        );
        lpName_ = string.concat("Everything LP (", symbol0, "/", symbol1, ")");
    }

    /// @notice Emits the tick grid and every parameter-update event with the values in storage, changing no state.
    /// @dev Deliberately NOT emitted from `initialize` (which runs in the proxy constructor, before the factory's
    /// `PairCreated`); the factory calls this right after `PairCreated` so the creation event stays first for indexers.
    function announceParams() external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TickGrid grid = s.tickGrid;
        emit IUniPoolPairCore.TickGridSet(TickMath._lnBase(grid), TickMath._minTick(grid), TickMath._maxTick(grid));
        // emissions mirror the canonical setter order (addresses, fees, interest, borrow risk, swap & curve,
        // orders, pause) — a new setter's event slots into its domain group
        emit IUniPoolPairCore.CapacityModelUpdated(address(s.capacityModel));
        emit IUniPoolPairCore.FeeCollectorUpdated(s.feeCollector);
        emit IUniPoolPairCore.FeesUpdated(s.lpSwapFeePips, s.protocolSwapFeePips, s.burnFeePips);
        _emitProtocolFeeThresholds(s.protocolFeeThresholds);
        emit IUniPoolPairCore.DynamicFeeUpdated(s.lpSwapOutFeePips, s.swapFeeGamma);
        emit IUniPoolPairCore.MakerFeesUpdated(s.makerFeeLentPips, s.makerFeeNonLentPips);
        emit IUniPoolPairCore.UtilizationFeeUpdated(s.utilizationFeeMaxPips, s.utilizationKinkBps);
        emit IUniPoolPairCore.LoanFeeUpdated(address(s.token0.tokenAddress), s.token0.protocolLoanFeePips);
        emit IUniPoolPairCore.LoanFeeUpdated(address(s.token1.tokenAddress), s.token1.protocolLoanFeePips);
        emit IUniPoolPairCore.InterestRatesUpdated(
            address(s.token0.tokenAddress),
            s.token0.protocolInterestFeePips,
            s.token0.optimalPointBps,
            s.token0.interestRateBaseBps,
            s.token0.interestRateOptimalBps,
            s.token0.interestRateAddBps
        );
        emit IUniPoolPairCore.InterestRatesUpdated(
            address(s.token1.tokenAddress),
            s.token1.protocolInterestFeePips,
            s.token1.optimalPointBps,
            s.token1.interestRateBaseBps,
            s.token1.interestRateOptimalBps,
            s.token1.interestRateAddBps
        );
        emit IUniPoolPairCore.LendFactorUpdated(true, s.token0.lendFactorBps);
        emit IUniPoolPairCore.LendFactorUpdated(false, s.token1.lendFactorBps);
        emit IUniPoolPairCore.BorrowLimitBpsUpdated(s.borrowLimitBps);
        emit IUniPoolPairCore.LendBorrowBpsUpdated(s.lendBorrowBps);
        emit IUniPoolPairCore.LiquidationPenaltyBpsUpdated(s.liquidationPenaltyBps);
        emit IUniPoolPairCore.MaxBorrowPerTickAndRangeUpdated(s.maxBorrowPerTickBps, s.maxBorrowPerTickRangeBps);
        emit IUniPoolPairCore.TickBufferUpdated(s.tickBuffer);
        emit IUniPoolPairCore.TickRangeSizeUpdated(TickMath._rangeSize(grid));
        emit IUniPoolPairCore.SwapPriceToleranceBpsUpdated(s.swapPriceToleranceBps);
        emit IUniPoolPairCore.AGammaRampStopped(s.initialAnn, s.initialGamma);
        emit IUniPoolPairCore.RepegParamsUpdated(s.allowedExtraProfit, s.adjustmentStep, s.maTime);
        emit IUniPoolPairCore.PriceDecayUpdated(s.priceDecay);
        emit IUniPoolPairCore.MinTokenAmountUpdated(true, s.minTokenAmount0);
        emit IUniPoolPairCore.MinTokenAmountUpdated(false, s.minTokenAmount1);
        emit IUniPoolPairCore.LentOrderFactorUpdated(s.lentOrderFactorBps);
        emit IUniPoolPairCore.FillTicksUpdated(s.minFillTicks, s.maxFillTicks);
        emit IUniPoolPairCore.PausedMaskUpdated(s.pausedMask);
    }

    /// @notice Sets the pair's borrow-capacity model.
    /// @param capacityModel The new borrow-capacity model contract. Must not be the zero address.
    function setCapacityModel(ICapacityModel capacityModel) external {
        // the borrow gate staticcalls the model on every borrow and loan-tick move — a zero address would brick both
        // (repay/liquidation never consult it)
        require(address(capacityModel) != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        Utils._getMainStorage().capacityModel = capacityModel;
        emit IUniPoolPairCore.CapacityModelUpdated(address(capacityModel));
    }

    /// @notice Sets the address that will receive fees.
    /// @param feeCollector New address that will receive fees. Must not be the zero address.
    function setFeeCollector(address feeCollector) external {
        // standard ERC20s revert on transfer-to-zero — a zero collector would brick `distributeProtocolFees`
        require(feeCollector != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        Utils._getMainStorage().feeCollector = feeCollector;
        emit IUniPoolPairCore.FeeCollectorUpdated(feeCollector);
    }

    /// @notice Wires the two supply satellites once, at creation ({IUniPoolPairCore.setSupplyTokens}).
    /// @param supplyToken0 The token0-side satellite. Must not be the zero address.
    /// @param supplyToken1 The token1-side satellite. Must not be the zero address.
    function setSupplyTokens(address supplyToken0, address supplyToken1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // one-shot: the satellites are the sole callers of `transferSupply`, so a re-point would hand every
        // position's transfer right to a new contract
        require(s.supplyToken0 == address(0), IUniPoolPairCore.UniPoolPairSupplyTokensSet());
        require(supplyToken0 != address(0) && supplyToken1 != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        s.supplyToken0 = supplyToken0;
        s.supplyToken1 = supplyToken1;
        emit IUniPoolPairCore.SupplyTokensSet(supplyToken0, supplyToken1);
    }

    /// @notice Wires the LP token once, at creation ({IUniPoolPairCore.setLPToken}).
    /// @param lpToken The LP token. Must not be the zero address.
    function setLPToken(address lpToken) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // one-shot: the LP balances and supply live there, so a re-point would orphan every holder
        require(s.lpToken == address(0), IUniPoolPairCore.UniPoolPairLPTokenSet());
        require(lpToken != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());
        s.lpToken = lpToken;
        emit IUniPoolPairCore.LPTokenSet(lpToken);
    }

    /// @notice Sets `lpSwapFeePips`, `protocolSwapFeePips`, `burnFeePips` and the protocol fee thresholds for the pair.
    /// @param lpSwapFeePips New fee going to liquidity providers.
    /// @param protocolSwapFeePips New fee going to the protocol.
    /// @param burnFeePips New burn fee retained in reserves when burning liquidity.
    /// @param protocolFeeThresholds New packed thresholds ({UniPoolPairPayments._encodeProtocolFeeThresholds}).
    function setFees(uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips, uint24 protocolFeeThresholds)
        external
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.lpSwapFeePips = lpSwapFeePips;
        s.protocolSwapFeePips = protocolSwapFeePips;
        s.burnFeePips = burnFeePips;
        s.protocolFeeThresholds = protocolFeeThresholds;
        emit IUniPoolPairCore.FeesUpdated(lpSwapFeePips, protocolSwapFeePips, burnFeePips);
        _emitProtocolFeeThresholds(protocolFeeThresholds);
    }

    /// @notice Sets the dynamic-fee parameters (Curve V2 `out_fee` / `fee_gamma`).
    /// @param lpSwapOutFeePips New LP fee bound at deep pool imbalance.
    /// @param swapFeeGamma New dynamic-fee `fee_gamma` (WAD); LARGER is flatter, towards `mid_fee`.
    function setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.lpSwapOutFeePips = lpSwapOutFeePips;
        s.swapFeeGamma = swapFeeGamma;
        emit IUniPoolPairCore.DynamicFeeUpdated(lpSwapOutFeePips, swapFeeGamma);
    }

    /// @notice Sets the per-lend-status maker-fee split: the share of a filled order's LP fee at the static mid rate
    /// redirected to its maker (the LP reserve keeps the rest), keyed by the order's binary lend status.
    /// @param makerFeeLentPips New share for filled lent (yield-earning) orders (<= PIPS).
    /// @param makerFeeNonLentPips New share for filled non-lent orders (<= PIPS).
    function setMakerFees(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) external {
        // each share is a fraction of its fill's mid-rate LP fee — above PIPS the maker would take more than it and
        // the LP reserve's complement would underflow; no accrual preamble (the split gates FUTURE fills only)
        require(
            makerFeeLentPips <= PIPS && makerFeeNonLentPips <= PIPS,
            IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax()
        );
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.makerFeeLentPips = makerFeeLentPips;
        s.makerFeeNonLentPips = makerFeeNonLentPips;
        emit IUniPoolPairCore.MakerFeesUpdated(makerFeeLentPips, makerFeeNonLentPips);
    }

    /// @notice Sets the utilization swap-fee surcharge parameters; a zero max disables the surcharge.
    /// @param utilizationFeeMaxPips New LP surcharge at full depletion of the out-side pricing reserve.
    /// @param utilizationKinkBps New out-side borrow utilization where the surcharge ramp starts.
    function setUtilizationFee(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.utilizationFeeMaxPips = utilizationFeeMaxPips;
        s.utilizationKinkBps = utilizationKinkBps;
        emit IUniPoolPairCore.UtilizationFeeUpdated(utilizationFeeMaxPips, utilizationKinkBps);
    }

    /// @notice Sets `protocolLoanFeePips` for the specified token.
    /// @param protocolLoanFeePips The value of the loan fee, in pips.
    /// @param isToken0 Whether to update the fee for token0 (true) or token1 (false) loans.
    function setProtocolLoanFeePips(uint24 protocolLoanFeePips, bool isToken0) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        token.protocolLoanFeePips = protocolLoanFeePips;
        emit IUniPoolPairCore.LoanFeeUpdated(address(token.tokenAddress), protocolLoanFeePips);
    }

    /// @notice Sets the interest rate parameters for the borrow curve; accrues the pending window first.
    /// @param params The interest rate model parameters.
    /// @param isToken0 True if interest rate of token 0 should be updated, false otherwise.
    function setInterestRates(InterestParams calldata params, bool isToken0) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;

        // settle the pending accrual window at the OLD curve first: whatever curve is
        // stored when the next accrual runs prices the WHOLE elapsed window — a change must be PROSPECTIVE, never
        // retroactive. For the protocol fee this is also what keeps booked state invariant: the cut on still-unpaid
        // interest stays what was booked (`unrealizedInterestCut` tracks it), so neither the fee pot, the supplier
        // receivable nor the outstanding front is re-valued by the change — a raise cannot strand a front above its
        // backing and a lower cannot free a phantom fee slice
        State.updateState();

        token.protocolInterestFeePips = params.protocolInterestFeePips;
        token.optimalPointBps = params.optimalPointBps;
        token.interestRateBaseBps = params.interestRateBaseBps;
        token.interestRateOptimalBps = params.interestRateOptimalBps;
        token.interestRateAddBps = params.interestRateAddBps;
        emit IUniPoolPairCore.InterestRatesUpdated(
            address(token.tokenAddress),
            params.protocolInterestFeePips,
            params.optimalPointBps,
            params.interestRateBaseBps,
            params.interestRateOptimalBps,
            params.interestRateAddBps
        );
        State.emitSync();
    }

    /// @notice Sets one token side's shared lend-budget factor; runs the accrual preamble first.
    /// @param isToken0 Whether to update the token0 side (true) or the token1 side (false).
    /// @param lendFactorBps The new shared lend-budget factor in basis points (<= `MAX_LEND_FACTOR_BPS`).
    function setLendFactor(bool isToken0, uint32 lendFactorBps) external {
        // a factor above BPS is legitimate (a MULTIPLE of the reserve); only absurd values are rejected. No lower
        // bound: zero stops new lending on the side and lent principal counting toward the side cap; repays never
        // read the factor
        require(lendFactorBps <= Constants.MAX_LEND_FACTOR_BPS, IUniPoolPairCore.UniPoolPairLendFactorExceedsMax());
        // settle the pending accrual window at the OLD factor first: the factor is a budget
        // (`lendFactorBps·pricingReserve/BPS`, read by the lend, supply and lent-order admission gates and by
        // {UniPoolPairAvailability._calcSideCap}), and a budget under the lent total shrinks the rate
        // denominator
        State.updateState();
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        token.lendFactorBps = lendFactorBps;
        emit IUniPoolPairCore.LendFactorUpdated(isToken0, lendFactorBps);
        State.emitSync();
    }

    /// @notice Sets the maximum ratio of all liquidity that can be borrowed; accrues the pending window first.
    /// @param borrowLimitBps Borrow limit expressed in basis points.
    function setBorrowLimitBps(uint16 borrowLimitBps) external {
        // settle the pending accrual window at the OLD capacity first: the limit is the reserve term of the rate
        // denominator ({UniPoolPairAvailability._calcSideCap})
        State.updateState();
        Utils._getMainStorage().borrowLimitBps = borrowLimitBps;
        emit IUniPoolPairCore.BorrowLimitBpsUpdated(borrowLimitBps);
        State.emitSync();
    }

    /// @notice Sets the borrowable fraction of the lent escrow: side capacity =
    /// `borrowLimitBps·pricingReserve + lendBorrowBps·lentTotal`; accrues the pending window first.
    /// @param lendBorrowBps The new borrowable fraction of the lent escrow in basis points.
    function setLendBorrowBps(uint16 lendBorrowBps) external {
        // settle the pending accrual window at the OLD capacity first: the fraction changes the rate denominator
        State.updateState();
        Utils._getMainStorage().lendBorrowBps = lendBorrowBps;
        emit IUniPoolPairCore.LendBorrowBpsUpdated(lendBorrowBps);
        State.emitSync();
    }

    /// @notice Sets the liquidation penalty.
    /// @param liquidationPenaltyBps Penalty fee in basis points applied to liquidated positions.
    function setLiquidationPenaltyBps(uint16 liquidationPenaltyBps) external {
        Utils._getMainStorage().liquidationPenaltyBps = liquidationPenaltyBps;
        emit IUniPoolPairCore.LiquidationPenaltyBpsUpdated(liquidationPenaltyBps);
    }

    /// @notice Sets the maximum borrow ratio versus available liquidity (tick and tick range).
    /// @param maxBorrowPerTickBps Max borrow ratio per tick in basis points.
    /// @param maxBorrowPerTickRangeBps Max borrow ratio per tick range in basis points.
    function setMaxBorrowPerTickAndRange(uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.maxBorrowPerTickBps = maxBorrowPerTickBps;
        s.maxBorrowPerTickRangeBps = maxBorrowPerTickRangeBps;
        emit IUniPoolPairCore.MaxBorrowPerTickAndRangeUpdated(maxBorrowPerTickBps, maxBorrowPerTickRangeBps);
    }

    /// @notice Sets the tick buffer.
    /// @param tickBuffer Minimum tick gap between the current tick and the liquidation tick.
    function setTickBuffer(int16 tickBuffer) external {
        Utils._getMainStorage().tickBuffer = tickBuffer;
        emit IUniPoolPairCore.TickBufferUpdated(tickBuffer);
    }

    /// @notice Sets the tick range size, keeping the grid's `lnBase`, `minTick` and `maxTick`.
    /// @param tickRangeSize Size of a tick range, in ticks (`1..TickMath.MAX_RANGE_SIZE`).
    function setTickRangeSize(uint16 tickRangeSize) external {
        // no accrual preamble: the range size gates FUTURE borrows and lent placements only, no accrual-bearing state
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.tickGrid = TickMath._withRangeSize(s.tickGrid, tickRangeSize);
        emit IUniPoolPairCore.TickRangeSizeUpdated(tickRangeSize);
    }

    /// @notice Reverts unless a min-order floor clears BOTH of the parameter's independent duties.
    /// @param minTokenAmount The candidate floor in the side's raw native units.
    /// @param precision The side's raw-to-value scale, `10 ** (18 - decimals)`.
    function _requireMinTokenAmountFloors(uint256 minTokenAmount, uint256 precision) internal pure {
        // ECONOMIC duty, denominated in VALUE and therefore decimals-scaling: what a dust order COSTS to place;
        // checked FIRST so a floor that is cheap in both domains names the economic breach
        require(
            minTokenAmount * precision >= FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR,
            IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor()
        );
        // SAFETY duty, denominated in RAW UNITS and therefore decimals-INDEPENDENT: a member's rounding loss on a
        // deeply filled or rescaled bucket is a few units of its leg, so the smallest position must hold enough
        require(
            minTokenAmount >= FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS,
            IUniPoolPairCore.UniPoolPairMinTokenAmountBelowRawFloor()
        );
    }

    /// @param token The per-token state to initialize.
    /// @param tokenAddress The side's underlying token.
    /// @param config The creation config carrying the (side-shared) per-token parameters.
    function _initializeTokenSide(TokenStorage storage token, IERC20 tokenAddress, PairCreationConfig calldata config)
        private
    {
        token.tokenAddress = tokenAddress;
        token.protocolLoanFeePips = config.fees.protocolLoanFeePips;
        token.protocolInterestFeePips = config.interest.protocolInterestFeePips;
        token.optimalPointBps = config.interest.optimalPointBps;
        token.interestRateBaseBps = config.interest.interestRateBaseBps;
        token.interestRateOptimalBps = config.interest.interestRateOptimalBps;
        token.interestRateAddBps = config.interest.interestRateAddBps;
        token.lendFactorBps = config.interest.lendFactorBps;
        // SAFETY: `RAY < 2^184`
        // forge-lint: disable-next-line(unsafe-typecast)
        token.interestMultiplier = uint184(RAY);
        token.supplyIndex = RAY;
        token.lowestTick = type(int24).max; // no loan yet
    }

    /// @param protocolFeeThresholds The pair's packed protocol fee thresholds, emitted decoded.
    function _emitProtocolFeeThresholds(uint24 protocolFeeThresholds) private {
        emit IUniPoolPairCore.ProtocolFeeThresholdsUpdated(
            Payments._protocolFeeThreshold(protocolFeeThresholds, true),
            Payments._protocolFeeThreshold(protocolFeeThresholds, false)
        );
    }
}
