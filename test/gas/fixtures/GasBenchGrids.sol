// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanParams } from "../../../src/UniPoolTypes.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { CurvePreset, CurvePresets } from "./CurvePresets.sol";
import { GasBenchCurves } from "./GasBenchCurves.sol";

abstract contract GasBenchGrids is GasBenchCurves {
    uint24 internal constant FIVE_BASIS_POINTS_TIER = 500;
    uint24 internal constant TEN_BASIS_POINTS_TIER = 1000;
    uint24 internal constant THIRTY_BASIS_POINTS_TIER = 3000;

    string internal matrixAt;

    function _tierName(uint24 tier) internal pure returns (string memory name_) {
        if (tier == FINEST_TIER) return "0.17 bp";
        if (tier == BASIS_POINT_TIER) return "1 bp";
        if (tier == FIVE_BASIS_POINTS_TIER) return "5 bp";
        if (tier == TEN_BASIS_POINTS_TIER) return "10 bp";
        if (tier == THIRTY_BASIS_POINTS_TIER) return "30 bp";
        assertEq(tier, OnePercentGrid.TIER, "a grid of the matrix");
        name_ = "1 %";
    }

    function _betweenTheCorners() internal pure returns (CurvePreset[] memory presets_) {
        CurvePreset[] memory every = CurvePresets.every();
        presets_ = new CurvePreset[](5);
        (presets_[0], presets_[1], presets_[2], presets_[3], presets_[4]) =
        (every[3], every[5], every[6], every[7], every[8]);
    }

    function _theDefaultCurve() internal pure returns (CurvePreset[] memory curves_) {
        curves_ = new CurvePreset[](1);
        curves_[0] = CurvePresets.defaultCurve();
    }

    function _onEveryCurveOf(CurvePreset[] memory curves, uint24 tier, function() internal rows) internal {
        for (uint256 i; i < curves.length; ++i) {
            uint256 root = vm.snapshotState();
            _onCurve(curves[i], tier);
            matrixAt = string.concat(", ", _tierName(tier), " grid");
            rows();
            vm.revertToState(root);
        }
    }

    function _at(string memory variant) internal view returns (string memory variant_) {
        variant_ = string.concat(variant, matrixAt);
    }

    function _sizedLoans(bool isToken0, uint256 n, uint128 usual, int16 offset)
        internal
        returns (LoanParams[] memory loans_, bool fits_)
    {
        loans_ = _loansAt(n, usual, _liquidationTick(isToken0, offset), 3);
        uint256 room = type(uint256).max;
        for (uint256 i; i < n; ++i) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(loans_[i].liquidationTick, isToken0);
            room = FixedPointMathLib.min(room, FixedPointMathLib.min(onTick, inRange));
        }
        uint128 amount = uint128(FixedPointMathLib.min(usual, room / 4));
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        fits_ = amount != 0 && amount >= (isToken0 ? min0 : min1);
        for (uint256 i; i < n; ++i) {
            loans_[i].amountOut = amount;
        }
    }
}
