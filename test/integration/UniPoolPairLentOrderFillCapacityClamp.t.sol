// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, ExecBucket, FillTickParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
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
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

/// @title Regression: a swap that crosses a grown LENT limit order fills it only up to the two-bucket capacity
/// headroom the fill itself leaves behind, never past it. The pre-P1-hard sweep snapshotted `frontableCeiling` (whose
/// envelope includes the order's own `lentOrderTotal`) BEFORE the fill, then fronted the grown yield and removed the
/// lent principal afterwards — letting one fill push `totalBorrowed + frontedYield` past the post-fill `sideCap`, a
/// state the equivalent lent-order cancel would revert on. The `capacityBudget` clamp closes it: a lent fill is bounded
/// by `sideCap − grossBorrowed` and charges `fronted + principalFilled·lendBorrowBps/BPS` against it, so the fill
/// saturates the cap at most and leaves the rest of the order resting. The charge is the same basis the ledger books
/// (`fronted + growthFunded + principalFilled·lendBorrowBps/BPS`); this fixture's regime has zero realized surplus, so
/// `growthFunded == 0` here and the surplus-funded arm is pinned by
/// {UniPoolPairLentFillSurplusGrowthCapacityTest} instead.
contract UniPoolPairLentOrderFillCapacityClampTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant BPS = 10_000;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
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
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS); // isolate the fill-capacity clamp under test
        // from the per-tick lent-order admission
        // cap
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
        factory.setLendBorrowBps(uint16(BPS), ps);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _placeLentToken0Order(uint128 principal, int24 tick) internal returns (uint256 orderId) {
        token0.mint(maker, principal);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, principal, true, address(0));
        vm.stopPrank();
    }

    function _borrowOneToken0(uint128 amount, int16 offset) internal returns (bool ok) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + IUniPoolPair(address(pair)).getTickBuffer() + offset,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            ok = true;
        } catch {
            ok = false;
        }
        vm.stopPrank();
    }

    function _borrowToken0Toward(uint256 targetGross, uint128 chunk) internal {
        for (uint256 k = 0; k < 80; ++k) {
            Ledger memory l = pair.ledger0();
            uint256 cur = uint256(l.totalBorrowed) + l.frontedYield;
            if (cur >= targetGross) break;
            uint256 remaining = targetGross - cur;
            uint128 amt = remaining < chunk ? uint128(remaining) : chunk;
            if (amt == 0) break;
            if (!_borrowOneToken0(amt, int16(int256(6 + k)))) {
                if (!_borrowOneToken0(amt / 4 + 1, int16(int256(6 + k)))) break;
            }
        }
    }

    /// @dev Fill the token0-input order AT its tick directly (no curve leg), so the drained token0 reserve never blocks
    /// the taker; the direct fill runs the SAME sweep prepare/clamp as a crossing swap. Returns true when it did not
    /// revert.
    function _fillTickToken0Out(int24 tick, uint128 amountIn) internal returns (bool ok) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) {
            ok = true;
        } catch {
            ok = false;
        }
        vm.stopPrank();
    }

    /// Mirrors the worked example: reserve 1000 (reserve-only token0 cap 850), a lent token0 order of 100 lifts the
    /// side cap to 950, borrowers take 900 (into the order's own capacity), the order grows, and one fill crosses it.
    /// The fill fronts the grown yield and exits the principal only up to the pre-fill headroom of 50 — filling ~47
    /// of
    /// the 100 principal and leaving ~53 resting — instead of honouring the full grown value and breaching the cap.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentOrderFill_capacityClamp_partialFill_remainderStaysResting() public {
        int24 tick = _spotTick() - 1;
        uint128 principal = 100e18;
        _placeLentToken0Order(principal, tick);

        _borrowToken0Toward(900e18, 40e18);

        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        Ledger memory pre = pair.ledger0();
        uint256 capPre = pair.committedSideCap(true);
        uint256 grossPre = uint256(pre.totalBorrowed) + pre.frontedYield;
        uint256 capacityBudgetPre = capPre - grossPre;

        assertGt(pre.lentOrderTotal, 0, "order principal is lent and counted toward the side cap");
        assertGt(grossPre, uint256(pre.pricingReserve) * 8500 / BPS, "borrowed past the reserve-only cap");
        assertGt(pre.supplyIndex, 1e27, "order grew above raw principal");
        // grown order value >= raw principal, so a headroom below the principal guarantees the order cannot fully exit
        // through the fill: any partial outcome is the clamp binding, not order exhaustion
        assertLt(capacityBudgetPre, pre.lentOrderTotal, "capacity headroom is below the order principal (clamp binds)");

        assertTrue(_fillTickToken0Out(tick, 100e18), "fillTick reverted");

        Ledger memory post = pair.ledger0();
        uint256 capPost = pair.committedSideCap(true);
        uint256 grossPost = uint256(post.totalBorrowed) + post.frontedYield;
        uint256 lbb = IUniPoolPair(address(pair)).getLendBorrowBps();
        uint256 principalFilled = uint256(pre.lentOrderTotal) - post.lentOrderTotal;
        uint256 frontedDelta = uint256(post.frontedYield) - pre.frontedYield;
        uint256 charge = frontedDelta + principalFilled * lbb / BPS;

        // (1) the P1-hard invariant: the fill never pushes gross borrowed past the POST-fill side cap
        assertLe(grossPost, capPost, "fill breached the two-bucket cap");

        // (2) partial fill: principal exited, but the order is NOT fully consumed — the remainder stays resting/stale
        assertLt(post.lentOrderTotal, pre.lentOrderTotal, "no principal filled");
        assertGt(post.lentOrderTotal, 0, "order fully consumed (expected a partial, capacity-clamped fill)");
        assertTrue(_orderStillResting(tick), "no resting order left (expected a stale remainder)");

        // (3) the fill fronted the grown yield out of the collective reserve
        assertGt(post.frontedYield, pre.frontedYield, "no yield fronted at the fill");

        // (4) the fill's capacity charge (front + exited principal) respected the PRE-fill headroom: the clamp works
        assertLe(charge, capacityBudgetPre + 2, "fill spent more capacity than the pre-fill headroom");

        // (5) capacity WAS the binding constraint: the fill went right up to the cap and stopped (gross == cap),
        // which is exactly "fill up to the headroom, leave the rest resting" — not a full grown-value fill
        assertApproxEqAbs(grossPost, capPost, 1e12, "fill did not saturate the cap (capacity was not the limiter)");
    }

    function _orderStillResting(int24 tick) internal view returns (bool) {
        ExecBucket memory bkt = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        // a partial fill leaves the sub-bucket resting: remainingFactor stays positive over its static norm shares
        return bkt.remainingFactor > 0 && (bkt.orderNormShares > 0 || bkt.orderFixedNorm > 0);
    }

    /// The clamp holds for ANY (order size, borrow level, growth, fill input, lent-borrow fraction): a lent-order fill
    /// can never push gross borrowed past the POST-fill side cap — the accounting invariant an unclamped sweep would
    /// violate — and can only shrink the order, never grow it. forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lentOrderFill_neverBreachesPostFillCap(
        uint128 principalSeed,
        uint256 targetSeed,
        uint256 warpSeed,
        uint128 fillSeed,
        uint16 lbbSeed
    ) public {
        uint16 lbb = uint16(bound(lbbSeed, 1, BPS));
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setLendBorrowBps(lbb, ps);

        uint128 principal = uint128(bound(principalSeed, 20e18, 300e18));
        int24 tick = _spotTick() - 1;
        _placeLentToken0Order(principal, tick);

        uint256 reserveCap = 1000e18 * 8500 / BPS;
        uint256 target = bound(targetSeed, reserveCap, reserveCap + uint256(principal) * lbb / BPS);
        _borrowToken0Toward(target, 40e18);

        vm.warp(vm.getBlockTimestamp() + bound(warpSeed, 1 days, 180 days));
        pair.updateState();

        Ledger memory pre = pair.ledger0();

        _fillTickToken0Out(tick, uint128(bound(fillSeed, 1e15, 200e18)));

        Ledger memory post = pair.ledger0();
        uint256 capPost = pair.committedSideCap(true);
        uint256 grossPost = uint256(post.totalBorrowed) + post.frontedYield;

        // the flagship invariant: after the fill, gross borrowed never exceeds the (freshly-shrunk) side cap
        assertLe(grossPost, capPost, "fill breached the two-bucket cap");
        // a fill can only shrink the lent order principal, never grow it
        assertLe(post.lentOrderTotal, pre.lentOrderTotal, "fill grew the lent order principal");
        // the fill only ever ADDS fronting (it advances grown yield; it never books negative front here)
        assertGe(post.frontedYield, pre.frontedYield, "fill reduced fronted amount");
    }
}
