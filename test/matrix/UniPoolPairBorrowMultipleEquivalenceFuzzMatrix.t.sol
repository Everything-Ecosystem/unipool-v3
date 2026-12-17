// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import {
    UniPoolPairBorrowMultipleEquivalenceFuzz
} from "../integration/UniPoolPairBorrowMultipleEquivalenceFuzz.t.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.fuzz.runs = 256
contract UniPoolPairBorrowMultipleEquivalenceFuzzMatrix is UniPoolPairBorrowMultipleEquivalenceFuzz, MatrixPreset {
    string internal constant OWN_PAIR_ONLY = "the suite runs this test on its own pair only";
    string internal constant NO_LOAN_TO_QUERY = "no batch opens a loan to query on this curve";

    function setUp() public override {
        _enterMatrix("core fuzz", "UniPoolPairBorrowMultipleEquivalenceFuzz");
        if (_matrixRandom) _drawRandomDecimals();
        super.setUp();
    }

    function _decimals() internal view override returns (uint8 d0_, uint8 d1_) {
        (d0_, d1_) = _matrixRandom ? (randomDecimals0, randomDecimals1) : super._decimals();
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }

    function test_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWould() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWouldOnFiveCurves() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_borrowMultiple_lendingTheSupplyOutLeavesTheCashBelowTheSeniorClaimsYetFullyBacked() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_borrowMultiple_oneWeiLeakedFromTheLentOutSupplyTripsTheBackingCheck() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_borrowMultiple_eachLoanQueriesTheModelAsASingleLoanWould() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MinAMinGamma@17 MinAMinGamma@100 MaxAMaxGamma@1000")) {
            vm.skip(true, NO_LOAN_TO_QUERY);
        }
        super.test_borrowMultiple_eachLoanQueriesTheModelAsASingleLoanWould();
    }

    function testFuzz_borrowMultiple_eachLoanQueriesTheModelAsASingleLoanWould(
        uint256 seed,
        uint8 nRaw,
        bool isToken0,
        bool sameTick,
        bool defaultCaps,
        uint16 daysRaw
    ) public override {
        if (_onPreset("MaxAMaxGamma@1000")) vm.skip(true, NO_LOAN_TO_QUERY);
        super.testFuzz_borrowMultiple_eachLoanQueriesTheModelAsASingleLoanWould(
            seed, nRaw, isToken0, sameTick, defaultCaps, daysRaw
        );
    }

    function testFuzz_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWould(
        uint256 seed,
        uint8 nRaw,
        bool isToken0,
        bool sameTick,
        bool defaultCaps,
        uint16 daysRaw,
        uint24 surchargeRaw,
        uint16 kinkRaw,
        uint128 lendRaw,
        uint8 curveRaw
    ) public override {
        super.testFuzz_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWould(
            seed, nRaw, isToken0, sameTick, defaultCaps, daysRaw, surchargeRaw, kinkRaw, lendRaw, curveRaw
        );
    }
}
