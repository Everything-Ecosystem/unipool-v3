// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairNonLentFloorTest is UniPoolPairAvailabilityFixture {
    address internal victim = maker;

    address internal attacker = address(0xA77ACC);

    uint128 internal constant O = 250e18;

    uint128 internal constant S = 250e18;

    using FixedPointMathLib for uint256;

    uint256 internal constant V_OWED = 250e18;

    function _lend0(address who, uint128 amount) internal returns (uint128 shares) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (shares,) = pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _openSpillRegime() internal {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        vm.prank(address(factory));
        pair.setLendBorrowBps(10_000);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
    }

    function _borrowToCap() internal {
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        for (uint256 j = 0; j < 120; j++) {
            uint256 remaining = cap - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 25e18 ? remaining : 25e18), int16(int256(6 + j / 2)));
        }
        assertEq(pair.ledger0().totalBorrowed, cap, "borrowed exactly to the supply-extended cap");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_standaloneSupplyUnlend_blocksAndNeverDrainsNonLentOrderFloor() public {
        _openSpillRegime();

        uint256 vOrderId = _place(victim, true, O, _spotTick() - 4, false);
        assertEq(pair.ledger0().lentOrderTotal, 0, "V's order is NON-LENT (adds no capacity)");

        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        _lend0(attacker, S);
        assertEq(IUniPoolPair(address(pair)).getSideCap(true) - capBefore, S, "only the lent supply grows the cap");

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        _borrowToCap();
        assertEq(uint256(pair.ledger0().totalBorrowed) - pair.ledger0().pricingReserve, S, "spill == A's lent supply");
        assertEq(
            IUniPoolPair(address(pair)).getAvailableSupplyEscrow(true),
            0,
            "A's supply is fully lent out (own available == 0)"
        );
        assertEq(IUniPoolPair(address(pair)).getAvailableOrderEscrow(true), O, "V's non-lent floor fully preserved");
        assertEq(token0.balanceOf(address(pair)), O, "the pair physically holds exactly V's floor");

        (, uint128 heldA,) = IUniPoolPair(address(pair)).getSupplyPosition(attacker, true);
        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, heldA, address(0));
        assertEq(token0.balanceOf(address(pair)), O, "V's floor untouched by the blocked unlend");
        assertEq(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            O,
            "V's non-lent floor still fully reserved after the block"
        );

        uint256 vBefore = token0.balanceOf(victim);
        vm.prank(victim);
        uint256 cancelled = pair.cancelOrder(vOrderId, 0, false, address(0));
        assertEq(cancelled, O, "the NON-LENT order always exits in full");
        assertEq(token0.balanceOf(victim) - vBefore, O, "paid real");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_standaloneSupplyUnlend_healsAndSucceedsAfterRepay() public {
        _openSpillRegime();
        _place(victim, true, O, _spotTick() - 4, false);
        _lend0(attacker, S);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        _borrowToCap();

        (, uint128 heldA,) = IUniPoolPair(address(pair)).getSupplyPosition(attacker, true);
        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, heldA, address(0));

        _repayAll();
        uint256 aBefore = token0.balanceOf(attacker);
        vm.prank(attacker);
        (uint256 withdrawn,) = pair.unlendShares(true, heldA, address(0));
        assertEq(withdrawn, S, "once the repays free the spill, the lender withdraws its full principal");
        assertEq(token0.balanceOf(attacker) - aBefore, S, "paid real");
    }

    function test_lentOrderCancel_blocksAndNeverDrainsNonLentOrderFloor() public {
        _openSpillRegime();

        uint256 vOrderId = _place(victim, true, O, _spotTick() - 4, false);
        uint256 aOrderId = _place(attacker, true, S, _spotTick() - 6, true);
        assertEq(pair.ledger0().lentOrderTotal, S, "A's lent order is the only lendable escrow");

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        _borrowToCap();
        assertEq(uint256(pair.ledger0().totalBorrowed) - pair.ledger0().pricingReserve, S, "spill == A's lent order");
        assertEq(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            O,
            "V's non-lent floor preserved (500 - min(250,250))"
        );
        assertEq(token0.balanceOf(address(pair)), O, "the pair physically holds exactly V's floor");

        uint256 aBefore = token0.balanceOf(attacker);
        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(aOrderId, 0, true, address(0));
        assertEq(token0.balanceOf(attacker) - aBefore, 0, "A extracted nothing");
        assertEq(token0.balanceOf(address(pair)), O, "V's floor untouched by the blocked lent cancel");

        uint256 vBefore = token0.balanceOf(victim);
        vm.prank(victim);
        uint256 cancelled = pair.cancelOrder(vOrderId, 0, false, address(0));
        assertEq(cancelled, O, "the NON-LENT order always exits in full");
        assertEq(token0.balanceOf(victim) - vBefore, O, "paid real");
    }

    function _twoTickSpilledSetup()
        internal
        returns (uint256 aLentId, uint256 vDeadId, int24 aTick, int24 vTick, uint256 bV)
    {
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
                (nudge, vTick, aTick, found) = (candidates[i], t, t + 1, true);
            }
        }
        require(found, "geometry pin: a nudge with two adjacent gap ticks (A above V, both stale) exists");
        bV = TickMath._calcPriceAtTick(vTick, OnePercentGrid.GRID);

        aLentId = _place(maker, true, 250e18, aTick, true);
        vDeadId = _place(maker2, true, 250e18, vTick, false);
        vm.recordLogs();
        _swap(nudge, true);
        require(_decodeFills().length == 0, "the walls were traversed WITHOUT fill (net landed short of B)");
        require(pair.spotWad() <= bV, "the lpFee push left the walls STALE (spot at-or-below the lower B)");

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);

        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        require(cap == uint256(pair.ledger0().pricingReserve) + 250e18, "sideCap == reserve + f_o*order (1000+250)");

        for (uint256 j = 0; j < 90; j++) {
            uint256 remaining = cap - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 30e18 ? remaining : 30e18), int16(int256(6 + j / 2)));
        }
    }

    function _nonLentFloor0() internal view returns (uint256) {
        return uint256(pair.ledger0().orderBalance).zeroFloorSub(pair.ledger0().lentOrderTotal);
    }

    function _assertSpilledExhaustedState() internal {
        Ledger memory l0 = pair.ledger0();
        assertEq(l0.totalBorrowed, uint256(l0.pricingReserve) + 250e18, "borrowed EXACTLY to the escrow-extended cap");
        assertEq(l0.lentOrderTotal, 250e18, "A's lent escrow is the full lendable order pool");
        assertEq(l0.orderBalance, 500e18, "both makers' escrow booked (A 250 lent + V 250 non-lent)");
        assertEq(token0.balanceOf(address(pair)), 250e18, "the pair physically holds EXACTLY V's non-lent floor");
        assertEq(_nonLentFloor0(), 250e18, "non-lent floor == V's principal (500 - 250)");
        assertGe(token0.balanceOf(address(pair)), _nonLentFloor0(), "non-lent floor fully backed before the swap");
        _assertIdentity0();
    }

    function _fireBetterLentWallSwap(uint256 bV) internal returns (int24[] memory filledTicks_) {
        (uint24 lpFee, uint24 protocolFee,) = IUniPoolPair(address(pair)).getFeesPips();
        uint128 amountIn = uint128(uint256(200e18).fullMulDiv(WAD, bV) * PIPS / (PIPS - (uint256(lpFee) + protocolFee)));
        vm.recordLogs();
        _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();
        filledTicks_ = new int24[](fills.length);
        for (uint256 i; i < fills.length; i++) {
            filledTicks_[i] = fills[i].tick;
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentWallStaleWhenReserveExhausted_neverDrainsNonLentFloor() public {
        (, uint256 vDeadId, int24 aTick, int24 vTick, uint256 bV) = _twoTickSpilledSetup();
        _assertSpilledExhaustedState();

        uint256 aVerBefore = IUniPoolPair(address(pair)).getExecTickVersion(aTick, true);
        int24[] memory filledTicks = _fireBetterLentWallSwap(bV);

        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(aTick, true),
            aVerBefore,
            "A's LENT wall NOT consumed (lentBudget+front == 0)"
        );
        bool filledAtV;
        for (uint256 i; i < filledTicks.length; i++) {
            assertTrue(filledTicks[i] != aTick, "no fill occurred at A's LENT tick");
            if (filledTicks[i] == vTick) filledAtV = true;
        }
        assertTrue(filledAtV, "the flow was routed to V's OWN non-lent order, not stolen for A's lent order");
        assertGt(uint256(pair.ledger1().fillClaimsOwed), 0, "V's own fill proceeds reserved for collection");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "nothing fronted (reserve exhausted)");
        assertGe(token0.balanceOf(address(pair)), _nonLentFloor0(), "non-lent floor stays FULLY backed after swap");
        emit log_named_uint("physical AFTER", token0.balanceOf(address(pair)));
        emit log_named_uint("non-lent floor AFTER", _nonLentFloor0());
        emit log_named_uint("fillClaimsOwed token1 (V own fill?)", uint256(pair.ledger1().fillClaimsOwed));
        emit log_named_string(
            "V order alive after swap", IUniPoolPair(address(pair)).getOrder(vDeadId).owner == maker2 ? "YES" : "NO"
        );
        _assertIdentity0();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_nonLentMakerNotStrandedThroughRealDefault() public {
        (, uint256 vDeadId,,, uint256 bV) = _twoTickSpilledSetup();
        _assertSpilledExhaustedState();

        _fireBetterLentWallSwap(bV);
        assertGe(token0.balanceOf(address(pair)), _nonLentFloor0(), "floor backed after swap");

        uint256 tbBefore = pair.ledger0().totalBorrowed;
        assertLt(0, tbBefore, "there was debt to default on");
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(type(uint256).max);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 20);
        assertLt(guard, 20, "the default cascade terminates");
        assertGt(pair.ledger0().totalBorrowed, 0, "the unabsorbable remainder parks instead of writing off");

        assertGe(token0.balanceOf(address(pair)), _nonLentFloor0(), "V's non-lent floor survives the parked default");
        emit log_named_uint("physical at the parked state", token0.balanceOf(address(pair)));
        emit log_named_uint("non-lent floor at the parked state", _nonLentFloor0());

        uint256 balBefore = token0.balanceOf(maker2);
        vm.prank(maker2);
        uint256 paid = pair.cancelOrder(vDeadId, 0, false, address(0));
        assertGt(uint256(paid), 0, "V cancels for real (NOT permanently stranded) through the default");
        assertEq(token0.balanceOf(maker2) - balBefore, paid, "paid real");
        emit log_named_uint("V cancel paid while parked", uint256(paid));
    }
}
