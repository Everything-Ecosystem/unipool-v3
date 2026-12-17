// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    ExecBucket,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderFilledData,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    UniPoolPairRampExecHarness,
    deployUniPoolPairRampExecHarness
} from "../harness/UniPoolPairRampExecHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairRampExecHarness;

/// @title Ramp × execution layer, integration (scenarios a/b/d): an ACTIVE A/gamma ramp (mid-course, the
/// interpolated `currentAGamma` strictly between start and target, the cached `D` stale vs the fresh re-solve)
/// while the execution layer runs for real.
/// @notice What is pinned, per scenario (the sister suites carry the ramp-free baselines):
///  (a) WALL FILL under an active ramp ({test_a_*}): the sweep's memory curve is built ramp-aware
///      ({UniPoolPairSweep._curveState} → `currentAGammaAndD`), so `D` differs from the cached invariant between
///      the tick scan and the fill — yet the wall still fills at its EXACT static `B` (off-curve, ramp-immune by
///      construction), the maker leg stays fee-free, the whole-input fee stays a function of `amountIn` only, and
///      input conservation holds to the wei on both directions.
///  (d) RAMP × REPEG × RESTING WALLS ({test_d_*}, mirroring the committed-repeg resting-wall baseline in
///      {UniPoolPairSwapFillTest}): swaps under a ramp run `tweakPrice` with the virtual-price-dip exemption (a
///      re-solve at interpolated params can dip the LP virtual price with no trade) and leave un-crossed walls fully
///      AT REST; and the ramp's OWN parameter drift — the spot moves between transactions with ZERO flow, in BOTH
///      directions — is a mechanical traversal like a repeg's: the crossed wall stays resting and the next opposing
///      swap harvests it FIRST, at exactly `B`, off-curve (stale-priority under a ramp-moved `spot0`).
/// Invariants under ramp, asserted throughout: the solvency wedge on both sides, the fill-payout waterfall identity +
/// `fillPayoutBase >= fillClaimsOwed` on both sides, exact per-leg conservation, and live previews
/// (`previewReserves` / the pure-curve control) at every mid-ramp state touched.
/// Scenario (c) — the liquidation cascade under an active ramp — lives in {UniPoolPairRampExecLiquidationTest}
/// below (it needs the defaulted-spill liquidation-brick fixture geometry).
contract UniPoolPairRampExecTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address internal rando = address(0x4A11);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairRampExecHarness internal pair;

    struct Fill {
        int24 tick;
        uint256 version;
        bool inputIsToken0;
        uint256 filledInput;
        uint256 filledOutput;
        uint256 priceB;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairRampExecHarness impl = deployUniPoolPairRampExecHarness();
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
        pair = UniPoolPairRampExecHarness(address(p));
        // Mechanism suite: disable the swap spread guard (these tests do large >tolerance swaps and ramp-drift
        // displacements to reach fill/harvest states). Guard behaviour is covered by UniPoolPairSwapSpreadGuard.t.sol.
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    /* ───────────────────────────── shared helpers (the
    sister suites' shapes) ───────────────────────────── */

    function _pairs() internal view returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
    }

    function _assertWedge(Ledger memory l, string memory side) internal pure {
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(claim + 64, l.pricingReserve, string.concat("WEDGE inverted on ", side));
    }

    function _assertWedgeBoth() internal view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    /// @dev The fill-payout backing identity on one side (the SwapFill suite's waterfall restatement): every
    /// filled order's output is physically backed by the on-hand balance.
    function _assertR3Identity(Ledger memory l, uint256 bal, bool isToken0, string memory side) internal view {
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0);
        uint256 escrowSpill = uint256(l.totalBorrowed).zeroFloorSub(l.pricingReserve);
        uint256 reserved = uint256(l.pricingReserve).zeroFloorSub(l.totalBorrowed) + realizedFees
            + uint256(l.orderBalance).zeroFloorSub(escrowSpill)
            + uint256(l.collateralBalance).zeroFloorSub(escrowSpill.zeroFloorSub(l.orderBalance)) + l.fillClaimsOwed;
        assertGe(bal, reserved, string.concat("fill-backing identity violated on ", side));
    }

    function _assertR3IdentityBoth() internal view {
        _assertR3Identity(pair.ledger0(), token0.balanceOf(address(pair)), true, "token0");
        _assertR3Identity(pair.ledger1(), token1.balanceOf(address(pair)), false, "token1");
        // the closure legs: the CONTRACT's netted fill base covers the fill-backed aggregate (exact).
        assertGe(pair.fillPayoutBase(true), pair.ledger0().fillClaimsOwed, "fillPayoutBase < fillClaimsOwed: token0");
        assertGe(pair.fillPayoutBase(false), pair.ledger1().fillClaimsOwed, "fillPayoutBase < fillClaimsOwed: token1");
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

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    /// @dev Decode all OrderFilled events from the recorded logs (the SwapFill decoder).
    function _decodeFills() internal returns (Fill[] memory fills) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = IUniPoolPairCore.OrderFilled.selector;
        uint256 n;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) n++;
        }
        fills = new Fill[](n);
        uint256 j;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != sig) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            fills[j++] = Fill({
                tick: int24(int256(uint256(logs[i].topics[1])) >> 232),
                version: uint256(uint232(uint256(logs[i].topics[1]))),
                inputIsToken0: d.inputIsToken0,
                filledInput: d.filledInput,
                filledOutput: d.makerOutput,
                priceB: 0
            });
            fills[j - 1].priceB = TickMath._calcPriceAtTick(fills[j - 1].tick, OnePercentGrid.GRID);
        }
    }

    /* ───────────────────────────── ramp helpers
    ───────────────────────────── */

    /// @dev Start an A ramp (gamma held constant — the {UniPoolPairRampTest} shape) toward `mulNum/mulDen × ann`
    /// over 10 days and warp HALF-WAY, then pin the ACTIVE-mid-course premise: the live `ann` is strictly between
    /// start and target, and the CACHED invariant `D` (frozen by the last committed `tweakPrice` at the START
    /// params) differs from the ramp-fresh re-solve — the exact "D changes between the scan and the fill" state
    /// the sweep/liquidation/repeg consumers must survive. PRECONDITION for the D-drift leg: the pool is OFF
    /// BALANCE (a balanced pool's `D == Σ values` for any `(ann, gamma)`), which every caller guarantees with a
    /// prior displacing swap.
    function _startRampAndWarpMid(uint256 mulNum, uint256 mulDen) internal returns (uint256 annMid) {
        (uint256 ann0, uint256 gamma0,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        uint256 target = ann0 * mulNum / mulDen;
        uint256 duration = 10 days;
        factory.rampAGamma(uint64(target), uint64(gamma0), uint64(vm.getBlockTimestamp() + duration), _pairs());

        uint256 dCachedAtStart = pair.cachedInvariantD();
        vm.warp(vm.getBlockTimestamp() + duration / 2);

        uint256 dFresh;
        (annMid,,, dFresh,,) = IUniPoolPair(address(pair)).getCurveParams();
        // mid-course: strictly between the endpoints (the ramp is ACTIVE, not resting at either end).
        if (target > ann0) {
            assertGt(annMid, ann0, "ann did not move up mid-ramp");
            assertLt(annMid, target, "ann already at the target (ramp not active)");
        } else {
            assertLt(annMid, ann0, "ann did not move down mid-ramp");
            assertGt(annMid, target, "ann already at the target (ramp not active)");
        }
        // the ramp-vs-execution premise: the cached D (start params) is STALE vs the fresh mid-ramp re-solve on the
        // same reserves.
        assertEq(pair.cachedInvariantD(), dCachedAtStart, "no tx ran: the cached D slot is untouched by the warp");
        assertTrue(dFresh != dCachedAtStart, "fresh mid-ramp D == cached D: the ramp-drift premise is not live");
    }

    /// @dev The smallest FALLING gross input whose pure-curve landing is at-or-below `b` on the CURRENT (possibly
    /// mid-ramp) state — the reach cost to the wall, found by bisection over the view-only
    /// {UniPoolPairFillHarness.netOnlyLandedWad} (monotone: more input ⇒ lower landing). Ramp-aware for free: the
    /// probe prices through the same ramp-resolved curve state as the real sweep.
    function _minGrossFallingTo(uint256 b) internal view returns (uint128 gross) {
        uint256 lo = 1e18;
        uint256 hi = 2_000_000e18;
        assertLe(pair.netOnlyLandedWad(true, uint128(hi)), b, "bisection ceiling cannot reach B (geometry pin)");
        for (uint256 i = 0; i < 48; i++) {
            uint256 mid = (lo + hi) / 2;
            if (pair.netOnlyLandedWad(true, uint128(mid)) <= b) hi = mid;
            else lo = mid;
        }
        gross = uint128(hi);
    }

    /* ───────────────────────────── borrow helpers
    ───────────────────────────── */

    function _token1BorrowParams(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (BorrowParams memory bp)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(false); // token1 loans price against
        // token0's L
        uint256 price = (r0 * WAD) / r1; // token0 per token1 (the token1-loan liquidation-price orientation)
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m1, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    /* ═════════════════ (a) wall fill mid-ramp: exact B, whole-input fee,
    conservation
    ═════════════════ */

    /// @notice (a, FALLING) A token0-sell wall fully filled by a falling swap MID-RAMP (ann ramping ×3, half-way;
    /// the cached `D` provably stale vs the fresh re-solve on the displaced reserves): the wall fills at EXACTLY
    /// its static `B` (the off-curve leg is ramp-immune by construction), the maker leg is fee-free to the wei,
    /// the fee is charged on the WHOLE `amountIn` exactly as at rest, input conservation holds to the
    /// wei, and the taker still strictly beats the same-size pure-curve control priced on the SAME mid-ramp state.
    function test_a_wallFillMidRampFallingExactBAndConservation() public {
        // displace the pool off balance FIRST (the D-drift premise needs imbalance) — a falling leg, so the wall
        // placed at the NEW spot tick stays on its resting side while the ×3 up-ramp then drifts the spot back UP
        // toward `price_scale`, AWAY from the wall (never traverses it before the fill swap).
        _swap(150_000e18, true);
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 150_000e18;
        _place(maker, true, wall, tick);

        _startRampAndWarpMid(3, 1); // ACTIVE ramp, mid-course, cached D stale (asserted inside)

        // live previews on the mid-ramp state (the "previews alive" leg) + the pure-curve control for dominance.
        IUniPoolPair(address(pair)).previewReserves();
        uint128 amountIn = 700_000e18;
        uint128 pure_ = pair.pureCurveOut(true, amountIn);
        assertGt(pure_, 0, "pure-curve preview alive mid-ramp");

        Ledger memory t1Before = pair.ledger1(); // IN side (token1)
        Ledger memory t0Before = pair.ledger0(); // OUT side (token0)
        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();

        // exact-B fill, maker fee-free, whole wall consumed — all UNCHANGED by the active ramp.
        assertEq(fills.length, 1, "one wall filled mid-ramp");
        assertEq(fills[0].tick, tick, "filled at the wall's tick");
        assertEq(fills[0].priceB, b, "fill price == the static B (ramp-immune off-curve leg)");
        assertEq(fills[0].filledInput, wall, "the whole wall filled");
        assertEq(fills[0].filledOutput, uint256(wall).fullMulDiv(WAD, b), "maker leg fee-free: wall * WAD / B exact");

        // whole-input fee + conservation, to the wei (the fee is a function of amountIn only — ramp cannot change
        // it).
        _assertOptionAConservation(amountIn, fills[0].filledOutput, _takerPaid(fills[0]), t1Before);

        // per-leg conservation: taker out == wall fill + the residual the OUT-side reserve paid.
        uint256 residualOut = uint256(t0Before.pricingReserve) - pair.ledger0().pricingReserve;
        assertEq(takerOut, uint256(wall) + residualOut, "taker out == wall fill + residual curve output");
        // dominance vs the same-size mid-ramp pure-curve control (the wall at B beats the curve at/beyond B).
        assertGt(takerOut, pure_, "orders-first output beats the mid-ramp pure-curve control");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @dev The whole-input fee identities for a falling one-wall fill (own frame, legacy codegen): (i) protocolFee ==
    /// amountIn·protocolSwapFeePips/PIPS exact; (ii) in-reserve += amountIn − protocolFee − takerPaid (residual
    /// net + retained lpFee); (iii) conservation protocolFee + takerPaid + reserveInDelta == amountIn, the maker
    /// credited the floor `makerNet`.
    function _takerPaid(Fill memory f) internal pure returns (uint256 paid_) {
        paid_ = Sweep._outToInCeil(f.inputIsToken0, f.filledInput, f.priceB, 1, 1);
    }

    function _assertOptionAConservation(uint128 amountIn, uint256 makerNet, uint256 takerPaid, Ledger memory t1Before)
        private
        view
    {
        Ledger memory t1After = pair.ledger1();
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        uint256 reserveInDelta = uint256(t1After.pricingReserve) - t1Before.pricingReserve;
        assertEq(
            t1After.protocolFeesAccumulated - t1Before.protocolFeesAccumulated,
            protocolFee,
            "protocol fee on the WHOLE amountIn (ramp-invariant)"
        );
        assertEq(
            reserveInDelta,
            uint256(amountIn) - protocolFee - takerPaid,
            "in-reserve += amountIn - protocolFee - takerPaid (lpFee retained)"
        );
        assertEq(protocolFee + takerPaid + reserveInDelta, uint256(amountIn), "input conservation exact mid-ramp");
        assertLe(takerPaid - makerNet, 1, "the wall-limited crumb stays in the pair");
    }

    /// @notice (a, RISING mirror) A token1-sell wall fully filled by a rising swap MID-RAMP: exact-B pricing, the
    /// fee-free maker leg (`filledInput · B / WAD` to the wei on a wall-limited full consume) and the whole-input
    /// fee all hold with the ramp active.
    function test_a_wallFillMidRampRisingMirror() public {
        _swap(150_000e18, false); // rising displacement: pool off balance, spot ABOVE price_scale
        int24 tick = _spotTick() + 1;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 50_000e18; // token1 resting to sell
        _place(maker, false, wall, tick);

        // the ×3 up-ramp drifts the displaced-UP spot back DOWN toward price_scale — away from the wall above.
        _startRampAndWarpMid(3, 1);

        uint128 amountIn = 700_000e18; // token0 in
        uint128 pure_ = pair.pureCurveOut(false, amountIn);
        Ledger memory t0Before = pair.ledger0(); // IN side (token0)
        Ledger memory t1Before = pair.ledger1(); // OUT side (token1)

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, false);
        Fill[] memory fills = _decodeFills();

        assertEq(fills.length, 1, "one wall filled (rising, mid-ramp)");
        assertEq(fills[0].tick, tick, "filled at the rising wall's tick");
        assertFalse(fills[0].inputIsToken0, "the token1 grid filled (token1-sellers)");
        assertEq(fills[0].priceB, b, "fill price == the static B");
        assertEq(fills[0].filledInput, wall, "the whole wall filled (wall-limited)");
        assertEq(fills[0].filledOutput, uint256(wall).fullMulDiv(b, WAD), "maker leg fee-free: wall * B / WAD exact");

        // whole-input fee + conservation on the rising IN side (token0).
        {
            Ledger memory t0After = pair.ledger0();
            (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
            uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
            uint256 reserveInDelta = uint256(t0After.pricingReserve) - t0Before.pricingReserve;
            assertEq(
                t0After.protocolFeesAccumulated - t0Before.protocolFeesAccumulated,
                protocolFee,
                "whole-input protocol fee"
            );
            assertEq(
                protocolFee + _takerPaid(fills[0]) + reserveInDelta,
                uint256(amountIn),
                "input conservation exact (rising, mid-ramp)"
            );
        }
        uint256 residualOut = uint256(t1Before.pricingReserve) - pair.ledger1().pricingReserve;
        assertEq(takerOut, uint256(wall) + residualOut, "taker out == wall fill + residual curve output");
        assertGt(takerOut, pure_, "rising orders-first output beats the mid-ramp pure-curve control");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /* ═════════════ (d) ramp × repeg exemption × walls at rest
    ═════════════ */

    /// @notice (d, virtual-price exemption × resting walls) MID a DOWN-ramp on a displaced pool — the state the
    /// virtual-price exemption exists for: re-solving the invariant at the interpolated params can dip the LP
    /// virtual price without any trade — dust swaps run the FULL swap path (preamble, sweep, `tweakPrice` with its
    /// repeg/oracle machinery) in BOTH directions WITHOUT reverting `UniPoolPairVirtualPriceDecreased` and WITHOUT
    /// touching the out-of-reach resting walls: both stay fully AT REST (populated, virgin factor, zero output,
    /// order alive). The next real opposing flow then fills the wall at EXACTLY its B, still mid-ramp. (The
    /// committed-repeg × resting-wall baseline lives in the SwapFill suite; this is its RAMP surface.)
    function test_d_rampSwapVpExemptLeavesWallsAtRestThenFillsAtExactB() public {
        _swap(200_000e18, true); // displace DOWN (off balance; the down-ramp drifts the spot further DOWN)
        int24 st = _spotTick();
        // the token1-sell wall rests ABOVE spot: the downward drift moves AWAY from it (never traversed by the
        // ramp); the dust swaps cannot reach it either. +2 keeps it cheap for the final rising fill.
        int24 wallTick = st + 2;
        uint256 bWall = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        uint256 wallId = _place(maker, false, 30_000e18, wallTick);

        _startRampAndWarpMid(1, 3); // DOWN-ramp: ann → ann/3, mid-course (the VP-dip regime)

        // dust swaps both directions: the full swap path (incl. tweakPrice under the virtual-price exemption) must
        // run clean, fill nothing, and leave the wall alone.
        vm.recordLogs();
        _swap(1e18, true);
        _swap(1e18, false);
        assertEq(_decodeFills().length, 0, "dust swaps filled nothing (walls out of reach)");

        // at-rest shape on the wall, mid-ramp.
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(wallTick, false), 0, "version unchanged (no consume)");
        ExecBucket memory bkt = IUniPoolPair(address(pair)).getExecBucket(wallTick, false);
        assertEq(bkt.count, 1, "the order is still resting in the bucket");
        assertEq(bkt.remainingFactor, ExecMath._fullFactor(), "zero consumption (full factor)");
        assertEq(bkt.outputOwed, 0, "no fill output accrued");
        assertEq(IUniPoolPair(address(pair)).getOrder(wallId).owner, maker, "order alive");
        // previews alive on the mid-down-ramp state.
        IUniPoolPair(address(pair)).previewReserves();
        assertGt(pair.pureCurveOut(false, 1000e18), 0, "pure-curve preview alive mid-down-ramp");

        // a real rising flow fills the wall at EXACTLY B, still mid-ramp.
        vm.recordLogs();
        _swap(900_000e18, false);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "the resting wall filled by the real opposing flow");
        assertEq(fills[0].tick, wallTick, "at the wall's tick");
        assertEq(fills[0].priceB, bWall, "at exactly B (mid-ramp)");
        assertEq(fills[0].filledInput, 30_000e18, "the whole wall filled");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @notice (d, FALLING ramp-drift traversal) The ramp's OWN parameter drift is a stale-priority traversal
    /// source: on a displaced pool a DOWN-ramp moves the RAW spot DOWN between transactions with ZERO flow
    /// (`spotPriceWad` resolves through `currentAGammaAndD`), crossing a resting token0-sell wall's B. The wall
    /// stays AT REST through the crossing (nothing ran), and the next opposing swap — whose sweep classifies
    /// staleness against the RAMP-MOVED `spot0` — harvests it FIRST, at exactly B, OFF-CURVE: taker-limited, so
    /// the whole net budget lands on the wall and the OUT-side reserve does not move at all.
    function test_d_rampDriftDownTraversesWallStaleHarvestAtExactB() public {
        _swap(200_000e18, true); // displace DOWN ~2 ticks: the down-ramp amplifies the deviation (drifts DOWN)
        int24 wallTick = _spotTick(); // first tick below spot: B < spot (legal resting placement)
        uint256 b = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        _place(maker, true, 50_000e18, wallTick);

        // DOWN-ramp ann → ann/3 over 10 days; hunt the drift crossing in 20 view-only steps (no transactions:
        // the crossing is the ramp's alone). Loud failure if the geometry ever stops producing a crossing.
        {
            (uint256 ann0, uint256 gamma0,,,,) = IUniPoolPair(address(pair)).getCurveParams();
            factory.rampAGamma(uint64(ann0 / 3), uint64(gamma0), uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        }
        bool crossed;
        for (uint256 i = 0; i < 19 && !crossed; i++) {
            vm.warp(vm.getBlockTimestamp() + 10 days / 20);
            crossed = pair.spotWad() <= b;
        }
        assertTrue(crossed, "the down-ramp's parameter drift crossed the wall's B (geometry pin)");
        // the wall was traversed by pure parameter drift: still fully resting.
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(wallTick, true), 0, "wall resting through the ramp crossing"
        );
        assertEq(IUniPoolPair(address(pair)).getExecBucket(wallTick, true).count, 1, "wall still holds its order");

        // the HARVEST: a taker-limited falling swap fills the stale wall FIRST at exactly B, off-curve.
        uint128 amountIn2 = 20_000e18; // net ~19k token1 ⇒ ~38k token0 at B < the 50k wall (taker-limited)
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 net2 = uint256(amountIn2) * (PIPS - (uint256(lpSwapFeePips) + protocolSwapFeePips)) / PIPS;
        Ledger memory t0Before = pair.ledger0(); // OUT side (token0): must not move (zero residual)
        vm.recordLogs();
        uint256 out2 = _swap(amountIn2, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "stale wall harvested first");
        assertEq(fills[0].tick, wallTick, "at the ramp-crossed wall's tick");
        assertEq(fills[0].priceB, b, "harvest at exactly B (off-curve, ramp-immune)");
        assertEq(fills[0].filledInput, net2.fullMulDiv(b, WAD), "the whole net budget bought at B (taker-limited)");
        assertEq(fills[0].filledOutput, Sweep._outToIn(true, fills[0].filledInput, b, 1, 1), "maker credited the floor");
        assertLe(net2 - fills[0].filledOutput, Sweep._outToInCeil(true, 1, b, 1, 1), "crumb under one OUT unit");
        assertEq(pair.ledger0().pricingReserve, t0Before.pricingReserve, "zero residual: no curve movement");
        assertEq(out2, fills[0].filledInput, "taker output == the wall fill only");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @notice (d, RISING ramp-drift mirror) An UP-ramp on a deeply displaced pool pulls the spot back UP toward
    /// `price_scale` between transactions, crossing a resting token1-sell wall's B with zero flow. Same pins as
    /// the falling twin: the wall rests through the crossing, and the next opposing (rising) swap harvests it at
    /// exactly B off-curve with no OUT-side reserve movement.
    function test_d_rampDriftUpTraversesWallStaleHarvestAtExactB() public {
        _swap(600_000e18, true); // deep DOWN displacement: the ×9 up-ramp pulls the spot strongly back UP
        int24 wallTick = _spotTick() + 1; // first tick above spot: B > spot (legal resting placement)
        uint256 b = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        _place(maker, false, 50_000e18, wallTick);

        {
            (uint256 ann0, uint256 gamma0,,,,) = IUniPoolPair(address(pair)).getCurveParams();
            factory.rampAGamma(uint64(ann0 * 9), uint64(gamma0), uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        }
        bool crossed;
        for (uint256 i = 0; i < 19 && !crossed; i++) {
            vm.warp(vm.getBlockTimestamp() + 10 days / 20);
            crossed = pair.spotWad() >= b;
        }
        assertTrue(crossed, "the up-ramp's parameter drift crossed the wall's B (geometry pin)");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(wallTick, false), 0, "wall resting through the ramp crossing"
        );
        assertEq(IUniPoolPair(address(pair)).getExecBucket(wallTick, false).count, 1, "wall still holds its order");

        uint128 amountIn2 = 40_000e18; // net ~38k token0 ⇒ ~20k token1 at B < the 50k wall (taker-limited)
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 net2 = uint256(amountIn2) * (PIPS - (uint256(lpSwapFeePips) + protocolSwapFeePips)) / PIPS;
        Ledger memory t1Before = pair.ledger1(); // OUT side (token1): must not move (zero residual)
        vm.recordLogs();
        uint256 out2 = _swap(amountIn2, false);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "stale wall harvested first (rising)");
        assertEq(fills[0].tick, wallTick, "at the ramp-crossed wall's tick");
        assertEq(fills[0].priceB, b, "harvest at exactly B");
        assertEq(fills[0].filledInput, net2.fullMulDiv(WAD, b), "the whole net budget bought at B (taker-limited)");
        assertEq(
            fills[0].filledOutput, Sweep._outToIn(false, fills[0].filledInput, b, 1, 1), "maker credited the floor"
        );
        assertLe(net2 - fills[0].filledOutput, Sweep._outToInCeil(false, 1, b, 1, 1), "crumb under one OUT unit");
        assertEq(pair.ledger1().pricingReserve, t1Before.pricingReserve, "zero residual: no curve movement");
        assertEq(out2, fills[0].filledInput, "taker output == the wall fill only");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }
}

/// @title Scenario (c) — the liquidation cascade under an ACTIVE ramp, on the defaulted-spill fixture (the
/// {UniPoolPairLiquidationCascadeTest} recipe with the ramp overlaid): the attempt-then-classify liquidation-price
/// guard (`lendingTicks` → `_trySpot` → `tryGetD`) resolves `ann`/`gamma` through
/// {UniPoolPairRamp._currentAGamma}, so its acceptance floor MOVES with the ramp; here the whole parked cascade
/// runs END-TO-END with the ramp mid-course.
contract UniPoolPairRampExecLiquidationTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    function setUp() public override {
        super.setUp();
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    function _warpToDefaultedSpillMidRamp() internal returns (uint256 orderId, int24 gapTick, uint256 b) {
        (orderId, gapTick, b) = _scenarioSetup();
        (uint256 ann0, uint256 gamma0,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.rampAGamma(uint64(ann0 * 3), uint64(gamma0), uint64(vm.getBlockTimestamp() + 1460 days), ps);

        vm.warp(vm.getBlockTimestamp() + 730 days);
        (uint256 annMid,,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertGt(annMid, ann0, "ann did not move up mid-ramp");
        assertLt(annMid, ann0 * 3, "ann already resting at the target (ramp not active)");

        pair.updateState();
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            5 * RAY,
            "the 730-day step at the capped rate is exactly x5"
        );
    }

    function _drainToParkedFixpoint() internal returns (LiquidationResult memory last_) {
        uint256 guard;
        do {
            last_ = pair.liquidate(type(uint256).max);
            guard++;
        } while (last_.liquidatedTicks0 + last_.liquidatedTicks1 > 0 && guard < 40);
        assertLt(guard, 40, "the mid-ramp cascade terminates");
    }

    function _assertParkedBacklogMidRamp() internal {
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0, "the mid-ramp spill parks the token0 walk");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0, "parked loans stay alive mid-ramp");
        assertEq(pair.ledger0().orderBalance, 500e18, "makers stay senior via the INTACT orderBalance");
        _assertWedgeBoth();
    }

    function test_c_unboundedPreambleMidRampStaysLiveAndParks() public {
        _warpToDefaultedSpillMidRamp();

        IUniPoolPair(address(pair)).previewReserves();

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        token0.mint(borrower, uint256(loan.amount) * 6);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertEq(remaining, 0, "nothing left to repay");

        _drainToParkedFixpoint();
        IUniPoolPair(address(pair)).previewReserves();
        _assertParkedBacklogMidRamp();
    }

    function test_c_boundedLadderMidRampParksPreviewLiveThroughout() public {
        _warpToDefaultedSpillMidRamp();

        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(1);
            IUniPoolPair(address(pair)).previewReserves();
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 60);
        assertLt(guard, 60, "the single-tick mid-ramp ladder terminates");

        _drainToParkedFixpoint();
        _assertParkedBacklogMidRamp();
    }

    function _openHealthyToken1Loan() internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 40;
        token0.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: 20e18, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function test_c_twoSidedMidRampHealthyToken1LoanSurvivesAndRepays() public {
        _scenarioSetup();
        LoanId t1Loan = _openHealthyToken1Loan();
        _startMidRampOverlay();

        IUniPoolPair(address(pair)).previewReserves();
        _drainToParkedFixpoint();

        (, uint256 totalLoans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans1, 1, "the healthy token1 loan SURVIVES the mid-ramp cross-side pricing");
        assertEq(IUniPoolPair(address(pair)).getLoan(t1Loan).owner, borrower, "loan intact, not written off");
        IUniPoolPair(address(pair)).previewReserves();

        _repaySurvivingToken1Loan(t1Loan);
        (, totalLoans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans1, 0, "token1 side clean after the repay");
        _assertWedgeBoth();
    }

    function _startMidRampOverlay() private {
        (uint256 ann0, uint256 gamma0,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.rampAGamma(uint64(ann0 * 3), uint64(gamma0), uint64(vm.getBlockTimestamp() + 1460 days), ps);
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            5 * RAY,
            "the 730-day step at the capped rate is exactly x5"
        );
    }

    function _repaySurvivingToken1Loan(LoanId t1Loan) private {
        LoanInfo memory loan1 = IUniPoolPair(address(pair)).getLoan(t1Loan);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        token1.mint(borrower, Repay._calcAmountToRepay(loan1.scaledDebt, m1) + 1e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool success, uint256 remaining) = pair.repay(_ramp1RepayParams(t1Loan, loan1.amount));
        vm.stopPrank();
        assertTrue(success, "repay of the healthy token1 loan stays live mid-ramp");
        assertEq(remaining, 0, "fully repaid");
    }

    function _ramp1RepayParams(LoanId id, uint128 amount) private view returns (RepayParams memory) {
        return RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }
}
