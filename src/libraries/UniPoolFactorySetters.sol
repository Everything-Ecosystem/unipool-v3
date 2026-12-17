// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../interfaces/IUniPoolPair.sol";
import { MAX_FEE_GAMMA } from "./CryptoSwapConstants.sol";
import { BPS, BPS_TO_PIPS, PIPS, WAD } from "./UniPoolConstants.sol";
import { UniPoolFactoryConstants as Constants } from "./UniPoolFactoryConstants.sol";
import { UniPoolFactoryUtils as Utils } from "./UniPoolFactoryUtils.sol";
import { UniPoolPairPayments as PairPayments } from "./UniPoolPairPayments.sol";

/// @title The externally-linked setter fan-out for `UniPoolFactory`.
/// @notice Reached by `delegatecall`, so factory storage writes and event emissions land on the factory. Access
/// control stays on the factory wrapper — nothing here is authorized. Pair lists are taken as given, not checked
/// against `isPair`: the configurator is trusted to name the pairs it means.
library UniPoolFactorySetters {
    using FixedPointMathLib for uint256;

    /* ------------------------------- Addresses -------------------------------- */

    /// @notice Sets the capacity model on `pairs`, or the factory default when the list is empty.
    /// @param capacityModel The new capacity model.
    /// @param pairs The pairs to update; empty updates the factory default instead.
    function setCapacityModel(address capacityModel, IUniPoolPair[] calldata pairs) external {
        require(capacityModel != address(0), IUniPoolFactory.UniPoolFactoryInvalidAddress());

        uint256 len = pairs.length;
        for (uint256 i; i < len; i++) {
            pairs[i].setCapacityModel(ICapacityModel(capacityModel));
        }
        if (len > 0) return;

        Utils._getMainStorage().capacityModel = capacityModel;
        emit IUniPoolFactory.CapacityModelUpdated(capacityModel);
    }

    /// @notice Sets the fee collector on `pairs`, or the factory default when the list is empty.
    /// @param feeCollector The new fee collector.
    /// @param pairs The pairs to update; empty updates the factory default instead.
    function setFeeCollector(address feeCollector, IUniPoolPair[] calldata pairs) external {
        require(feeCollector != address(0), IUniPoolFactory.UniPoolFactoryInvalidAddress());

        uint256 len = pairs.length;
        for (uint256 i; i < len; i++) {
            pairs[i].setFeeCollector(feeCollector);
        }
        if (len > 0) return;

        Utils._getMainStorage().feeCollector = feeCollector;
        emit IUniPoolFactory.FeeCollectorUpdated(feeCollector);
    }

    /* ---------------------------------- Fees ---------------------------------- */

    /// @notice Sets the static swap fees, the burn fee and the protocol fee thresholds on `pairs`.
    /// @param lpSwapFeePips The new static LP swap fee in pips.
    /// @param protocolSwapFeePips The new protocol swap fee in pips.
    /// @param burnFeePips The new burn fee in pips.
    /// @param protocolFeeThresholdDigit0 The new token0 threshold's digit (<= 127).
    /// @param protocolFeeThresholdExponent0 The new token0 threshold's power of ten (<= 31).
    /// @param protocolFeeThresholdDigit1 The new token1 threshold's digit (<= 127).
    /// @param protocolFeeThresholdExponent1 The new token1 threshold's power of ten (<= 31).
    /// @param pairs The pairs to update.
    function setFees(
        uint24 lpSwapFeePips,
        uint24 protocolSwapFeePips,
        uint24 burnFeePips,
        uint8 protocolFeeThresholdDigit0,
        uint8 protocolFeeThresholdExponent0,
        uint8 protocolFeeThresholdDigit1,
        uint8 protocolFeeThresholdExponent1,
        IUniPoolPair[] calldata pairs
    ) external {
        _setFees(
            lpSwapFeePips,
            protocolSwapFeePips,
            burnFeePips,
            PairPayments._encodeProtocolFeeThresholds(
                protocolFeeThresholdDigit0,
                protocolFeeThresholdExponent0,
                protocolFeeThresholdDigit1,
                protocolFeeThresholdExponent1
            ),
            pairs
        );
    }

    /// @notice Sets the dynamic-fee parameters on `pairs`.
    /// @param lpSwapOutFeePips The new dynamic-fee upper bound in pips.
    /// @param swapFeeGamma The new dynamic-fee gamma; zero disables the dynamic fee.
    /// @param pairs The pairs to update.
    function setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma, IUniPoolPair[] calldata pairs) external {
        require(swapFeeGamma <= MAX_FEE_GAMMA, IUniPoolFactory.UniPoolFactoryInvalidDynamicFee());

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            if (swapFeeGamma != 0) {
                (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pairs[i].getFeesPips();
                require(lpSwapOutFeePips >= lpSwapFeePips, IUniPoolFactory.UniPoolFactoryInvalidDynamicFee());
                (uint24 utilizationFeeMaxPips,) = pairs[i].getUtilizationFee();
                // swapFeeGamma != 0 here, so {_worstCaseFees} picks `lpSwapOutFeePips` — the former inline sum
                _requireFeeEnvelope(
                    lpSwapFeePips,
                    lpSwapOutFeePips,
                    swapFeeGamma,
                    protocolSwapFeePips,
                    utilizationFeeMaxPips,
                    pairs[i].getLiquidationPenaltyBps()
                );
            }
            pairs[i].setDynamicFee(lpSwapOutFeePips, swapFeeGamma);
            // disabling can only shrink the worst-case fee, so only enabling re-checks the band
            if (swapFeeGamma != 0) _requireTickBufferCoversFeeBand(pairs[i]);
        }
    }

    /// @notice Sets the maker fee split on `pairs`.
    /// @param makerFeeLentPips The new lent-maker share of the mid-rate LP fee in pips.
    /// @param makerFeeNonLentPips The new non-lent-maker share of the mid-rate LP fee in pips.
    /// @param pairs The pairs to update.
    function setMakerFees(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips, IUniPoolPair[] calldata pairs) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setMakerFees(makerFeeLentPips, makerFeeNonLentPips);
        }
    }

    /// @notice Sets the utilization surcharge parameters on `pairs`.
    /// @param utilizationFeeMaxPips The new surcharge at full out-side reserve depletion in pips; zero disables it.
    /// @param utilizationKinkBps The new surcharge kink in bps (`>= BPS`).
    /// @param pairs The pairs to update.
    function setUtilizationFee(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps, IUniPoolPair[] calldata pairs)
        external
    {
        require(utilizationKinkBps >= BPS, IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap());
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            if (utilizationFeeMaxPips != 0) {
                (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pairs[i].getFeesPips();
                (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = pairs[i].getDynamicFeeParams();
                _requireFeeEnvelope(
                    lpSwapFeePips,
                    lpSwapOutFeePips,
                    swapFeeGamma,
                    protocolSwapFeePips,
                    utilizationFeeMaxPips,
                    pairs[i].getLiquidationPenaltyBps()
                );
            }
            pairs[i].setUtilizationFee(utilizationFeeMaxPips, utilizationKinkBps);
            // disabling can only shrink the worst-case fee, so only enabling re-checks the band
            if (utilizationFeeMaxPips != 0) _requireTickBufferCoversFeeBand(pairs[i]);
        }
    }

    /// @notice Sets the protocol loan fee on each `tokens` side.
    /// @param protocolLoanFeePips The new protocol loan fee in pips.
    /// @param tokens The pair/side targets to update.
    function setProtocolLoanFeePips(uint24 protocolLoanFeePips, PairToken[] calldata tokens) external {
        require(protocolLoanFeePips <= Constants.MAX_PROTOCOL_LOAN_FEE_PIPS, IUniPoolFactory.UniPoolExceedMax());

        uint256 len = tokens.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            tokens[i].pair.setProtocolLoanFeePips(protocolLoanFeePips, tokens[i].isToken0);
        }
    }

    /* -------------------------------- Interest -------------------------------- */

    /// @notice Sets the interest-rate curve on each `tokens` side; each pair accrues first.
    /// @param params The new interest parameters.
    /// @param tokens The pair/side targets to update.
    function setInterestRates(InterestParams calldata params, PairToken[] calldata tokens) external {
        require(
            params.protocolInterestFeePips <= Constants.MAX_PROTOCOL_INTEREST_FEE_PIPS,
            IUniPoolFactory.UniPoolExceedMax()
        );
        require(params.optimalPointBps < BPS, IUniPoolFactory.UniPoolExceedMax());
        require(params.optimalPointBps != 0, IUniPoolFactory.UniPoolZeroOptimalPoint());
        // widen before summing: three `uint32` legs can carry past `2^32` and would panic ahead of the bound below
        uint256 sumInterest =
            uint256(params.interestRateBaseBps) + params.interestRateOptimalBps + params.interestRateAddBps;
        require(sumInterest <= Constants.MAX_INTEREST_RATE_BPS, IUniPoolFactory.UniPoolExceedMaxInterest());

        uint256 len = tokens.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            tokens[i].pair.setInterestRates(params, tokens[i].isToken0);
        }
    }

    /// @notice Sets the shared lend-budget factor on each `tokens` side; each pair accrues first.
    /// @param lendFactorBps The new lend-budget factor in bps.
    /// @param tokens The pair/side targets to update.
    function setLendFactor(uint32 lendFactorBps, PairToken[] calldata tokens) external {
        // an empty list would be a silent no-op — reject it (as every per-pair-only setter does); the bound and the
        // event live on the pair
        uint256 len = tokens.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            tokens[i].pair.setLendFactor(tokens[i].isToken0, lendFactorBps);
        }
    }

    /* ------------------------------ Borrow risk ------------------------------- */

    /// @notice Sets the borrow limit on `pairs`; each pair accrues first.
    /// @param borrowLimitBps The new borrow limit in bps.
    /// @param pairs The pairs to update.
    function setBorrowLimitBps(uint16 borrowLimitBps, IUniPoolPair[] calldata pairs) external {
        require(borrowLimitBps < BPS, IUniPoolFactory.UniPoolExceedMax());

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setBorrowLimitBps(borrowLimitBps);
        }
    }

    /// @notice Sets the borrowable fraction of the lent escrow on `pairs`; each pair accrues first.
    /// @param lendBorrowBps The new borrowable fraction in bps.
    /// @param pairs The pairs to update.
    function setLendBorrowBps(uint16 lendBorrowBps, IUniPoolPair[] calldata pairs) external {
        // BPS = the whole lent escrow counts, 0 = the lent escrow adds no borrow capacity — both are valid settings
        require(lendBorrowBps <= BPS, IUniPoolFactory.UniPoolExceedMax());

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setLendBorrowBps(lendBorrowBps);
        }
    }

    /// @notice Sets the liquidation penalty on `pairs`, keeping it strictly above each pair's worst-case swap fee.
    /// @param liquidationPenaltyBps The new liquidation penalty in bps.
    /// @param pairs The pairs to update.
    function setLiquidationPenaltyBps(uint16 liquidationPenaltyBps, IUniPoolPair[] calldata pairs) external {
        require(
            liquidationPenaltyBps <= Constants.MAX_LIQUIDATION_PENALTY_BPS, IUniPoolFactory.UniPoolMaxPenaltyExceeded()
        );

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pairs[i].getFeesPips();
            (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = pairs[i].getDynamicFeeParams();
            (uint24 utilizationFeeMaxPips,) = pairs[i].getUtilizationFee();
            // liquidation penalty must remain strictly above the pair's WORST-CASE swap fee: a static ordering in
            // pips only; the borrow-cost floor is enforced per borrow by {UniPoolPairBorrow._validateBorrowCost}
            require(
                _worstCaseFees(
                        lpSwapFeePips, lpSwapOutFeePips, swapFeeGamma, protocolSwapFeePips, utilizationFeeMaxPips
                    ) < uint256(liquidationPenaltyBps) * BPS_TO_PIPS,
                IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty()
            );
            pairs[i].setLiquidationPenaltyBps(liquidationPenaltyBps);
        }
    }

    /// @notice Sets the per-tick and per-range borrow caps on `pairs`.
    /// @param maxBorrowPerTickBps The new per-tick cap in bps.
    /// @param maxBorrowPerTickRangeBps The new per-range cap in bps.
    /// @param pairs The pairs to update.
    function setMaxBorrowPerTickAndRange(
        uint32 maxBorrowPerTickBps,
        uint32 maxBorrowPerTickRangeBps,
        IUniPoolPair[] calldata pairs
    ) external {
        require(maxBorrowPerTickBps <= Constants.MAX_BORROW_PER_TICK_BPS, IUniPoolFactory.UniPoolExceedMax());
        require(maxBorrowPerTickRangeBps <= Constants.MAX_BORROW_PER_TICK_RANGE_BPS, IUniPoolFactory.UniPoolExceedMax());

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setMaxBorrowPerTickAndRange(maxBorrowPerTickBps, maxBorrowPerTickRangeBps);
        }
    }

    /// @notice Sets the liquidation tick buffer on `pairs`, keeping it at or above each pair's fee band.
    /// @param tickBuffer The new tick buffer.
    /// @param pairs The pairs to update.
    function setTickBuffer(int16 tickBuffer, IUniPoolPair[] calldata pairs) external {
        // an int16 buffer above any stored tick stays below `int24.max` ({TickMath.TICK_CAP}): no upper bound needed
        require(tickBuffer >= 0, IUniPoolFactory.UniPoolFactoryInvalidTickBuffer());

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setTickBuffer(tickBuffer);
            _requireTickBufferCoversFeeBand(pairs[i]);
        }
    }

    /// @notice Sets the factory's correction delay, the step the tick-buffer coupling charges ({_minTickBuffer}).
    /// @param correctionDelay The new correction delay, in seconds.
    function setCorrectionDelay(uint64 correctionDelay) external {
        require(
            correctionDelay >= Constants.MIN_CORRECTION_DELAY && correctionDelay <= Constants.MAX_PRICE_DECAY,
            IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay()
        );
        Utils._getMainStorage().correctionDelay = correctionDelay;
        emit IUniPoolFactory.CorrectionDelayUpdated(correctionDelay);
    }

    /// @notice Sets the tick range size on `pairs`.
    /// @param tickRangeSize The new range size, in ticks.
    /// @param pairs The pairs to update.
    function setTickRangeSize(uint16 tickRangeSize, IUniPoolPair[] calldata pairs) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setTickRangeSize(tickRangeSize);
        }
    }

    /* ------------------------------ Swap & curve ------------------------------ */

    /// @notice Sets the swap spread guard tolerance on `pairs`, keeping each pair's tick buffer at or above its fee
    /// band.
    /// @param swapPriceToleranceBps The new tolerance in bps.
    /// @param pairs The pairs to update.
    function setSwapPriceToleranceBps(uint16 swapPriceToleranceBps, IUniPoolPair[] calldata pairs) external {
        require(
            swapPriceToleranceBps >= Constants.MIN_SWAP_PRICE_TOLERANCE_BPS,
            IUniPoolFactory.UniPoolFactoryInvalidSwapPriceTolerance()
        );

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setSwapPriceToleranceBps(swapPriceToleranceBps);
            _requireTickBufferCoversFeeBand(pairs[i]);
        }
    }

    /// @notice Starts an A/gamma ramp on `pairs`.
    /// @param futureAnn The ramp's target `ann`.
    /// @param futureGamma The ramp's target `gamma`.
    /// @param futureTime The ramp's end timestamp.
    /// @param pairs The pairs to update.
    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime, IUniPoolPair[] calldata pairs)
        external
    {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].rampAGamma(futureAnn, futureGamma, futureTime);
        }
    }

    /// @notice Freezes any running A/gamma ramp on `pairs` at its current value.
    /// @param pairs The pairs to update.
    function stopRampAGamma(IUniPoolPair[] calldata pairs) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].stopRampAGamma();
        }
    }

    /// @notice Sets the repeg parameters on `pairs`.
    /// @param allowedExtraProfit The new repeg profit threshold.
    /// @param adjustmentStep The new repeg step.
    /// @param maTime The new moving-average time.
    /// @param pairs The pairs to update.
    function setRepegParams(
        uint64 allowedExtraProfit,
        uint64 adjustmentStep,
        uint64 maTime,
        IUniPoolPair[] calldata pairs
    ) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setRepegParams(allowedExtraProfit, adjustmentStep, maTime);
        }
    }

    /// @notice Sets the lending-band price decay on `pairs`, keeping each pair's tick buffer at or above its fee band;
    /// each pair settles its band advance first.
    /// @param priceDecay The new price decay.
    /// @param pairs The pairs to update.
    function setPriceDecay(uint64 priceDecay, IUniPoolPair[] calldata pairs) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setPriceDecay(priceDecay);
            _requireTickBufferCoversFeeBand(pairs[i]);
        }
    }

    /// @notice Forces a gate-free repeg on `pairs`.
    /// @param pairs The pairs to force-repeg.
    /// @return committed_ Per pair, whether a candidate step existed and committed.
    function forceRepeg(IUniPoolPair[] calldata pairs) external returns (bool[] memory committed_) {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        committed_ = new bool[](len);
        for (uint256 i; i < len; i++) {
            committed_[i] = pairs[i].forceRepeg();
        }
    }

    /* --------------------------------- Orders --------------------------------- */

    /// @notice Sets one side's minimum position size on `pairs`.
    /// @dev The floor is load-bearing beyond placement: it also bounds a borrow's principal, the residue a partial
    /// cancel or repay must leave, and the residual a partial fill must leave in a bucket.
    /// All but the placement and borrow gates read it LIVE ({IUniPoolPairCore.setMinTokenAmount}), so a raise
    /// reaches open positions: a bucket resting at or under the new floor fills only whole, and partial cancels and
    /// repays under it revert. A loan's derived collateral is NOT bounded by it (see `MIN_COLLATERAL_RAW_UNITS`).
    /// @param isToken0 Whether the floor applies to the token0 side.
    /// @param minTokenAmount The new floor in raw token units.
    /// @param pairs The pairs to update.
    function setMinTokenAmount(bool isToken0, uint128 minTokenAmount, IUniPoolPair[] calldata pairs) external {
        // new pairs take their floors from `config.orders.minTokenAmountValue` (18-decimal value unit) while this
        // per-pair setter takes RAW token units, so an empty list has no coherent target — reject it (as every
        // per-pair-only setter does); the > 0 bound and the event live on the pair
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setMinTokenAmount(isToken0, minTokenAmount);
        }
    }

    /// @notice Sets the LENT limit-order capacity factor on `pairs`.
    /// @param lentOrderFactorBps The new factor in bps; zero blocks LENT placement.
    /// @param pairs The pairs to update.
    function setLentOrderFactor(uint32 lentOrderFactorBps, IUniPoolPair[] calldata pairs) external {
        // per-pair knob: new pairs are seeded at `initialize` from the factory constants, so an empty list has no
        // coherent target (the setMinTokenAmount pattern); the bound and the event live on the pair
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setLentOrderFactor(lentOrderFactorBps);
        }
    }

    /// @notice Sets the per-call collected-tick bounds on `pairs`.
    /// @param minFillTicks The new lower bound.
    /// @param maxFillTicks The new upper bound.
    /// @param pairs The pairs to update.
    function setFillTicks(uint16 minFillTicks, uint16 maxFillTicks, IUniPoolPair[] calldata pairs) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setFillTicks(minFillTicks, maxFillTicks);
        }
    }

    /* ---------------------------------- Pause --------------------------------- */

    /// @notice Pauses or unpauses the entry points in `flags` on `pairs`.
    /// @param flags The entry points to update.
    /// @param paused True to pause them, false to unpause them.
    /// @param pairs The pairs to update.
    function setPaused(uint64 flags, bool paused, IUniPoolPair[] calldata pairs) external {
        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            pairs[i].setPaused(flags, paused);
        }
    }

    /// @notice Requires a fan-out target list to be non-empty — the shared guard of every multi-pair setter.
    /// @param len The target list length.
    function _requireNonEmpty(uint256 len) internal pure {
        require(len > 0, IUniPoolFactory.UniPoolFactoryEmptyPairs());
    }

    /// @notice Requires the worst-case swap fee to stay inside the protocol cap AND strictly below the liquidation
    /// penalty — the shared envelope behind {setFees}, {setDynamicFee}, {setUtilizationFee} and the pair-creation
    /// config validation.
    /// @param lpSwapFeePips Static LP fee in pips, used when the dynamic fee is disabled.
    /// @param lpSwapOutFeePips Upper bound of the dynamic LP fee in pips.
    /// @param swapFeeGamma Dynamic-fee gamma; zero disables the dynamic LP fee.
    /// @param protocolSwapFeePips Protocol (pool) fee in pips.
    /// @param utilizationFeeMaxPips Upper bound of the utilization surcharge in pips; zero disables the surcharge.
    /// @param liquidationPenaltyBps The penalty (bps) the worst-case fee must stay strictly below.
    function _requireFeeEnvelope(
        uint24 lpSwapFeePips,
        uint24 lpSwapOutFeePips,
        uint64 swapFeeGamma,
        uint24 protocolSwapFeePips,
        uint24 utilizationFeeMaxPips,
        uint256 liquidationPenaltyBps
    ) internal pure {
        uint256 worstFees = _worstCaseFees(
            lpSwapFeePips, lpSwapOutFeePips, swapFeeGamma, protocolSwapFeePips, utilizationFeeMaxPips
        );
        require(worstFees <= Constants.MAX_COMBINED_SWAP_FEES_PIPS, IUniPoolFactory.UniPoolExceedMaxFees());
        // the WORST-CASE swap fee must remain strictly below the liquidation penalty: a static ordering in pips only;
        // the borrow-cost floor is enforced per borrow by {UniPoolPairBorrow._validateBorrowCost}
        require(worstFees < liquidationPenaltyBps * BPS_TO_PIPS, IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty());
    }

    /// @notice Worst-case total swap fee: the dynamic LP fee peaks at `lpSwapOutFeePips` when enabled (`swapFeeGamma !=
    /// 0`), at the static `lpSwapFeePips` otherwise, plus the maxed utilization surcharge and `protocolSwapFeePips`.
    /// @param lpSwapFeePips Static LP fee in pips, used when the dynamic fee is disabled.
    /// @param lpSwapOutFeePips Upper bound of the dynamic LP fee in pips.
    /// @param swapFeeGamma Dynamic-fee gamma; zero disables the dynamic LP fee.
    /// @param protocolSwapFeePips Protocol (pool) fee in pips.
    /// @param utilizationFeeMaxPips Upper bound of the utilization surcharge in pips; zero disables the surcharge.
    /// @return worstFees_ Worst-case total swap fee in pips.
    function _worstCaseFees(
        uint24 lpSwapFeePips,
        uint24 lpSwapOutFeePips,
        uint64 swapFeeGamma,
        uint24 protocolSwapFeePips,
        uint24 utilizationFeeMaxPips
    ) internal pure returns (uint256 worstFees_) {
        worstFees_ = uint256(swapFeeGamma == 0 ? lpSwapFeePips : lpSwapOutFeePips) + protocolSwapFeePips
            + utilizationFeeMaxPips;
    }

    /// @notice Requires `pair`'s live tick buffer to be at least {_minTickBuffer} of its live configuration — the
    /// coupling behind {setFees}, {setDynamicFee}, {setUtilizationFee}, {setTickBuffer}, {setSwapPriceToleranceBps}
    /// and {setPriceDecay}, read after the setter's write.
    /// @param pair The pair to check.
    function _requireTickBufferCoversFeeBand(IUniPoolPair pair) internal view {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pair.getFeesPips();
        (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = pair.getDynamicFeeParams();
        (uint24 utilizationFeeMaxPips,) = pair.getUtilizationFee();
        (uint64 lnBase,,,) = pair.getTickGrid();
        uint256 minTickBuffer = _minTickBuffer(
            lnBase,
            _worstCaseFees(lpSwapFeePips, lpSwapOutFeePips, swapFeeGamma, protocolSwapFeePips, utilizationFeeMaxPips),
            pair.getSwapPriceToleranceBps(),
            pair.getPriceDecay(),
            Utils._getMainStorage().correctionDelay
        );
        // a stored buffer is never negative (INV-FACTORY-12), so the widening is exact
        require(
            uint256(int256(pair.getTickBuffer())) >= minTickBuffer,
            IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand()
        );
    }

    /// @notice The smallest tick buffer a pair admits: its fee band edge to edge, `1 / (1 − f)² − 1`, plus one
    /// correction delay of band decay at its spread tolerance, `tolerance · min(1, correctionDelay / priceDecay)`, in
    /// ticks of its grid.
    /// @param lnBase The pair grid's `ln(base)` (WAD, nonzero).
    /// @param worstFeePips The pair's worst-case swap fee in pips ({_worstCaseFees}).
    /// @param swapPriceToleranceBps The pair's spread-guard tolerance in bps; `type(uint16).max` disables the guard.
    /// @param priceDecay The pair's band decay window in seconds.
    /// @param correctionDelay The factory's correction delay in seconds ({setCorrectionDelay}).
    /// @return minTickBuffer_ The smallest admitted tick buffer; zero with the spread guard disabled.
    function _minTickBuffer(
        uint256 lnBase,
        uint256 worstFeePips,
        uint16 swapPriceToleranceBps,
        uint64 priceDecay,
        uint64 correctionDelay
    ) internal pure returns (uint256 minTickBuffer_) {
        // no finite buffer bounds a push the guard does not cap: disabling it waives the coupling
        if (swapPriceToleranceBps == type(uint16).max) return minTickBuffer_;
        uint256 fee = worstFeePips * (WAD / PIPS);
        if (fee >= WAD) return type(uint256).max;
        uint256 tolerance = uint256(swapPriceToleranceBps) * (WAD / BPS);
        // round up throughout: the band `1 / (1 − f)² − 1 = f · (2 − f) / (1 − f)²` and the step bound the
        // log-price distances they stand for from above
        uint256 step = priceDecay <= correctionDelay ? tolerance : (tolerance * correctionDelay).divUp(priceDecay);
        uint256 band = ((fee * (2 * WAD - fee)).divUp(WAD - fee) * WAD).divUp(WAD - fee);
        minTickBuffer_ = (band + step).divUp(lnBase);
    }

    /// @param lpSwapFeePips The new static LP swap fee in pips.
    /// @param protocolSwapFeePips The new protocol swap fee in pips.
    /// @param burnFeePips The new burn fee in pips.
    /// @param protocolFeeThresholds The new packed protocol fee thresholds.
    /// @param pairs The pairs to update.
    function _setFees(
        uint24 lpSwapFeePips,
        uint24 protocolSwapFeePips,
        uint24 burnFeePips,
        uint24 protocolFeeThresholds,
        IUniPoolPair[] calldata pairs
    ) private {
        require(lpSwapFeePips >= Constants.MIN_LP_SWAP_FEE_PIPS, IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor());
        require(
            uint256(lpSwapFeePips) + protocolSwapFeePips <= Constants.MAX_COMBINED_SWAP_FEES_PIPS,
            IUniPoolFactory.UniPoolExceedMaxFees()
        );
        require(burnFeePips <= Constants.MAX_BURN_FEE_PIPS, IUniPoolFactory.UniPoolExceedMax());

        uint256 len = pairs.length;
        _requireNonEmpty(len);

        for (uint256 i; i < len; i++) {
            (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = pairs[i].getDynamicFeeParams();
            require(
                swapFeeGamma == 0 || lpSwapFeePips <= lpSwapOutFeePips,
                IUniPoolFactory.UniPoolFactoryInvalidDynamicFee()
            );
            (uint24 utilizationFeeMaxPips,) = pairs[i].getUtilizationFee();
            _requireFeeEnvelope(
                lpSwapFeePips,
                lpSwapOutFeePips,
                swapFeeGamma,
                protocolSwapFeePips,
                utilizationFeeMaxPips,
                pairs[i].getLiquidationPenaltyBps()
            );
            pairs[i].setFees(lpSwapFeePips, protocolSwapFeePips, burnFeePips, protocolFeeThresholds);
            _requireTickBufferCoversFeeBand(pairs[i]);
        }
    }
}
