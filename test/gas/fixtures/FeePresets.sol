// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairFeeConfig } from "../../../src/UniPoolTypes.sol";
import { defaultPairCreationConfig } from "../../utils/PairCreationConfig.sol";

struct FeePreset {
    string name;
    PairFeeConfig fees;
}

library FeePresets {
    uint24 internal constant STATIC_LP_SWAP_FEE_PIPS = 2550;
    uint24 internal constant STATIC_PROTOCOL_SWAP_FEE_PIPS = 450;
    uint24 internal constant DYNAMIC_LP_SWAP_OUT_FEE_PIPS = 4500;
    uint64 internal constant DYNAMIC_SWAP_FEE_GAMMA = 2.3e14;
    uint24 internal constant SURCHARGE_MAX_PIPS = 10_000;
    uint16 internal constant SURCHARGE_KINK_BPS = 10_000;
    uint24 internal constant MAKER_FEE_LENT_PIPS = 300_000;
    uint24 internal constant MAKER_FEE_NON_LENT_PIPS = 500_000;

    function staticFee() internal pure returns (FeePreset memory preset_) {
        preset_ = _preset("0.3 % static fee", false, false, false);
    }

    function dynamicFee() internal pure returns (FeePreset memory preset_) {
        preset_ = _preset("0.3 % dynamic fee", true, false, false);
    }

    function surcharged() internal pure returns (FeePreset memory preset_) {
        preset_ = _preset("0.3 % static fee + surcharge", false, true, false);
    }

    function dynamicSurcharged() internal pure returns (FeePreset memory preset_) {
        preset_ = _preset("0.3 % dynamic fee + surcharge", true, true, false);
    }

    function staticWithMakerFees() internal pure returns (FeePreset memory preset_) {
        preset_ = _preset("0.3 % static fee + maker fees", false, false, true);
    }

    function everyFeeWithMakerFees() internal pure returns (FeePreset memory preset_) {
        preset_ = _preset("0.3 % dynamic fee + surcharge + maker fees", true, true, true);
    }

    function types() internal pure returns (FeePreset[] memory presets_) {
        presets_ = new FeePreset[](4);
        presets_[0] = staticFee();
        presets_[1] = dynamicFee();
        presets_[2] = surcharged();
        presets_[3] = dynamicSurcharged();
    }

    function withMakerFees() internal pure returns (FeePreset[] memory presets_) {
        presets_ = new FeePreset[](2);
        presets_[0] = staticWithMakerFees();
        presets_[1] = everyFeeWithMakerFees();
    }

    function _preset(string memory name, bool dynamic, bool surcharge, bool makerFees)
        private
        pure
        returns (FeePreset memory preset_)
    {
        preset_.name = name;
        preset_.fees = defaultPairCreationConfig().fees;
        preset_.fees.lpSwapFeePips = STATIC_LP_SWAP_FEE_PIPS;
        preset_.fees.protocolSwapFeePips = STATIC_PROTOCOL_SWAP_FEE_PIPS;
        if (dynamic) {
            preset_.fees.lpSwapOutFeePips = DYNAMIC_LP_SWAP_OUT_FEE_PIPS;
            preset_.fees.swapFeeGamma = DYNAMIC_SWAP_FEE_GAMMA;
        }
        if (surcharge) {
            preset_.fees.utilizationFeeMaxPips = SURCHARGE_MAX_PIPS;
            preset_.fees.utilizationKinkBps = SURCHARGE_KINK_BPS;
        }
        if (makerFees) {
            preset_.fees.makerFeeLentPips = MAKER_FEE_LENT_PIPS;
            preset_.fees.makerFeeNonLentPips = MAKER_FEE_NON_LENT_PIPS;
        }
    }
}
