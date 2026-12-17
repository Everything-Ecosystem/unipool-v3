// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { PairCreationConfig } from "../../../src/UniPoolTypes.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { atMinTickBuffer } from "../../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../../utils/PairCreationConfig.sol";
import { CurvePreset } from "./CurvePresets.sol";
import { GasBenchFixture } from "./GasBenchFixture.sol";

abstract contract GasBenchCurves is GasBenchFixture {
    int16 internal constant CURVE_LOAN_OFFSET = 3;
    string internal constant CURVE_LOAN_AT = "3 ticks out";

    uint24 internal curveTier;
    string internal curveName;

    function _onCurve(CurvePreset memory curve, uint24 tier) internal {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        _createPair(18, 18, GENESIS0, GENESIS1, tier, atMinTickBuffer(factory, tier, config));
        curveName = curve.name;
        curveTier = tier;
    }

    function _onEveryCurve(CurvePreset[] memory curves, uint24 tier, function() internal rows) internal {
        for (uint256 i; i < curves.length; ++i) {
            uint256 root = vm.snapshotState();
            _onCurve(curves[i], tier);
            rows();
            vm.revertToState(root);
        }
    }

    function _logCurveFacts() internal {
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        _logCurveFact("ann", ann);
        _logCurveFact("gamma", gamma);
        (, uint256 r1) = pair.getReserves();
        uint256[3] memory tenthsOfAPercent = [uint256(1), 10, 100];
        string[3] memory labels = ["0.1 %", "1 %", "10 %"];
        for (uint256 i; i < tenthsOfAPercent.length; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 before = _spotWad();
            vm.prank(taker2);
            try pair.swap(_swapParams(true, uint128(r1 * tenthsOfAPercent[i] / 1000), taker2)) {
                uint256 moved = FixedPointMathLib.dist(_spotWad(), before);
                _logCurveFact(string.concat("spot move in ppb, ", labels[i], " of reserve1 in"), moved * 1e9 / before);
            } catch {
                _logCurveFact(string.concat("spot move in ppb, ", labels[i], " of reserve1 in: reverts"), 0);
            }
            vm.revertToState(snap);
        }
    }

    function _logCurveFact(string memory fact, uint256 value) internal view {
        console2.log(string.concat("CURVE|", curveName, "|", fact, "|"), value);
    }

    function _log(string memory op, string memory status, uint256 gasUsed) internal view override {
        console2.log(string.concat("BENCH|", stateName, "|", op, "|", status, "|", curveName, "|"), gasUsed);
    }

    function _runsOnEveryPairType() internal pure override returns (bool every_) {
        every_ = false;
    }

    function _tryWithHints(IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data)
        internal
        returns (bool ok_, bytes4 selector_, uint256 gas_)
    {
        bytes memory ret;
        (ok_, gas_, ret) = _tryMeasureCall(address(hintActor), 0, _actorCall(hints, data));
        if (!ok_) selector_ = bytes4(ret);
    }

    function _unhintedGoesThrough(string memory id, string memory variant, bytes memory data)
        internal
        returns (bool ok_)
    {
        IUniPoolCapacityModelCurve.CapacityHint[] memory none;
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 selector, uint256 used) = _tryWithHints(none, data);
        vm.revertToState(snap);
        if (!ok) {
            _recordRevert(id, string.concat(variant, "/unhinted"), selector, used);
            _recordSkip(id, string.concat(variant, "/hinted"), "the unhinted call reverts");
        }
        ok_ = ok;
    }
}
