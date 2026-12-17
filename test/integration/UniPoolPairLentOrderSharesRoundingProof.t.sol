// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillTickFixture } from "./UniPoolPairFillTick.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract LentOrderSharesRoundingProof is UniPoolPairFillTickFixture {
    address internal makerC = address(0x1C4E);

    function _shares(int24 tick) internal view returns (uint256) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        return ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
    }

    function test_lent_placeReverts_whenSharesRoundToZero() public {
        pair.forceSupplyIndex(true, 2e15 * RAY);
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        int24 tick = _spotTick();
        token0.mint(maker, min0);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderSharesZero.selector);
        pair.placeOrderTracked(true, tick, min0, true, address(0));
        vm.stopPrank();
    }

    function test_lent_minSize_realisticIndex_mintsManyShares() public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 realisticIndex = 100 * RAY;
        pair.forceSupplyIndex(true, realisticIndex);
        int24 tick = _spotTick();
        _place(maker, true, min0, tick, true);

        uint256 shares = _shares(tick);
        assertEq(shares, uint256(min0) * RAY / realisticIndex, "floor share credit");
        assertGt(shares, 1e6, "a min-size lent order at a realistic 100x-grown index still mints millions of shares");
        uint256 represented = shares * realisticIndex / RAY;
        assertLe(uint256(min0) - represented, realisticIndex / RAY + 1, "unrepresented principal is sub-share dust");
        _assertWedgeBoth();
    }

    function test_lent_fractionalRemainder_escrowsOnlyTheShareBackedPrincipal() public {
        uint256 quantum = 1e15;
        pair.forceSupplyIndex(true, quantum * RAY);
        int24 tick = _spotTick();
        uint128 offered = 19e14;
        uint256 id = _place(maker, true, offered, tick, true);

        assertEq(_shares(tick), 1, "shares floor to 1");
        assertEq(pair.ledger0().orderBalance, quantum, "custody is the shares' exact image, not the raw offer");
        assertEq(
            IUniPoolPair(address(pair)).getOrder(id).inputAmount, quantum, "the order records the escrowed principal"
        );
        assertLt(quantum, offered, "the escrow is strictly below the offer at a non-quantized amount");

        (uint128 filled,) = _fill(filler, true, tick, 10e15, 0);
        assertEq(filled, quantum, "the whole escrow is fillable: wall depth == shares*L/RAY == custody");
        assertEq(pair.ledger0().orderBalance, 0, "nothing survives the full consume");

        uint256 makerT1Before = token1.balanceOf(maker);
        vm.prank(maker);
        pair.collectOrder(id, address(0));
        assertGt(token1.balanceOf(maker) - makerT1Before, 0, "maker collected the filled output");
        assertEq(pair.ledger0().orderBalance, 0, "no residue is created by the settle either");
        _assertWedgeBoth();
    }

    function test_lent_fractionalRemainder_cancelRecoversTheWholeEscrow() public {
        uint256 quantum = 1e15;
        pair.forceSupplyIndex(true, quantum * RAY);
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 19e14, tick, true);

        uint256 escrowed = IUniPoolPair(address(pair)).getOrder(id).inputAmount;
        uint256 makerT0Before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        assertGe(token0.balanceOf(maker) - makerT0Before, escrowed, "cancel returns the whole escrow");
        assertEq(pair.ledger0().orderBalance, 0, "custody fully released on the voluntary exit");
    }

    function testFuzz_lent_fullConsumeStrandsNothing(uint128 principal, uint256 growth) public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        principal = uint128(bound(principal, min0, 1e23));
        uint256 L = bound(growth, RAY, 1e12 * RAY);
        pair.forceSupplyIndex(true, L);
        // the offer is quantized DOWN at admission, so only offers whose share image still clears the floor place
        vm.assume(((uint256(principal) * RAY) / L) * L / RAY >= min0);

        int24 tick = _spotTick();
        _place(maker, true, principal, tick, true);
        _fill(filler, true, tick, type(uint96).max, 0);

        assertEq(pair.ledger0().orderBalance, 0, "a full consume leaves no unowned custody");
        _assertWedgeBoth();
    }

    function testFuzz_lent_cancelNeverStrandsPrincipal(uint128 principal, uint256 growth) public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        principal = uint128(bound(principal, min0, 1e23));
        uint256 L = bound(growth, RAY, 1e12 * RAY);
        pair.forceSupplyIndex(true, L);
        vm.assume(((uint256(principal) * RAY) / L) * L / RAY >= min0);

        int24 tick = _spotTick();
        uint256 id = _place(maker, true, principal, tick, true);
        uint256 escrowed = IUniPoolPair(address(pair)).getOrder(id).inputAmount;
        uint256 before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        assertGe(token0.balanceOf(maker) - before, escrowed, "cancel floors at the whole escrowed principal");
        assertEq(pair.ledger0().orderBalance, 0, "custody fully released on the voluntary exit");
    }

    function testFuzz_lent_partialFillThenCancelRecoversResting(uint128 principal, uint256 growth, uint128 fillIn)
        public
    {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        principal = uint128(bound(principal, 3 * min0, 1e23));
        uint256 L = bound(growth, RAY, 1e12 * RAY);
        pair.forceSupplyIndex(true, L);
        vm.assume((uint256(principal) * RAY) / L != 0);

        int24 tick = _spotTick();
        uint256 id = _place(maker, true, principal, tick, true);
        fillIn = uint128(bound(fillIn, min0, principal / 2));
        _fill(filler, true, tick, fillIn, 0);

        uint256 before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        assertGt(token0.balanceOf(maker) - before, 0, "resting principal recovered via the cancel floor");
        _assertWedgeBoth();
    }

    function testFuzz_lent_placeFillCollectCancel_conserves(uint128 principal, uint256 growth, uint128 fillIn) public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        principal = uint128(bound(principal, 3 * min0, 1e23));
        uint256 L = bound(growth, RAY, 1e12 * RAY);
        pair.forceSupplyIndex(true, L);
        vm.assume((uint256(principal) * RAY) / L != 0);

        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        uint256 orderBalBefore = pair.ledger0().orderBalance;

        int24 tick = _spotTick();
        uint256 id = _place(maker, true, principal, tick, true);
        fillIn = uint128(bound(fillIn, min0, principal / 2));
        _fill(filler, true, tick, fillIn, 0);

        uint256 makerT0Before = token0.balanceOf(maker);
        vm.startPrank(maker);
        pair.collectOrder(id, address(0));
        pair.cancelOrder(id, 0, false, address(0));
        vm.stopPrank();

        assertLe(token0.balanceOf(maker) - makerT0Before, principal, "maker never recovers more input than deposited");
        assertApproxEqAbs(
            pair.ledger0().totalSupplyShares, sharesBefore, 2, "shares telescope back to baseline over the order life"
        );
        assertLe(pair.ledger0().orderBalance, orderBalBefore + principal, "orderBalance never exceeds deposits");
        _assertWedgeBoth();
    }

    function test_lent_twoMakers_oneCancelDoesNotStrandOther() public {
        pair.forceSupplyIndex(true, 1e6 * RAY);
        int24 tick = _spotTick();
        uint128 amt = 5000e18;
        uint256 id1 = _place(maker, true, amt, tick, true);
        uint256 id2 = _place(taker, true, amt, tick, true);

        _fill(filler, true, tick, 3000e18, 0);

        uint256 m1Before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id1, 0, false, address(0));
        uint256 m1Got = token0.balanceOf(maker) - m1Before;

        uint256 m2Before = token0.balanceOf(taker);
        vm.prank(taker);
        pair.cancelOrder(id2, 0, false, address(0));
        uint256 m2Got = token0.balanceOf(taker) - m2Before;

        assertGt(m2Got, 0, "second maker's refund is not stranded by the first maker's cancel");
        assertApproxEqRel(m1Got, m2Got, 5e16, "symmetric makers get symmetric refunds (no cross-order leak)");
        _assertWedgeBoth();
    }

    function _tryFill(int24 tick, uint128 amountIn) internal {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        ) { }
        catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "unexpected fill revert");
        }
        vm.stopPrank();
    }

    function _exit(address who, uint256 id, bool collectFirst) internal {
        vm.startPrank(who);
        if (collectFirst) {
            try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch { }
        }
        try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch { }
        vm.stopPrank();
    }

    function _twoMakerGeometry(uint128 min0, uint256 mult, uint256 fillDiv) internal returns (uint256 phantom_) {
        uint128 qty = uint128(uint256(min0) * mult);
        uint256 baseline = pair.ledger0().totalSupplyShares;
        int24 tick = _spotTick();
        uint256 idA = _place(maker, true, qty, tick, true);
        uint256 idB = _place(taker, true, qty, tick, true);
        _fill(filler, true, tick, uint128((uint256(qty) * 2) / fillDiv), 0);
        _exit(maker, idA, true);
        _exit(taker, idB, true);
        uint256 now_ = pair.ledger0().totalSupplyShares;
        phantom_ = now_ > baseline ? now_ - baseline : 0;
    }

    function test_lent_noPhantomSharesSurviveAnyTwoMakerGeometry() public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 dirty;
        for (uint256 mult = 3; mult <= 9; mult++) {
            for (uint256 fillDiv = 3; fillDiv <= 7; fillDiv++) {
                uint256 snap = vm.snapshotState();
                if (_twoMakerGeometry(min0, mult, fillDiv) != 0) dirty++;
                vm.revertToState(snap);
            }
        }
        emit log_named_uint("two-maker geometries leaving unowned supply shares (of 35)", dirty);
        assertEq(dirty, 0, "every two-maker lent geometry telescopes totalSupplyShares back to its baseline");
    }

    function test_lent_noPhantomSharesWithThreeMakersAtAGrownIndex() public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 dirty;
        for (uint256 mult = 3; mult <= 9; mult++) {
            for (uint256 fillDiv = 3; fillDiv <= 7; fillDiv++) {
                uint256 snap = vm.snapshotState();
                pair.forceSupplyIndex(true, RAY + RAY / 3);
                uint128 qty = uint128(uint256(min0) * mult);
                uint256 baseline = pair.ledger0().totalSupplyShares;
                int24 tick = _spotTick();
                uint256 idA = _place(maker, true, qty, tick, true);
                uint256 idB = _place(taker, true, qty, tick, true);
                uint256 idC = _place(makerC, true, qty, tick, true);
                _tryFill(tick, uint128((uint256(qty) * 3) / fillDiv));
                _exit(makerC, idC, false);
                _exit(maker, idA, true);
                _exit(taker, idB, true);
                uint256 now_ = pair.ledger0().totalSupplyShares;
                if (now_ > baseline) dirty++;
                vm.revertToState(snap);
            }
        }
        emit log_named_uint("three-maker grown-index geometries leaving unowned shares (of 35)", dirty);
        assertEq(dirty, 0, "three co-members at a grown index still telescope back exactly");
    }

    function test_lent_noPhantomSharesAcrossRepeatedFillCyclesOnOneSlot() public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        pair.forceSupplyIndex(true, RAY + RAY / 7);
        uint256 baseline = pair.ledger0().totalSupplyShares;
        int24 tick = _spotTick();
        uint128 qty = uint128(uint256(min0) * 7);

        uint256[] memory ids = new uint256[](4);
        address[] memory who = new address[](4);
        who[0] = maker;
        who[1] = taker;
        who[2] = makerC;
        who[3] = maker;
        for (uint256 i; i < 4; i++) {
            ids[i] = _place(who[i], true, qty, tick, true);
            _tryFill(tick, uint128(uint256(qty) / (3 + i)));
        }
        for (uint256 i; i < 4; i++) {
            uint256 idx = 3 - i;
            vm.startPrank(who[idx]);
            try pair.collectOrder(ids[idx], address(0), OrderBook.batchOf(address(pair), ids[idx])) returns (
                uint256, uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch { }
            try pair.cancelOrder(ids[idx], 0, false, address(0), OrderBook.batchOf(address(pair), ids[idx])) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch { }
            vm.stopPrank();
        }

        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(bucket.restingShares, 0, "the slot's exact share ledger is swept by the last member out");
        assertEq(bucket.count, 0, "no member survives");
        assertLe(
            pair.ledger0().totalSupplyShares, baseline, "four placements and four partial fills leave nothing unowned"
        );
    }

    function testFuzz_lent_coMembersNeverStrandUnownedShares(uint128 qtySeed, uint128 fillSeed, uint256 growth) public {
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 L = bound(growth, RAY, 1e9 * RAY);
        pair.forceSupplyIndex(true, L);
        uint128 qty = uint128(bound(qtySeed, 3 * uint256(min0), 1e22));
        vm.assume((uint256(qty) * RAY) / L >= 4);

        uint256 baseline = pair.ledger0().totalSupplyShares;
        int24 tick = _spotTick();
        uint256 idA = _place(maker, true, qty, tick, true);
        uint256 idB = _place(taker, true, qty, tick, true);
        _tryFill(tick, uint128(bound(fillSeed, min0, uint256(qty))));

        _exit(taker, idB, true);
        _exit(maker, idA, true);

        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(bucket.restingShares, 0, "the closed slot holds no shares");
        assertLe(pair.ledger0().totalSupplyShares, baseline, "no unowned supply share survives the pair of exits");
        _assertWedgeBoth();
    }
}
