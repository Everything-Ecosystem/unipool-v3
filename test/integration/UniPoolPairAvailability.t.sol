// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderFilledData,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @title End-to-end proof of AVAILABILITY-GATED EXECUTION (the sweep's
/// order/TP delivery gates), the full/partial/zero cancel re-anchor, and the `residualOut == 0` swap escape at full
/// spill —
/// built around THE BLOCKED-EXECUTION SCENARIO (locked arithmetic, mirrored 1:1 in 18-dec
/// units): reserve 1000 USDT + maker order 500 USDT at f_o = 50% ⇒ sideCap 1250 at borrowLimit 100%; borrow 1250
/// (spill 250 == f_o·orderBalance); a taker brings the other token against the wall ⇒ availOrderEscrow == 500 −
/// min(250, 250) == 250, so HALF the wall fills — the dead leg + unlent part stays deliverable BY CONSTRUCTION while
/// the LENT fraction cannot be delivered; the cancel pays exactly the 250 available (partial re-anchor) and 0 more;
/// after a repay frees liquidity the SAME wall fills at its exact B (stale-priority seniority intact).
/// GEOMETRY: a fresh 1000/500 pair (spot = 2 RAY — the big suites' shape scaled 2000×); the wall is made STALE by a
/// zero-fill lpFee traversal (the SwapFill gap-tick mechanism) BEFORE the borrows, because at full spill an in-path
/// wall is unreachable (the positioning curve segment is itself a blocked reserve delivery) — only the stale branch
/// (fill at B, off-curve) can execute, which is exactly what the `residualOut == 0` escape keeps alive.
///
/// FIXTURE SHARING: the setup + helpers live in the abstract {UniPoolPairAvailabilityFixture} below so the
/// terminal-insolvency-freeze regression suite ({UniPoolPairLiquidationCascadeTest}) can warp the SAME verbatim
/// scenario into its defaulted-spill regime without duplicating the geometry (the MockERC20/Ledger cross-import idiom).
abstract contract UniPoolPairAvailabilityFixture is Test {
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
    UniPoolPairFillHarness internal pair;

    // the spill ladder's loan stack, repaid LIFO.
    LoanId[] internal loans;
    // how many of those rungs actually reached the LENT-collateral state. `lendCollateral` is a second call that
    // may refuse (all-or-nothing budget, parked liquidation), so a driver that asks for lent loans must be able
    // to prove it got some instead of silently degrading into an all-custody run.
    uint256 internal lentCollateralAdmissions;

    struct Fill {
        int24 tick;
        uint256 version;
        bool inputIsToken0;
        uint256 filledInput;
        uint256 filledOutput;
        uint256 priceB;
    }

    function setUp() public virtual {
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
        // THE NUMBERS: reserve 1000 "USDT" (token0) against 500 of the other token (spot = 2 RAY).
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp, unguardedPairCreationConfig()
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        // Mechanism suite: disable the swap spread guard (these tests do large >tolerance swaps to reach
        // fill/sweep/liquidation states). Guard behaviour is covered by UniPoolPairSwapSpreadGuard.t.sol.
        IUniPoolPair[] memory _tolOff = new IUniPoolPair[](1);
        _tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _tolOff);
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick) internal returns (uint256 id) {
        return _place(who, inputIsToken0, inputAmount, tick, true);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick, bool wantsLent)
        internal
        returns (uint256 id)
    {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, wantsLent, address(0));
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

    /// @dev One best-effort token0 borrow chunk of the ladder (token1 collateral, generous margin funding).
    function _tryBorrowToken0(uint128 amount, int16 margin) internal {
        _tryBorrowToken0(amount, margin, false);
    }

    /// @dev `collateralLent` opts the new loan's collateral into the shared lend budget AFTER the borrow —
    /// {IUniPoolPairCore.borrow} admits pure custody and never converts. The opt-in is its own try/catch: the
    /// budget is all-or-nothing and can be full by the time the ladder gets here, and a refused opt-in must
    /// leave a live NON-LENT loan behind rather than dropping the whole rung.
    function _tryBorrowToken0(uint128 amount, int16 margin, bool collateralLent) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loans.push(id);
            if (collateralLent) {
                try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lbBatch2) {
                    LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                    lentCollateralAdmissions++;
                } catch { }
            }
        } catch { } // an individual tick/range cap miss is fine — the ladder moves on
        vm.stopPrank();
    }

    /// @dev Fully repay the whole ladder, LIFO (frees the spill; skips anything liquidated).
    function _repayAll() internal {
        for (uint256 j = loans.length; j > 0; j--) {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[j - 1]);
            if (loan.owner == address(0)) continue;
            uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
            uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
            token0.mint(borrower, amountToRepay + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: loans[j - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
    }

    /// @dev The waterfall-restated fill-payout backing identity on the token0 side (reserve term zeroFloorSub'd,
    /// escrow terms spill-netted against the FULL pools; see the SwapFill suite's restatement note).
    function _assertIdentity0() internal view {
        Ledger memory l = pair.ledger0();
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(true);
        uint256 escrowSpill = uint256(l.totalBorrowed).zeroFloorSub(l.pricingReserve);
        uint256 reserved = uint256(l.pricingReserve).zeroFloorSub(l.totalBorrowed) + realizedFees
            + uint256(l.orderBalance).zeroFloorSub(escrowSpill)
            + uint256(l.collateralBalance).zeroFloorSub(escrowSpill.zeroFloorSub(l.orderBalance)) + l.fillClaimsOwed;
        assertGe(token0.balanceOf(address(pair)), reserved, "fill-payout backing identity violated on token0");
    }

    function _assertWedgeBoth() internal view {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertGe((uint256(l0.reserveShares) * l0.supplyIndex) / RAY + 64, l0.pricingReserve, "WEDGE inverted on token0");
        assertGe((uint256(l1.reserveShares) * l1.supplyIndex) / RAY + 64, l1.pricingReserve, "WEDGE inverted on token1");
    }

    /* ───────────────────────────── THE SCENARIO FIXTURE
    ───────────────────────────── */

    /// @dev THE SETUP: reserve ~1000 + order 500 at f_o = 50% ⇒ cap = reserve + 250 at borrowLimit
    /// 100%; borrow EXACTLY to the cap ⇒ spill == 250 == f_o·orderBalance, availOrderEscrow == 250, and the pair
    /// physically holds EXACTLY those 250 on the token0 side. The wall is made ε-STALE first (a zero-fill lpFee
    /// traversal) so it stays executable at full spill through the stale branch + the residualOut == 0 escape.
    function _scenarioSetup() internal returns (uint256 orderId, int24 gapTick, uint256 b) {
        // (1) borrowLimit 100% — the scenario's number, EXACT. The factory passthrough caps at 99.99%, so drive the
        // pair's own factory-gated setter directly (the pair is the authority; the bound is a factory policy).
        // lendBorrowBps 100% pins the full-lent capacity the scenario's arithmetic is built on (the
        // two-bucket lend/borrow capacity haircut has its own dedicated suite, UniPoolPairLendBorrowCap.t.sol).
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        vm.prank(address(factory));
        pair.setLendBorrowBps(10_000);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs); // the factory maxima: roomy per-tick caps

        // (2) find a falling gap tick (B between the net-only and real landings of a calibrated nudge) and
        // traverse it with ZERO fill — the SwapFill lpFee-nudge mechanism, scaled to this pool.
        uint128 nudge;
        bool found;
        uint128[5] memory candidates = [uint128(60e18), 80e18, 100e18, 130e18, 160e18];
        for (uint256 i = 0; i < 5 && !found; i++) {
            uint256 netLand = pair.netOnlyLandedWad(true, candidates[i]);
            uint256 realLand;
            {
                uint256 snap = vm.snapshotState();
                _swap(candidates[i], true);
                realLand = pair.spotWad();
                vm.revertToState(snap);
            }
            int24 t = TickMath._calcTickAtPrice(realLand, TickMath.Rounding.Up, OnePercentGrid.GRID); // smallest tick
            // with B >= realLand
            if (TickMath._calcPriceAtTick(t, OnePercentGrid.GRID) < netLand && t < _spotTick()) {
                (nudge, gapTick, found) = (candidates[i], t, true);
            }
        }
        assertTrue(found, "a nudge size with a tick inside the lpFee gap exists (geometry pin)");
        b = TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID);

        // (3) the maker's 500 USDT escrow at the gap tick, booked BINARY as a 250 LENT order (the yield/capacity leg
        // — occupies the shared budget, spills at full utilization) + a 250 NON-LENT order (the dead leg — pure
        // custody, always deliverable), then the nudge traverses the tick WITHOUT fill ⇒ both rest STALE. This
        // reproduces the scenario's f_o=50% ledger state (orderBalance 500, lentOrderTotal 250, availOrderEscrow 250)
        // under the binary lend-factor. `orderId` is the LENT order.
        orderId = _place(maker, true, 250e18, gapTick, true);
        _place(maker, true, 250e18, gapTick, false);
        vm.recordLogs();
        _swap(nudge, true);
        assertEq(_decodeFills().length, 0, "the wall was traversed WITHOUT fill (net landed short of B)");
        assertLe(pair.spotWad(), b, "the lpFee push left the wall STALE (spot at-or-below B)");

        // (4) converge the anti-MEV virtual reserves (no loans open ⇒ nothing accrues).
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);

        // (5) THE CAPACITY ARITHMETIC: cap == reserve (100% limit) + 250 (50% of the 500 order) — the
        // 1000 + 250 == 1250 shape on the live post-nudge reserve.
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        assertEq(
            cap, uint256(pair.ledger0().pricingReserve) + 250e18, "sideCap == reserve + f_o*order (1000 + 250 == 1250)"
        );

        // (6) BORROW EXACTLY TO THE CAP: a small-chunk ladder at consecutive near-spot ticks (the Capacity
        // fixture's proven geometry scaled to this pool — the per-tick cap is ~20x a tick's ~0.4% liquidity, so
        // chunks must stay well under ~65; the escrow term is what admits the last 250).
        for (uint256 j = 0; j < 90; j++) {
            uint256 remaining = cap - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 30e18 ? remaining : 30e18), int16(int256(6 + j / 2)));
        }
        Ledger memory l0 = pair.ledger0();
        assertEq(l0.totalBorrowed, cap, "borrowed EXACTLY the escrow-extended cap (borrow 1250)");
        assertEq(uint256(l0.totalBorrowed) - l0.pricingReserve, 250e18, "spill == f_o*orderBalance == 250, exactly");
        assertEq(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            250e18,
            "availOrderEscrow == 500 - min(250, 250) == 250 (the dead leg + unlent part)"
        );
        assertEq(token0.balanceOf(address(pair)), 250e18, "the pair physically holds EXACTLY the available escrow");
        _assertIdentity0();
    }

    function _sharesForPrincipal(address who, bool isToken0, uint256 principal)
        internal
        view
        returns (uint128 shares_)
    {
        (uint128 raw, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(who, isToken0);
        shares_ = principal >= raw ? held : uint128((principal * held + raw - 1) / raw);
    }
}

