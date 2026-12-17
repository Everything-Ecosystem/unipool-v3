// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    ExecBucket,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @title End-to-end proof of the BINARY lend-factor yield booking for limit orders: a limit order is admitted-lent
/// (opt-in `wantsLent`, first-come-first-served against the shared budget `lendFactorBps·pricingReserve/BPS`) → its
/// WHOLE input earns supplier yield and joins the side's borrow capacity; or non-lent → pure custody, no yield, no
/// capacity. Every order is ALL of one leg, but a bucket still MIXES lent (yield-leg) and non-lent (dead-leg) members,
/// so the per-leg reserved-output split (that pays each maker its VALUE share) stays live. `orderBalance` debits stay
/// PRINCIPAL-EXACT (custody tracks raw principal, growth is paid separately) through place/fill/cancel/collect.
contract UniPoolPairTwoLegYieldTest is Test {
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        // Mechanism suite: disable the swap spread guard (these tests do large >tolerance swaps to reach
        // fill/sweep/liquidation states). Guard behaviour is covered by UniPoolPairSwapSpreadGuard.t.sol.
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

    function _borrowToken0(uint128 amount) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + 6;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _repayToken0(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    /// @dev Set the token0 side's shared lend-budget factor directly (the factory is the caller gate).
    function _setLendFactor0(uint32 factorBps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, factorBps);
    }

    /// @dev Grow token0's supply index with REALIZED backing: borrow, warp a year, accrue, repay (the interest cash
    /// arrives with the repay, so yield legs can pay real / deliver at fill). No other op moves the spot.
    function _accrueRealizedYear() internal {
        LoanId loanId = _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0(loanId);
    }

    /// @dev MATERIAL realized accrual over `warpSecs`: crank the token0 borrow rate + limits, borrow a real chunk,
    /// warp, then repay so the index moves a visible fraction AND the interest cash is realized as surplus.
    function _accrueHeavyRealized(uint256 warpSecs) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setBorrowLimitBps(9000, pairs);
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 0,
                interestRateOptimalBps: 30_000,
                interestRateAddBps: 0
            }),
            tokens
        );
        LoanId loanId = _borrowToken0(150_000e18);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        _repayToken0(loanId);
    }

    /// @dev The fill-backing accounting identity on the token0 side (a filled order's output is physically backed at
    /// fill; the per-side floor the SwapFill fuzz enforces), asserted manually where this suite mutates yield-bearing
    /// fills.
    function _assertIdentity0() internal view {
        Ledger memory l = pair.ledger0();
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(true);
        // net `frontedYield` into the reserve term: a front is a phantom addition to `totalBorrowed` (advanced cash
        // the reserve is owed back), so the un-borrowed reserve backing shrinks by it.
        int128 fronted = IUniPoolPair(address(pair)).getFrontedYield(true);
        uint256 reserved = uint256(l.pricingReserve)
            .zeroFloorSub(uint256(l.totalBorrowed) + (fronted > 0 ? uint128(fronted) : 0)) + realizedFees
        + l.collateralBalance + l.orderBalance + l.fillClaimsOwed;
        assertGe(token0.balanceOf(address(pair)), reserved, "fill-backing identity violated on token0");
    }

    /* ───────────────── a LENT order earns the FULL supplier yield
    ───────────────── */

    /// @notice A lent (admitted) order books its WHOLE input as yield shares, adds no dead leg, and — after a
    /// realized-interest year — cancels for exactly `deposit·L` (the full supplier payout, paid real off the
    /// surplus).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentOrderEarnsFullSupplierYield() public {
        uint128 notional = 40_000e18;
        int24 tick = _spotTick() - 2;
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        uint256 orderId = _place(maker, true, notional, tick, true);
        assertTrue(IUniPoolPair(address(pair)).getOrder(orderId).isLent, "admitted lent: the binary full-yield flag");
        assertEq(
            pair.ledger0().totalSupplyShares - sharesBefore, notional, "lent: the WHOLE input books as yield shares"
        );
        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).orderFixedNorm, 0, "no dead leg on a lent order");

        _accrueRealizedYear();
        uint256 lIndex = pair.ledger0().supplyIndex;
        assertGt(lIndex, RAY, "the index grew over the warp");
        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(
            token0.balanceOf(maker) - balBefore,
            uint256(notional) * lIndex / RAY,
            "lent cancel pays deposit * L (the full supplier payout), to the wei"
        );
    }

    /* ───────────────── a NON-LENT order is pure custody (zero yield, no
    capacity) ───────────────── */

    /// @notice `wantsLent == false`: the order books ZERO shares (no yield, no dilution, no capacity), survives
    /// accrual unchanged, cancels for exactly the deposit, and its FILL/COLLECT path runs entirely on the dead leg
    /// (the zero-shares collect regression: the dead sub-pot is what makes an all-dead order collectable).
    function test_nonLentOrderPureCustody() public {
        uint128 notional = 40_000e18;
        int24 tick = _spotTick();

        // (a) placement books NO shares and adds NO capacity.
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        uint256 cancelId = _place(maker, true, notional, tick - 4, false);
        assertEq(pair.ledger0().totalSupplyShares, sharesBefore, "non-lent: no shares booked");
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), capBefore, "non-lent: no capacity added");
        Order memory o = IUniPoolPair(address(pair)).getOrder(cancelId);
        assertEq(o.inputShares, 0, "zero yield-leg shares");
        assertFalse(o.isLent, "frozen non-lent flag");

        // (b) a year of accrual earns the pure-custody order NOTHING: cancel returns exactly the deposit.
        _accrueRealizedYear();
        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(cancelId, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - balBefore, notional, "pure custody: exactly the deposit back, zero yield");

        // (c) fill + collect run on the NON-LENT sub-bucket: filledYieldValue stays 0; the dead sub-pot pays
        // the maker.
        uint256 fillId = _place(maker2, true, notional, tick, false);
        _swap(400_000e18, true);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true), 1, "non-lent wall fully filled");
        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, 0);
        assertEq(bkt.filledYieldValue, 0, "no yield value consumed on an all-dead wall");
        assertEq(bkt.potNorm, 0, "no cell pot on a plain wall");
        vm.prank(maker2);
        (uint256 collected, uint256 claimed) = pair.collectOrder(fillId, address(0));
        assertEq(claimed, 0, "real");
        assertEq(collected, bkt.outputOwed, "the all-dead order collects its whole pot (zero-shares regression)");
    }

    /* ───────────────── a MIXED bucket (lent + non-lent) collects per leg,
    value-exact (L == RAY) ───────────────── */

    /// @notice One LENT order (A, all-yield) and one NON-LENT order (B, all-dead) at the SAME tick land in the two
    /// sub-buckets (lent / non-lent). A full fill at L == RAY debits `orderBalance` by EXACTLY both principals,
    /// releases EXACTLY A's yield-leg shares, and books each maker's owed output as the WHOLE pot of its own
    /// sub-bucket, so each collects its VALUE share (A ≈ 3/4, B ≈ 1/4) — the per-sub-bucket split is what makes a
    /// mixed tick fair (a single shared shares-keyed split would pay the all-dead B nothing).
    function test_mixedBucketPerLegConservationExact() public {
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 nA = 30_000e18; // LENT → full yield leg
        uint128 nB = 10_000e18; // NON-LENT → full dead leg

        uint256 idA = _place(maker, true, nA, tick, true);
        uint256 idB = _place(maker2, true, nB, tick, false);
        assertTrue(IUniPoolPair(address(pair)).getOrder(idA).isLent, "A lent (all-yield)");
        assertFalse(IUniPoolPair(address(pair)).getOrder(idB).isLent, "B non-lent (all-dead)");

        // the fill + the ledger-delta asserts in ONE scope so `before`/`afterL` free before the pot/collect section
        // (keeps the frame shallow — legacy codegen).
        {
            Ledger memory before = pair.ledger0();
            _swap(400_000e18, true); // fully fills the wall (both sub-buckets) at L == RAY
            assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "lent sub-bucket fully filled");
            assertEq(
                IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true), 1, "non-lent sub-bucket fully filled"
            );
            Ledger memory afterL = pair.ledger0();
            // PRINCIPAL-EXACT custody debit: at L == RAY there is no growth, so both full principals
            // leave.
            assertEq(
                uint256(before.orderBalance) - afterL.orderBalance,
                uint256(nA) + nB,
                "orderBalance debited EXACTLY both principals"
            );
            // only A's yield-leg shares released; token0 is also the residual OUT side, whose mirror debits
            // reserveShares and totalSupplyShares EQUALLY — differencing the two isolates A's order-leg release.
            assertEq(
                (before.totalSupplyShares - afterL.totalSupplyShares)
                    - (uint256(before.reserveShares) - afterL.reserveShares),
                nA,
                "totalSupplyShares released EXACTLY A's yield-leg shares beyond the residual mirror"
            );
        }

        // the two sub-buckets: A's reserved pot lives in the LENT sub-bucket (yield-keyed), B's in the NON-LENT one
        // (dead-keyed); the side aggregate `fillClaimsOwed` sums both. Each pot is that maker's whole owed output.
        // Scoped so the two ExecBucket memory reads free before the collects (keeps the frame shallow — legacy
        // codegen).
        uint256 potA;
        uint256 potB;
        {
            ExecBucket memory bktL = pair.getExecBucket0AtVersion(tick, 0); // A's lent sub-bucket
            ExecBucket memory bktD = pair.getExecBucketDead0AtVersion(tick, 0); // B's non-lent sub-bucket
            potA = bktL.outputOwed;
            potB = bktD.outputOwed;
            assertApproxEqAbs(potA, uint256(nA).fullMulDiv(WAD, b), 2, "lent pot == A's output at B");
            assertEq(bktL.filledYieldValue, 0, "the lent sub-bucket keeps no value denominator");
            assertEq(
                bktL.yieldFillAcc,
                potA.fullMulDiv(ACC_SCALE, IUniPoolPair(address(pair)).getOrder(idA).inputShares),
                "lent yieldFillAcc == the reserved output per unit of registered weight, floored"
            );
            assertEq(bktL.potNorm, 0, "no cell pot in the lent sub-bucket");
            assertApproxEqAbs(potB, uint256(nB).fullMulDiv(WAD, b), 2, "non-lent pot == B's output at B");
            assertEq(bktD.potNorm, 0, "no cell pot in the non-lent sub-bucket");
        }
        assertEq(
            pair.ledger1().fillClaimsOwed, potA + potB, "fillClaimsOwed == both sub-bucket pots (reserved once each)"
        );

        // each maker collects the whole pot of its OWN sub-bucket, exact, real, drained to zero: A ≈ pot·30k/40k
        // (3/4), B ≈ pot·10k/40k (1/4) — the same value shares a single shared pot would produce, now cleanly per
        // bucket.
        vm.prank(maker);
        (uint256 collA, uint256 clA) = pair.collectOrder(idA, address(0));
        vm.prank(maker2);
        (uint256 collB, uint256 clB) = pair.collectOrder(idB, address(0));
        assertEq(clA, 0, "A real");
        assertEq(clB, 0, "B real");
        assertEq(collA, potA, "A collects the whole lent-bucket pot (its 3/4 value share)");
        assertEq(collB, potB, "B collects the whole non-lent-bucket pot (its 1/4 value share)");
        assertApproxEqAbs(uint256(collA) + collB, uint256(nA + nB).fullMulDiv(WAD, b), 2, "the two pots conserve");
        assertApproxEqAbs(pair.ledger1().fillClaimsOwed, 0, 2, "reservation fully released");
        _assertIdentity0();
    }

    /* ───────────────── NON-LENT-FIRST fill priority
    ───────────────── */

    /// @notice non-lent-first: a fill SMALLER than the non-lent depth consumes ONLY the NON-LENT sub-bucket — the
    /// LENT order at the same tick stays fully resting (its version untouched, nothing to collect), so a lent maker is
    /// never filled out of a non-lent maker's escrow.
    function test_fillConsumesNonLentBeforeLent() public {
        int24 tick = _spotTick();
        uint256 lentId = _place(maker, true, 100_000e18, tick, true); // lent → yield sub-bucket
        uint256 deadId = _place(maker2, true, 3_000_000e18, tick, false); // non-lent → dead sub-bucket (deep)

        // a swap that reaches B but whose flow is well UNDER the deep non-lent depth ⇒ non-lent-first fills only the
        // dead order (partial), never spilling into the lent one.
        _swap(400_000e18, true);

        // the LENT sub-bucket is UNTOUCHED (no version bump, full resting) — nothing to collect on it.
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 0, "lent sub-bucket untouched (non-lent-first)"
        );
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(lentId, address(0));

        // the NON-LENT order filled FIRST (its collect pays real; deadId is maker2's only order, index 0).
        vm.prank(maker2);
        (uint256 collected, uint256 claimed) = pair.collectOrder(deadId, address(0));
        assertGt(collected, 0, "the non-lent order filled FIRST");
        assertEq(claimed, 0, "real");
    }

    /* ───────────────── fill AFTER accrual: growth delivered from surplus, debit
    stays principal ───────────────── */

    /// @notice A lent order's fill delivers `yieldShares·L` (more than the deposit) to the taker while `orderBalance`
    /// is debited by EXACTLY the raw principal — the growth is paid from the side's REALIZED surplus
    /// ({Pass.surplusBudget}), never smeared into custody — and the per-side identity holds to the wei.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillAfterAccrualDeliversGrowthFromSurplusPrincipalExact() public {
        uint128 notional = 50_000e18;
        int24 tick = _spotTick();
        _place(maker, true, notional, tick, true); // LENT: the whole input is the yield leg

        _accrueRealizedYear(); // grow L with REALIZED cash backing (the surplus that funds the growth)
        uint256 lIndex = pair.ledger0().supplyIndex;
        uint256 expectedDepth = uint256(notional) * lIndex / RAY; // all-yield ⇒ grown by L, no dead component
        assertGt(expectedDepth, notional, "the yield leg grew the wall's depth");

        Ledger memory before = pair.ledger0();
        _swap(400_000e18, true); // fully fills (flow far exceeds the wall)
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "wall fully filled");
        Ledger memory afterL = pair.ledger0();

        // the delivered maker input == the grown yield depth, yet the custody debit is the RAW principal only — the
        // growth was funded by the realized surplus.
        assertEq(
            uint256(before.orderBalance) - afterL.orderBalance,
            notional,
            "orderBalance debited the RAW principal only (growth paid from surplus)"
        );
        ExecBucket memory bkt = pair.getExecBucket0AtVersion(tick, 0);
        assertEq(bkt.potNorm, 0, "no cell pot on a fully-lent wall");
        // the reserved pot values the grown yield depth at B (floor dust only).
        assertApproxEqAbs(
            bkt.outputOwed,
            expectedDepth.fullMulDiv(WAD, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID)),
            2,
            "the pot values the grown yield leg at B"
        );
        _assertIdentity0(); // the surplus funded the growth: the identity floor holds to the wei
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillFrontsUnrealizedGrowthWhenSurplusExhausted() public {
        uint128 notional = 50_000e18;
        int24 tick = _spotTick();
        uint256 orderId = _place(maker, true, notional, tick, true);

        _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        uint256 lIndex = pair.ledger0().supplyIndex;
        assertGt(uint256(notional) * lIndex / RAY, notional, "the yield leg grew past its raw principal");

        uint256 availOrder = IUniPoolPair(address(pair)).getAvailableOrderEscrow(true);
        assertGt(availOrder, 0, "low utilization leaves most of the wall fillable");
        assertLt(availOrder, notional, "standing debt keeps a pro-rata slice of the lent escrow attributed");

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, true, address(0));
        vm.revertToState(snap);
        assertGt(cancelled, notional, "regime: the cash cancel pays the whole grown wall");

        Ledger memory before = pair.ledger0();
        int128 frontedBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        _swap(400_000e18, true);
        Ledger memory afterL = pair.ledger0();

        assertEq(uint256(before.orderBalance) - afterL.orderBalance, notional, "the whole wall filled, as its cancel");
        assertGt(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            frontedBefore,
            "the unrealized growth was fronted (not smeared/capped)"
        );
        _assertIdentity0();
    }

    /// @notice `quoteAmountOut` must NOT revert and must match `swap` to the wei across a fill that FRONTS — the
    /// front
    /// extends the wall-cap past `escrowBudget`, and the quote twin must consume the pass budgets identically (a plain
    /// `escrowBudget -= filledInput` in the quote would underflow).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillFrontQuoteMatchesExec() public {
        uint128 notional = 100_000e18;
        int24 tick = _spotTick();
        _place(maker, true, notional, tick, true); // LENT: grows past its raw custody ⇒ the fill fronts
        _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        uint128 amountIn = 400_000e18;
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn); // must NOT revert (the
        // quote
        // twin must not underflow on a fronting fill) and must match exec
        uint256 actualOut = _swap(amountIn, true);
        assertEq(uint256(quotedOut), actualOut, "quoteAmountOut == swap output across a fronting fill");
        assertGt(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            0,
            "the fill actually fronted (the front path is exercised)"
        );
    }

    /* ───────────────── ALL-OR-NOTHING admission: revert when the budget can't
    fit the full amount ───────────────── */

    /// @notice The shared per-token budget `lendFactorBps·pricingReserve/BPS` admits lent orders FIRST-COME: a lent
    /// order that fits is admitted (adds `lendBorrowBps` of its input to capacity); an opt-in that would exceed the
    /// remaining budget REVERTS {UniPoolPairLendBudgetExhausted} (all-or-nothing — no silent non-lent placement); a
    /// later smaller order that still fits the remainder is admitted.
    function test_fcfsAdmissionRevertsWhenBudgetExhausted() public {
        // budget = factorBps·pricingReserve/BPS; pricingReserve0 == 2_000_000e18 ⇒ factorBps 500 gives a 100k
        // budget.
        _setLendFactor0(500);
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);

        uint256 id1 = _place(maker, true, 80_000e18, _spotTick() - 2, true);
        assertTrue(IUniPoolPair(address(pair)).getOrder(id1).isLent, "first lent order admitted (80k <= 100k budget)");
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true),
            capBefore + 72_000e18,
            "an admitted lent order adds lendBorrowBps of its input to capacity"
        );

        uint256 cap1 = IUniPoolPair(address(pair)).getSideCap(true);
        int24 overTick = _spotTick() - 3;
        token0.mint(maker2, 40_000e18);
        vm.startPrank(maker2);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.placeOrderTracked(true, overTick, 40_000e18, true, address(0)); // 80k + 40k = 120k > 100k budget
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), cap1, "the reverted order added NO capacity");

        uint256 id3 = _place(maker, true, 15_000e18, _spotTick() - 4, true); // 80k + 15k = 95k <= 100k budget
        assertTrue(
            IUniPoolPair(address(pair)).getOrder(id3).isLent,
            "a lent order within the REMAINING budget is admitted (FCFS)"
        );
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true),
            cap1 + 13_500e18,
            "the fitting lent order adds lendBorrowBps of its input"
        );
    }

    /* ───────────── the yield pot must not blend output across supply-index epochs
    ───────────── */

    /// @notice A partially-filled live bucket must not let an EARLY maker (filled at a LOW index) skim a LATER maker's
    /// fill output after the input-side `supplyIndex` grows and the later maker joins the same bucket. The yield-leg
    /// pot is settled per fill-time VALUE (per-order reward-debt snapshot), so a maker collects exactly the value its
    /// own input generated — the cross-epoch blend that let an old maker average away part of a new maker's output is
    /// gone.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_crossEpochYieldPotDoesNotBlendAcrossSupplyIndex() public {
        _setLendFactor0(100_000); // roomy budget: both epochs' LENT (all-yield) orders admitted despite reserve moves
        int24 tick = _spotTick() - 2;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);

        uint128 attackerInput = 800_000e18;
        uint128 victimInput = 400_000e18;

        // (1) the attacker rests below spot at the low index L1.
        uint256 attackerId = _place(maker, true, attackerInput, tick);

        // (2) a falling swap PARTIALLY fills the attacker's wall — the bucket stays live at version 0.
        _swap(200_000e18, true);
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 0, "epoch-1 fill is partial: bucket still live"
        );
        ExecBucket memory afterFirst = pair.getExecBucket0AtVersion(tick, 0);
        assertGt(afterFirst.outputOwed, 0, "epoch-1 output reserved into the pot");
        assertGt(
            ExecMath._bucketResting(afterFirst.orderNormShares, afterFirst.remainingFactor),
            0,
            "attacker still has resting shares (bucket not mass-consumed)"
        );

        // (3) the input-side index advances materially (a high-rate borrow, a year, then repay: the realized surplus
        // funds the delivered growth of the attacker's remainder at the higher index).
        uint256 lLow = pair.ledger0().supplyIndex;
        _accrueHeavyRealized(5 * 365 days);
        uint256 lHigh = pair.ledger0().supplyIndex;
        assertGt(lHigh, (lLow * 105) / 100, "input-side supplyIndex advanced materially between the two epochs");

        // (4) restore spot strictly above B(tick) so a fresh maker may join the SAME resting bucket.
        _swap(1_500_000e18, false);
        assertGt(pair.spotWad(), b, "spot restored above the wall so the tick is placeable again");

        // (5) the victim joins the SAME live bucket at the grown index L2 (same version == same output epoch).
        uint256 victimId = _place(maker2, true, victimInput, tick);
        assertEq(
            IUniPoolPair(address(pair)).getOrder(victimId).bucketVersion,
            IUniPoolPair(address(pair)).getOrder(attackerId).bucketVersion,
            "victim joined the attacker's live bucket (shared pot)"
        );

        // (6) a second falling swap consumes the bucket at the HIGH index L2.
        _swap(3_000_000e18, true);

        // the victim's fill-time value: it placed AND filled entirely at L2 with no growth in between, so its filled
        // input value is exactly `filledShares · L2` — its fair output is that valued at B, fee-free.
        uint256 victimFilled = _filledYieldValue(victimId, tick);
        assertGt(victimFilled, 0, "victim was filled in epoch 2");
        uint256 victimFair = victimFilled.fullMulDiv(WAD, b);

        uint256 pot = pair.getExecBucket0AtVersion(tick, 0).outputOwed;

        // (7) both collect — the VICTIM first, so its payout cannot be a mere conservation residual after the
        // attacker.
        vm.prank(maker2);
        (uint256 victimCollected,) = pair.collectOrder(victimId, address(0));
        vm.prank(maker);
        (uint256 attackerCollected,) = pair.collectOrder(attackerId, address(0));

        // the victim collects its full fill-time value; it is not underpaid by the attacker's stale
        // low-index shares blended into the shared pot (a blended average would leave it short by
        // many orders of magnitude more than the sub-wei settlement dust the fixed split leaves).
        assertApproxEqAbs(victimCollected, victimFair, 1e9, "victim collects its full fill-time value (no blend)");
        // conservation: the pot splits between the two makers with no leak.
        assertApproxEqAbs(uint256(attackerCollected) + victimCollected, pot, 8, "pot conserved across both collects");
        _assertIdentity0();
    }

    /// @notice The fill-time-value fairness invariant across a randomized index move + victim size: the later maker
    /// (placed at the HIGH index, filled entirely there) always collects exactly its own fill-time value valued at B,
    /// never the cross-epoch blended average — and the pot conserves across both collects. Without per-fill valuation
    /// the victim was underpaid by the interest that accrued between the two epochs; keyed by value it is exact to
    /// settlement dust for every input.
    /// forge-config: default.fuzz.runs = 32
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_crossEpochYieldPotFairAcrossIndexMove(uint128 victimInput, uint256 warpSecs) public {
        victimInput = uint128(bound(victimInput, 50_000e18, 700_000e18));
        warpSecs = bound(warpSecs, 365 days, 5 * 365 days);

        _setLendFactor0(100_000);
        int24 tick = _spotTick() - 2;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);

        uint256 attackerId = _place(maker, true, 800_000e18, tick);
        _swap(200_000e18, true);
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 0, "epoch-1 partial fill leaves the bucket live"
        );

        _accrueHeavyRealized(warpSecs);
        _swap(1_500_000e18, false);
        assertGt(pair.spotWad(), b, "spot restored above the wall");

        uint256 victimId = _place(maker2, true, victimInput, tick);
        _swap(3_000_000e18, true);

        uint256 victimFilled = _filledYieldValue(victimId, tick);
        assertGt(victimFilled, 0, "victim was filled at the high index");
        uint256 victimFair = victimFilled.fullMulDiv(WAD, b);
        uint256 pot = pair.getExecBucket0AtVersion(tick, 0).outputOwed;

        // the VICTIM collects FIRST, so its payout cannot be a mere conservation residual after the attacker.
        vm.prank(maker2);
        (uint256 victimCollected,) = pair.collectOrder(victimId, address(0));
        vm.prank(maker);
        (uint256 attackerCollected,) = pair.collectOrder(attackerId, address(0));

        assertApproxEqAbs(victimCollected, victimFair, 1e9, "victim collects exactly its own fill-time value");
        assertApproxEqAbs(uint256(attackerCollected) + victimCollected, pot, 64, "pot conserved across both collects");
        _assertIdentity0();
    }

    /// @dev The maker's filled YIELD-LEG value valued at the CURRENT input index: `filledShares · L` where
    /// `filledShares` is `inputShares − objectResting` (a bucket-version mismatch ⇒ 100% filled). VALID AS A
    /// FILL-TIME oracle ONLY for a maker whose fills all happened at the current index — i.e. a SINGLE-EPOCH maker
    /// that placed, filled and is read with no supply-index move in between (the victim: placed + filled at L2, loan
    /// already repaid so nothing accrues before collect). For a maker filled across MULTIPLE epochs this over-values
    /// the early-epoch shares and must not be used.
    function _filledYieldValue(uint256 orderId, int24 tick) internal view returns (uint256 value_) {
        Order memory o = IUniPoolPair(address(pair)).getOrder(orderId);
        uint256 filledShares;
        if (o.bucketVersion != IUniPoolPair(address(pair)).getExecTickVersion(tick, o.inputIsToken0)) {
            filledShares = o.inputShares;
        } else {
            ExecBucket memory bkt = pair.getExecBucket0AtVersion(tick, o.bucketVersion);
            filledShares = o.inputShares
                - ExecMath._memberResting(o.inputShares, o.entryFactor, bkt.scale - o.entryScale, bkt.remainingFactor);
        }
        value_ = filledShares * pair.ledger0().supplyIndex / RAY;
    }

    /* ───────────────── the burn interest leg still excludes the FULL order
    escrow ───────────────── */

    /// @notice The burn's surplus gates reserve the FULL `orderBalance` — binary booking did not shrink the custody
    /// exclusion: an LP burn right after placement pays out no maker escrow, and the maker still cancels for the full
    /// deposit.
    function test_burnInterestLegStillExcludesOrderEscrow() public {
        uint128 notional = 80_000e18;
        uint256 orderId = _place(maker, true, notional, _spotTick() - 2, true);

        uint256 lpBurn = lpOf(address(pair)).totalSupply() / 20;
        vm.startPrank(lp);
        pair.burn(lpBurn, lp);
        vm.stopPrank();

        assertGe(
            token0.balanceOf(address(pair)),
            uint256(pair.ledger0().pricingReserve) + pair.ledger0().orderBalance,
            "the burn left the FULL order escrow in custody"
        );
        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - balBefore, notional, "maker recovers the full deposit after the burn");
    }

    /* ───────────────── a sub-share fill cannot orphan reserved maker output
    ───────────────── */

    /// @dev The lpFee "flow-less nudge" geometry ({UniPoolPairSwapFill}'s recipe): for a falling swap of `amountIn`,
    /// the tick whose B lies in (realLanding, netLanding] — the fill loop's NET budget lands SHORT of it (no fill),
    /// then the retained lpFee pushes the committed spot past it, leaving it TRAVERSED-WITHOUT-FILL (a fresh stale
    /// wall whose bucket has never filled).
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
        assertLt(bGap, netLandWad, "gap B below the net-only landing (the net budget cannot reach it)");
        assertGe(bGap, realLandWad, "gap B at-or-above the real landing (the lpFee push traverses it)");
        assertLt(gapTick, _spotTick(), "gap tick below spot (legal resting placement)");
    }

    /// @notice A 1-wei stale-wall harvest at a grown index (`toShares(1, L > RAY) == 0`) reserves output the
    /// floored `yieldFillAcc` advance registers per unit of registered weight, but the sole maker's floored draw of
    /// it lands at zero: the wei stays reserved in `outputOwed`/`fillClaimsOwed` and is released as ownerless
    /// surplus at the maker's exit, never drawn by anyone. The share release moves in exact lockstep with the
    /// factor-derived consumption.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_subShareStaleFillReservedOutputGoesToTheSurplusAtTheExit() public {
        _accrueRealizedYear();
        assertGt(pair.ledger0().supplyIndex, RAY, "the index grew: a 1-wei fill converts to zero floored shares");

        uint128 nudgeIn = 200_000e18;
        int24 gapTick = _lpFeeGapTickFalling(nudgeIn);
        uint128 notional = 40_000e18;
        uint256 orderId = _place(maker, true, notional, gapTick, true);

        _swap(nudgeIn, true);
        assertLt(
            pair.spotWad(),
            TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID),
            "the nudge traversed the wall (stale)"
        );
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(gapTick, true).outputOwed, 0, "the nudge did not fill the wall"
        );
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(gapTick, true).remainingFactor,
            RAY,
            "wall fully resting after the traversal"
        );

        uint256 shares0BeforeDust = pair.ledger0().totalSupplyShares;
        (uint256 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, 3);
        uint256 dustOut = _swap(3, true);
        assertEq(dustOut, quotedOut, "quote == exec on the sub-share harvest");
        assertGt(dustOut, 0, "the dust harvest filled maker input");
        assertLe(dustOut, 4, "a few wei of it");

        ExecBucket memory afterDust = IUniPoolPair(address(pair)).getExecBucket(gapTick, true);
        assertGt(afterDust.outputOwed, 0, "the fill reserved the maker output");
        assertGt(afterDust.yieldFillAcc, 0, "every reserved wei advanced the accumulator");
        assertEq(
            shares0BeforeDust - pair.ledger0().totalSupplyShares,
            ExecMath._bucketResting(afterDust.orderNormShares, RAY)
                - ExecMath._bucketResting(afterDust.orderNormShares, afterDust.remainingFactor),
            "the share release moves in lockstep with the factor-derived consumption"
        );

        uint256 makerT1Before = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(collected, 0, "the sole maker's floored draw of a 1-wei fill is nothing");
        assertEq(claimed, 0, "paid real, no defensive claim");
        assertEq(token1.balanceOf(maker), makerT1Before, "no output paid");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(gapTick, true).outputOwed,
            afterDust.outputOwed,
            "the reserved wei stays in the pot"
        );
        assertEq(pair.ledger1().fillClaimsOwed, afterDust.outputOwed, "the reservation stays on the output side");

        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertApproxEqAbs(cancelled, notional - dustOut, 4, "maker recovers the unfilled deposit (stale, no cooldown)");
        assertEq(token0.balanceOf(maker) - balBefore, cancelled, "the cancel paid real");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(gapTick, true).outputOwed,
            0,
            "the last exit released the reserved wei as surplus"
        );
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the fill-backed reservation dropped on the output side");
    }

    function _cancel(address who, uint256 id) internal returns (uint256 paid) {
        vm.prank(who);
        paid = pair.cancelOrder(id, 0, false, address(0));
    }

    function _openLiquidatableToken0Loan(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (LoanId loanId)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: who, to: who, callbackData: "" });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _buyToken0Out(uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_nonLentOrderRecoversFullPrincipalThroughRealDefault_whileLentFillFronted() public {
        address V = maker2;

        _place(maker, true, 50_000e18, _spotTick() - 2, true); // A: LENT, better-priced
        int24 vTick = _spotTick() - 400; // V: NON-LENT, much deeper (never crossed)
        uint256 vId = _place(V, true, 40_000e18, vTick, false);

        _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        _swap(200_000e18, true);
        assertGt(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            0,
            "A's lent fill fronted its unrealized growth from the reserve"
        );
        assertEq(
            uint256(pair.ledger0().orderBalance) - pair.ledger0().lentOrderTotal,
            40_000e18,
            "V's principal is exactly the non-lent floor (A's attributed remainder stays lent, resting)"
        );
        assertGe(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            40_000e18,
            "V's non-lent floor fully available after A's fronting fill"
        );

        _openLiquidatableToken0Loan(borrower, 5000e18, 2);
        uint128 reserveBefore = pair.ledger0().pricingReserve;

        _buyToken0Out(400_000e18);
        vm.warp(vm.getBlockTimestamp() + 5 * 365 days);
        pair.updateState();

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertGt(res.totalAmount0, 0, "a REAL liquidation happened: token0 debt was written off");
        assertEq(pair.ledger0().totalBorrowed, 0, "all token0 debt cleared by the liquidation");
        assertLt(pair.ledger0().pricingReserve, reserveBefore, "the junior LP reserve absorbed the realized loss");

        assertEq(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            0,
            "the live front was written off at the terminal (junior loss)"
        );
        assertEq(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            pair.ledger0().orderBalance,
            "zero debt after the default: nothing attributed, the whole escrow is available"
        );
        assertGe(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            40_000e18,
            "V's non-lent floor untouched by the default"
        );

        uint256 vBefore = token0.balanceOf(V);
        uint256 vPaid = _cancel(V, vId);
        assertEq(vPaid, 40_000e18, "V cancels for its FULL non-lent principal after the default");
        assertEq(token0.balanceOf(V) - vBefore, 40_000e18, "paid real");
    }
}
