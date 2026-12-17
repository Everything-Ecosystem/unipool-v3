// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { SwapCapture, UniPoolPairSwapFeeFixture } from "./UniPoolPairSwapFeeFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairSwapFeeExtremesTest is UniPoolPairSwapFeeFixture {
    uint128 internal constant HARVEST_IN = 20_000e18 + 3;
    uint24 internal constant CEILING_PROTOCOL_PIPS = 7500;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _fullMakerShare() internal {
        factory.setMakerFees(uint24(PIPS), uint24(PIPS), _pairList());
    }

    function _dynamicFeeFullMakerShare() internal {
        _fullMakerShare();
        factory.setDynamicFee(140_000, 23e14, _pairList());
    }

    function _onePipLpFeeFullMakerShare() internal {
        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, 0, 0, 0, 0, 0, _pairList());
        _fullMakerShare();
    }

    function _combinedCeilingFullMakerShare() internal {
        factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, _pairList());
        factory.setFees(
            FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS - 1 - CEILING_PROTOCOL_PIPS,
            CEILING_PROTOCOL_PIPS,
            0,
            0,
            0,
            0,
            0,
            _pairList()
        );
        _fullMakerShare();
    }

    function _harvestAtExtreme(function() internal configure, bool isToken0Out) internal returns (uint24 rate_) {
        _strandStaleWall(isToken0Out, false);
        configure();
        rate_ = _preStateRate(isToken0Out, HARVEST_IN);
        Ledger memory inBefore = _ledger(!isToken0Out);
        Ledger memory outBefore = _ledger(isToken0Out);

        SwapCapture memory c = _swapCaptured(isToken0Out, HARVEST_IN, taker);

        _assertPureHarvest(c, "extreme harvest");
        _assertExactFeeSplit(c, rate_, "extreme harvest");
        (uint24 lpPips,,) = IUniPoolPair(address(pair)).getFeesPips();
        assertGt(c.makerFee, 0, "the maker is paid a fee");
        assertEq(c.makerFee, c.makerOutput * lpPips / PIPS, "a full maker share is the whole mid-rate LP fee");
        assertGt(c.flow.lpFee, 0, "the LPs still keep a fee");
        assertEq(
            uint256(_ledger(!isToken0Out).pricingReserve) - inBefore.pricingReserve,
            c.flow.lpFee,
            "the retained LP fee is the in-side curve growth"
        );
        assertEq(_ledger(isToken0Out).pricingReserve, outBefore.pricingReserve, "the out-side curve is untouched");
        assertEq(
            uint256(_ledger(!isToken0Out).protocolFeesAccumulated) - inBefore.protocolFeesAccumulated,
            c.flow.protocolFee,
            "the protocol fee accrues to its pot"
        );
    }

    function _bothDirections(function() internal configure) internal returns (uint24[2] memory rates_) {
        uint256 root = vm.snapshotState();
        rates_[0] = _harvestAtExtreme(configure, true);
        vm.revertToState(root);
        rates_[1] = _harvestAtExtreme(configure, false);
        vm.revertToStateAndDelete(root);
    }

    function test_swap_fullMakerShareUnderTheDynamicFee_staleWallAbsorbsTheFlowAndTheLpsKeepTheRest() public {
        uint24[2] memory rates = _bothDirections(_dynamicFeeFullMakerShare);
        (uint24 lpPips, uint24 protocolPips,) = IUniPoolPair(address(pair)).getFeesPips();
        for (uint256 i; i < 2; ++i) {
            assertGt(rates[i], uint256(lpPips) + protocolPips, "the dynamic rate is above its mid");
        }
    }

    function test_swap_onePipLpFeeAndFullMakerShare_staleWallAbsorbsTheFlowAndTheLpsKeepTheRest() public {
        uint24[2] memory rates = _bothDirections(_onePipLpFeeFullMakerShare);
        for (uint256 i; i < 2; ++i) {
            assertEq(rates[i], FactoryConstants.MIN_LP_SWAP_FEE_PIPS, "the swap pays exactly the one-pip floor");
        }
    }

    function test_swap_combinedFeeCeilingAndFullMakerShare_staleWallAbsorbsTheFlowAndTheLpsKeepTheRest() public {
        uint24[2] memory rates = _bothDirections(_combinedCeilingFullMakerShare);
        for (uint256 i; i < 2; ++i) {
            assertEq(
                rates[i],
                FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS - 1,
                "the swap pays the highest combined rate the penalty envelope admits"
            );
        }
    }
}
