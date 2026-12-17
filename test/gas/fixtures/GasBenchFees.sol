// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { atMinTickBuffer } from "../../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../../utils/PairCreationConfig.sol";
import { CurvePreset, CurvePresets } from "./CurvePresets.sol";
import { FeePreset } from "./FeePresets.sol";
import { GasBenchGrids } from "./GasBenchGrids.sol";

using LoanBook for IUniPoolPair;

abstract contract GasBenchFees is GasBenchGrids {
    string internal feeName;

    function _onCurveWithFee(CurvePreset memory curve, FeePreset memory fee, uint24 tier) internal {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        config.fees = fee.fees;
        _createPair(18, 18, GENESIS0, GENESIS1, tier, atMinTickBuffer(factory, tier, config));
        curveName = curve.name;
        curveTier = tier;
        feeName = fee.name;
        _assertRunsTheFees(fee);
    }

    function _assertRunsTheFees(FeePreset memory fee) internal view {
        string memory label = string.concat(fee.name, ": the pair runs the preset's fees");
        {
            (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pair.getFeesPips();
            assertEq(lpSwapFeePips, fee.fees.lpSwapFeePips, label);
            assertEq(protocolSwapFeePips, fee.fees.protocolSwapFeePips, label);
        }
        {
            (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = pair.getDynamicFeeParams();
            assertEq(lpSwapOutFeePips, fee.fees.lpSwapOutFeePips, label);
            assertEq(swapFeeGamma, fee.fees.swapFeeGamma, label);
        }
        {
            (uint24 surchargeMaxPips, uint16 kinkBps) = pair.getUtilizationFee();
            assertEq(surchargeMaxPips, fee.fees.utilizationFeeMaxPips, label);
            assertEq(kinkBps, fee.fees.utilizationKinkBps, label);
        }
        (uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) = pair.getMakerFeesPips();
        assertEq(makerFeeLentPips, fee.fees.makerFeeLentPips, label);
        assertEq(makerFeeNonLentPips, fee.fees.makerFeeNonLentPips, label);
    }

    function _onEveryFee(FeePreset[] memory fees, CurvePreset[] memory curves, uint24 tier, function() internal rows)
        internal
    {
        for (uint256 f; f < fees.length; ++f) {
            for (uint256 i; i < curves.length; ++i) {
                uint256 root = vm.snapshotState();
                _onCurveWithFee(curves[i], fees[f], tier);
                matrixAt = string.concat(", ", _tierName(tier), " grid, ", feeName);
                rows();
                vm.revertToState(root);
            }
        }
    }

    function _only(FeePreset memory fee) internal pure returns (FeePreset[] memory fees_) {
        fees_ = new FeePreset[](1);
        fees_[0] = fee;
    }

    function _theDefaultAndTheConcentratedCurves() internal pure returns (CurvePreset[] memory curves_) {
        CurvePreset[] memory every = CurvePresets.every();
        curves_ = new CurvePreset[](3);
        (curves_[0], curves_[1], curves_[2]) = (every[4], every[8], every[9]);
    }

    function _withFee(string memory variant) internal view returns (string memory variant_) {
        variant_ = string.concat(variant, ", ", feeName);
    }

    function _enterSideCap() internal {
        (uint128 min0,) = pair.getMinTokenAmounts();
        for (uint256 j; j < 160 && pair.getTotalBorrowed0() < pair.getSideCap(true); ++j) {
            int24 tick = _liquidationTick(true, int16(int256(30 + j)));
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, true);
            uint256 room = onTick < inRange ? onTick : inRange;
            uint256 gap = pair.getSideCap(true) - pair.getTotalBorrowed0();
            if (gap < min0) break;
            if (room > gap) room = gap;
            if (room < 2e6 || room < min0) continue;
            vm.prank(seeder);
            pair.borrowTracked(_borrowParams(seeder, true, uint128(room), tick));
        }
        assertLt(pair.getSideCap(true) - pair.getTotalBorrowed0(), min0, "sideCap: token0 is borrowed to its cap");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        stateName = "sideCap";
    }

    function _surchargeOf(bool isToken0Out, uint128 amountIn) internal returns (uint256 forgoneOut_) {
        (uint24 maxPips, uint16 kinkBps) = pair.getUtilizationFee();
        if (maxPips == 0) return 0;
        (uint128 charged,,,) = pair.quoteAmountOut(isToken0Out, amountIn);
        uint256 snap = vm.snapshotState();
        factory.setUtilizationFee(0, kinkBps, _pairs());
        (uint128 free,,,) = pair.quoteAmountOut(isToken0Out, amountIn);
        vm.revertToState(snap);
        assertLe(charged, free, "the surcharge never pays the taker");
        forgoneOut_ = free - charged;
    }
}
