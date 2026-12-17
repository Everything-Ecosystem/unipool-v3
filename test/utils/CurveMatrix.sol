// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME
} from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { CurvePreset, DefaultPairConfig, logUniform, randomCurve, randomTier } from "./PairCreationConfig.sol";

function gridOf(IUniPoolPair pair) view returns (TickGrid grid_) {
    (uint64 lnBase,,, uint16 rangeSize) = pair.getTickGrid();
    grid_ = TickMath._buildGrid(lnBase, rangeSize);
}

contract CurveRampHandler is CommonBase, StdUtils {
    uint256 internal constant MAX_RAMP_SPAN = 7 days;

    IUniPoolFactory internal immutable FACTORY;
    IUniPoolPair internal immutable PAIR;
    address internal immutable CONFIGURATOR;

    uint256 public ramps;
    uint256 public stops;

    constructor(IUniPoolFactory factory, IUniPoolPair pair, address configurator) {
        FACTORY = factory;
        PAIR = pair;
        CONFIGURATOR = configurator;
    }

    function rampAGamma(uint256 annSeed, uint256 gammaSeed, uint256 durationSeed) external {
        (,,,, uint64 startedAt,) = PAIR.getAGammaRampState();
        uint256 earliest = uint256(startedAt) + MIN_RAMP_TIME;
        if (vm.getBlockTimestamp() < earliest) vm.warp(earliest);
        (uint64 ann, uint64 gamma,,,,) = PAIR.getCurveParams();
        uint256 futureAnn = logUniform(
            annSeed,
            FixedPointMathLib.max(MIN_A, FixedPointMathLib.divUp(ann, MAX_A_CHANGE)),
            FixedPointMathLib.min(MAX_A, uint256(ann) * MAX_A_CHANGE)
        );
        uint256 futureGamma = logUniform(
            gammaSeed,
            FixedPointMathLib.max(MIN_GAMMA, FixedPointMathLib.divUp(gamma, MAX_GAMMA_CHANGE)),
            FixedPointMathLib.min(MAX_GAMMA, uint256(gamma) * MAX_GAMMA_CHANGE)
        );
        uint256 futureTime = vm.getBlockTimestamp() + bound(durationSeed, MIN_RAMP_TIME, MAX_RAMP_SPAN);
        _beforeFactoryCall();
        vm.prank(CONFIGURATOR);
        FACTORY.rampAGamma(uint64(futureAnn), uint64(futureGamma), uint64(futureTime), _pairs());
        _afterFactoryCall();
        ++ramps;
    }

    function stopRampAGamma(uint256 secondsSeed) external {
        (,,,,, uint64 endsAt) = PAIR.getAGammaRampState();
        if (vm.getBlockTimestamp() + 1 >= endsAt) return;
        vm.warp(vm.getBlockTimestamp() + bound(secondsSeed, 0, endsAt - vm.getBlockTimestamp() - 1));
        _beforeFactoryCall();
        vm.prank(CONFIGURATOR);
        FACTORY.stopRampAGamma(_pairs());
        _afterFactoryCall();
        ++stops;
    }

    function _beforeFactoryCall() internal virtual { }

    function _afterFactoryCall() internal virtual { }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = PAIR;
    }
}

/// @dev A suite's handler whose oracle folds the pair's events, as the interest cut's drift budget counts each
/// accrual it sees ({InterestCutDriftOracle}).
interface IPairEventObserver {
    function observePairEvents(Vm.Log[] calldata logs) external;
}

/// @dev The ramps of a suite whose handler folds the pair's events: a ramp updates the pair's state, and with it its
/// interest, outside that handler's calls, so the events of each ramp and stop go to it.
contract ObservedCurveRampHandler is CurveRampHandler {
    IPairEventObserver internal immutable OBSERVER;

    constructor(IUniPoolFactory factory, IUniPoolPair pair, address configurator, IPairEventObserver observer)
        CurveRampHandler(factory, pair, configurator)
    {
        OBSERVER = observer;
    }

    function _beforeFactoryCall() internal override {
        vm.recordLogs();
    }

    function _afterFactoryCall() internal override {
        OBSERVER.observePairEvents(vm.getRecordedLogs());
    }
}

abstract contract RandomPair is CommonBase {
    uint24 internal constant STATIC_LP_SWAP_FEE_PIPS = 2500;
    uint24 internal constant STATIC_PROTOCOL_SWAP_FEE_PIPS = 500;
    uint24 internal constant MAKER_FEE_LENT_PIPS = 30_000;
    uint24 internal constant MAKER_FEE_NON_LENT_PIPS = 15_000;

    uint64 internal randomAnn;
    uint64 internal randomGamma;
    uint24 internal randomTickTier;
    bool internal randomStaticFee;
    bool internal randomDynamicFee;
    bool internal randomUtilizationFee;
    bool internal randomMakerFees;
    uint64 internal randomSwapFeeGamma;
    uint24 internal randomUtilizationFeeMaxPips;
    uint16 internal randomUtilizationKinkBps;
    uint8 internal randomDecimals0 = 18;
    uint8 internal randomDecimals1 = 18;
    uint256 internal randomSalted;

    function _drawRandomPair(string memory salt) internal {
        uint256 seed = vm.envOr(CurvePreset.SEED_ENV, vm.randomUint());
        randomSalted = uint256(keccak256(abi.encode(seed, salt)));
        (randomAnn, randomGamma) = randomCurve(randomSalted);
        randomTickTier = randomTier(_draw("tier"));
        console.log("pair seed", seed);
        console.log("curve ann", randomAnn);
        console.log("curve gamma", randomGamma);
        console.log("tick tier", randomTickTier);
    }

    function _drawRandomFees() internal {
        uint256 feeKind = _draw("fee kind") % 4;
        randomDynamicFee = feeKind % 2 == 1;
        randomUtilizationFee = feeKind >= 2;
        randomStaticFee = _draw("static fee") % 2 == 1;
        randomMakerFees = _draw("maker fees") % 2 == 1;
        randomSwapFeeGamma = [uint64(2.3e14), 5e15, 1e17][_draw("fee gamma") % 3];
        randomUtilizationFeeMaxPips = [uint24(10_000), 20_000][_draw("utilization max") % 2];
        randomUtilizationKinkBps = [uint16(10_000), 12_000][_draw("utilization kink") % 2];
        console.log("static fee", randomStaticFee);
        console.log("dynamic fee gamma", randomDynamicFee ? randomSwapFeeGamma : 0);
        console.log("utilization fee max pips", randomUtilizationFee ? randomUtilizationFeeMaxPips : 0);
        console.log("utilization kink bps", randomUtilizationKinkBps);
        console.log("maker fees", randomMakerFees);
    }

    function _drawRandomDecimals() internal {
        uint8[2][5] memory pairs = [[uint8(18), 18], [uint8(6), 6], [uint8(6), 18], [uint8(18), 6], [uint8(8), 18]];
        uint8[2] memory picked = pairs[_draw("decimals") % 5];
        (randomDecimals0, randomDecimals1) = (picked[0], picked[1]);
        console.log("token0 decimals", randomDecimals0);
        console.log("token1 decimals", randomDecimals1);
    }

    function _applyRandomFees(IUniPoolFactory factory, IUniPoolPair pair, address configurator) internal {
        _drawRandomFees();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        vm.startPrank(configurator);
        if (randomStaticFee) {
            (,, uint24 burnFeePips) = pair.getFeesPips();
            // the random pair is created on the default configuration's protocol fee thresholds: they stay
            factory.setFees(
                STATIC_LP_SWAP_FEE_PIPS,
                STATIC_PROTOCOL_SWAP_FEE_PIPS,
                burnFeePips,
                DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_DIGIT,
                DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_EXPONENT,
                DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_DIGIT,
                DefaultPairConfig.PROTOCOL_FEE_THRESHOLD_EXPONENT,
                pairs
            );
        }
        if (randomDynamicFee) {
            (uint24 lpSwapFeePips,,) = pair.getFeesPips();
            factory.setDynamicFee(2 * lpSwapFeePips, randomSwapFeeGamma, pairs);
        }
        if (randomUtilizationFee) {
            factory.setUtilizationFee(randomUtilizationFeeMaxPips, randomUtilizationKinkBps, pairs);
        }
        if (randomMakerFees) factory.setMakerFees(MAKER_FEE_LENT_PIPS, MAKER_FEE_NON_LENT_PIPS, pairs);
        vm.stopPrank();
    }

    function _draw(string memory axis) internal view returns (uint256 draw_) {
        draw_ = uint256(keccak256(abi.encode(randomSalted, axis)));
    }
}
