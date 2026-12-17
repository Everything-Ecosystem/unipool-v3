// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { OrderValue } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLentFillExitsLikeHandCancelFixture } from "./UniPoolPairLentFillExitsLikeHandCancel.t.sol";
import { UniPoolPairLentFillRegimeFixture } from "./UniPoolPairLentFillRegimeQuoteParity.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillPinnedSeedRegimesTest is UniPoolPairLentFillExitsLikeHandCancelFixture {
    uint256 internal constant CASH_GIFT = 1e24;
    uint16 internal constant WIDE_BORROW_LIMIT_BPS = 9999;

    struct Worlds {
        Fills base;
        Fills widened;
        Fills funded;
    }

    function _capacityBoundSeed() internal pure returns (Scenario memory sc_) {
        sc_ = _sc(
            [
                uint256(0x000000000000000000000000000000000000000000000002b5e3af16b1880000),
                0x264f58110ff8625e2a2185378517690eacd9881fc62eee12ecd6197be9c3ba00,
                0x0000000000000000000000000000000000000000000000000000000000000045,
                0x000000000000000000000000000000000000000000000000000000000000324a,
                0x0000000000000000000000000000000000000000000000000000000000002328,
                0x0000000000000000000000000000000000000000000000000000000000000006,
                0x8ec2c8807faa1a86f9d27134738ff4d3d2ae6556dcf4ac06c048ed32b5443604,
                0x0000000000000000000000000000000000000000000000000000000000000b51,
                0x000000000000000000000000c7183455a4c133ae270771860664b6b7ec320bb0,
                0x000000000000000080000000000000000000000000000000000000000000001b,
                0x0000000000000000000000000000000000000000000000000000000000001e0a
            ]
        );
    }

    function _cashBoundSeed() internal pure returns (Scenario memory sc_) {
        sc_ = _sc(
            [
                uint256(0x427da25fe773164f88948d3e215c94b6554e2ed5e5f203a821c9f2f6131cf759),
                0x0000000000000000000000000000000000000000000000000000000000003f04,
                0x000000000000000000000000000000000000000000000000000000000000001e,
                0x0000000000000000000000000000000000000000000000000000000000989680,
                0x000000000000000000000000000000000000000000000004563918244f400000,
                0x000000000000000000000000000000000000000000000000000000000000007f,
                0x0000000000000000000000000000000000000000000000000000000000001d4c,
                0x000000000000000000000000000000000000000000000000000000000000237c,
                0x0000000000000000000000000000000000000000000000000000000000003453,
                0x0000000000000000000000000000000000000000000000000000000000001a94,
                0x0000000000000000000000000000000000000000000000000000000000000d49
            ]
        );
    }

    function _swapCapacityBoundSeed() internal pure returns (Scenario memory sc_) {
        sc_ = _sc(
            [
                uint256(0x0000000000000000000000000000000000000000000000000000000000000003),
                0x0000000000000000000000000000000000000000001799b29b275f829fbe1ccb,
                0x000000000000000000aa47ae2b5471df97e17b36659c3f6d2320a4bada8bbc5c,
                0x0000000000000000000000000000000000000000000000000000000001f0ae81,
                0x0000000000000000000000000000000000071d27ac7ec9becae0bb6ecda1b59c,
                0x00000000000000000000000000000000000000000000000730e69bff8bec5202,
                0x0000000000000069bb98620eff684513e870e60fcfb27e02578564afdf0dc914,
                0x00000000013dee7c14abba4b2c7d08e95ef8d556158de63e3ba4b44d33aa41a8,
                0x000000000000000000000000000000015aef657a6f1835f17e74736b3e6b36c7,
                0x000000000000000000000000000000008a6c63ecc47fdaafa1c7dc7e78a641f0,
                0x000000000000234356b10181794d02a7979bd555e02fe786c5bd65ee6cb9f996
            ]
        );
    }

    function _widen() internal {
        factory.setBorrowLimitBps(WIDE_BORROW_LIMIT_BPS, _pairs());
    }

    function _fund() internal {
        token0.mint(address(pair), CASH_GIFT);
    }

    function _fillTickWorlds() internal returns (Worlds memory w_) {
        uint256 snap = vm.snapshotState();
        w_.base = _fillTickEach();
        vm.revertToState(snap);
        _widen();
        w_.widened = _fillTickEach();
        vm.revertToState(snap);
        _fund();
        w_.funded = _fillTickEach();
        vm.revertToStateAndDelete(snap);
    }

    function _swapWorlds() internal returns (Worlds memory w_) {
        uint256 snap = vm.snapshotState();
        uint128 amountIn = _largestSwap();
        w_.base = _swapFills(amountIn);
        vm.revertToState(snap);
        _widen();
        w_.widened = _swapFills(_largestSwap());
        vm.revertToState(snap);
        _fund();
        w_.funded = _swapFills(amountIn);
        vm.revertToStateAndDelete(snap);
    }

    function _assertCapacityNotCash(Worlds memory w, uint256 k) internal view {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), lentIds[k]);
        for (uint256 j; j < k; ++j) {
            assertTrue(w.base.whole[j], "regime: every lent wall before the bound one fills whole");
        }
        assertGt(w.base.lent[k], 0, "regime: the bound lent wall fills");
        assertFalse(w.base.whole[k], "regime: the bound lent wall stays resting in part");
        assertLt(w.base.lent[k], v.value, "regime: the bound lent wall fills short of its value");
        assertGt(w.widened.lent[k], w.base.lent[k], "regime: a wider borrow limit fills the bound wall further");
        assertGe(w.funded.lent[k], w.base.lent[k], "regime: a cash gift never fills the bound wall less");
        assertLt(
            w.funded.lent[k] - w.base.lent[k],
            w.widened.lent[k] - w.base.lent[k],
            "regime: a cash gift fills the bound wall less further than a wider borrow limit, the capacity binds"
        );
        assertLe(
            w.funded.lent[k] - w.base.lent[k],
            v.value - v.principal,
            "regime: a cash gift fills the bound wall further only within its growth, never its principal"
        );
    }

    function _firstInPart(Fills memory f) internal pure returns (uint256 k_) {
        while (k_ < f.whole.length && f.whole[k_]) ++k_;
    }

    function test_fillTick_capacityBoundPinnedSeed_stopsItsPartialWallAtTheCapacityNotTheCash() public {
        _build(_capacityBoundSeed());
        Worlds memory w = _fillTickWorlds();
        _assertCapacityNotCash(w, _firstInPart(w.base));
    }

    function test_fillTick_cashBoundPinnedSeed_stopsItsPartialWallAtTheCapacityNotTheCash() public {
        _build(_cashBoundSeed());
        Worlds memory w = _fillTickWorlds();
        _assertCapacityNotCash(w, _firstInPart(w.base));
    }

    function test_swap_capacityBoundPinnedSeed_stopsItsLastWallAtTheCapacityNotTheCash() public {
        _build(_swapCapacityBoundSeed());
        Worlds memory w = _swapWorlds();
        _assertCapacityNotCash(w, _lastReached(w.base));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillCountedRegimesTest is UniPoolPairLentFillRegimeFixture {
    function _uncountedBook(uint16 rate, uint32 lendFactorBps) internal {
        _openBook(rate);
        _raiseLendFactor(lendFactorBps);
    }

    function test_fillTickAndSwap_sidePastItsCapWithUncountedPrincipal_fillNoLentWall() public {
        _uncountedBook(9000, 2000);
        _settleAt(_views().getSideCap(true) * 8000 / BPS, 0);
        factory.setBorrowLimitBps(1000, _pairs());
        pair.stabilize();
        assertGt(_views().getLendBorrowBps(), 0, "regime: a nonzero lendBorrowBps");
        assertGt(_uncounted(), 0, "regime: lent principal rests past the lend budget");
        assertFalse(_withinCap(), "regime: the side is past its cap");
        uint256 lent = pair.ledger0().lentOrderTotal;
        uint256 root = vm.snapshotState();
        Fills memory f = _fillTickEach();
        vm.revertToState(root);
        Pass memory p = _swapAsQuoted(_largestSwap());
        vm.revertToStateAndDelete(root);
        for (uint256 k; k < lentIds.length; ++k) {
            assertEq(f.lent[k], 0, "a fillTick past the cap fills no lent wall, its uncounted principal included");
            assertEq(p.f.lent[k], 0, "a swap past the cap fills no lent wall, its uncounted principal included");
            assertEq(_handMax(lentIds[k], lentOwners[k]), 0, "regime: a cash cancel past the cap pays nothing");
        }
        assertEq(pair.ledger0().lentOrderTotal, lent, "no lent principal left the side past its cap");
    }

    function test_fillTick_grownWallWithUncountedPrincipal_takesItPastTheCountedRoomAsItsHandCancel() public {
        _uncountedBook(9000, 2500);
        _ladder0(_views().getSideCap(true) * 6000 / BPS);
        _warp(30 days);
        _settleAt(_views().getSideCap(true) - 1e18, 0);
        OrderValue memory v = _orderValue(0);
        uint256 uncounted = _uncounted();
        assertGt(v.value, v.principal, "regime: the wall has grown");
        assertGt(uncounted, 0, "regime: lent principal rests past the lend budget");
        assertLt(uncounted, v.principal, "regime: the uncounted principal is short of the wall");
        assertTrue(_withinCap(), "regime: the side is within its cap");
        assertFalse(_lifted(), "regime: the pass's capacity budget is not lifted");
        _assertCapacityBound(0);
        (uint256 out,) = _fillTickAsQuoted(0, FILL_ALL);
        assertGe(out * v.principal / v.value, uncounted, "the grown fill takes the whole uncounted principal out");
        assertApproxEqAbs(
            out, _handMax(lentIds[0], lentOwners[0]), PARITY_TOLERANCE, "the grown fill pays its hand cancel"
        );
        _fillOut(lentTicks[0], FILL_ALL);
        assertTrue(_withinCap(), "the grown fill leaves the side within its cap");
    }

    function test_swap_growthFreeLentWalls_payEachWallItsHandCancel() public {
        _openBook(10_000);
        _settleAt(_views().getSideCap(true) - 3 * WALL / 2, 0);
        uint256 root = vm.snapshotState();
        Pass memory p = _swapAsQuoted(_largestSwap());
        vm.revertToStateAndDelete(root);
        uint256 last = _lastReached(p.f);
        assertGe(last, 1, "regime: the swap fills two lent walls or more");
        for (uint256 k; k <= last; ++k) {
            assertFalse(_isGrown(lentIds[k]), "regime: the swap's lent wall has not grown");
            assertApproxEqAbs(
                p.f.lent[k],
                _handMax(lentIds[k], lentOwners[k]),
                PARITY_TOLERANCE,
                "each growth-free lent wall of the swap pays its hand cancel after the walls before it"
            );
            _cancelExactly(k, p.f.lent[k], p.f.whole[k]);
            _check("after the hand cancel of a swap wall");
        }
    }
}
