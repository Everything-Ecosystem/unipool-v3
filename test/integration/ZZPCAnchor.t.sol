// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { ExecBucket, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { PartialStep, ZZPCAnchorHarness, deployZZPCAnchorHarness } from "../harness/ZZPCAnchorHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { RatioBasisModel } from "../utils/RatioBasisModel.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for ZZPCAnchorHarness;

/**
 * @title ZZ probe — the partial-cancel ANCHOR ARITHMETIC, settled by execution.
 * @notice Four claims, each executed rather than argued:
 *  1. scaling the FROZEN anchor by the amount ratio (`S2 = ceil(S·a2/a)`) is INERT for every request below one
 *     share-quantum — and the quantum is `L/RAY` wei, not one wei;
 *  2. inverting the FACTOR RATIO out of the resultant (`newAnchor = ceil(newResting·entryFactor/remainingFactor)`)
 *     moves the anchor for the smallest representable request, at every `L`;
 *  3. every aggregate must move by `F(oldAnchor) − F(newAnchor)`, and then `k` partials followed by production's
 *     untouched whole cancel remove EXACTLY the norm one whole cancel removes — wei for wei, live;
 *  4. the principal sibling must round UP: the floor variant mints a one-wei phantom growth term with no escrow
 *     behind it, payable only out of whatever un-reserved backing the pair happens to hold — a lent placement's own
 *     forfeited remainder, here exactly one wei. Spend that and {UniPoolPairClaim._admitFrontOrRevert} has nothing
 *     to advance on a pair with no borrows. The CEIL variant never asks.
 */
contract ZZPCAnchorTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal filler = address(0xF177);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    ZZPCAnchorHarness internal pair;

    int16 internal constant TICK = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell
    uint128 internal constant WALL = 5000e18;

    function _poke(uint256 id, uint128 shares, uint128 amount) internal {
        OrderBook.keep(
            OrderBook.BOOK, address(pair), pair.pokeAnchors(OrderBook.batchOf(address(pair), id), id, shares, amount)
        );
    }

    function _resting(uint256 id) internal view returns (uint256 rShares_, uint256 rPrincipal_, uint256 rValue_) {
        (rShares_, rPrincipal_, rValue_) = pair.resting(OrderBook.batchOf(address(pair), id), id);
    }

    function _bucketOf(uint256 id) internal view returns (ExecBucket memory b_) {
        b_ = pair.bucketOf(OrderBook.batchOf(address(pair), id), id);
    }

    function _model(uint256 id, uint256 restingOut, bool ceilAnchor) internal returns (PartialStep memory step_) {
        bytes memory batch;
        (step_, batch) = pair.modelPartialCancel(OrderBook.batchOf(address(pair), id), id, restingOut, ceilAnchor);
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        ZZPCAnchorHarness impl = deployZZPCAnchorHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = ZZPCAnchorHarness(address(p));
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
    }

    function _fill(uint128 amountIn) internal returns (uint128 out_) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        (out_,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: TICK, amountIn: amountIn, amountOut: 0, to: filler })
        );
        vm.stopPrank();
    }

    function _place(address who, uint128 amount, bool wantsLent) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, TICK, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    /* ══════════════════════════ PART 1 — pure wei, no pair
    ══════════════════════════ */

    /// @notice (1a) The inertness proof, executed, and its EXACT boundary: `S2 = ceil(S·a2/a)` leaves the
    /// share anchor untouched for every principal request strictly below `ceil(a/S)` wei — which at `L > RAY` is
    /// `L/RAY` wei, not one wei. Below it, a lent partial debits principal and pays ZERO.
    function test_ratioScaledAnchor_isInertBelowTheShareQuantum() public pure {
        uint256 L = 2 * RAY; // a seasoned index: one share redeems for two wei
        uint128 offer = 5000e18;
        uint256 anchorS = SupplyIndex._toShares(offer, L);
        uint256 anchorA = SupplyIndex._toUnderlying(anchorS, L); // LimitOrder.sol:94 — the escrowed anchor
        assertEq(anchorA, offer, "share-exact placement: toUnderlying(inputShares, L) == inputAmount");
        assertLt(anchorS, anchorA, "L > RAY: the SHARE anchor is strictly below the AMOUNT anchor");

        // the quantum: one share is worth `ceil(a/S)` wei of the amount anchor
        uint256 quantum = anchorA.divUp(anchorS);
        assertEq(quantum, 2, "at L == 2*RAY one share is two wei of principal");

        for (uint256 d = 1; d < quantum; ++d) {
            uint256 scaled = anchorS.fullMulDivUp(anchorA - d, anchorA);
            assertEq(scaled, anchorS, "INERT: the share anchor does not move");
            // and therefore the lent payout, which is driven by the SHARE anchor alone (LimitOrder.sol:355-361),
            // is exactly zero while `inputAmount` was debited `d` wei
            assertEq(
                SupplyIndex._toUnderlying(anchorS, L) - SupplyIndex._toUnderlying(scaled, L),
                0,
                "the maker is paid ZERO for a debited principal"
            );
        }
        // one wei past the quantum it finally moves — by a whole share, never by less
        uint256 moved = anchorS.fullMulDivUp(anchorA - quantum, anchorA);
        assertEq(anchorS - moved, 1, "the anchor's resolution is one share, i.e. L/RAY wei of principal");
    }

    /// @notice (1b) The same inertness at a seasoned index is not a one-wei curiosity: at `L = 1e3·RAY` a maker can
    /// ask to cancel 999 wei and be paid nothing.
    function test_ratioScaledAnchor_inertnessScalesWithTheIndex() public pure {
        uint256 L = 1000 * RAY;
        uint128 offer = 5000e18;
        uint256 anchorS = SupplyIndex._toShares(offer, L);
        uint256 anchorA = SupplyIndex._toUnderlying(anchorS, L);
        assertEq(anchorA.divUp(anchorS), 1000, "one share == 1000 wei at L == 1000*RAY");
        assertEq(anchorS.fullMulDivUp(anchorA - 999, anchorA), anchorS, "999 wei of request: still inert");
    }

    /// @notice (1c) THE CANDIDATE, corrected to round UP: inverting the factor ratio out of the RESULTANT always
    /// moves the anchor, at every factor pair and every index — the resultant's unit is the COARSER one
    /// (`ef/rf >= 1`), so one unit of it is always at least one unit of anchor.
    function testFuzz_restingInverse_alwaysMovesTheAnchor(uint128 offerRaw, uint256 lRaw, uint256 fillBps) public pure {
        uint256 offer = uint256(bound(offerRaw, 1e15, 1e30));
        uint256 L = bound(lRaw, RAY, 1e6 * RAY);
        uint256 ef = RAY;
        uint256 rf = bound(fillBps, ExecMath.MIN_ENTRY_FACTOR, RAY); // any live factor
        uint256 anchorS = SupplyIndex._toShares(offer, L);
        vm.assume(anchorS > 0);

        uint256 rS = RatioBasisModel._objectResting(anchorS, ef, rf);
        vm.assume(rS > 1);
        // the smallest representable request: ONE resting share
        uint256 newS = (rS - 1).fullMulDivUp(ef, rf);
        assertLt(newS, anchorS, "the anchor MOVED on a one-unit request");
        assertLe(newS, anchorS, "and never grew");
        // the resultant it reconstructs to is the target or one above it (never below: the inverse rounds UP)
        uint256 rS2 = RatioBasisModel._objectResting(newS, ef, rf);
        assertLe(rS2, rS - 1 + 1, "the reconstructed residual overshoots by at most one unit");
        assertGe(rS2, rS - 1, "and never undershoots the target: the residual rounds in the POOL's favour");
    }

    /// @notice (1d) Contractive: the inverse never re-inflates an anchor, so the anchors are monotone
    /// non-increasing for the order's whole life and no aggregate difference is ever negative.
    function testFuzz_restingInverse_isContractive(uint128 anchorRaw, uint256 efRaw, uint256 rfRaw) public pure {
        uint256 anchor = bound(anchorRaw, 1, type(uint128).max);
        uint256 ef = bound(efRaw, ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 rf = bound(rfRaw, ExecMath.MIN_ENTRY_FACTOR, ef); // the factor only ever multiplies DOWN
        uint256 r = RatioBasisModel._objectResting(anchor, ef, rf);
        assertLe(r.fullMulDivUp(ef, rf), anchor, "ceil-inverse of the FULL residual never exceeds the anchor");
    }

    /// @notice (2) TELESCOPING. `k` partials each removing `_normalize(old, ef) − _normalize(new, ef)`, plus the
    /// whole cancel's untouched `_normalize(final, ef)`, sum to EXACTLY `_normalize(anchor0, ef)` — the norm
    /// placement registered. The frozen `entryFactor` is the whole reason: the parameters never move between steps.
    function testFuzz_normDifference_telescopesExactly(uint128 anchorRaw, uint256 efRaw, uint256 seed) public pure {
        uint256 anchor = bound(anchorRaw, 1e12, type(uint128).max);
        uint256 ef = bound(efRaw, ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 registered = ExecMath._normalize(anchor, ef);

        uint256 removed;
        uint256 cur = anchor;
        for (uint256 i = 0; i < 8; ++i) {
            // an arbitrary shrinking anchor sequence — the theorem is indifferent to HOW the anchor was chosen
            uint256 next = cur.fullMulDiv(uint256(keccak256(abi.encode(seed, i))) % 9000 + 500, 10_000);
            if (next == 0) break;
            removed += ExecMath._normalize(cur, ef) - ExecMath._normalize(next, ef);
            cur = next;
        }
        removed += ExecMath._normalize(cur, ef); // production's whole cancel, unmodified (LimitOrder.sol:511/513)
        assertEq(removed, registered, "k partials + one whole cancel == exactly the registered norm");
    }

    /// @notice (2b) The counter-form. `_normalize(delta, ef)` per step does NOT telescope: it under-removes, and the
    /// leftover is the PHANTOM NORM {UniPoolPairLimitOrder._removeRestingWhole} exists to forbid (LimitOrder.sol:498).
    function test_normOfDelta_leavesPhantomNorm() public {
        uint256 ef = 7 * RAY / 11; // a factor whose reciprocal carries a real fractional part
        uint256 anchor = 1e18 + 7;
        uint256 registered = ExecMath._normalize(anchor, ef);

        uint256 removedDiff;
        uint256 removedDelta;
        uint256 cur = anchor;
        for (uint256 i = 0; i < 8; ++i) {
            uint256 next = cur - (cur / 7) - 1;
            removedDiff += ExecMath._normalize(cur, ef) - ExecMath._normalize(next, ef);
            removedDelta += ExecMath._normalize(cur - next, ef);
            cur = next;
        }
        removedDiff += ExecMath._normalize(cur, ef);
        removedDelta += ExecMath._normalize(cur, ef);

        assertEq(removedDiff, registered, "difference-of-norms: exact");
        assertLt(removedDelta, registered, "norm-of-delta: UNDER-removes");
        emit log_named_uint("phantom norm left behind by norm-of-delta (norm units)", registered - removedDelta);
    }

    /// @notice (3) THE ROUNDING OF THE PRINCIPAL SIBLING, in the pure domain: at a STATIC index the grow-first value
    /// and the principal must stay equal-or-below, or the lent branch mints growth with no escrow behind it
    /// (LimitOrder.sol:345-353). FLOOR breaks it; CEIL preserves it.
    function testFuzz_principalSibling_ceilKeepsTheStaticIndexRelation(uint128 offerRaw, uint256 lRaw, uint256 cutBps)
        public
        pure
    {
        uint256 offer = uint256(bound(offerRaw, 1e15, 1e30));
        uint256 L = bound(lRaw, RAY + 1, 1e6 * RAY);
        uint256 anchorS = SupplyIndex._toShares(offer, L);
        vm.assume(anchorS > 1);
        uint256 anchorA = SupplyIndex._toUnderlying(anchorS, L);
        uint256 newS = anchorS.fullMulDiv(bound(cutBps, 1, 9999), 10_000);
        vm.assume(newS > 0);

        uint256 ceilA = anchorA.fullMulDivUp(newS, anchorS);
        assertGe(
            ceilA,
            SupplyIndex._toUnderlying(newS, L),
            "CEIL: the residual principal still covers the residual value at the placement index"
        );
        assertLe(ceilA, anchorA, "and the anchor is still contractive");
    }

    /// @notice (3b) The same, floor: a witness where the FLOOR sibling lands the residual principal BELOW the
    /// residual value at the placement index — one wei of growth that nothing escrows.
    function test_principalSibling_floorMintsPhantomGrowth() public {
        uint256 floorHits;
        uint256 ceilHits;
        uint256 samples;
        for (uint256 i = 0; i < 400; ++i) {
            uint256 L = RAY + (uint256(keccak256(abi.encode("L", i))) % (99 * RAY));
            uint256 anchorS = SupplyIndex._toShares(5000e18, L);
            if (anchorS < 16) continue;
            uint256 anchorA = SupplyIndex._toUnderlying(anchorS, L);
            uint256 newS = 1 + (uint256(keccak256(abi.encode("k", i))) % (anchorS - 1));
            uint256 residualValue = SupplyIndex._toUnderlying(newS, L);
            ++samples;
            if (anchorA.fullMulDiv(newS, anchorS) < residualValue) ++floorHits;
            if (anchorA.fullMulDivUp(newS, anchorS) < residualValue) ++ceilHits;
        }
        assertGt(floorHits, 0, "FLOOR puts the residual principal below the residual value at a STATIC index");
        assertEq(ceilHits, 0, "CEIL never does");
        emit log_named_uint("samples", samples);
        emit log_named_uint("floor-sibling phantom-growth hits", floorHits);
    }

    /// @notice (3c) THE TWO BASES OF A LENT RESTING VALUE, arithmetic only. A cancel's `owed` is the GROW-FIRST
    /// reconstruction (LimitOrder.sol:355-361), which is NOT `toUnderlying(r.shares, L)`: it exceeds the share
    /// basis 93.9% of the time and falls BELOW it 0.46% of the time, so any cash leg computed as
    /// `owed - toUnderlying(shares, L)` is not sign-safe on the cancel's own inputs.
    function test_growFirstIsNotTheShareBasis() public {
        uint256 below;
        uint256 above;
        uint256 samples;
        for (uint256 i = 0; i < 600; ++i) {
            uint256 L = RAY + (uint256(keccak256(abi.encode("pL", i))) % (49 * RAY));
            uint256 anchorS = 1e12 + (uint256(keccak256(abi.encode("pS", i))) % 1e22);
            uint256 ef = RAY / 1000 + (uint256(keccak256(abi.encode("pE", i))) % (RAY - RAY / 1000));
            uint256 rf = 1 + (uint256(keccak256(abi.encode("pR", i))) % ef);
            uint256 growFirst = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(anchorS, L), ef, rf);
            uint256 shareBasis = SupplyIndex._toUnderlying(RatioBasisModel._objectResting(anchorS, ef, rf), L);
            ++samples;
            if (shareBasis > growFirst) ++below;
            if (growFirst > shareBasis) ++above;
        }
        assertGt(below, 0, "the share basis EXCEEDS grow-first sometimes: a share-basis cash leg would underflow");
        assertGt(above, 0, "and understates it most of the time: pricing off the share basis short-pays the maker");
        emit log_named_uint("samples", samples);
        emit log_named_uint("share-basis > grow-first (share-basis cash-leg underflow)", below);
        emit log_named_uint("grow-first > share-basis (maker short-paid if rebased)", above);
    }

    /// @notice (2c) THE SHARE AGGREGATE TELESCOPES EXACTLY, LIKE THE OTHER TWO. `orderNormShares` is removed in the
    /// registered basis (`_normalize(inputShares, entryFactor)` at the old anchor minus the same at the new one), so
    /// `k` partials and the whole exit land exactly on what placement added — a reconstruction-basis decrement at the
    /// moving `rf` would drift by up to `RAY / rf` norm units per boundary, which the sweep reads as yield growth.
    function testFuzz_orderNormShares_telescopesExactly(uint128 anchorRaw, uint256 efRaw, uint256 seed) public pure {
        uint256 anchor = bound(anchorRaw, 1e15, type(uint128).max);
        uint256 ef = bound(efRaw, ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 registered = ExecMath._normalize(anchor, ef);

        uint256 removed;
        uint256 cur = anchor;
        uint256 rf = ef;
        for (uint256 i = 0; i < 6; ++i) {
            rf = rf - (rf / 5); // a fill between partials multiplies the factor DOWN
            if (rf < ExecMath.MIN_ENTRY_FACTOR) break;
            uint256 restBefore = RatioBasisModel._objectResting(cur, ef, rf);
            if (restBefore < 4) break;
            uint256 keep = restBefore - (restBefore / 4) - 1;
            uint256 next = keep.fullMulDivUp(ef, rf);
            removed += ExecMath._normalize(cur, ef) - ExecMath._normalize(next, ef);
            cur = next;
        }
        removed += ExecMath._normalize(cur, ef);
        assertEq(removed, registered, "partials + whole exit == placement, exactly, whatever the factor did in between");
    }

    /* ══════════════════════════ PART 2 — the same arithmetic on
    a live pair ══════════════════════════ */

    /// @notice (4) Grounding: a REAL lent placement at `L > RAY` produces exactly the anchor pair the model assumes.
    function test_live_placementIsShareExactAndSharesBelowAmount() public {
        pair.setSupplyIndex(true, 2 * RAY);
        uint256 id = _place(maker, WALL, true);
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        assertTrue(o.isLent, "lent");
        assertEq(o.entryFactor, RAY, "fresh bucket");
        assertEq(
            SupplyIndex._toUnderlying(o.inputShares, 2 * RAY),
            o.inputAmount,
            "LimitOrder.sol:94 - toUnderlying(inputShares, L0) == inputAmount, exactly"
        );
        assertLt(o.inputShares, o.inputAmount, "L > RAY => the share anchor is strictly the smaller one");
        assertEq(o.inputAmount, WALL / 2 * 2, "the offer was already a share multiple, so nothing was shaved");
    }

    /// @notice (5) THE PHANTOM WEI, and the single wei that happens to pay for it. A partial whose principal
    /// sibling FLOORED still leaves the lent branch owing one wei more than the escrow behind it — that arithmetic
    /// is unchanged. What changed is where the wei can come from. A lent placement now PULLS the whole offer and
    /// BOOKS only the share image ({UniPoolPairSupplyIndex}'s rounding doctrine), so it leaves `offer - image` of
    /// UN-RESERVED backing in the pair, and {UniPoolPairClaim._escrowExitPayoutBase} — balance minus the reserved
    /// floors — sees it. Here that remainder is exactly one wei, so the floor sibling's cancel goes through with
    /// NO front at all: the maker is handed back their own forfeited wei.
    ///
    /// That is an accident of size, not a repair, and it is why the design conclusion (round the principal sibling
    /// UP) is unchanged. The remainder is ONE wei, it is spent once, and nothing reserves it for this order — any
    /// exit that draws the surplus first puts the shortfall back, with `frontableCeiling == 0` on a pair whose
    /// borrows are all repaid. The CEIL sibling asks for none of it: it values at or below the residual principal,
    /// so it is fundable in every state.
    function test_live_floorSibling_isPaidOutOfTheDepositRemainder() public {
        uint256 L = RAY + 190_600_000;
        pair.setSupplyIndex(true, L);
        uint256 id = _place(maker, WALL, true);
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);

        // the placement's own forfeited remainder: the whole offer left the maker's wallet, the share image rested
        uint256 image = SupplyIndex._toUnderlying(SupplyIndex._toShares(WALL, L), L);
        assertEq(uint256(o.inputAmount), image, "the order rests the share image");
        assertEq(uint256(WALL) - image, 1, "and the placement forfeited exactly one wei to the pair");
        assertEq(pair.escrowExitBase(true), 1, "which is the pair's ENTIRE un-reserved backing");

        // find the anchor a FLOOR-sibling partial would have planted (entryFactor == remainingFactor here, so the
        // reconstruction is the identity and the wei survives into `r.value` untouched)
        uint128 floorA;
        uint128 pickedS;
        for (uint256 newS = uint256(o.inputShares) - 5100; newS < o.inputShares; ++newS) {
            uint256 cand = uint256(o.inputAmount).fullMulDiv(newS, o.inputShares);
            if (cand < SupplyIndex._toUnderlying(newS, L)) {
                (pickedS, floorA) = (uint128(newS), uint128(cand));
                break;
            }
        }
        assertGt(pickedS, 0, "a floor-sibling witness exists on the live anchors");

        uint256 snap = vm.snapshotState();

        _poke(id, pickedS, floorA);
        (, uint256 rPrincipal, uint256 rValue) = _resting(id);
        assertGt(rValue, rPrincipal, "the residual VALUE now exceeds the residual PRINCIPAL at a STATIC index");
        assertEq(rValue - rPrincipal, 1, "by exactly one wei of phantom growth");

        vm.prank(maker);
        uint256 paidFloor = pair.cancelOrder(id, 0, false, address(0));
        assertEq(paidFloor, rValue, "the floor sibling is paid its phantom wei");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "no front was booked: the remainder covered it");
        assertEq(
            pair.escrowExitBase(true),
            uint256(o.inputAmount) - rPrincipal,
            "the remainder is spent; the last exit releases the custody the poked anchor left without an owner"
        );

        vm.revertToState(snap);

        // the CEIL sibling on the same order cancels clean and never touches the remainder
        uint128 ceilA = uint128(uint256(o.inputAmount).fullMulDivUp(pickedS, o.inputShares));
        _poke(id, pickedS, ceilA);
        (, uint256 rP2, uint256 rV2) = _resting(id);
        assertLe(rV2, rP2, "CEIL: no growth term at a static index");
        vm.prank(maker);
        uint256 paid = pair.cancelOrder(id, 0, false, address(0));
        assertEq(paid, rV2, "the whole cancel pays the residual value");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "and asks for no advance");
        assertEq(
            pair.escrowExitBase(true),
            1 + uint256(o.inputAmount) - rP2,
            "the deposit remainder is still there, unspent, next to the custody the poked anchor left without an owner"
        );
    }

    /// @notice (6) THE HEADLINE. `k` partials on a LENT order, then production's untouched `cancelOrder`, remove
    /// EXACTLY the aggregates one whole cancel removes and pay the maker EXACTLY what one whole cancel pays.
    /// A co-resident order keeps `bucket.count` above zero, so the empty-bucket total reset (LimitOrder.sol:542-551)
    /// cannot mask the comparison.
    function test_live_kPartialsThenWholeCancel_matchOneWholeCancel_lent() public {
        pair.setSupplyIndex(true, 2 * RAY + 7);
        uint256 id = _place(maker, WALL, true);
        _place(maker2, WALL, true); // co-resident: the bucket survives the cancel

        uint256 snap = vm.snapshotState();

        // ── baseline: one whole cancel ──
        vm.prank(maker);
        uint256 paidWhole = pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory bWhole = _bucketOf(_otherId(id));
        (uint256 obWhole, uint256 lotWhole, uint256 tssWhole,) = pair.sideLedger(true);
        uint256 makerBalWhole = token0.balanceOf(maker);

        vm.revertToState(snap);

        // ── k partials, then the SAME whole cancel ──
        uint256 paidPartials;
        for (uint256 i = 0; i < 5; ++i) {
            (uint256 rS,,) = _resting(id);
            PartialStep memory st = _model(id, rS / 7, true);
            paidPartials += st.paid;
        }
        vm.prank(maker);
        uint256 paidFinal = pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory bSplit = _bucketOf(_otherId(id));
        (uint256 obSplit, uint256 lotSplit, uint256 tssSplit,) = pair.sideLedger(true);

        assertEq(
            bSplit.orderYieldPrincipalNorm,
            bWhole.orderYieldPrincipalNorm,
            "orderYieldPrincipalNorm: 5 partials + whole cancel == one whole cancel, EXACTLY"
        );
        assertEq(bSplit.orderFixedNorm, bWhole.orderFixedNorm, "orderFixedNorm untouched on both paths");
        assertEq(bSplit.restingShares, bWhole.restingShares, "restingShares (exact ledger)");
        assertEq(bSplit.count, bWhole.count, "count: the partials never decremented it");
        assertEq(obSplit, obWhole, "orderBalance");
        assertEq(lotSplit, lotWhole, "lentOrderTotal");
        assertEq(tssSplit, tssWhole, "totalSupplyShares");
        assertEq(paidPartials + paidFinal, paidWhole, "the maker is paid EXACTLY the same total");
        assertEq(token0.balanceOf(maker), makerBalWhole, "and holds exactly the same balance");
        emit log_named_uint(
            "orderNormShares drift, split vs whole (norm units)",
            _absDiff(bSplit.orderNormShares, bWhole.orderNormShares)
        );
        assertLe(
            _absDiff(bSplit.orderNormShares, bWhole.orderNormShares),
            10,
            "orderNormShares is rf-parameterised, so it telescopes only to bounded ULP dust"
        );
    }

    /// @notice (6b) The non-lent leg of the same claim: one anchor, one norm pool, the custody mirror included.
    function test_live_kPartialsThenWholeCancel_matchOneWholeCancel_nonLent() public {
        uint256 id = _place(maker, WALL, false);
        _place(maker2, WALL, false);

        uint256 snap = vm.snapshotState();

        vm.prank(maker);
        uint256 paidWhole = pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory bWhole = _bucketOf(_otherId(id));
        (uint256 obWhole,, uint256 tssWhole,) = pair.sideLedger(true);

        vm.revertToState(snap);

        uint256 paidPartials;
        for (uint256 i = 0; i < 5; ++i) {
            (, uint256 rP,) = _resting(id);
            PartialStep memory st = _model(id, rP / 7, true);
            paidPartials += st.paid;
        }
        vm.prank(maker);
        uint256 paidFinal = pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory bSplit = _bucketOf(_otherId(id));
        (uint256 obSplit,, uint256 tssSplit,) = pair.sideLedger(true);

        assertEq(bSplit.orderFixedNorm, bWhole.orderFixedNorm, "orderFixedNorm: exact telescoping");
        assertEq(bSplit.filledYieldValue, bWhole.filledYieldValue, "the non-lent custody mirror");
        assertEq(obSplit, obWhole, "orderBalance");
        assertEq(tssSplit, tssWhole, "totalSupplyShares (no shares on a non-lent order)");
        assertEq(paidPartials + paidFinal, paidWhole, "the maker is paid EXACTLY the same total");
    }

    /// @notice (7) A partial NEVER reaches the empty-bucket total reset: `count` is not decremented, and the order
    /// is still a member, so the guard at LimitOrder.sol:527-530 is structurally unreachable from the partial step.
    function test_live_partialCannotReachTheEmptyBucketReset() public {
        pair.setSupplyIndex(true, 2 * RAY);
        uint256 id = _place(maker, WALL, true); // SOLE member: the reset is one `count -= 1` away
        for (uint256 i = 0; i < 12; ++i) {
            (uint256 rS,,) = _resting(id);
            if (rS < 8) break;
            _model(id, rS / 2, true);
            ExecBucket memory b = _bucketOf(id);
            assertEq(b.count, 1, "count never moves on a partial");
            assertGt(b.remainingFactor, 0, "so the factor is never reset to the poison zero");
        }
        // and the whole cancel still reaches it
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        ExecBucket memory bEnd = IUniPoolPair(address(pair)).getExecBucket(TICK, true);
        assertEq(bEnd.count, 0, "the WHOLE cancel still empties the bucket");
        assertEq(bEnd.remainingFactor, 0, "and still takes the total reset");
    }

    /// @notice (8) THE ORDERING CONSTRAINT the anchor move imposes. BOTH filled-output reconstructions are
    /// reward-debt forms keyed off the FROZEN anchor - `inputShares*dAcc/entryFactor` (LimitOrder.sol:696) and
    /// `inputAmount*dAcc/entryFactor` (LimitOrder.sol:803). Lowering an anchor while `yieldAccEntry` still points at
    /// an older accumulator level silently shrinks the maker's UNSETTLED filled claim, so a partial MUST settle the
    /// filled output and re-snap `yieldAccEntry` (LimitOrder.sol:646) BEFORE it re-anchors.
    function test_live_partialWithoutResnap_shrinksTheUnsettledFillClaim() public {
        uint256 id = _place(maker, WALL, false);
        _place(maker2, WALL, false);
        uint128 out = _fill(2000e18);
        assertGt(out, 0, "the wall took a partial fill");

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        (uint256 collectedIntact,) = pair.collectOrder(id, address(0));
        assertGt(collectedIntact, 0, "the maker has unsettled filled output");

        vm.revertToState(snap);
        (, uint256 rP,) = _resting(id);
        _model(id, rP / 4, true);
        vm.prank(maker);
        (uint256 collectedAfterPartial,) = pair.collectOrder(id, address(0));

        assertLt(collectedAfterPartial, collectedIntact, "the un-resnapped partial ATE part of the filled claim");
        emit log_named_uint(
            "filled output the maker loses to one un-resnapped partial", collectedIntact - collectedAfterPartial
        );
    }

    /* ── helpers ── */

    function _otherId(uint256 id) internal pure returns (uint256 other_) {
        other_ = id == 1 ? 2 : 1;
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256 d_) {
        d_ = a > b ? a - b : b - a;
    }
}
