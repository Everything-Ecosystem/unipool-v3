// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidityOrderAssumptionsFloorTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    function _spilledTwoTickSetup() internal returns (int24 aTick_, int24 vTick_, uint256 bV_) {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        vm.prank(address(factory));
        pair.setLendBorrowBps(10_000);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);

        uint128 nudge;
        bool found;
        uint128[6] memory candidates = [uint128(60e18), 80e18, 100e18, 130e18, 160e18, 200e18];
        for (uint256 i = 0; i < 6 && !found; i++) {
            uint256 netLand = pair.netOnlyLandedWad(true, candidates[i]);
            uint256 realLand;
            {
                uint256 snap = vm.snapshotState();
                _swap(candidates[i], true);
                realLand = pair.spotWad();
                vm.revertToState(snap);
            }
            int24 t = TickMath._calcTickAtPrice(realLand, TickMath.Rounding.Up, OnePercentGrid.GRID);
            if (TickMath._calcPriceAtTick(t + 1, OnePercentGrid.GRID) < netLand && t + 1 < _spotTick()) {
                (nudge, vTick_, aTick_, found) = (candidates[i], t, t + 1, true);
            }
        }
        assertTrue(found, "geometry pin: two adjacent stale gap ticks exist");
        bV_ = TickMath._calcPriceAtTick(vTick_, OnePercentGrid.GRID);

        _place(maker, true, 250e18, aTick_, true);
        _place(maker2, true, 250e18, vTick_, false);
        vm.recordLogs();
        _swap(nudge, true);
        assertEq(_decodeFills().length, 0, "walls traversed WITHOUT fill");
        assertLe(pair.spotWad(), bV_, "both walls stale");

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);

        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        for (uint256 j = 0; j < 90; j++) {
            uint256 remaining = cap - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 30e18 ? remaining : 30e18), int16(int256(6 + j / 2)));
        }
        assertEq(pair.ledger0().totalBorrowed, cap, "borrowed exactly to the escrow-extended cap");
        assertEq(token0.balanceOf(address(pair)), 250e18, "physical holdings == the non-lent floor");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_sweep_lentFillNeverDrawsDeadBudget() public {
        (int24 aTick, int24 vTick, uint256 bV) = _spilledTwoTickSetup();
        uint256 lentVerBefore = IUniPoolPair(address(pair)).getExecTickVersion(aTick, true);
        ExecBucket memory lentBefore = IUniPoolPair(address(pair)).getExecBucket(aTick, true);

        (uint24 lpFee, uint24 protocolFee,) = IUniPoolPair(address(pair)).getFeesPips();
        uint128 amountIn = uint128(uint256(200e18).fullMulDiv(WAD, bV) * PIPS / (PIPS - (uint256(lpFee) + protocolFee)));
        vm.recordLogs();
        _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();

        bool filledAtV;
        for (uint256 i; i < fills.length; i++) {
            assertTrue(fills[i].tick != aTick, "no fill at the better-priced LENT tick");
            if (fills[i].tick == vTick) filledAtV = true;
        }
        assertTrue(filledAtV, "the flow filled the non-lent wall instead");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(aTick, true), lentVerBefore, "lent wall not consumed");
        ExecBucket memory lentAfter = IUniPoolPair(address(pair)).getExecBucket(aTick, true);
        assertEq(lentAfter.remainingFactor, lentBefore.remainingFactor, "lent resting unchanged");
        assertEq(lentAfter.outputOwed, 0, "no lent output reserved");
        assertEq(pair.ledger0().lentOrderTotal, 250e18, "lent escrow occupancy unchanged");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "nothing fronted");
        assertGe(
            token0.balanceOf(address(pair)),
            uint256(pair.ledger0().orderBalance).zeroFloorSub(pair.ledger0().lentOrderTotal),
            "the reserved non-lent floor stays fully backed"
        );
        _assertIdentity0();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_sweep_lentFillNeverDrawsDeadBudget_capacityPositive() public {
        (int24 aTick, int24 vTick, uint256 bV) = _spilledTwoTickSetup();
        vm.prank(address(factory));
        pair.setBorrowLimitBps(15_000);
        uint256 gross = uint256(pair.ledger0().totalBorrowed) + pair.ledger0().frontedYield;
        assertGt(IUniPoolPair(address(pair)).getSideCap(true), gross, "capacityBudget strictly positive");
        assertGe(
            TickMath._calcPriceAtTick(aTick, OnePercentGrid.GRID),
            pair.spotWad(),
            "aTick stale: collected and visited first"
        );
        uint256 lentVerBefore = IUniPoolPair(address(pair)).getExecTickVersion(aTick, true);
        ExecBucket memory lentBefore = IUniPoolPair(address(pair)).getExecBucket(aTick, true);

        (uint24 lpFee, uint24 protocolFee,) = IUniPoolPair(address(pair)).getFeesPips();
        uint128 amountIn = uint128(uint256(200e18).fullMulDiv(WAD, bV) * PIPS / (PIPS - (uint256(lpFee) + protocolFee)));
        vm.recordLogs();
        _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();

        bool filledAtV;
        for (uint256 i; i < fills.length; i++) {
            assertTrue(fills[i].tick != aTick, "no fill at the better-priced LENT tick despite free capacity");
            if (fills[i].tick == vTick) filledAtV = true;
        }
        assertTrue(filledAtV, "the flow filled the non-lent wall instead");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(aTick, true), lentVerBefore, "lent wall not consumed");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(aTick, true).remainingFactor,
            lentBefore.remainingFactor,
            "lent resting unchanged: the LENT delivery budget alone blocked it"
        );
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "nothing fronted");
        assertGt(
            IUniPoolPair(address(pair)).getSideCap(true),
            uint256(pair.ledger0().totalBorrowed) + pair.ledger0().frontedYield,
            "capacity headroom survived untouched"
        );
        _assertIdentity0();
    }
}
