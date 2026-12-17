// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { SafeCast } from "@openzeppelin-contracts-5/utils/math/SafeCast.sol";
import { Vm } from "forge-std/Vm.sol";

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { defaultPairCreationConfig } from "./PairCreationConfig.sol";

Vm constant MATRIX_VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

function matrixTier(uint24 tier) view returns (uint24 tier_) {
    tier_ = uint24(MATRIX_VM.envOr("UNIPOOL_V3_MATRIX_TIER", uint256(tier)));
}

function matrixConfig(IUniPoolFactory factory, uint24 tier, PairCreationConfig memory config)
    view
    returns (PairCreationConfig memory config_)
{
    config_ = config;
    config_.curve.ann = uint64(MATRIX_VM.envOr("UNIPOOL_V3_MATRIX_ANN", uint256(config_.curve.ann)));
    config_.curve.gamma = uint64(MATRIX_VM.envOr("UNIPOOL_V3_MATRIX_GAMMA", uint256(config_.curve.gamma)));
    if (MATRIX_VM.envOr("UNIPOOL_V3_MATRIX_TIER", uint256(0)) != 0) config_ = atMinTickBuffer(factory, tier, config_);
}

function openPair(IUniPoolFactory factory, IUniPoolPair pair) {
    IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
    pairs[0] = pair;
    factory.unpause(UniPoolPairConstants.PAUSE_ALL, pairs);
}

function createOpenPairWithConfig(
    IUniPoolFactory factory,
    address token0,
    address token1,
    uint24 tier,
    uint128 amount0,
    uint128 amount1,
    address to,
    PairCreationConfig memory config
) returns (IUniPoolPair pair_, uint256 lpAmount_) {
    tier = matrixTier(tier);
    config = matrixConfig(factory, tier, config);
    (pair_, lpAmount_) = factory.createPairWithConfig(token0, token1, tier, amount0, amount1, to, config);
    openPair(factory, pair_);
}

function createOpenPair(
    IUniPoolFactory factory,
    address token0,
    address token1,
    uint24 tier,
    uint128 amount0,
    uint128 amount1,
    address to
) returns (IUniPoolPair pair_, uint256 lpAmount_) {
    tier = matrixTier(tier);
    PairCreationConfig memory config =
        matrixConfig(factory, tier, atMinTickBuffer(factory, tier, defaultPairCreationConfig()));
    (pair_, lpAmount_) = factory.createPairWithConfig(token0, token1, tier, amount0, amount1, to, config);
    openPair(factory, pair_);
}

function atMinTickBuffer(IUniPoolFactory factory, uint24 tier, PairCreationConfig memory config)
    view
    returns (PairCreationConfig memory config_)
{
    config_ = config;
    int16 minTickBuffer = SafeCast.toInt16(SafeCast.toInt256(factory.minTickBuffer(tier, config_)));
    if (config_.borrowRisk.tickBuffer < minTickBuffer) config_.borrowRisk.tickBuffer = minTickBuffer;
}
