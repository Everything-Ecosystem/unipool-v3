// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { CurvePresets } from "./fixtures/CurvePresets.sol";
import { FeePresets } from "./fixtures/FeePresets.sol";
import { GasBenchFees } from "./fixtures/GasBenchFees.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";

using OrderBook for IUniPoolPair;

contract FillTickGasBenchTest is GasBenchFixture {
    function _wallTick() internal view returns (int24 tick_) {
        tick_ = _spotTick() - 2;
    }

    function _halfWall(State state) internal {
        int24 tick = _wallTick();
        _placeWall(true, tick, UNLENT, WALL_SIZE);
        _enterState(state);
        _measureFill("FILL-01", "half of an unlent wall", tick, 5000e18);
    }

    function test_gas_fillTick_halfOfAnUnlentWall_empty() public {
        _halfWall(State.Empty);
    }

    function test_gas_fillTick_halfOfAnUnlentWall_loans() public {
        _halfWall(State.Loans);
    }

    function test_gas_fillTick_deepPartial_empty() public {
        int24 tick = _wallTick();
        _placeWall(true, tick, UNLENT, WALL_SIZE);
        (, uint128 amountIn) = pair.quoteFillTick(true, tick, 100_000e18);
        _measureFill("FILL-02", "to 1e-7 of the wall", tick, amountIn - amountIn / 10_000_000);
    }

    function test_gas_fillTick_wholeWall_empty() public {
        int24 tick = _wallTick();
        _placeWall(true, tick, UNLENT, WALL_SIZE);
        _measureFill("FILL-03", "whole unlent wall", tick, 100_000e18);
        assertEq(pair.getExecBucketDead(tick, true).potNorm, 0, "FILL-03: the tick is empty");
    }

    function _byType(string memory id, string memory variant, uint8 orderTypes, uint128 amountIn) internal {
        uint256 root = vm.snapshotState();
        int24 tick = _wallTick();
        _placeWall(true, tick, orderTypes, WALL_SIZE);
        _measureFill(id, variant, tick, amountIn);
        vm.revertToState(root);
    }

    function test_gas_fillTick_lentOrLiquidityWall_empty() public {
        _byType("FILL-04", "half of a lent wall", LENT, 5000e18);
        _byType("FILL-04", "whole lent wall", LENT, 100_000e18);
        _byType("FILL-04", "half of a liquidity wall", LIQUIDITY, 5000e18);
        _byType("FILL-04", "whole liquidity wall", LIQUIDITY, 100_000e18);
    }

    function test_gas_fillTick_allThreeOrderTypes_empty() public {
        _byType("FILL-05", "all three, a third", UNLENT | LENT | LIQUIDITY, 10_000e18);
        _byType("FILL-05", "all three, whole", UNLENT | LENT | LIQUIDITY, 100_000e18);
    }

    function test_gas_fillTick_withDueTicksInThePreamble_due() public {
        int24 tick = _wallTick();
        _placeWall(true, tick, UNLENT, WALL_SIZE);
        _enterState(State.Due);
        _measureFill("FILL-06", "half of an unlent wall", tick, 5000e18);
    }

    function test_gas_fillTick_staleOrEmptiedTick_empty() public {
        uint256 root = vm.snapshotState();
        int24 st = _spotTick();
        _placeWalls(_ticksDown(st, 8), LENT);
        SwapParams memory push = _swapParams(true, _amountPassing(400_000e18, 2, st - 7), taker2);
        vm.prank(taker2);
        pair.swap(push, 2);
        assertLt(_spotTick(), st - 7, "FILL-07: the price passed the book");
        _measureFill("FILL-07", "half of a stale lent wall", st - 4, 5000e18);
        vm.revertToState(root);
        int24 tick = _wallTick();
        uint256 first = pair.getNextOrderId();
        _placeWall(true, tick, UNLENT | LENT, WALL_SIZE);
        vm.prank(maker);
        pair.cancelOrder(first, 0, false, address(0));
        _measureFill("FILL-07", "half of a lent wall, its unlent orders cancelled", tick, 5000e18);
    }
}

contract FillTickGasBenchFeesTest is GasBenchFees {
    function _fillSurchargeOf(int24 tick, uint128 amountIn) internal returns (uint256 forgoneOut_) {
        (uint24 maxPips, uint16 kinkBps) = pair.getUtilizationFee();
        if (maxPips == 0) return 0;
        (uint128 charged,) = pair.quoteFillTick(true, tick, amountIn);
        uint256 snap = vm.snapshotState();
        factory.setUtilizationFee(0, kinkBps, _pairs());
        (uint128 free,) = pair.quoteFillTick(true, tick, amountIn);
        vm.revertToState(snap);
        assertLe(charged, free, "FILL-01: the surcharge never pays the filler");
        forgoneOut_ = free - charged;
    }

    function _feeFills() internal {
        int24 tick = _spotTick() - 2;
        _placeWall(true, tick, UNLENT, WALL_SIZE);
        uint256 root = vm.snapshotState();
        _measureFill("FILL-01", _at("half of an unlent wall"), tick, 5000e18);
        vm.revertToState(root);
        _measureFill("FILL-03", _at("whole unlent wall"), tick, 100_000e18);
    }

    function _sideCapFill() internal {
        int24 tick = _spotTick() - 2;
        _placeWall(true, tick, UNLENT, WALL_SIZE);
        _enterSideCap();
        (uint24 surchargeMaxPips,) = pair.getUtilizationFee();
        assertEq(
            _fillSurchargeOf(tick, 5000e18) != 0,
            surchargeMaxPips != 0,
            "FILL-01: the surcharge is charged on the capped side"
        );
        _measureFill("FILL-01", _at("half of an unlent wall"), tick, 5000e18);
    }

    function test_gas_fillTick_staticFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.staticFee()), CurvePresets.every(), OnePercentGrid.TIER, _feeFills);
    }

    function test_gas_fillTick_dynamicFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicFee()), CurvePresets.every(), OnePercentGrid.TIER, _feeFills);
    }

    function test_gas_fillTick_surchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.surcharged()), CurvePresets.every(), OnePercentGrid.TIER, _feeFills);
    }

    function test_gas_fillTick_dynamicFeeAndSurchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicSurcharged()), CurvePresets.every(), OnePercentGrid.TIER, _feeFills);
    }

    function test_gas_fillTick_feeTypesOnTheFinestGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), FINEST_TIER, _feeFills);
    }

    function test_gas_fillTick_feeTypesOnTheOneBpGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), BASIS_POINT_TIER, _feeFills);
    }

    function test_gas_fillTick_makerFeesOnTheOneBpGrid_empty() public {
        _onEveryFee(FeePresets.withMakerFees(), _theDefaultCurve(), BASIS_POINT_TIER, _feeFills);
    }

    function test_gas_fillTick_makerFeesOnTheOnePercentGrid_empty() public {
        _onEveryFee(FeePresets.withMakerFees(), _theDefaultCurve(), OnePercentGrid.TIER, _feeFills);
    }

    function test_gas_fillTick_feeTypesAtTheSideCap_sideCap() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), OnePercentGrid.TIER, _sideCapFill);
    }
}
