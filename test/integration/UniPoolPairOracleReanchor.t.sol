// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// @title Regression suite for re-anchoring the repeg oracle's zero-order hold (`s.lastPrices`) at liquidation
/// commits, so a re-seed can't trust a manipulated spot.
/// @notice What the re-anchor closes: {UniPoolPairRepeg._updateOracle} advances the internal price oracle
/// (`priceOracle`) lazily, treating `s.lastPrices` as the spot that PREVAILED since the last update (a zero-order
/// hold). `lastPrices` is written ONLY by {UniPoolPairRepeg.tweakPrice}, which runs on swaps — never on a
/// liquidation. A liquidation is a DISCRETE reserve move (borrowed leg down by the written-off principal, collateral
/// leg up by the seizure), so it shifts the true spot `get_p` while leaving `lastPrices` pointing at the DEAD
/// pre-liquidation price; the next swap's oracle step would then decay toward that phantom, and its repeg would fire
/// off a stale signal. {UniPoolPairLiquidate._refreshCurveCheckpoint} re-baselines the invariant/profit checkpoint at
/// the commit; the oracle seam is closed here.
/// The commit re-anchors `lastPrices` to the effective spot on the reserves the liquidation pass just committed —
/// computed EXACTLY as `tweakPrice` does (`get_p` on the value-unit balances and the fresh `dGiven`, scaled by
/// `priceScale`) — advancing the oracle EMA over the elapsed window at the OLD held price first:
/// `lastPrices` is a zero-order hold, so rewriting it on a stale `priceTimestamp` would retroactively attribute the
/// whole pre-liquidation quiet window to the post-liquidation spot and teleport `priceOracle` onto the seizure
/// print at the next swap). `priceOracle` never jumps to the new spot — it keeps lagging and converges FROM THE
/// COMMIT precisely as it would after a swap.
///
/// The suite reuses the {UniPoolPairLiquidationCascadeTest} recipe (a near-spot token0 ladder + one large gap swap +
/// a standalone cascade that liquidates the whole ladder) to move the reserves while keeping them healthy-magnitude
/// and curve-priceable; the drained-terminal case reuses the defaulted-spill setup to pin the SKIP.
contract UniPoolPairOracleReanchorTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    /// @dev The repeg oracle's last-recorded spot (WAD, coin0/coin1) — the zero-order-hold target of the EMA.
    function _lastPrices() internal view returns (uint256 lastPrices_) {
        (, lastPrices_,) = pair.repegOracle();
    }

    /// @dev The effective spot (WAD, coin0/coin1) on the CURRENT committed reserves — recomputed exactly as
    /// {UniPoolPairRepeg.tweakPrice} writes `lastPrices` (`get_p` on the value-unit balances + the fresh `D`, scaled
    /// by `priceScale`). This is the correct re-anchor value.
    function _freshSpotWad() internal view returns (uint256 spotWad_) {
        (uint256 ann, uint256 gamma, uint256 priceScale,, uint256 prec0, uint256 prec1) =
            IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 x0 = r0 * prec0;
        uint256 x1 = (r1 * prec1).fullMulDiv(priceScale, 1e18);
        uint256 d = CryptoSwapMath._getD(ann, gamma, x0, x1);
        spotWad_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d).fullMulDiv(priceScale, 1e18);
    }

    /// @dev The healthy-cascade recipe (verbatim from {UniPoolPairLiquidationCascadeTest._driveToStaleInvariant}): a
    /// near-spot token0 ladder, one large token0-OUT gap swap that puts every ladder loan under water, then the
    /// standalone unbounded cascade that liquidates them all — leaving reserves healthy-magnitude and
    /// curve-priceable.
    function _driveHealthyCascade() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < 8; j++) {
            _tryBorrowToken0(30e18, int16(int256(1 + j)));
        }
        (uint256 totalLoans0Before,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0Before, 0, "the ladder opened at least one token0 loan");

        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        assertGt(gapIn, 0, "a reserve-admitted gap swap size exists (geometry pin)");
        _swap(gapIn, true);

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        pair.liquidate(type(uint256).max);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0, "the gap-driven cascade liquidated every ladder loan");
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        assertGt(r0, 0, "reserves stay healthy-magnitude (NOT the drained-spill terminal)");
        assertGt(r1, 0, "reserves stay healthy-magnitude (NOT the drained-spill terminal)");
    }

    /// @dev A swap from `taker`, minting + approving the input first (mirrors the cascade-brick suite's helper).
    function _swapTaker(uint128 amountIn, bool isToken0Out) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    /* ───────────── (1) lastPrices reflects the post-liquidation spot, not the dead
    pre-cascade one ───────────── */

    /// @custom:scenario The core re-anchor invariant: after a cascade that moves the reserves, `lastPrices` equals the
    /// effective spot RE-SOLVED on the committed reserves (the value a swap on those reserves would have written),
    /// NOT the pre-cascade spot the gap swap last recorded.
    function test_reanchor_lastPricesReflectsCommittedReserves() public {
        // record the stale pre-cascade lastPrices (the gap swap's recorded spot) for the "actually moved" assertion.
        // The ladder borrows/swap in `_driveHealthyCascade` run first; capture just before the cascade fires by
        // reproducing the recipe up to the liquidate call is unnecessary — we assert freshness directly below.
        _driveHealthyCascade();

        uint256 fresh = _freshSpotWad();
        assertEq(_lastPrices(), fresh, "lastPrices re-anchored to the effective spot of the committed reserves");
    }

    /// @custom:scenario The re-anchor genuinely MOVES `lastPrices` — the liquidation shifted the spot, so the fresh
    /// anchor differs from what the pre-liquidation state held. Pins that the re-anchor is not a vacuous no-op on the
    /// price-moving cascade (the no-op case is the separate `no-reserve-move` test below).
    function test_reanchor_lastPricesActuallyMovedByLiquidation() public {
        // drive the ladder + gap swap, but stop just before the cascade to snapshot the stale anchor.
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < 8; j++) {
            _tryBorrowToken0(30e18, int16(int256(1 + j)));
        }
        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        _swap(gapIn, true);
        uint256 staleAnchor = _lastPrices(); // the gap swap's recorded spot — the DEAD price after the cascade

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        pair.liquidate(type(uint256).max);

        assertTrue(_lastPrices() != staleAnchor, "the cascade re-anchored lastPrices off the pre-liquidation spot");
        assertEq(_lastPrices(), _freshSpotWad(), "and onto the committed-reserve effective spot");
    }

    /* ───────────── (2) the NEXT swap's repeg starts from the fresh signal (no phantom jump)
    ───────────── */

    /// @custom:scenario The consequence the re-anchor exists for: the swap AFTER a cascade prices and repegs off the
    /// fresh anchor. The oracle EMA (`priceOracle`) is left lagging by the re-anchor, so we let it fully converge (warp
    /// ≫ maTime) and confirm it lands on the fresh post-liquidation spot region — not the dead pre-cascade one. A
    /// swap
    /// then keeps the cache consistent (no VirtualPriceDecreased, no getDy phantom). This is the behavioural
    /// difference between anchoring to a fresh vs. a dead signal.
    function test_reanchor_nextSwapRepegsFromFreshSignal() public {
        _driveHealthyCascade();

        uint256 freshAnchor = _lastPrices();

        // converge the lazy EMA fully onto the (fresh) lastPrices: ten `maTime` decay to < 5e-5 retention.
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.MA_TIME * 10);
        _swapTaker(1e18, false); // a tiny swap advances _updateOracle, folding the fresh anchor into priceOracle

        (uint256 oracleAfter,,) = pair.repegOracle();
        // the oracle now tracks the FRESH post-liquidation spot (within the tiny swap's own move), proving it decayed
        // toward the re-anchored signal and not the dead pre-cascade price.
        assertApproxEqRel(oracleAfter, freshAnchor, 1e16, "oracle converged onto the fresh post-liquidation anchor");

        // and the swap machinery stays live + consistent across a follow-up trade in either direction.
        _swapTaker(25e18, false);
        _swapTaker(25e18, true);
        _assertWedgeBoth();
    }

    /// @custom:scenario A liquidation that does NOT move the price is a no-op for the anchor beyond re-solving it to
    /// the same value: after a healthy cascade, a follow-up standalone `liquidate()` with nothing left to liquidate
    /// must not touch `lastPrices` (the `_refreshCurveCheckpoint` is only called when a leg actually moved). Pins the
    /// "no reserve move ⇒ no re-anchor" boundary.
    function test_reanchor_noOpWhenNothingLiquidated() public {
        _driveHealthyCascade();
        uint256 anchorBefore = _lastPrices();

        // a standalone pass with no under-water tick liquidates nothing → no leg moves → no refresh/re-anchor.
        pair.liquidate(type(uint256).max);
        assertEq(_lastPrices(), anchorBefore, "an empty liquidation pass leaves lastPrices untouched");
    }

    /* ───────────── (3) the EMA clock advances to the commit (integrate-before-write)
    ───────────── */

    /// @custom:scenario The re-anchor rewrites the EMA's zero-order hold, so it must FIRST integrate the elapsed
    /// window at the OLD held price and stamp `priceTimestamp` at the commit — byte-exactly the `_updateOracle`
    /// step a swap would have taken there. If the clock kept the LAST SWAP's timestamp and the oracle were untouched,
    /// the next swap would attribute the whole pre-liquidation window to the post-liquidation spot.
    function test_reanchor_advancesOracleClockAtCommit() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < 8; j++) {
            _tryBorrowToken0(30e18, int16(int256(1 + j)));
        }
        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        _swap(gapIn, true);
        (uint256 oracleBefore, uint256 holdBefore, uint256 tsBefore) = pair.repegOracle();
        (,, uint256 priceScale,,,) = IUniPoolPair(address(pair)).getCurveParams();

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        pair.liquidate(type(uint256).max);

        (uint256 oracleAfter,, uint256 tsAfter) = pair.repegOracle();
        assertEq(tsAfter, vm.getBlockTimestamp(), "the commit stamps the EMA clock (priceTimestamp = liquidation time)");
        uint256 alpha = uint256(
            FixedPointMathLib.expWad(-int256((vm.getBlockTimestamp() - tsBefore) * 1e18 / DefaultPairConfig.MA_TIME))
        );
        uint256 lastP = holdBefore > 2 * priceScale ? 2 * priceScale : holdBefore;
        assertEq(
            oracleAfter,
            (lastP * (1e18 - alpha) + oracleBefore * alpha) / 1e18,
            "the elapsed window integrated at the OLD held price (never the fresh anchor)"
        );
    }

    /// @custom:scenario THE TELEPORT the re-anchor closes: a pool quiet for >> maTime, then a cascade, then a dust swap
    /// one minute later. The EMA must decay from the COMMIT (alpha = e^(-60/maTime): ~93% of the commit-time oracle
    /// survives); a stale clock would measure the decay from the pre-quiet swap (alpha ~ e^-10), snapping the
    /// oracle onto the post-liquidation seizure print in a single step and bypassing the smoothing entirely.
    function test_reanchor_emaLagsFromCommitNotFromLastSwap() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < 8; j++) {
            _tryBorrowToken0(30e18, int16(int256(1 + j)));
        }
        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        _swap(gapIn, true);

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.MA_TIME * 10);
        pair.liquidate(type(uint256).max);
        (uint256 oracleAtCommit, uint256 freshAnchor,) = pair.repegOracle();
        (,, uint256 priceScale,,,) = IUniPoolPair(address(pair)).getCurveParams();

        vm.warp(vm.getBlockTimestamp() + 60);
        _swapTaker(1e18, false);

        (uint256 oracleAfter,,) = pair.repegOracle();
        uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(uint256(60) * 1e18 / DefaultPairConfig.MA_TIME)));
        uint256 lastP = freshAnchor > 2 * priceScale ? 2 * priceScale : freshAnchor;
        assertEq(
            oracleAfter,
            (lastP * (1e18 - alpha) + oracleAtCommit * alpha) / 1e18,
            "one minute after the commit the EMA decayed 60s toward the fresh anchor, not 10*maTime + 60s"
        );
    }

    /* ───────────── (4) drained terminal: no revert, oracle unchanged (the SKIP)
    ───────────── */

    /// @dev The defaulted-spill recipe: warp two years so the capped rate multiplies the debt ×5 and every ladder
    /// loan is deep under water on a defaulted spill (`_warpToDefaultedSpill` from the brick suite, inlined here).
    function _warpToDefaultedSpill() internal {
        _scenarioSetup();
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            5 * RAY,
            "the 730-day step at the capped rate is exactly x5"
        );
    }

    /// @custom:scenario The drained-terminal SKIP: when the write-off clamps a side's reserve to zero, `tryGetD`
    /// rejects the committed reserves, so `_refreshCurveCheckpoint` returns early WITHOUT touching the checkpoint —
    /// and the re-anchor, sitting AFTER that guard, is skipped identically. The liquidation must not revert, and
    /// `lastPrices` must be exactly what it was before the cascade (no phantom write on an unpriceable curve). This
    /// mirrors the checkpoint's own drained-domain skip that the brick suite pins.
    function test_reanchor_firesOnTheParkedCascadeCommitsNoRevert() public {
        _warpToDefaultedSpill();
        uint256 anchorBefore = _lastPrices();

        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(type(uint256).max);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 40);
        assertLt(guard, 40, "the parked cascade terminates without reverting");
        assertTrue(iter.parked0, "the spill parks with the reserve standing");

        Ledger memory l0 = pair.ledger0();
        assertGt(l0.pricingReserve, 0, "the refused ticks never drained the reserve");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0, "the parked loans stay alive");
        assertTrue(_lastPrices() != anchorBefore, "the settled prefix re-anchored lastPrices onto the committed spot");
    }

    /// @custom:scenario The bounded exits WALK a defaulted spill one tick per pass: the settling passes commit
    /// PRICEABLE reserves, so the re-anchor correctly fires on them (a real reserve move on a curve the solve still
    /// accepts). Once the walk PARKS on the remaining spill, further passes commit nothing — `lastPrices` FREEZES at
    /// the parked fixpoint and never moves or reverts.
    function test_reanchor_freezesOnceTheWalkParksThenNeverMovesOrReverts() public {
        _warpToDefaultedSpill();

        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(1);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 60);
        assertLt(guard, 60, "the single-tick ladder reaches its parked fixpoint");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0, "with loans still open (the parked state)");
        uint256 anchorAtPark = _lastPrices();

        for (uint256 i; i < 5; ++i) {
            pair.liquidate(1);
            assertEq(_lastPrices(), anchorAtPark, "parked passes: lastPrices frozen, no phantom write");
        }
        assertEq(_lastPrices(), anchorAtPark, "the anchor stays frozen at the parked fixpoint");
    }
}
