// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "./UniPoolTypes.sol";
import { ICapacityModel } from "./interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "./interfaces/IUniPoolFactory.sol";
import { IUniPoolPairCore } from "./interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "./interfaces/IUniPoolPairViews.sol";
import { TickMath } from "./libraries/TickMath.sol";
import { UniPoolPairAvailability as Availability } from "./libraries/UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "./libraries/UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairFees as Fees } from "./libraries/UniPoolPairFees.sol";
import { UniPoolPairGetters as Getters } from "./libraries/UniPoolPairGetters.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "./libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPayments as Payments } from "./libraries/UniPoolPairPayments.sol";
import { UniPoolPairPriceEma as PriceEma } from "./libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./libraries/UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "./libraries/UniPoolPairRepeg.sol";
import { UniPoolPairState as State } from "./libraries/UniPoolPairState.sol";
import { UniPoolPairSwap as SwapLib } from "./libraries/UniPoolPairSwap.sol";
import { UniPoolPairSwapFencePreview as SwapFence } from "./libraries/UniPoolPairSwapFencePreview.sol";
import { UniPoolPairTicks as Ticks } from "./libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./libraries/UniPoolPairUtils.sol";

/// @title UniPoolPairViews
/// @notice The pair's view surface, executed in the pair's storage context via the pair's fallback
/// delegatecall; view-only by construction, so it can never write pair state. Direct calls run against this
/// contract's own empty storage and return zero values — always read through the pair address.
contract UniPoolPairViews is IUniPoolPairViews {
    using SafeCastLib for uint256;

    /// @inheritdoc IUniPoolPairViews
    function DELEGATION_TYPEHASH() external pure returns (bytes32 typehash_) {
        typehash_ = Constants.DELEGATION_TYPEHASH;
    }

    /// @inheritdoc IUniPoolPairViews
    function ACTION_TYPEHASH() external pure returns (bytes32 typehash_) {
        typehash_ = Constants.ACTION_TYPEHASH;
    }

    /// @inheritdoc IUniPoolPairViews
    function getNonceBitmap(address owner, uint256 wordPos) external view returns (uint256 bitmap_) {
        bitmap_ = Utils._getMainStorage().nonceBitmap[owner][wordPos];
    }

    /// @inheritdoc IUniPoolPairViews
    function getFactory() external view returns (IUniPoolFactory factory_) {
        factory_ = Utils._getMainStorage().factory;
    }

    /// @inheritdoc IUniPoolPairViews
    function getCapacityModel() external view returns (ICapacityModel capacityModel_) {
        capacityModel_ = Utils._getMainStorage().capacityModel;
    }

    /// @inheritdoc IUniPoolPairViews
    function getFeeCollector() external view returns (address feeCollector_) {
        feeCollector_ = Utils._getMainStorage().feeCollector;
    }

    /// @inheritdoc IUniPoolPairViews
    function getTokens() external view returns (IERC20 token0_, IERC20 token1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        token0_ = s.token0.tokenAddress;
        token1_ = s.token1.tokenAddress;
    }

    /// @inheritdoc IUniPoolPairViews
    function getFeesPips()
        external
        view
        returns (uint24 lpSwapFeePips_, uint24 protocolSwapFeePips_, uint24 burnFeePips_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        lpSwapFeePips_ = s.lpSwapFeePips;
        protocolSwapFeePips_ = s.protocolSwapFeePips;
        burnFeePips_ = s.burnFeePips;
    }

    /// @inheritdoc IUniPoolPairViews
    function getProtocolFeeThresholds()
        external
        view
        returns (uint256 protocolFeeThreshold0_, uint256 protocolFeeThreshold1_)
    {
        uint24 thresholds = Utils._getMainStorage().protocolFeeThresholds;
        protocolFeeThreshold0_ = Payments._protocolFeeThreshold(thresholds, true);
        protocolFeeThreshold1_ = Payments._protocolFeeThreshold(thresholds, false);
    }

    /// @inheritdoc IUniPoolPairViews
    function getDynamicFeeParams() external view returns (uint24 lpSwapOutFeePips_, uint64 swapFeeGamma_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        lpSwapOutFeePips_ = s.lpSwapOutFeePips;
        swapFeeGamma_ = s.swapFeeGamma;
    }

    /// @inheritdoc IUniPoolPairViews
    function getMakerFeesPips() external view returns (uint24 makerFeeLentPips_, uint24 makerFeeNonLentPips_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        makerFeeLentPips_ = s.makerFeeLentPips;
        makerFeeNonLentPips_ = s.makerFeeNonLentPips;
    }

    /// @inheritdoc IUniPoolPairViews
    function getUtilizationFee() external view returns (uint24 utilizationFeeMaxPips_, uint16 utilizationKinkBps_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        utilizationFeeMaxPips_ = s.utilizationFeeMaxPips;
        utilizationKinkBps_ = s.utilizationKinkBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getProtocolLoanFeesPips() external view returns (uint24 protocolLoanFee0_, uint24 protocolLoanFee1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        protocolLoanFee0_ = s.token0.protocolLoanFeePips;
        protocolLoanFee1_ = s.token1.protocolLoanFeePips;
    }

    /// @inheritdoc IUniPoolPairViews
    function getAccumulatedProtocolFees()
        external
        view
        returns (uint256 protocolFeeToken0_, uint256 protocolFeeToken1_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        protocolFeeToken0_ = s.token0.protocolFeesAccumulated;
        protocolFeeToken1_ = s.token1.protocolFeesAccumulated;
    }

    /// @inheritdoc IUniPoolPairViews
    function getRealizedFeeReserve(bool isToken0) external view returns (uint256 reserved_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        reserved_ = Claim._realizedFeeReserve(isToken0 ? s.token0 : s.token1);
    }

    /// @inheritdoc IUniPoolPairViews
    function getRoundingSurplus(bool isToken0) external view returns (int256 ownerless_, uint256 skimmable_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (ownerless_, skimmable_) = Claim.roundingSurplus(isToken0 ? s.token0 : s.token1);
    }

    /// @inheritdoc IUniPoolPairViews
    function getInterestParams()
        external
        view
        returns (InterestParams memory paramsToken0_, InterestParams memory paramsToken1_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        paramsToken0_ = Getters._getInterestParams(s.token0);
        paramsToken1_ = Getters._getInterestParams(s.token1);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLendFactor(bool isToken0) external view returns (uint32 lendFactorBps_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        lendFactorBps_ = (isToken0 ? s.token0 : s.token1).lendFactorBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getLendBorrowBps() external view returns (uint16 lendBorrowBps_) {
        lendBorrowBps_ = Utils._getMainStorage().lendBorrowBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getInterestMultiplier0() external view returns (uint256 multiplier_) {
        multiplier_ = Utils._getMainStorage().token0.interestMultiplier;
    }

    /// @inheritdoc IUniPoolPairViews
    function getInterestMultiplier1() external view returns (uint256 multiplier_) {
        multiplier_ = Utils._getMainStorage().token1.interestMultiplier;
    }

    /// @inheritdoc IUniPoolPairViews
    function previewInterestMultiplier0(uint256 timestamp) external view returns (uint256 multiplier_) {
        multiplier_ = Getters.previewInterestMultiplier(true, timestamp);
    }

    /// @inheritdoc IUniPoolPairViews
    function previewInterestMultiplier1(uint256 timestamp) external view returns (uint256 multiplier_) {
        multiplier_ = Getters.previewInterestMultiplier(false, timestamp);
    }

    /// @inheritdoc IUniPoolPairViews
    function calcVariableInterestRate0() external view returns (uint256 rate_) {
        rate_ = Getters.calcVariableInterestRate(true);
    }

    /// @inheritdoc IUniPoolPairViews
    function calcVariableInterestRate1() external view returns (uint256 rate_) {
        rate_ = Getters.calcVariableInterestRate(false);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLastYieldAccumulator() external view returns (uint256 yieldAcc0_, uint256 yieldAcc1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // each token's yield is its own supply index `L`
        yieldAcc0_ = s.token0.supplyIndex;
        yieldAcc1_ = s.token1.supplyIndex;
    }

    /// @inheritdoc IUniPoolPairViews
    function previewYieldAccumulator(bool isToken0) external view returns (uint256 yieldAcc_) {
        // the collateral yield for these loans is the collateral side's supply index (token0 loans → token1's `L`),
        // projected to now: the value the next state update commits and an exit in this block prices at
        yieldAcc_ = Getters.previewSupplyIndex(!isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLastUpdateTimestamp() external view returns (uint64 timestamp_) {
        timestamp_ = Utils._getMainStorage().lastUpdateTimestamp;
    }

    /// @inheritdoc IUniPoolPairViews
    function getBorrowLimitBps() external view returns (uint16 borrowLimitBps_) {
        borrowLimitBps_ = Utils._getMainStorage().borrowLimitBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getLiquidationPenaltyBps() external view returns (uint16 liquidationPenaltyBps_) {
        liquidationPenaltyBps_ = Utils._getMainStorage().liquidationPenaltyBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getMaxBorrowPerTickAndRange()
        external
        view
        returns (uint32 maxBorrowPerTickBps_, uint32 maxBorrowPerTickRangeBps_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        maxBorrowPerTickBps_ = s.maxBorrowPerTickBps;
        maxBorrowPerTickRangeBps_ = s.maxBorrowPerTickRangeBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getTickBuffer() external view returns (int16 tickBuffer_) {
        tickBuffer_ = Utils._getMainStorage().tickBuffer;
    }

    /// @inheritdoc IUniPoolPairViews
    function getSideCap(bool isToken0) external view returns (uint256 cap_) {
        cap_ = Getters.getSideCap(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLentExitCapacity(bool isToken0) external view returns (uint256 maxPrincipal_) {
        maxPrincipal_ = Getters.getLentExitCapacity(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getMaxLendAssets(bool isToken0) external view returns (uint128 assets_) {
        assets_ = Getters.getMaxLendAssets(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getMaxUnlendShares(address supplier, bool isToken0) external view returns (uint128 shares_) {
        shares_ = Getters.getMaxUnlendShares(supplier, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getMaxUnlendAssets(address supplier, bool isToken0) external view returns (uint128 assets_) {
        assets_ = Getters.getMaxUnlendAssets(supplier, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getAvailableBorrow(int24 tick, bool isToken0)
        external
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_)
    {
        (availableOnTick_, availableInRange_) = Getters.getAvailableBorrow(tick, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getAvailableLentOrder(int24 tick, bool inputIsToken0)
        external
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_)
    {
        (availableOnTick_, availableInRange_) = Getters.getAvailableLentOrder(tick, inputIsToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getFrontedYield(bool isToken0) external view returns (int128 frontedYield_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        frontedYield_ = isToken0 ? s.token0.frontedYield : s.token1.frontedYield;
    }

    /// @inheritdoc IUniPoolPairViews
    function getSurplusAdvance(bool isToken0) external view returns (uint128 surplusAdvance_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        surplusAdvance_ = isToken0 ? s.surplusAdvance0 : s.surplusAdvance1;
    }

    /// @inheritdoc IUniPoolPairViews
    function getSwapPriceToleranceBps() external view returns (uint16 toleranceBps_) {
        toleranceBps_ = Utils._getMainStorage().swapPriceToleranceBps;
    }

    /// @inheritdoc IUniPoolPairViews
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
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        initialAnn_ = s.initialAnn;
        initialGamma_ = s.initialGamma;
        futureAnn_ = s.futureAnn;
        futureGamma_ = s.futureGamma;
        initialAGammaTime_ = s.initialAGammaTime;
        futureAGammaTime_ = s.futureAGammaTime;
    }

    /// @inheritdoc IUniPoolPairViews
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
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint256 ann, uint256 gamma, uint256 invariantD) = Ramp.currentAGammaAndD(s);
        // the live interpolation is bounded by its uint64 ramp endpoints
        ann_ = ann.toUint64();
        gamma_ = gamma.toUint64();
        invariantD_ = invariantD;
        priceScale_ = s.priceScale;
        precision0_ = s.precision0;
        precision1_ = s.precision1;
    }

    /// @inheritdoc IUniPoolPairViews
    function getCurveStatus() external view returns (uint8 status_) {
        status_ = uint8(PriceEma.committedStatus(Utils._getMainStorage()));
    }

    /// @inheritdoc IUniPoolPairViews
    function getOracleState()
        external
        view
        returns (
            uint256 priceOracle_,
            uint256 lastPrices_,
            uint64 priceTimestamp_,
            uint256 xcpProfit_,
            uint256 virtualPrice_
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        priceOracle_ = s.priceOracle;
        lastPrices_ = s.lastPrices;
        priceTimestamp_ = s.priceTimestamp;
        xcpProfit_ = s.xcpProfit;
        virtualPrice_ = s.virtualPrice;
    }

    /// @inheritdoc IUniPoolPairViews
    function getRepegParams()
        external
        view
        returns (uint64 allowedExtraProfit_, uint64 adjustmentStep_, uint64 maTime_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        allowedExtraProfit_ = s.allowedExtraProfit;
        adjustmentStep_ = s.adjustmentStep;
        maTime_ = s.maTime;
    }

    /// @inheritdoc IUniPoolPairViews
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
        )
    {
        (
            repegAvailable_,
            priceScaleCandidate_,
            virtualPriceCandidate_,
            profitGatePassed_,
            valueLostIfForced_,
            donationRequired0_,
            donationRequired1_
        ) = Repeg.previewRepeg();
    }

    /// @inheritdoc IUniPoolPairViews
    function getPriceDecay() external view returns (uint64 priceDecay_) {
        priceDecay_ = Utils._getMainStorage().priceDecay;
    }

    /// @inheritdoc IUniPoolPairViews
    function getPriceBand() external view returns (uint256 priceBuy_, uint256 priceSell_) {
        IUniPoolPair.Storage storage s = Utils._getMainStorage();
        (priceBuy_, priceSell_) = (s.priceBuy, s.priceSell);
    }

    /// @inheritdoc IUniPoolPairViews
    function getReserves() external view returns (uint256 reserve0_, uint256 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        reserve0_ = s.token0.pricingReserve;
        reserve1_ = s.token1.pricingReserve;
    }

    /// @inheritdoc IUniPoolPairViews
    function getMintBasis() external view returns (uint256 basis0_, uint256 basis1_) {
        (basis0_, basis1_) = Getters.getMintBasis();
    }

    /// @inheritdoc IUniPoolPairViews
    function previewMintBasis() external view returns (uint256 basis0_, uint256 basis1_) {
        (basis0_, basis1_) = LiquidatePreview.previewMintBasis();
    }

    /// @inheritdoc IUniPoolPairViews
    function previewReserves() external view returns (uint256 reserve0_, uint256 reserve1_) {
        (reserve0_, reserve1_) = LiquidatePreview.previewReserves();
    }

    /// @inheritdoc IUniPoolPairViews
    function getReservesAndFees() external view returns (uint128 reserve0_, uint128 reserve1_, FeeParams memory fees_) {
        (LiquidationResult memory preamble, ProjectedSide memory side0, ProjectedSide memory side1) =
            LiquidatePreview.projectPreamble();
        (reserve0_, reserve1_) = (preamble.reserve0, preamble.reserve1);
        fees_ = Fees._previewFeeParams(Utils._getMainStorage(), side0, side1);
    }

    /// @inheritdoc IUniPoolPairViews
    function getMinTokenAmounts() external view returns (uint128 minTokenAmount0_, uint128 minTokenAmount1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (minTokenAmount0_, minTokenAmount1_) = (s.minTokenAmount0, s.minTokenAmount1);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLentOrderFactor() external view returns (uint32 lentOrderFactorBps_) {
        lentOrderFactorBps_ = Utils._getMainStorage().lentOrderFactorBps;
    }

    /// @inheritdoc IUniPoolPairViews
    function getMaxLentOrderPerTickAndRange()
        external
        view
        returns (uint32 maxLentOrderPerTickBps_, uint32 maxLentOrderPerTickRangeBps_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 factor = s.lentOrderFactorBps;
        if (factor == 0) {
            return (0, 0);
        }
        (maxLentOrderPerTickBps_, maxLentOrderPerTickRangeBps_) =
            Availability._effectiveLentOrderRatios(factor, s.maxBorrowPerTickBps, s.maxBorrowPerTickRangeBps);
    }

    /// @inheritdoc IUniPoolPairViews
    function getFillTicks() external view returns (uint16 minFillTicks_, uint16 maxFillTicks_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (minFillTicks_, maxFillTicks_) = (s.minFillTicks, s.maxFillTicks);
    }

    /// @inheritdoc IUniPoolPairViews
    function getPausedMask() external view returns (uint64 pausedMask_) {
        pausedMask_ = Utils._getMainStorage().pausedMask;
    }

    /// @inheritdoc IUniPoolPairViews
    function getNextOrderId() external view returns (uint256 id_) {
        id_ = Utils._getMainStorage().nextOrderId;
    }

    /// @inheritdoc IUniPoolPairViews
    function getOrder(bytes calldata batch, uint256 orderId) external view returns (Order memory order_) {
        order_ = Getters.getOrder(batch, orderId);
    }

    /// @inheritdoc IUniPoolPairViews
    function getOrderBatch(uint256 key) external view returns (bytes32 hash_) {
        hash_ = Utils._getMainStorage().orderBatch[key];
    }

    /// @inheritdoc IUniPoolPairViews
    function getOrderValue(bytes calldata batch, uint256 orderId) external view returns (OrderValue memory value_) {
        value_ = Getters.getOrderValue(batch, orderId);
    }

    /// @inheritdoc IUniPoolPairViews
    function getExecBucket(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_) {
        bucket_ = Getters.getExecBucket(tick, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getExecBucketDead(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_) {
        bucket_ = Getters.getExecBucketDead(tick, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getExecTickVersion(int24 tick, bool isToken0) external view returns (uint232 version_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (version_,) = ExecVersions._read(isToken0 ? s.token0 : s.token1, tick, true);
    }

    /// @inheritdoc IUniPoolPairViews
    function getExecTickVersionDead(int24 tick, bool isToken0) external view returns (uint232 version_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (version_,) = ExecVersions._read(isToken0 ? s.token0 : s.token1, tick, false);
    }

    /// @inheritdoc IUniPoolPairViews
    function getFlipCell(int24 tick) external view returns (FlipCell memory cell_) {
        cell_ = Utils._getMainStorage().flipCell[tick];
    }

    /// @inheritdoc IUniPoolPairViews
    function getLiquidityPosition(address owner, int24 tick)
        external
        view
        returns (LiquidityPosition memory position_)
    {
        position_ = Utils._getMainStorage().liquidityPosition[owner][tick];
    }

    /// @inheritdoc IUniPoolPairViews
    function previewLiquidityDeposit(int24 tick, uint128 amount0Max, uint128 amount1Max)
        external
        view
        returns (uint256 shares_, uint256 amount0_, uint256 amount1_)
    {
        (shares_, amount0_, amount1_) = Getters.previewLiquidityDeposit(tick, amount0Max, amount1Max);
    }

    /// @inheritdoc IUniPoolPairViews
    function previewLiquidityClose(address owner, int24 tick, uint256 fractionWad)
        external
        view
        returns (uint256 amount0_, uint256 amount1_)
    {
        (amount0_, amount1_) = Getters.previewLiquidityClose(owner, tick, fractionWad);
    }

    /// @inheritdoc IUniPoolPairViews
    function getNextLoanId() external view returns (LoanId id_) {
        id_ = Utils._getMainStorage().nextLoanId;
    }

    /// @inheritdoc IUniPoolPairViews
    function getTotalBorrowed0() external view returns (uint256 borrowed_) {
        borrowed_ = Utils._getMainStorage().token0.totalBorrowed;
    }

    /// @inheritdoc IUniPoolPairViews
    function getTotalBorrowed1() external view returns (uint256 borrowed_) {
        borrowed_ = Utils._getMainStorage().token1.totalBorrowed;
    }

    /// @inheritdoc IUniPoolPairViews
    function getLoan(bytes calldata batch, LoanId loanId) external view returns (LoanInfo memory info_) {
        info_ = Getters.getLoan(batch, loanId);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLoanBatch(uint256 key) external view returns (bytes32 hash_) {
        hash_ = Utils._getMainStorage().loanBatch[key];
    }

    /// @inheritdoc IUniPoolPairViews
    function getIsLoanActive(bytes calldata batch, LoanId loanId) external view returns (bool active_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        LoanInfo memory loan = Getters.getLoan(batch, loanId);
        // TWO death modes, two markers: `owner == 0` is an entry {UniPoolPairRepay.repay} closed (a partial repay
        // clearing the last unit would BE a full one), and the version compare below is the liquidated marker, since
        // that O(1) cascade never touches a batch record
        if (loan.owner == address(0)) return false;
        uint232 currentTickVersion = loan.isToken0 ? s.token0.tickVersion[loan.tick] : s.token1.tickVersion[loan.tick];
        active_ = loan.tickVersion >= currentTickVersion;
    }

    /// @inheritdoc IUniPoolPairViews
    function getTickVersion(int24 tick, bool isToken0) external view returns (uint232 version_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (isToken0) {
            version_ = s.token0.tickVersion[tick];
        } else {
            version_ = s.token1.tickVersion[tick];
        }
    }

    /// @inheritdoc IUniPoolPairViews
    function getTickData0(int24 tickNumber, uint232 tickVersion) external view returns (TickData memory data_) {
        data_ = Utils._getMainStorage().token0.tick[Ticks._calcTickId(tickNumber, tickVersion)];
    }

    /// @inheritdoc IUniPoolPairViews
    function getTickData1(int24 tickNumber, uint232 tickVersion) external view returns (TickData memory data_) {
        data_ = Utils._getMainStorage().token1.tick[Ticks._calcTickId(tickNumber, tickVersion)];
    }

    /// @inheritdoc IUniPoolPairViews
    function getLowestTick0() external view returns (int24 tick_) {
        tick_ = Getters.findLowestTick(true);
    }

    /// @inheritdoc IUniPoolPairViews
    function getLowestTick1() external view returns (int24 tick_) {
        tick_ = Getters.findLowestTick(false);
    }

    /// @inheritdoc IUniPoolPairViews
    function getTickGrid() external view returns (uint64 lnBase_, int24 minTick_, int24 maxTick_, uint16 rangeSize_) {
        TickGrid grid = Utils._getMainStorage().tickGrid;
        (lnBase_, minTick_, maxTick_, rangeSize_) =
        (TickMath._lnBase(grid), TickMath._minTick(grid), TickMath._maxTick(grid), TickMath._rangeSize(grid));
    }

    /// @inheritdoc IUniPoolPairViews
    function calcPriceAtTick(int24 tick, uint256 interestMultiplier, uint256 collatYieldAccumulator, bool roundUp)
        external
        view
        returns (uint256 price_)
    {
        price_ = Ticks.calcPriceAtTickExternal(tick, interestMultiplier, collatYieldAccumulator, roundUp);
    }

    /// @inheritdoc IUniPoolPairViews
    function calcTickAtPrice(uint256 price, uint256 interestMultiplier, uint256 collatYieldAccumulator, bool roundUp)
        external
        view
        returns (int24 tick_)
    {
        tick_ = Ticks.calcTickAtPriceExternal(price, interestMultiplier, collatYieldAccumulator, roundUp);
    }

    /// @inheritdoc IUniPoolPairViews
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
        )
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        orderBalance_ = token.orderBalance;
        collateralBalance_ = token.collateralBalance;
        supplyBalance_ = token.supplyBalance;
        lentOrderTotal_ = token.lentOrderTotal;
        lentCollatTotal_ = token.lentCollatTotal;
        fillClaimsOwed_ = token.fillClaimsOwed;
    }

    /// @inheritdoc IUniPoolPairViews
    function getFreeReserve(bool isToken0) external view returns (uint256 free_) {
        free_ = Getters.getFreeReserve(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getAvailableOrderEscrow(bool isToken0) external view returns (uint256 available_) {
        available_ = Getters.getAvailableOrderEscrow(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getAvailableCollateralEscrow(bool isToken0) external view returns (uint256 available_) {
        available_ = Getters.getAvailableCollateralEscrow(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getAvailableSupplyEscrow(bool isToken0) external view returns (uint256 available_) {
        available_ = Getters.getAvailableSupplyEscrow(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getEscrowPayoutBase(bool isToken0) external view returns (uint256 orderBase_, uint256 exitBase_) {
        (orderBase_, exitBase_) = Getters.getEscrowPayoutBase(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getSupplyPosition(address supplier, bool isToken0)
        external
        view
        returns (uint128 raw_, uint128 shares_, uint256 value_)
    {
        (raw_, shares_, value_) = Getters.getSupplyPosition(supplier, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getSupplyTokens() external view returns (address supplyToken0_, address supplyToken1_) {
        (supplyToken0_, supplyToken1_) = Getters.getSupplyTokens();
    }

    /// @inheritdoc IUniPoolPairViews
    function getLPToken() external view returns (address lpToken_) {
        lpToken_ = Getters.getLPToken();
    }

    /// @inheritdoc IUniPoolPairViews
    function getLockedLiquidity() external view returns (uint256 lockedLiquidity_) {
        lockedLiquidity_ = Utils._getMainStorage().lockedLiquidity;
    }

    /// @inheritdoc IUniPoolPairViews
    function getLPSupply() external view returns (uint256 lpSupply_) {
        lpSupply_ = Utils._lpSupply(Utils._getMainStorage());
    }

    /// @inheritdoc IUniPoolPairViews
    function getSupplyPositionShares(bool isToken0) external view returns (uint128 shares_) {
        shares_ = Getters.getSupplyPositionShares(isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function getSupplyPositionSharesOf(address supplier, bool isToken0) external view returns (uint128 shares_) {
        shares_ = Getters.getSupplyPositionSharesOf(supplier, isToken0);
    }

    /// @inheritdoc IUniPoolPairViews
    function previewSwapFenced(bool isToken0Out) external view returns (bool fenced_) {
        fenced_ = SwapFence.previewSwapFenced(isToken0Out);
    }

    /// @inheritdoc IUniPoolPairViews
    function quoteAmountOut(bool isToken0Out, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        _requireNextSwapOpen(isToken0Out, amountIn);
        (amountOut_, wallOut_, residualNetIn_, residualOut_) = SwapLib.quoteAmountOut(isToken0Out, amountIn);
    }

    /// @inheritdoc IUniPoolPairViews
    function quoteAmountOut(bool isToken0Out, uint128 amountIn, uint16 maxFillTicks)
        external
        view
        returns (uint128 amountOut_, uint256 wallOut_, uint256 residualNetIn_, uint256 residualOut_)
    {
        _requireNextSwapOpen(isToken0Out, amountIn);
        (amountOut_, wallOut_, residualNetIn_, residualOut_) =
            SwapLib.quoteAmountOut(isToken0Out, amountIn, maxFillTicks);
    }

    /// @inheritdoc IUniPoolPairViews
    function quoteSwapPlan(bool isToken0Out, uint128 amountIn) external view returns (uint16 plan_) {
        _requireNextSwapOpen(isToken0Out, amountIn);
        plan_ = SwapLib.quoteSwapPlan(isToken0Out, amountIn);
    }

    /// @inheritdoc IUniPoolPairViews
    function quoteAmountIn(bool isToken0Out, uint128 amountOut)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        _requireNextSwapOpen(isToken0Out, amountOut);
        (amountIn_, amountOutDelivered_) = SwapLib.quoteAmountIn(isToken0Out, amountOut);
    }

    /// @inheritdoc IUniPoolPairViews
    function quoteAmountIn(bool isToken0Out, uint128 amountOut, uint16 maxFillTicks)
        external
        view
        returns (uint128 amountIn_, uint128 amountOutDelivered_)
    {
        _requireNextSwapOpen(isToken0Out, amountOut);
        (amountIn_, amountOutDelivered_) = SwapLib.quoteAmountIn(isToken0Out, amountOut, maxFillTicks);
    }

    /// @inheritdoc IUniPoolPairViews
    function quoteFillTick(bool isToken0Out, int24 tick, uint128 amountIn)
        external
        view
        returns (uint128 amountOut_, uint128 amountInUsed_)
    {
        (amountOut_, amountInUsed_) = State.quoteFillTick(isToken0Out, tick, amountIn);
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IERC165).interfaceId || interfaceId == type(IERC5267).interfaceId
            || interfaceId == type(IUniPoolPairCore).interfaceId || interfaceId == type(IUniPoolPairViews).interfaceId;
    }

    /// @notice {IUniPoolPairCore.swap}'s first two refusals, in its order: a zero amount, then the preamble's fence.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param amount The quote's amount: the input of an exact-in quote, the output of an exact-out one.
    function _requireNextSwapOpen(bool isToken0Out, uint128 amount) private view {
        require(amount > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        require(!SwapFence.previewSwapFenced(isToken0Out), IUniPoolPairCore.UniPoolPairLiquidationParked());
    }
}
