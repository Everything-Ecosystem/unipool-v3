// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairQuoteHarness, deployUniPoolPairQuoteHarness } from "../harness/UniPoolPairQuoteHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairQuoteHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairQuoteHarness;

/// @title End-to-end proof of the wall-aware quote: `quoteAmountOut`/`quoteSweep` ≡ the executed `swap`, to the wei.
/// @notice Every test builds a state, QUOTES, then EXECUTES the identical swap in the same block and asserts the
/// realized taker output (and the residual reserve moves) equal the quote exactly — across: pure curve, single and
/// multi-tick walls (stale + in-path), pure stale harvest (zero residual), the rising mirror, mixed order+TP
/// buckets, and the availability-capped spill states, including revert parity on the residual
/// liquidity guard and the mixed-bucket cap-zero pin. The seam-level tests compare {UniPoolPairSweepInverse.quoteSweep}
/// against the mutating {UniPoolPairSweep.sweep} field-by-field through the harness seams, guard/fee-noise-free.
contract UniPoolPairQuoteAmountOutTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairQuoteHarness internal pair;

    // the spill fixture's loan stack (only ever grows; loans are never repaid inside a test).
    LoanId[] internal spillLoans;
    uint256 internal spillWallId;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairQuoteHarness impl = deployUniPoolPairQuoteHarness();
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
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairQuoteHarness(address(p));
        // Mechanism suite: disable the swap spread guard (the guard is post-swap and out of the quote's documented
        // scope; its behaviour is covered by UniPoolPairSwapSpreadGuard.t.sol).
        IUniPoolPair[] memory _tolOff = new IUniPoolPair[](1);
        _tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _tolOff);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _tolOff);
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick) internal returns (uint256 id) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, true, address(0));
        vm.stopPrank();
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (uint256 out) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 balOutBefore = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out = tout.balanceOf(taker) - balOutBefore;
    }

    /// @dev One quote result, bundled so the identity helper's frame stays shallow (legacy codegen).
    struct Quote {
        uint128 amountOut;
        uint256 wallOut;
        uint256 residualNetIn;
        uint256 residualOut;
    }

    function _quote(bool isToken0Out, uint128 amountIn) internal view returns (Quote memory q) {
        (q.amountOut, q.wallOut, q.residualNetIn, q.residualOut) =
            IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, amountIn);
    }

    /// @dev THE identity: quote, execute the identical swap in the same block, and assert (a) the realized taker
    /// output == the quoted total, (b) the OUT-side reserve drop == the quoted curve residual output, (c) the
    /// IN-side reserve growth == the quoted residual net + the retained LP fee, and (d)
    /// the quote's own decomposition is conserved. Returns the quote for scenario-specific follow-up asserts.
    function _assertQuoteEqualsSwap(bool isToken0Out, uint128 amountIn) internal returns (Quote memory q) {
        q = _quote(isToken0Out, amountIn);
        assertEq(q.wallOut + q.residualOut, q.amountOut, "quote decomposition conserved (wall + residual == total)");

        Ledger memory outBefore = isToken0Out ? pair.ledger0() : pair.ledger1();
        Ledger memory inBefore = isToken0Out ? pair.ledger1() : pair.ledger0();
        uint256 got = _swap(amountIn, isToken0Out);
        assertEq(got, q.amountOut, "EXECUTED output == QUOTED output (to the wei)");

        Ledger memory outAfter = isToken0Out ? pair.ledger0() : pair.ledger1();
        assertEq(
            uint256(outBefore.pricingReserve) - outAfter.pricingReserve,
            q.residualOut,
            "OUT-side reserve drop == quoted residual output"
        );
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        uint256 net = uint256(amountIn) * (PIPS - (uint256(lpSwapFeePips) + protocolSwapFeePips)) / PIPS;
        uint256 lpFee = uint256(amountIn) - protocolFee - net;
        Ledger memory inAfter = isToken0Out ? pair.ledger1() : pair.ledger0();
        assertEq(
            uint256(inAfter.pricingReserve) - inBefore.pricingReserve,
            q.residualNetIn + lpFee,
            "IN-side reserve growth == quoted residual net + retained lpFee"
        );
    }

    /// @dev Geometry of the lpFee "flow-less nudge" (copied from the proven SwapFill fixture): the falling tick
    /// whose B lies in (realLanding, netLanding] for a swap of `amountIn` — the fill loop's NET budget lands SHORT
    /// of it (no fill) and the retained lpFee then pushes the committed spot past it (traversed-without-fill ⇒
    /// STALE). Call on a fresh pair.
    function _lpFeeGapTickFalling(uint128 amountIn) internal returns (int24 gapTick) {
        uint256 netLandWad = pair.netOnlyLandedWad(true, amountIn);
        uint256 realLandWad;
        {
            uint256 snap = vm.snapshotState();
            _swap(amountIn, true);
            realLandWad = pair.spotWad();
            vm.revertToState(snap);
        }
        assertLt(realLandWad, netLandWad, "lpFee moves the real landing below the net-only landing");
        gapTick = TickMath._calcTickAtPrice(realLandWad, TickMath.Rounding.Up, OnePercentGrid.GRID);
        uint256 bGap = TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID);
        assertLt(bGap, netLandWad, "gap B below the net-only landing");
        assertGe(bGap, realLandWad, "gap B at-or-above the real landing");
        assertLt(gapTick, _spotTick(), "gap tick below spot (legal resting placement)");
    }

    /* ─────────────── spill fixture (availability-capped wall in over-spill
    states) ─────────────── */

    /// @dev Crank the capacity so escrow can carry borrows past the reserve: borrow limit 99.99%, roomy
    /// per-tick/range caps (the proven Capacity-fixture shape). Orders opt into lending per-order at placement
    /// (`_place` passes `wantsLent = true`).
    function _crankLimits() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setBorrowLimitBps(9999, pairs);
    }

    /// @dev Borrow token0 with a `margin`-tick cushion (the Capacity fixture's borrow shape).
    function _borrowToken0Margin(uint128 amount, int16 margin) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev External borrow wrapper so the spill ladder can try/catch individual per-tick cap misses.
    function extBorrow(uint128 amount, int16 margin) external returns (LoanId loanId) {
        require(msg.sender == address(this), "only self");
        loanId = _borrowToken0Margin(amount, margin);
    }

    /// @dev Ladder token0 borrows at consecutive near-spot ticks until `totalBorrowed > pricingReserve +
    /// spillPast` — the over-spill state where the wall delivery budget binds BELOW the resting depth. Coarse 80k
    /// chunks cover the ~2M reserve, then fine 20k chunks land the spill just past the target (so the remaining
    /// availability stays deterministic for the harvest tests).
    function _ladderToSpill(uint256 spillPast) internal {
        uint256 i;
        while (true) {
            uint256 tb = pair.ledger0().totalBorrowed;
            uint256 target = uint256(pair.ledger0().pricingReserve) + spillPast;
            if (tb > target || i >= 120) break;
            uint128 chunk = target - tb > 120_000e18 ? 80_000e18 : 20_000e18;
            try this.extBorrow(chunk, int16(int256(6 + i))) returns (LoanId id) {
                spillLoans.push(id);
            } catch { } // an individual tick/range cap miss is fine — the ladder moves on
            i++;
        }
        Ledger memory l0 = pair.ledger0();
        assertGt(uint256(l0.totalBorrowed), uint256(l0.pricingReserve) + spillPast, "SPILL REACHED past the target");
    }

    /// @dev The SPILL + STALE-WALL fixture shared by the availability-capped quote tests: a 50k token0 wall made STALE
    /// by the lpFee nudge (traversed without fill), then the token0 side borrowed into over-spill so the wall's
    /// delivery
    /// budget ({orderEscrowBase}) binds strictly below its 50k resting. Returns the wall's tick and the budget.
    function _spillStaleFixture() internal returns (int24 gapTick, uint256 budget) {
        gapTick = _lpFeeGapTickFalling(200_000e18);
        spillWallId = _place(maker, true, 50_000e18, gapTick);
        _swap(200_000e18, true); // the nudge: net lands short (no fill), lpFee pushes the spot past B ⇒ stale
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true),
            0,
            "wall fully resting after the traversal (stale)"
        );
        assertLe(
            pair.spotWad(),
            TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID),
            "wall traversed (spot at-or-below B)"
        );

        // converge the price band past the nudge (no loans open ⇒ interest-free warp), then spill via the ladder.
        vm.warp(vm.getBlockTimestamp() + 121);
        pair.updateState();
        _crankLimits();
        _ladderToSpill(10_000e18);

        budget = pair.orderEscrowBase(true);
        assertGt(budget, 0, "some order-escrow delivery budget remains");
        assertLt(budget, 50_000e18, "the budget binds BELOW the wall's resting depth (availability-capped)");
    }

    /* ───────────────────────────── (1) curve-only
    ───────────────────────────── */

    /// @notice Wall-free pair: the quote equals the executed swap AND the pure-curve `getAmountOut` preview —
    /// byte-equivalence of the quote path with the existing curve-only quoter when there is nothing to fill.
    function test_quoteCurveOnlyMatchesSwapAndGetAmountOut() public {
        uint128 amountIn = 150_000e18;
        uint128 pure_ = pair.pureCurveOut(true, amountIn);
        Quote memory q = _assertQuoteEqualsSwap(true, amountIn);
        assertEq(q.amountOut, pure_, "curve-only quote == pure-curve getAmountOut");
        assertEq(q.wallOut, 0, "no wall leg on a wall-free pair");
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(
            q.residualNetIn,
            uint256(amountIn) * (PIPS - (uint256(lpSwapFeePips) + protocolSwapFeePips)) / PIPS,
            "whole net budget reaches the curve"
        );
    }

    /* ───────────────────────────── (2) single wall, falling
    ───────────────────────────── */

    /// @notice One token0-sell wall crossed by a falling swap: quote == executed swap to the wei, and the quoted
    /// wall leg equals the wall's full resting (the swap is big enough to consume it entirely).
    function test_quoteSingleWallFallingMatchesSwap() public {
        int24 tick = _spotTick();
        uint128 wall = 200_000e18;
        _place(maker, true, wall, tick);

        Quote memory q = _assertQuoteEqualsSwap(true, 400_000e18);
        assertEq(q.wallOut, wall, "quoted wall leg == the whole wall (fully consumed)");
        assertGt(q.residualOut, 0, "a curve residual remains after the wall");
    }

    /* ───────────────────────────── (3) rising mirror
    ───────────────────────────── */

    /// @notice The rising-direction mirror: a token1-sell wall above spot, crossed by a token1-out swap.
    function test_quoteRisingWallMatchesSwap() public {
        int24 tick = _spotTick() + 1;
        uint128 wall = 30_000e18;
        _place(maker, false, wall, tick);

        Quote memory q = _assertQuoteEqualsSwap(false, 300_000e18);
        assertEq(q.wallOut, wall, "quoted wall leg == the whole token1 wall");
        assertGt(q.residualOut, 0, "curve residual after the wall");
    }

    /* ───────────────────────────── (4) stale + in-path
    multi-tick ───────────────────────────── */

    /// @notice A STALE wall (traversed by the lpFee nudge) + a fresh IN-PATH wall lower: the harvest swap fills the
    /// stale wall first (off-curve, at its B), positions to the second wall's B, fills it, then dumps the residual
    /// — and the quote predicts the whole composite exactly.
    function test_quoteStaleThenInPathMultiTickMatchesSwap() public {
        int24 gapTick = _lpFeeGapTickFalling(200_000e18);
        _place(maker, true, 30_000e18, gapTick);
        _swap(200_000e18, true); // the nudge: traversed without fill ⇒ stale
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true), 0, "stale wall fully resting");

        // a second, fresh wall strictly below the post-nudge spot (in-path for the next falling swap).
        int24 lowTick = gapTick - 2;
        _place(maker2, true, 40_000e18, lowTick);

        Quote memory q = _assertQuoteEqualsSwap(true, 600_000e18);
        // both walls consumed: the wall leg spans the stale 30k + the in-path 40k, plus a live residual.
        assertEq(q.wallOut, 70_000e18, "wall leg == stale wall + in-path wall");
        assertGt(q.residualOut, 0, "residual remains");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true), 1, "stale wall consumed by the harvest");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(lowTick, true), 1, "in-path wall consumed by the harvest"
        );
    }

    /* ───────────────────────────── (5) pure harvest: walls
    absorb everything ───────────────────────────── */

    /// @notice `amountIn` fully absorbed by a stale wall (taker-limited): the quote's residual legs are ZERO, the
    /// executed swap moves the curve by nothing, and quote == swap to the wei.
    function test_quotePureHarvestZeroResidualMatchesSwap() public {
        int24 gapTick = _lpFeeGapTickFalling(200_000e18);
        _place(maker, true, 50_000e18, gapTick);
        _swap(200_000e18, true); // the nudge ⇒ stale

        Quote memory q = _assertQuoteEqualsSwap(true, 20_000e18); // flow-at-B ≪ the 50k wall ⇒ fully absorbed
        assertEq(q.residualOut, 0, "no curve leg: the wall absorbed the whole flow");
        assertEq(q.residualNetIn, 0, "no net reached the curve");
        assertEq(q.wallOut, q.amountOut, "output is 100% wall leg");
    }

    /* ───────────────────────────── (7) the quote is a pure
    view ───────────────────────────── */

    /// @notice Quoting twice returns identical values (no hidden state), and the swap still matches the first.
    function test_quoteIsStatelessAndRepeatable() public {
        _place(maker, true, 100_000e18, _spotTick());
        Quote memory q1 = _quote(true, 300_000e18);
        Quote memory q2 = _quote(true, 300_000e18);
        assertEq(q1.amountOut, q2.amountOut, "repeat quote: amountOut");
        assertEq(q1.wallOut, q2.wallOut, "repeat quote: wallOut");
        assertEq(q1.residualNetIn, q2.residualNetIn, "repeat quote: residualNetIn");
        assertEq(q1.residualOut, q2.residualOut, "repeat quote: residualOut");
        assertEq(_swap(300_000e18, true), q1.amountOut, "swap matches the (repeated) quote");
    }

    /* ─────────────── (8) spill: revert parity on the residual liquidity guard
    ─────────────── */

    /// @notice OVER-SPILL state (`totalBorrowed > pricingReserve`): a swap whose flow exceeds the wall's
    /// availability-capped depth needs a curve leg the drained reserve cannot pay — the EXECUTION reverts
    /// {UniPoolPairInsufficientSwapLiquidity}, and the QUOTE reverts with the SAME typed error (never a phantom
    /// number for an unexecutable swap).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteSpillRevertParityWithSwap() public {
        _spillStaleFixture();

        uint128 amountIn = 300_000e18; // flow-at-B far beyond the capped wall ⇒ a residual leg is unavoidable
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);

        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteRevertParityWhenTheLentFillDrainsTheResidualGuard() public {
        _spillStaleFixture();

        uint128 amountIn = 24_000e18;

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);

        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    /* ─────────────── (9) spill: the stale harvest + freed-reserve residual quotes
    exactly
    ─────────────── */

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteSpillStaleHarvestWithinAvailabilityMatchesSwap() public {
        _spillStaleFixture();

        (, uint256 quotedWall,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, 18_000e18);
        assertTrue(_cashCancelPasses(quotedWall), "wall leg within what the wall's cash cancel pays");
        Quote memory q = _assertQuoteEqualsSwap(true, 18_000e18);
        assertGt(q.wallOut, 0, "the stale wall still harvests");
        assertEq(q.residualOut, 0, "the lent exit takes the freed reserve slice: no curve leg at full spill");
    }

    /* ─────────────── (10) spill: the availability CAP itself, seam-level (quote ≡
    sweep) ─────────────── */

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteSpillCappedWallSeamParity() public {
        (int24 gapTick,) = _spillStaleFixture();

        for (uint256 i; i < 60 && _headroom0() >= pair.orderEscrowBase(true); ++i) {
            try this.extBorrow(2000e18, int16(int256(60 + i / 2))) returns (LoanId id) {
                spillLoans.push(id);
            } catch { }
        }
        uint256 budget = pair.orderEscrowBase(true);
        uint256 headroom = _headroom0();
        assertGt(budget, 0, "the attribution-floored delivery budget stays open");
        assertLt(headroom, budget, "the two-bucket capacity headroom binds BELOW the delivery budget");

        uint128 amountIn = 300_000e18;
        Sweep.SweepResult memory q = pair.quoteSweepRaw(true, amountIn, 0);
        uint256 wallLeg = q.takerOut - q.residualOut;
        assertTrue(_cashCancelPasses(wallLeg), "wall leg within what the wall's cash cancel pays");
        assertFalse(_cashCancelPasses(wallLeg + 1e9), "wall leg == what the wall's cash cancel pays");
        Sweep.SweepResult memory r = pair.sweepWithBound(true, amountIn, 0);
        assertEq(q.takerOut, r.takerOut, "seam: takerOut identical");
        assertEq(q.residualNetIn, r.residualNetIn, "seam: residualNetIn identical");
        assertEq(q.residualOut, r.residualOut, "seam: residualOut identical");
        assertGt(IUniPoolPair(address(pair)).getExecBucket(gapTick, true).count, 0, "capped remainder stays resting");
    }

    function _cashCancelPasses(uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        try pair.cancelOrder(spillWallId, ask, true, maker, OrderBook.batchOf(address(pair), spillWallId)) returns (
            uint256, bytes memory
        ) {
            ok_ = true;
        } catch { }
        vm.revertToState(snap);
    }

    function _headroom0() internal view returns (uint256 headroom_) {
        Ledger memory l0 = pair.ledger0();
        headroom_ = Availability._calcSideCap(
                l0.pricingReserve,
                IUniPoolPair(address(pair)).getBorrowLimitBps(),
                IUniPoolPair(address(pair)).getLendBorrowBps(),
                IUniPoolPair(address(pair)).getLendFactor(true),
                l0.lentOrderTotal,
                l0.lentCollatTotal,
                l0.supplyBalance,
                false
            ).zeroFloorSub(l0.totalBorrowed + l0.frontedYield);
    }

    /* ───────────────────────────── identity fuzzes
    ───────────────────────────── */

    /// @notice FUZZ IDENTITY (end-to-end): lone wall at a fuzzed offset/direction, fuzzed swap size — the quote
    /// equals the executed swap to the wei, twice in a row (the second swap harvests whatever the first left
    /// stale/resting, covering traversals, partial fills and full consumes).
    function testFuzz_quoteMatchesSwapLoneWall(uint16 rawOffset, uint128 rawAmountIn, bool isToken0Out) public {
        int16 offset = int16(int256(uint256(rawOffset % 40) + 1));
        int24 st = _spotTick();
        int24 wallTick = isToken0Out ? st - offset : st + offset;
        uint128 amountIn = uint128(bound(rawAmountIn, 1000e18, 4_000_000e18));

        _place(maker, isToken0Out, 50_000e18, wallTick);
        _assertQuoteEqualsSwap(isToken0Out, amountIn);
        _assertQuoteEqualsSwap(isToken0Out, 200_000e18);
    }

    /// @notice FUZZ IDENTITY (seam): after an arbitrary state evolution (fuzzed swap over a fuzzed wall), the raw
    /// {quoteSweep} result equals the raw {sweep} result field-by-field for a follow-up sweep — the guard/fee-free
    /// core of the wall-aware-quote exactness claim.
    function testFuzz_quoteSeamMatchesSweep(uint16 rawOffset, uint128 rawAmountIn, bool isToken0Out) public {
        int16 offset = int16(int256(uint256(rawOffset % 40) + 1));
        int24 st = _spotTick();
        int24 wallTick = isToken0Out ? st - offset : st + offset;
        uint128 amountIn = uint128(bound(rawAmountIn, 1000e18, 4_000_000e18));

        _place(maker, isToken0Out, 50_000e18, wallTick);
        _swap(amountIn, isToken0Out); // evolve: fill / partial fill / traversal / nothing

        uint256 bound_ = isToken0Out ? 0 : type(uint256).max; // production {swap}'s inert bound
        Sweep.SweepResult memory q = pair.quoteSweepRaw(isToken0Out, 150_000e18, bound_);
        Sweep.SweepResult memory r = pair.sweepWithBound(isToken0Out, 150_000e18, bound_);
        assertEq(q.takerOut, r.takerOut, "fuzz seam: takerOut identical");
        assertEq(q.residualNetIn, r.residualNetIn, "fuzz seam: residualNetIn identical");
        assertEq(q.residualOut, r.residualOut, "fuzz seam: residualOut identical");
    }

    /* ─────────────── grown LENT walls across multiple in-path ticks
    ─────────────── */

    /// @dev Grow the token0 supply index with UNREALIZED interest (borrow, warp a year, no repay): the lent walls'
    /// yield legs outgrow their raw principal, so the fills carry growth the ~0 realized surplus cannot fund and the
    /// front path in {UniPoolPairClaim._admitFrontOrRevert} fires.
    function _accrueUnrealizedYear() internal {
        _borrowToken0Margin(12_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    /// @dev Four LENT token0 walls on consecutive in-path ticks, so one sweep runs a multi-candidate
    /// {UniPoolPairSweepPlan._planSplit} projection and then fills the candidates sequentially.
    function _placeLentLadder() internal returns (int24 base) {
        base = _spotTick();
        _place(maker, true, 40_000e18, base);
        _place(maker, true, 40_000e18, base - 1);
        _place(maker2, true, 40_000e18, base - 2);
        _place(maker2, true, 40_000e18, base - 3);
    }

    /// @dev How many of the ladder's four ticks the sweep consumed outright (their sub-bucket version bumped).
    function _consumedLadderTicks(int24 base) internal view returns (uint256 consumed) {
        for (int16 i; i < 4; ++i) {
            if (IUniPoolPair(address(pair)).getExecTickVersion(base - i, true) > 0) ++consumed;
        }
    }

    /// @notice IDENTITY across a MULTI-TICK grown-lent sweep: four lent walls whose yield legs have outgrown their
    /// principal fill in one pass, so the projection, the sequential in-path fills, the surplus/front split and the
    /// two-bucket capacity charge all run — the quote still equals the executed swap to the wei.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteMultiTickGrownLentFillsMatchSwap() public {
        int24 base = _placeLentLadder();
        _accrueUnrealizedYear();

        _assertQuoteEqualsSwap(true, 400_000e18);

        assertGt(_consumedLadderTicks(base), 1, "the sweep consumed MULTIPLE in-path ticks");
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the fills exercised the front path");
    }

    /// @notice IDENTITY with a STALE prefix ahead of the grown-lent in-path ticks: the execution mutates bucket
    /// state in the prefix before {UniPoolPairSweepPlan._planSplit} runs, the view twin does not — the follow-up
    /// sweep's quote still equals its execution to the wei.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteStalePrefixThenGrownLentMatchesSwap() public {
        _placeLentLadder();
        _accrueUnrealizedYear();
        _swap(60_000e18, true);

        _assertQuoteEqualsSwap(true, 250_000e18);
    }

    /// @notice IDENTITY with the LENT ORDER GATE ACTIVE: the fixture pins `lentOrderFactor = 0` (gate disabled)
    /// everywhere else in this suite, so the placement-gated path never reaches the quote/exec comparison.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_quoteGrownLentFillsMatchSwapWithOrderGateActive() public {
        _crankLimits();
        vm.prank(address(factory));
        pair.setLentOrderFactor(FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS);

        _placeLentLadder();
        _accrueUnrealizedYear();

        _assertQuoteEqualsSwap(true, 400_000e18);
    }

    /// @notice FUZZ IDENTITY over the multi-tick grown-lent ladder: every taker budget — under-filling one wall,
    /// landing mid-ladder, or clearing all four into the curve residual — quotes exactly what it executes.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteMultiTickGrownLentMatchesSwap(uint128 rawAmountIn) public {
        _placeLentLadder();
        _accrueUnrealizedYear();

        _assertQuoteEqualsSwap(true, uint128(bound(rawAmountIn, 1e18, 900_000e18)));
    }
}
