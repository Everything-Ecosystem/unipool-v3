// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCast } from "@openzeppelin-contracts-5/utils/math/SafeCast.sol";

import { PairCreationConfig } from "../../../src/UniPoolTypes.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../../utils/PairCreationConfig.sol";

library GasBenchPairTypes {
    struct Profile {
        uint24 tier;
        uint64 ann;
        uint64 gamma;
        uint64 adjustmentStep;
        uint64 maTime;
        uint16 swapPriceToleranceBps;
        uint64 priceDecay;
        uint24 lpSwapFeePips;
        uint24 protocolSwapFeePips;
        uint16 liquidationPenaltyBps;
        uint16 tickBufferBps;
    }

    string internal constant REFERENCE = "reference";

    error GasBenchUnknownPairType(string name);

    function _isReference(string memory name) internal pure returns (bool isReference_) {
        (isReference_,) = _profile(name);
    }

    function _tierOf(string memory name) internal pure returns (uint24 tier_) {
        (bool isReference, Profile memory p) = _profile(name);
        tier_ = isReference ? OnePercentGrid.TIER : p.tier;
    }

    function _configOn(string memory name, uint24 tier) internal pure returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        (bool isReference, Profile memory p) = _profile(name);
        if (isReference) return config_;
        config_.curve.ann = p.ann;
        config_.curve.gamma = p.gamma;
        config_.curve.adjustmentStep = p.adjustmentStep;
        config_.curve.maTime = p.maTime;
        config_.curve.swapPriceToleranceBps = p.swapPriceToleranceBps;
        config_.curve.priceDecay = p.priceDecay;
        config_.fees.lpSwapFeePips = p.lpSwapFeePips;
        config_.fees.protocolSwapFeePips = p.protocolSwapFeePips;
        config_.borrowRisk.liquidationPenaltyBps = p.liquidationPenaltyBps;
        config_.borrowRisk.tickBuffer =
            SafeCast.toInt16(SafeCast.toInt256((uint256(p.tickBufferBps) * 100 + tier - 1) / tier));
    }

    function _profile(string memory name) private pure returns (bool isReference_, Profile memory p_) {
        bytes32 key = keccak256(bytes(name));
        if (key == keccak256(bytes(REFERENCE))) return (true, p_);
        if (key == keccak256("stable")) {
            p_ = Profile({
                tier: 100,
                ann: 400_000_000,
                gamma: 1e17,
                adjustmentStep: 5e14,
                maTime: 1800,
                swapPriceToleranceBps: 200,
                priceDecay: 600,
                lpSwapFeePips: 500,
                protocolSwapFeePips: 100,
                liquidationPenaltyBps: 500,
                tickBufferBps: 200
            });
        } else if (key == keccak256("yield")) {
            p_ = Profile({
                tier: 200,
                ann: 40_000_000,
                gamma: 2e16,
                adjustmentStep: 5e14,
                maTime: 1800,
                swapPriceToleranceBps: 200,
                priceDecay: 600,
                lpSwapFeePips: 500,
                protocolSwapFeePips: 100,
                liquidationPenaltyBps: 500,
                tickBufferBps: 200
            });
        } else if (key == keccak256("correlated")) {
            p_ = Profile({
                tier: 500,
                ann: 8_000_000,
                gamma: 1e16,
                adjustmentStep: 5e14,
                maTime: 1800,
                swapPriceToleranceBps: 200,
                priceDecay: 600,
                lpSwapFeePips: 1000,
                protocolSwapFeePips: 200,
                liquidationPenaltyBps: 800,
                tickBufferBps: 200
            });
        } else if (key == keccak256("high-cap")) {
            p_ = Profile({
                tier: 1000,
                ann: 2_000_000,
                gamma: 2e15,
                adjustmentStep: 2e15,
                maTime: 866,
                swapPriceToleranceBps: 1000,
                priceDecay: 120,
                lpSwapFeePips: 2500,
                protocolSwapFeePips: 500,
                liquidationPenaltyBps: 1000,
                tickBufferBps: 400
            });
        } else if (key == keccak256("rwa")) {
            p_ = Profile({
                tier: 3000,
                ann: 1_000_000,
                gamma: 1e15,
                adjustmentStep: 2e15,
                maTime: 866,
                swapPriceToleranceBps: 1000,
                priceDecay: 300,
                lpSwapFeePips: 3000,
                protocolSwapFeePips: 600,
                liquidationPenaltyBps: 1500,
                tickBufferBps: 1000
            });
        } else if (key == keccak256("long-tail")) {
            p_ = Profile({
                tier: 10_000,
                ann: 200_000,
                gamma: 5e14,
                adjustmentStep: 3e15,
                maTime: 1200,
                swapPriceToleranceBps: 1500,
                priceDecay: 600,
                lpSwapFeePips: 7500,
                protocolSwapFeePips: 1500,
                liquidationPenaltyBps: 2000,
                tickBufferBps: 1500
            });
        } else {
            revert GasBenchUnknownPairType(name);
        }
    }
}
