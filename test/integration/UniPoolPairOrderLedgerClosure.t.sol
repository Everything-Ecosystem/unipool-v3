// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillTickFixture } from "./UniPoolPairFillTick.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairOrderLedgerClosureTest is UniPoolPairFillTickFixture {
    function _restingShares(int24 tick) internal view returns (uint256) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        return ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
    }

    /// @notice REGRESSION: the zero-proceeds gate must be evaluated on the ESCROWED amount, not on the pre-
    /// quantization OFFER. The lent admission floors the offer to its share image, so gating the offer would admit
    /// an order whose escrow converts to zero output at `B` — an order that rests permanently unfillable, which is
    /// the exact state `UniPoolPairOrderOutputZero` exists to reject. The property is read off the PRODUCTION
    /// conversion (`UniPoolPairSweep._outToIn`, the same one a fill pays), never re-derived here.
    function testFuzz_placeOrder_admittedLentEscrowAlwaysBuysNonZeroOutput(uint128 offered, uint256 growth) public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 L = bound(growth, RAY, 1e18 * RAY);
        pair.forceSupplyIndex(true, L);
        offered = uint128(bound(offered, min0, 1e24));

        int24 tick = _spotTick();
        token0.mint(maker, offered);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        // a rejected placement is the gate doing its job; only an ADMITTED one carries the property
        try pair.placeOrder(true, tick, offered, true, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            vm.stopPrank();
            uint128 escrowed = IUniPoolPair(address(pair)).getOrder(id).inputAmount;
            (,,,, uint64 p0, uint64 p1) = IUniPoolPair(address(pair)).getCurveParams();
            assertGt(
                Sweep._outToIn(true, escrowed, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), p0, p1),
                0,
                "an admitted lent order must convert its ESCROW to nonzero output, not just its offer"
            );
        } catch {
            vm.stopPrank();
        }
    }

    function test_placeOrder_lentEscrowIsExactlyTheShareImage() public {
        uint256 L = 3 * RAY + 7;
        pair.forceSupplyIndex(true, L);
        int24 tick = _spotTick();
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 offered = min0 + 13;

        uint256 id = _place(maker, true, offered, tick, true);

        uint128 escrowed = IUniPoolPair(address(pair)).getOrder(id).inputAmount;
        uint256 shares = _restingShares(tick);
        assertEq(escrowed, shares * L / RAY, "escrow is the shares' exact image");
        assertEq(pair.ledger0().orderBalance, escrowed, "orderBalance credits only the escrow");
        assertEq(pair.ledger0().lentOrderTotal, escrowed, "budget occupancy credits only the escrow");
        assertLe(escrowed, offered, "never more than the offer");
        _assertWedgeBoth();
    }

    function test_cancelOrder_twoLentMakersPartialFillBurnEveryShare() public {
        pair.forceSupplyIndex(true, 4 * RAY);
        int24 tick = _spotTick();
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();

        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        uint256 idA = _place(maker, true, min0 * 3, tick, true);
        uint256 idB = _place(taker, true, min0 * 3, tick, true);
        uint256 minted = pair.ledger0().totalSupplyShares - sharesBefore;
        assertGt(minted, 0, "both placements minted shares");

        _fill(filler, true, tick, min0, 0);
        assertGt(_restingShares(tick), 0, "the bucket is only partially consumed");

        vm.prank(maker);
        pair.collectOrder(idA, address(0));
        vm.prank(maker);
        pair.cancelOrder(idA, 0, false, address(0));
        vm.prank(taker);
        pair.cancelOrder(idB, 0, false, address(0));

        assertEq(
            pair.ledger0().totalSupplyShares,
            sharesBefore,
            "every share the bucket ever minted is burned once its last member leaves"
        );
        assertLe(pair.ledger0().orderBalance, 1, "no custody outlives its owners beyond the lent one-wei smear");
        assertLe(pair.ledger0().lentOrderTotal, 1, "the lend budget is reclaimed to the same one-wei smear");
        _assertWedgeBoth();
    }

    function test_collectOrder_lentSecondCollectRevertsWithoutReAnchoring() public {
        pair.forceSupplyIndex(true, 2 * RAY);
        int24 tick = _spotTick();
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 id = _place(maker, true, min0 * 4, tick, true);
        uint128 anchorBefore = IUniPoolPair(address(pair)).getOrder(id).entryFactor;
        uint128 principalBefore = IUniPoolPair(address(pair)).getOrder(id).inputAmount;

        _fill(filler, true, tick, uint128(uint256(min0) * 2), 0);
        vm.prank(maker);
        pair.collectOrder(id, address(0));

        assertEq(IUniPoolPair(address(pair)).getOrder(id).entryFactor, anchorBefore, "the anchor never moves");
        assertEq(IUniPoolPair(address(pair)).getOrder(id).inputAmount, principalBefore, "the principal never erodes");

        vm.prank(maker);
        vm.expectRevert(bytes4(keccak256("UniPoolPairNothingToCollect()")));
        pair.collectOrder(id, address(0));
    }

    /// @notice REGRESSION: a LENT sub-bucket that empties by CANCELS is reset in place — the version only bumps on a
    /// FULL CONSUME — so the very next placement re-opens the SAME slot. The drained cohort's pot residue is
    /// released with the reset, and the accumulator it advanced persists: the next cohort snapshots it at placement,
    /// so it draws exactly its own proceeds, never a stale cohort's.
    function test_placeOrder_reopenedLentSlotPaysTheNextCohortInFull() public {
        pair.forceSupplyIndex(true, RAY);
        int24 tick = _spotTick();
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();

        // cohort 1: two makers, one small fill, both settle then both leave -> total reset, count == 0
        uint256 idA = _place(maker, true, min0 * 3, tick, true);
        uint256 idB = _place(taker, true, min0 * 3 - 1, tick, true);
        _fill(filler, true, tick, min0 / 2, 0);
        vm.prank(maker);
        pair.collectOrder(idA, address(0));
        vm.prank(taker);
        pair.collectOrder(idB, address(0));
        vm.prank(maker);
        pair.cancelOrder(idA, 0, false, address(0));
        vm.prank(taker);
        pair.cancelOrder(idB, 0, false, address(0));

        ExecBucket memory empty = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(empty.count, 0, "the slot is empty");
        assertEq(empty.outputOwed, 0, "the drained pot was released");
        assertGt(empty.yieldFillAcc, 0, "the accumulator persists across the reset");
        assertEq(empty.filledYieldValue, 0, "the lent sub-bucket keeps no value denominator");

        // cohort 2 re-opens the SAME slot (no version bump happened) and must be paid its own proceeds in full
        uint256 idC = _place(maker, true, min0 * 3, tick, true);
        _fill(filler, true, tick, min0 / 2, 0);
        uint256 before = token1.balanceOf(maker);
        vm.prank(maker);
        pair.collectOrder(idC, address(0));
        assertGt(token1.balanceOf(maker) - before, 0, "the re-opened slot's first collector must not be paid zero");
        _assertWedgeBoth();
    }

    function testFuzz_lent_placeCollectCancel_returnsEveryShareAndEveryUnit(
        uint128 offered,
        uint256 growth,
        uint128 fillIn
    ) public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 L = bound(growth, RAY, 1e9 * RAY);
        pair.forceSupplyIndex(true, L);
        offered = uint128(bound(offered, min0, 1e22));
        vm.assume(((uint256(offered) * RAY) / L) * L / RAY >= min0);

        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        uint256 balanceBefore = pair.ledger0().orderBalance;

        int24 tick = _spotTick();
        uint256 id = _place(maker, true, offered, tick, true);
        uint128 escrowed = IUniPoolPair(address(pair)).getOrder(id).inputAmount;
        assertEq(pair.ledger0().orderBalance - balanceBefore, escrowed, "custody == escrow at admission");

        fillIn = uint128(bound(fillIn, uint256(escrowed) / 4, uint256(escrowed) * 2));
        if (fillIn >= min0) {
            _fill(filler, true, tick, fillIn, 0);
        }

        if (IUniPoolPair(address(pair)).getOrder(id).owner == maker) {
            vm.prank(maker);
            // a lifecycle revert (nothing owed yet) is legitimate here; an arithmetic PANIC is the bricked-collect
            // class this fuzz exists to rule out, so it must fail the run rather than read as "collected nothing"
            try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch (bytes memory err) {
                if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
                    assertTrue(false, "arithmetic panic on collect");
                }
            }
        }
        if (IUniPoolPair(address(pair)).getOrder(id).owner == maker) {
            vm.prank(maker);
            pair.cancelOrder(id, 0, false, address(0));
        }

        assertEq(pair.ledger0().totalSupplyShares, sharesBefore, "no share survives the order");
        assertLe(
            pair.ledger0().orderBalance - balanceBefore,
            1,
            "at most the lent leg's one-wei custody smear survives (the fill debits an aggregate-derived custody, the exit a per-member floor; the LENT sub-bucket has no custody mirror to release it from, unlike the dead one)"
        );
        assertLe(pair.ledger0().lentOrderTotal, 1, "budget occupancy follows the same one-wei smear");
        _assertWedgeBoth();
    }
}
