// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { RandomPair } from "../utils/CurveMatrix.sol";
import { CurvePreset, DefaultPairConfig, withCurve, withCurveUnguarded } from "../utils/PairCreationConfig.sol";

abstract contract MatrixPreset is RandomPair {
    error UnknownMatrixPreset(string preset);

    string internal constant MATRIX_PRESET_ENV = "UNIPOOL_V3_MATRIX_PRESET";
    string internal constant MATRIX_GROUPS_ENV = "UNIPOOL_V3_MATRIX_GROUPS";
    string internal constant NOT_A_PRESET_OF_THIS_SUITE =
        "test/matrix runs with a preset set (UNIPOOL_V3_MATRIX_PRESET), on the presets each contract names";
    string internal constant RANDOM_DRAW_SKIPS_THE_WALK = "a random draw cannot promise a fixed walk its reach";

    string internal _matrixPreset;
    bool internal _matrixRandom;
    bool internal _matrixCurve;
    uint64 internal _matrixAnn;
    uint64 internal _matrixGamma;
    uint24 internal _matrixTier;

    function _enterMatrix(string memory runs, string memory salt) internal {
        string memory preset = vm.envOr(MATRIX_PRESET_ENV, string(""));
        if (!_runsPreset(runs, preset, vm.envOr(MATRIX_GROUPS_ENV, string("")))) {
            vm.skip(true, NOT_A_PRESET_OF_THIS_SUITE);
        }
        _matrixPreset = preset;
        console.log("matrix preset", preset);
        if (_same(preset, "random")) {
            _drawRandomPair(salt);
            (_matrixRandom, _matrixCurve, _matrixAnn, _matrixGamma, _matrixTier) =
            (true, true, randomAnn, randomGamma, randomTickTier);
            return;
        }
        string[] memory grid = vm.split(preset, "@");
        if (grid.length > 2) revert UnknownMatrixPreset(preset);
        (_matrixAnn, _matrixGamma) = _curve(grid[0], preset);
        _matrixCurve = true;
        if (grid.length == 2) _matrixTier = uint24(vm.parseUint(grid[1]));
    }

    function _presetTier(uint24 own) internal view returns (uint24 tier_) {
        tier_ = _matrixTier == 0 ? own : _matrixTier;
    }

    function _presetPairConfig(PairCreationConfig memory own)
        internal
        view
        returns (PairCreationConfig memory config_)
    {
        if (_matrixTier != 0) {
            config_ = withCurveUnguarded(own, _matrixAnn, _matrixGamma);
        } else if (_matrixCurve) {
            config_ = withCurve(own, _matrixAnn, _matrixGamma);
        } else {
            config_ = own;
        }
    }

    function _presetAnn(uint64 own) internal view returns (uint64 ann_) {
        ann_ = _matrixCurve ? _matrixAnn : own;
    }

    function _presetGamma(uint64 own) internal view returns (uint64 gamma_) {
        gamma_ = _matrixCurve ? _matrixGamma : own;
    }

    function _onPreset(string memory presets) internal view returns (bool on_) {
        string[] memory names = vm.split(presets, " ");
        for (uint256 i; i < names.length; ++i) {
            if (_same(names[i], _matrixPreset)) return true;
        }
    }

    function _runsPreset(string memory runs, string memory preset, string memory groups)
        private
        pure
        returns (bool runs_)
    {
        if (bytes(preset).length == 0) return false;
        string[] memory names = vm.split(runs, " ");
        string[] memory presetGroups = vm.split(groups, " ");
        for (uint256 i; i < names.length; ++i) {
            bytes memory name = bytes(names[i]);
            if (name.length == 0) continue;
            if (name[0] == "-") {
                if (_same(_withoutFirst(name), preset)) return false;
                continue;
            }
            if (_same(names[i], preset)) runs_ = true;
            for (uint256 j; j < presetGroups.length; ++j) {
                if (_same(names[i], presetGroups[j])) runs_ = true;
            }
        }
    }

    function _curve(string memory name, string memory preset) private pure returns (uint64 ann_, uint64 gamma_) {
        if (_same(name, "Default")) return (DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        if (_same(name, "MinAMinGamma")) return (uint64(MIN_A), uint64(MIN_GAMMA));
        if (_same(name, "MinAMaxGamma")) return (uint64(MIN_A), uint64(MAX_GAMMA));
        if (_same(name, "MaxAMinGamma")) return (uint64(MAX_A), uint64(MIN_GAMMA));
        if (_same(name, "MaxAMaxGamma")) return (uint64(MAX_A), uint64(MAX_GAMMA));
        if (_same(name, "Concentrated")) return (CurvePreset.CONCENTRATED_ANN, CurvePreset.CONCENTRATED_GAMMA);
        if (_same(name, "VeryConcentrated")) {
            return (CurvePreset.VERY_CONCENTRATED_ANN, CurvePreset.VERY_CONCENTRATED_GAMMA);
        }
        if (_same(name, "ExtremelyConcentrated")) {
            return (CurvePreset.EXTREMELY_CONCENTRATED_ANN, CurvePreset.EXTREMELY_CONCENTRATED_GAMMA);
        }
        if (_same(name, "GammaKnee")) return (CurvePreset.GAMMA_KNEE_ANN, CurvePreset.GAMMA_KNEE);
        if (_same(name, "PastGammaKnee")) return (CurvePreset.GAMMA_KNEE_ANN, CurvePreset.PAST_GAMMA_KNEE);
        revert UnknownMatrixPreset(preset);
    }

    function _withoutFirst(bytes memory name) private pure returns (string memory rest_) {
        bytes memory rest = new bytes(name.length - 1);
        for (uint256 i = 1; i < name.length; ++i) {
            rest[i - 1] = name[i];
        }
        rest_ = string(rest);
    }

    function _same(string memory a, string memory b) private pure returns (bool same_) {
        same_ = keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
