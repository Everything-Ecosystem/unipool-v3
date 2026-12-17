// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    AccessControlDefaultAdminRulesUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/access/extensions/AccessControlDefaultAdminRulesUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";

import "./UniPoolTypes.sol";
import { IUniPoolFactory } from "./interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "./interfaces/IUniPoolPair.sol";
import { UniPoolFactoryConstants as Constants } from "./libraries/UniPoolFactoryConstants.sol";
import { UniPoolFactoryCreation as Creation } from "./libraries/UniPoolFactoryCreation.sol";
import { UniPoolFactorySetters as Setters } from "./libraries/UniPoolFactorySetters.sol";
import { UniPoolFactoryUtils as Utils } from "./libraries/UniPoolFactoryUtils.sol";

/// @title UniPoolFactory
/// @notice Deploys `UniPoolPair` beacon proxies, holds the factory-wide default parameters and forwards parameter
/// updates and pauses to live pairs; every mutator is gated by its role.
contract UniPoolFactory is UUPSUpgradeable, AccessControlDefaultAdminRulesUpgradeable, IUniPoolFactory {
    /// @inheritdoc IUniPoolFactory
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    /// @inheritdoc IUniPoolFactory
    bytes32 public constant CONFIGURATOR_ROLE = keccak256("CONFIGURATOR_ROLE");

    /// @inheritdoc IUniPoolFactory
    bytes32 public constant PAIR_CREATOR_ROLE = keccak256("PAIR_CREATOR_ROLE");

    /// @inheritdoc IUniPoolFactory
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    /// @inheritdoc IUniPoolFactory
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /* -------------------------------------------------------------------------- */
    /*                                  Lifecycle                                 */
    /* -------------------------------------------------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function initialize(
        address admin,
        address pairBeacon,
        address feeCollector,
        address supplyTokenBeacon,
        address lpTokenBeacon,
        address capacityModel,
        uint64 correctionDelay
    ) external initializer {
        __AccessControl_init();
        __AccessControlDefaultAdminRules_init(Constants.DEFAULT_ADMIN_DELAY, admin);
        __UUPSUpgradeable_init();
        _grantRole(UPGRADER_ROLE, admin);
        _grantRole(CONFIGURATOR_ROLE, admin);
        _grantRole(PAIR_CREATOR_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        _grantRole(UNPAUSER_ROLE, admin);

        Storage storage s = Utils._getMainStorage();
        require(pairBeacon != address(0), UniPoolFactoryInvalidAddress());
        require(feeCollector != address(0), UniPoolFactoryInvalidAddress());
        require(supplyTokenBeacon != address(0), UniPoolFactoryInvalidAddress());
        require(lpTokenBeacon != address(0), UniPoolFactoryInvalidAddress());
        require(capacityModel != address(0), UniPoolFactoryInvalidAddress());

        s.pairBeacon = pairBeacon;
        s.supplyTokenBeacon = supplyTokenBeacon;
        s.lpTokenBeacon = lpTokenBeacon;
        s.capacityModel = capacityModel;
        s.feeCollector = feeCollector;
        emit CapacityModelUpdated(capacityModel);
        emit FeeCollectorUpdated(feeCollector);
        Setters.setCorrectionDelay(correctionDelay);
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyRole(UPGRADER_ROLE) { }

    /// @inheritdoc IUniPoolFactory
    function createPairWithConfig(
        address token0,
        address token1,
        uint24 tier,
        uint128 amount0,
        uint128 amount1,
        address to,
        PairCreationConfig calldata config
    ) external onlyRole(PAIR_CREATOR_ROLE) returns (IUniPoolPair pair_, uint256 lpAmount_) {
        (pair_, lpAmount_) = Creation.createPairWithConfig(token0, token1, tier, amount0, amount1, to, config);
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Setters                                  */
    /* -------------------------------------------------------------------------- */

    /* ------------------------------- Addresses -------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function setCapacityModel(address capacityModel, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setCapacityModel(capacityModel, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setFeeCollector(address feeCollector, IUniPoolPair[] calldata pairs) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setFeeCollector(feeCollector, pairs);
    }

    /* ---------------------------------- Fees ---------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function setFees(
        uint24 lpSwapFeePips,
        uint24 protocolSwapFeePips,
        uint24 burnFeePips,
        uint8 protocolFeeThresholdDigit0,
        uint8 protocolFeeThresholdExponent0,
        uint8 protocolFeeThresholdDigit1,
        uint8 protocolFeeThresholdExponent1,
        IUniPoolPair[] calldata pairs
    ) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setFees(
            lpSwapFeePips,
            protocolSwapFeePips,
            burnFeePips,
            protocolFeeThresholdDigit0,
            protocolFeeThresholdExponent0,
            protocolFeeThresholdDigit1,
            protocolFeeThresholdExponent1,
            pairs
        );
    }

    /// @inheritdoc IUniPoolFactory
    function setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setDynamicFee(lpSwapOutFeePips, swapFeeGamma, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setMakerFees(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setMakerFees(makerFeeLentPips, makerFeeNonLentPips, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setUtilizationFee(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setUtilizationFee(utilizationFeeMaxPips, utilizationKinkBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setProtocolLoanFeePips(uint24 protocolLoanFeePips, PairToken[] calldata tokens)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setProtocolLoanFeePips(protocolLoanFeePips, tokens);
    }

    /// @inheritdoc IUniPoolFactory
    function skimSurplus(IUniPoolPair pair, bool isToken0, address to, uint256 maxAmount)
        external
        onlyRole(CONFIGURATOR_ROLE)
        returns (uint256 skimmed_)
    {
        require(Utils._getMainStorage().isPair[address(pair)], UniPoolFactoryInvalidAddress());
        skimmed_ = pair.skimSurplus(isToken0, to, maxAmount);
    }

    /* -------------------------------- Interest -------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function setInterestRates(InterestParams calldata params, PairToken[] calldata tokens)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setInterestRates(params, tokens);
    }

    /// @inheritdoc IUniPoolFactory
    function setLendFactor(uint32 lendFactorBps, PairToken[] calldata tokens) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setLendFactor(lendFactorBps, tokens);
    }

    /* ------------------------------ Borrow risk ------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function setBorrowLimitBps(uint16 borrowLimitBps, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setBorrowLimitBps(borrowLimitBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setLendBorrowBps(uint16 lendBorrowBps, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setLendBorrowBps(lendBorrowBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setLiquidationPenaltyBps(uint16 liquidationPenaltyBps, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setLiquidationPenaltyBps(liquidationPenaltyBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setMaxBorrowPerTickAndRange(
        uint32 maxBorrowPerTickBps,
        uint32 maxBorrowPerTickRangeBps,
        IUniPoolPair[] calldata pairs
    ) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setMaxBorrowPerTickAndRange(maxBorrowPerTickBps, maxBorrowPerTickRangeBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setTickBuffer(int16 tickBuffer, IUniPoolPair[] calldata pairs) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setTickBuffer(tickBuffer, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setCorrectionDelay(uint64 correctionDelay) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setCorrectionDelay(correctionDelay);
    }

    /// @inheritdoc IUniPoolFactory
    function setTickRangeSize(uint16 tickRangeSize, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setTickRangeSize(tickRangeSize, pairs);
    }

    /* ------------------------------ Swap & curve ------------------------------ */

    /// @inheritdoc IUniPoolFactory
    function setSwapPriceToleranceBps(uint16 swapPriceToleranceBps, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setSwapPriceToleranceBps(swapPriceToleranceBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.rampAGamma(futureAnn, futureGamma, futureTime, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function stopRampAGamma(IUniPoolPair[] calldata pairs) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.stopRampAGamma(pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setRepegParams(
        uint64 allowedExtraProfit,
        uint64 adjustmentStep,
        uint64 maTime,
        IUniPoolPair[] calldata pairs
    ) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setRepegParams(allowedExtraProfit, adjustmentStep, maTime, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setPriceDecay(uint64 priceDecay, IUniPoolPair[] calldata pairs) external onlyRole(CONFIGURATOR_ROLE) {
        Setters.setPriceDecay(priceDecay, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function forceRepeg(IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
        returns (bool[] memory committed_)
    {
        committed_ = Setters.forceRepeg(pairs);
    }

    /* --------------------------------- Orders --------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function setMinTokenAmount(bool isToken0, uint128 minTokenAmount, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setMinTokenAmount(isToken0, minTokenAmount, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setLentOrderFactor(uint32 lentOrderFactorBps, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setLentOrderFactor(lentOrderFactorBps, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function setFillTicks(uint16 minFillTicks, uint16 maxFillTicks, IUniPoolPair[] calldata pairs)
        external
        onlyRole(CONFIGURATOR_ROLE)
    {
        Setters.setFillTicks(minFillTicks, maxFillTicks, pairs);
    }

    /* ---------------------------------- Pause --------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function pause(uint64 flags, IUniPoolPair[] calldata pairs) external onlyRole(PAUSER_ROLE) {
        Setters.setPaused(flags, true, pairs);
    }

    /// @inheritdoc IUniPoolFactory
    function unpause(uint64 flags, IUniPoolPair[] calldata pairs) external onlyRole(UNPAUSER_ROLE) {
        Setters.setPaused(flags, false, pairs);
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Getters                                  */
    /* -------------------------------------------------------------------------- */

    /* ------------------------------- Addresses -------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function getPairBeacon() external view returns (address pairBeacon_) {
        pairBeacon_ = Utils._getMainStorage().pairBeacon;
    }

    /// @inheritdoc IUniPoolFactory
    function getSupplyTokenBeacon() external view returns (address supplyTokenBeacon_) {
        supplyTokenBeacon_ = Utils._getMainStorage().supplyTokenBeacon;
    }

    /// @inheritdoc IUniPoolFactory
    function getLPTokenBeacon() external view returns (address lpTokenBeacon_) {
        lpTokenBeacon_ = Utils._getMainStorage().lpTokenBeacon;
    }

    /// @inheritdoc IUniPoolFactory
    function getCapacityModel() external view returns (address capacityModel_) {
        capacityModel_ = Utils._getMainStorage().capacityModel;
    }

    /// @inheritdoc IUniPoolFactory
    function getFeeCollector() external view returns (address feeCollector_) {
        feeCollector_ = Utils._getMainStorage().feeCollector;
    }

    /* ------------------------------ Borrow risk ------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function minTickBuffer(uint24 tier, PairCreationConfig calldata config)
        external
        view
        returns (uint256 minTickBuffer_)
    {
        minTickBuffer_ = Creation.minTickBuffer(tier, config);
    }

    /// @inheritdoc IUniPoolFactory
    function getCorrectionDelay() external view returns (uint64 correctionDelay_) {
        correctionDelay_ = Utils._getMainStorage().correctionDelay;
    }

    /* -------------------------------- Registry -------------------------------- */

    /// @inheritdoc IUniPoolFactory
    function isPair(address pair) external view returns (bool isPair_) {
        isPair_ = Utils._getMainStorage().isPair[pair];
    }

    /// @inheritdoc IUniPoolFactory
    function getPairTier(address pair) external view returns (uint24 tier_) {
        tier_ = Utils._getMainStorage().pairTier[pair];
    }

    /// @inheritdoc IUniPoolFactory
    function getPairCount(address token0, address token1) external view returns (uint256 count_) {
        count_ = Utils._getMainStorage().pairCount[token0][token1];
    }

    /// @inheritdoc IUniPoolFactory
    function getPairBySalt(address token0, address token1, uint256 salt) external view returns (address pair_) {
        pair_ = Utils._getMainStorage().pairBySalt[token0][token1][salt];
    }

    /// @inheritdoc IUniPoolFactory
    function getPairsOf(address token0, address token1) external view returns (address[] memory pairs_) {
        Storage storage s = Utils._getMainStorage();
        uint256 count = s.pairCount[token0][token1];
        pairs_ = new address[](count);
        for (uint256 i; i < count; i++) {
            pairs_[i] = s.pairBySalt[token0][token1][i];
        }
    }

    /// @inheritdoc IUniPoolFactory
    function getPairAtIndex(uint256 index) external view returns (address pair_) {
        pair_ = Utils._getMainStorage().allPairs[index];
    }

    /// @inheritdoc IUniPoolFactory
    function getAllPairsLength() external view returns (uint256 length_) {
        length_ = Utils._getMainStorage().allPairs.length;
    }
}
