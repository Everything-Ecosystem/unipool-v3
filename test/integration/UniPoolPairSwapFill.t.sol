// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    ExecBucket,
    LiquidationResult,
    LoanData,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    OrderFilledData,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { CUT_FRACTION_SCALE, PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "../harness/UniPoolPairFillHarness.t.sol";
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
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { FillHarnessBook } from "./UniPoolPairFillHarnessBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

struct CutDriftBudget {
    uint256 below;
    uint256 above;
    uint24 feePips;
    uint64 borrows;
    uint64 repays;
    uint64 passes;
    uint64 accruals;
}

abstract contract InterestCutDriftOracle is Test {
    uint256 internal constant CUT_DRIFT_WEI = RAY * PIPS;
    uint256 internal constant CUT_DRIFT_CARRY_UNIT = CUT_DRIFT_WEI / CUT_FRACTION_SCALE;

    CutDriftBudget[2] internal cutDrift;
    bool internal cutDriftOn;
    uint256 internal cutDriftClosedSides;

    function _cutDriftPair() internal view virtual returns (UniPoolPairFillHarness pair_);

    function _cutDriftStart() internal {
        cutDriftOn = true;
        _cutDriftStartSide(true);
        _cutDriftStartSide(false);
    }

    function _cutDriftFold(Vm.Log[] memory logs) internal {
        if (!cutDriftOn) return;
        address emitter = address(_cutDriftPair());
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter || logs[i].topics.length == 0) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.Loan.selector) {
                _cutDriftOnBorrow(abi.decode(logs[i].data, (LoanData)));
            } else if (topic == IUniPoolPairCore.LoanRepaid.selector) {
                _cutDriftOnRepay(_cutDriftRepaidSide(logs, i));
            } else if (topic == IUniPoolPairCore.LiquidationCommitted.selector) {
                _cutDriftOnPass(logs[i].topics[1] != bytes32(0));
            } else if (topic == IUniPoolPairCore.AccrualSync.selector) {
                _cutDriftOnAccrual(cutDrift[0]);
                _cutDriftOnAccrual(cutDrift[1]);
            }
        }
    }

    function _cutDriftCheck(string memory where) internal {
        assertTrue(cutDriftOn, "cut drift: the oracle runs from a started state");
        _cutDriftCheckSide(true, where);
        _cutDriftCheckSide(false, where);
    }

    function _cutDriftExcess(Ledger memory l) internal pure returns (int256 excess_) {
        uint256 debtWhole = FixedPointMathLib.fullMulDiv(l.scaledBorrow, l.interestMultiplier, RAY);
        uint256 debtPart = mulmod(l.scaledBorrow, l.interestMultiplier, RAY);
        int256 exact = int256(uint256(l.protocolInterestFeePips) * RAY) * (int256(debtWhole) - int256(l.totalBorrowed))
            + int256(uint256(l.protocolInterestFeePips) * debtPart);
        excess_ = int256(uint256(l.unrealizedInterestCut) * CUT_DRIFT_WEI)
            + int256(uint256(l.interestCutFraction) * CUT_DRIFT_CARRY_UNIT) - exact;
    }

    function _cutDriftLedger(bool isT0) internal view returns (Ledger memory l_) {
        l_ = isT0 ? _cutDriftPair().ledger0() : _cutDriftPair().ledger1();
    }

    function _cutDriftStartSide(bool isT0) private {
        Ledger memory l = _cutDriftLedger(isT0);
        assertEq(l.totalBorrowed, 0, "cut drift: a side starts with no debt");
        assertEq(l.unrealizedInterestCut, 0, "cut drift: a side starts with no tracked cut");
        assertEq(l.interestCutFraction, 0, "cut drift: a side starts with no carried cut");
        _cutDriftRestart(isT0, l.protocolInterestFeePips);
    }

    function _cutDriftRestart(bool isT0, uint24 feePips) private {
        delete cutDrift[isT0 ? 0 : 1];
        cutDrift[isT0 ? 0 : 1].feePips = feePips;
    }

    function _cutDriftOnBorrow(LoanData memory d) private {
        CutDriftBudget storage b = cutDrift[d.isToken0 ? 0 : 1];
        uint256 debtWhole = FixedPointMathLib.fullMulDiv(d.scaledDebt, d.entryMultiplier, RAY);
        uint256 debtPart = mulmod(d.scaledDebt, d.entryMultiplier, RAY);
        b.below += uint256(b.feePips) * ((debtWhole - d.amount) * RAY + debtPart);
        ++b.borrows;
    }

    function _cutDriftOnRepay(bool isT0) private {
        CutDriftBudget storage b = cutDrift[isT0 ? 0 : 1];
        uint256 step = (PIPS + b.feePips) * RAY;
        b.below += step;
        b.above = FixedPointMathLib.max(b.above, step);
        ++b.repays;
    }

    function _cutDriftOnPass(bool isT0) private {
        CutDriftBudget storage b = cutDrift[isT0 ? 0 : 1];
        b.below += uint256(b.feePips) * RAY + CUT_DRIFT_WEI;
        b.above += (PIPS + b.feePips) * RAY;
        ++b.passes;
    }

    function _cutDriftOnAccrual(CutDriftBudget storage b) private {
        b.below += CUT_DRIFT_CARRY_UNIT;
        ++b.accruals;
    }

    function _cutDriftRepaidSide(Vm.Log[] memory logs, uint256 i) private pure returns (bool isT0_) {
        assertTrue(
            i + 1 < logs.length && logs[i + 1].topics[0] == IUniPoolPairCore.TickDataUpdated.selector,
            "cut drift: a repay's tick update names the repaid side"
        );
        isT0_ = abi.decode(logs[i + 1].data, (bool));
    }

    function _cutDriftCheckSide(bool isT0, string memory where) private {
        Ledger memory l = _cutDriftLedger(isT0);
        string memory at = string.concat("cut drift @", where, isT0 ? " token0" : " token1");
        if (_cutDriftEmptied(l)) {
            assertEq(
                IUniPoolPair(address(_cutDriftPair())).getRealizedFeeReserve(isT0),
                l.protocolFeesAccumulated,
                string.concat(at, ": a side with no debt and no tracked cut realizes its whole pot")
            );
            if (cutDrift[isT0 ? 0 : 1].borrows != 0) ++cutDriftClosedSides;
            _cutDriftRestart(isT0, l.protocolInterestFeePips);
            return;
        }
        CutDriftBudget memory b = cutDrift[isT0 ? 0 : 1];
        if (l.totalBorrowed != 0 || l.scaledBorrow != 0) {
            assertEq(
                l.protocolInterestFeePips, b.feePips, string.concat(at, ": the closed form prices one interest fee")
            );
        }
        int256 excess = _cutDriftExcess(l);
        assertLe(excess, int256(b.above), string.concat(at, _cutDriftCounts(b), ": tracked cut over the exact cut"));
        assertGe(excess, -int256(b.below), string.concat(at, _cutDriftCounts(b), ": tracked cut under the exact cut"));
        if (l.totalBorrowed == 0) _cutDriftAssertNextUpdateClears(isT0, at);
    }

    function _cutDriftEmptied(Ledger memory l) private pure returns (bool emptied_) {
        emptied_ =
            l.totalBorrowed == 0 && l.scaledBorrow == 0 && l.unrealizedInterestCut == 0 && l.interestCutFraction == 0;
    }

    function _cutDriftAssertNextUpdateClears(bool isT0, string memory at) private {
        uint256 snap = vm.snapshotState();
        _cutDriftPair().updateState();
        Ledger memory l = _cutDriftLedger(isT0);
        assertTrue(_cutDriftEmptied(l), string.concat(at, ": the update after the last loan clears the tracked cut"));
        assertEq(
            IUniPoolPair(address(_cutDriftPair())).getRealizedFeeReserve(isT0),
            l.protocolFeesAccumulated,
            string.concat(at, ": the update after the last loan realizes the whole pot")
        );
        vm.revertToState(snap);
    }

    function _cutDriftCounts(CutDriftBudget memory b) private pure returns (string memory counts_) {
        counts_ = string.concat(
            " (borrows ",
            vm.toString(uint256(b.borrows)),
            ", repays ",
            vm.toString(uint256(b.repays)),
            ", passes ",
            vm.toString(uint256(b.passes)),
            ", accruals ",
            vm.toString(uint256(b.accruals)),
            ")"
        );
    }
}

abstract contract UniPoolPairSwapFillFixture is InterestCutDriftOracle {
    using FixedPointMathLib for uint256;

    using OrderListsLib for OrderLists;

    uint256 constant RAY = 1e27;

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

    // captured OrderFilled event fields (the last fill seen); recordLogs + _decodeFills reads them.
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        // Mechanism suite: disable the swap spread guard (these tests do large >tolerance swaps to reach
        // fill/sweep/liquidation states). Guard behaviour is covered by UniPoolPairSwapSpreadGuard.t.sol.
        IUniPoolPair[] memory _tolOff = new IUniPoolPair[](1);
        _tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _tolOff);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _tolOff);
        // this suite is written about books deeper than the born cap
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _tolOff);
    }

    function _cutDriftPair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    /// @dev The one-element pair list the batch factory setters take.
    function _pairList() internal view returns (IUniPoolPair[] memory list) {
        list = new IUniPoolPair[](1);
        list[0] = IUniPoolPair(address(pair));
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    /// @dev The solvency wedge for one side: `reserveShares · L / RAY >= pricingReserve` (dust budget for floors).
    function _assertWedge(Ledger memory l, string memory side) internal pure {
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(claim + 64, l.pricingReserve, string.concat("WEDGE inverted on ", side));
    }

    function _assertWedgeBoth() internal view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    /// @dev Place a limit order of `inputAmount` on `inputIsToken0`'s grid at `tick`, funding + approving the maker.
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

    /// @dev Do a real swap of `amountIn`, `isToken0Out`, from `taker` (direct transferFrom; no callback). Returns the
    /// taker's realized output-token balance delta.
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

    /// @dev Set the pair's LP + pool fee to ZERO (owner drives the factory). Used by the fill-ORDERING tests so the fee
    /// model does not perturb what they measure: with a nonzero LP fee the swap RETAINS `lpFee` in the in-side reserve
    /// AFTER the sweep (no offsetting curve output), which moves the spot FURTHER in the sweep direction — on a dense
    /// CONTIGUOUS wall cluster that extra move traverses the next unfilled wall, leaving it STALE for the following
    /// swap (the stale-priority harvest proven by
    /// {test_stalePriorityHarvestFalling}/{test_epsilonStaleAfterPinnedFill}). Here we isolate the fee-INDEPENDENT fill
    /// ORDER by removing the fee, so a mid-cluster stop leaves no stale
    /// leftovers and the single-swap fill sequence is exactly the observable.
    function _setFeesZero() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _zeroFees(pairs);
    }

    /// @dev The spot tick (largest tick with B <= spot), rounded down — the sweep's starting cursor.
    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    /// @dev Decode all OrderFilled events from the recorded logs into an array (call `vm.recordLogs()` before the
    /// swap).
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
            fills[j] = Fill({
                tick: int24(int256(uint256(logs[i].topics[1])) >> 232),
                version: uint256(uint232(uint256(logs[i].topics[1]))),
                inputIsToken0: d.inputIsToken0,
                filledInput: d.filledInput,
                filledOutput: d.makerOutput,
                priceB: 0
            });
            fills[j].priceB = TickMath._calcPriceAtTick(fills[j].tick, OnePercentGrid.GRID);
            j++;
        }
    }

    function _takerPaid(Fill memory f) internal pure returns (uint256 paid_) {
        paid_ = Sweep._outToInCeil(f.inputIsToken0, f.filledInput, f.priceB, 1, 1);
    }

    /* ───────────────────────────── borrow helpers (utilize a
    side) ───────────────────────────── */

    /// @dev Open a token1-collateralised TOKEN0 loan of `borrowAmount` at the current (genesis-ish) price, draining
    /// physical token0 out of the pair (utilizing the token0 side for the real-or-claim test). A borrow leaves the spot
    /// ratio unmoved, so this can run BEFORE the fill swap without perturbing the fill's price. Mirrors the two-ledger
    /// / claims harness's proven borrow setup.
    function _borrowToken0(uint128 borrowAmount) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true); // token1 supply index = yield acc
        // for token0 loans
        uint256 price = (r1 * WAD) / r0; // token1 per token0
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 6;
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Fully repay a token0 loan (principal + interest), freeing token0 back into the pair (what a claim redeems).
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

    /* ─────────── (18) STALE-PRIORITY HARVEST: traversed walls fill FIRST at exact
    B ─────────── */

    /// @dev Geometry for the lpFee "flow-less nudge" (the pinned partial-fill scenario): for a falling
    /// swap of `amountIn`, find the tick whose B lies in (realLanding, netLanding] — the fill loop's NET budget lands
    /// SHORT of it (so it cannot fill), then the retained `lpFee` pushes the committed spot past it, leaving it
    /// TRAVERSED-WITHOUT-FILL (stale). Uses a state snapshot for the real landing; call on a fresh pair.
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
        gapTick = TickMath._calcTickAtPrice(realLandWad, TickMath.Rounding.Up, OnePercentGrid.GRID); // smallest tick
        // with B >= realLand
        uint256 bGap = TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID);
        assertLt(bGap, netLandWad, "gap B below the net-only landing (the net budget cannot reach it)");
        assertGe(bGap, realLandWad, "gap B at-or-above the real landing (the lpFee push traverses it)");
        assertLt(gapTick, _spotTick(), "gap tick below spot (legal resting placement)");
    }

    /* ─────────── REPEG NUDGE: a committed repeg leaves crossed walls AT REST
    ─────────── */

    /// @dev One repeg-nudge scenario's shared context, threaded as ONE memory pointer across the phase frames (the
    /// {MixedFill}/{OrderFill} own-frame idiom — keeps every frame off stack-too-deep, legacy codegen).
    /// @param gapTick The tick strictly inside the committing repeg round's spot window (the wall's tick).
    /// @param bGap `calcPriceAtTick(gapTick)` — the wall's static price B.
    /// @param landSpot The previewed post-commit spot (the byte-identical wall-inertness pin).
    /// @param landPs The previewed post-commit `price_scale`.
    /// @param wallId The resting wall's order id.
    /// @param amountIn2 The harvest swap's gross input (WALL-LIMITED vs the 50k wall in both directions — one full
    /// consume; see {_repegNudgeHarvest}'s dev note on why).
    /// @param protocolFee2 `amountIn2·protocolSwapFeePips/PIPS` — the whole-input protocol fee on the WHOLE harvest
    /// input. @param net2 `amountIn2·(PIPS − lpFee − protocolFee)/PIPS` — the harvest's pre-skimmed net budget.
    struct RepegNudge {
        int24 gapTick;
        uint256 bGap;
        uint256 landSpot;
        uint256 landPs;
        uint256 wallId;
        uint128 amountIn2;
        uint256 protocolFee2;
        uint256 net2;
    }

    /// @dev The pair's live `price_scale` (WAD). {UniPoolPairRepeg._tryRepeg} is its ONLY writer post-genesis, so
    /// `priceScale` changing across a swap ⟺ that swap COMMITTED a repeg — the commit detector for the repeg-nudge
    /// tests.
    function _priceScale() internal view returns (uint256 ps) {
        (,, ps,,,) = IUniPoolPair(address(pair)).getCurveParams();
    }

    /// @dev Accrue LP profit so {UniPoolPairRepeg} can FUND a repeg: 10 rounds of roughly-offsetting churn (~3.1M
    /// gross volume at the ~2:1 spot, retained-lpFee profit with no lasting displacement). The commit needs BOTH
    /// profit gates (`(virtualPrice − allowedExtraProfit)² > xcpProfit·WAD` pre-check and `newVirtualPrice² >
    /// xcpProfit·WAD` at the candidate scale) — i.e. accumulated fee profit must cover the value cost of the
    /// `price_scale` step. Sufficiency is never assumed: {_repegGapTick} only returns a round whose preview
    /// ACTUALLY committed (`psAfter != psBefore`), and asserts one exists.
    function _accrueRepegProfit() internal {
        for (uint256 i = 0; i < 10; i++) {
            vm.warp(vm.getBlockTimestamp() + IUniPoolPair(address(pair)).getPriceDecay());
            vm.roll(vm.getBlockNumber() + 1);
            _swap(100_000e18, true); // token1 in (falling leg)
            _swap(210_000e18, false); // token0 in (rising leg, ~offsetting at the 2:1 price)
        }
    }

    /// @dev Find a COMMITTING repeg round whose spot window strictly contains a tick B — the repeg twin of
    /// {_lpFeeGapTickFalling}. Precondition: profit accrued ({_accrueRepegProfit}) and the spot displaced beyond
    /// the pair's `adjustmentStep` (0.2%) away from `price_scale`, so once the oracle converges the
    /// `norm > adjustmentStep` gate in {UniPoolPairRepeg._tryRepeg} passes. Each round: warp 10·`maTime`
    /// (EMA retention e^-10 < 5e-5 ⇒ the repeg oracle fully converges onto `lastPrices` for this purpose), then
    /// PREVIEW (snapshot) an OPPOSITE-GRID dust swap — a falling repeg is triggered by a RISING dust swap (its
    /// sweep runs only the token1 grid) and vice-versa, so the previewed spot move is the REPEG's alone (the dust
    /// flow's own move is ~1e-7 relative, on the wall-free grid). Returns at the first committed round whose
    /// (landing, pre-round spot) window strictly contains a tick B; otherwise the round runs for real and the scan
    /// continues. BOUND derivation: a committed step moves `price_scale` by the 0.2% `adjustmentStep`
    /// (this displacement keeps `norm/5` below the step floor) and the spot by a like relative amount; commits
    /// occur at least every other round (the profit gate re-arms from the round's own fee), so consecutive ~0.2%
    /// windows tile the 1% tick lattice within ~5 commits — 16 rounds covers it with margin, and `found` is
    /// asserted (loud failure, never a silent skip).
    /// @param n The scenario context — `gapTick`/`bGap`/`landSpot`/`landPs` are written here.
    /// @param fallingRepeg True to hunt a DOWNWARD repeg crossing (token0-grid wall), false the upward mirror.
    function _repegGapTick(RepegNudge memory n, bool fallingRepeg) internal {
        bool found;
        for (uint256 i = 0; i < 16 && !found; i++) {
            vm.warp(vm.getBlockTimestamp() + 866 * 10); // 10·maTime: the repeg oracle converges to lastPrices
            uint256 spotBefore = pair.spotWad();
            uint256 psBefore = _priceScale();
            uint256 spotAfter;
            uint256 psAfter;
            {
                uint256 snap = vm.snapshotState();
                _swap(1e18, !fallingRepeg); // opposite-grid dust: rising for a falling repeg, falling for rising
                spotAfter = pair.spotWad();
                psAfter = _priceScale();
                vm.revertToState(snap);
            }
            if (psAfter != psBefore) {
                // the ONLY tick that can sit in the ~0.2% window on the 1% lattice is the one adjacent to the
                // pre-round spot; require it STRICTLY inside (placement legality + unambiguous traversal).
                int24 t = fallingRepeg
                    ? TickMath._calcTickAtPrice(spotBefore, TickMath.Rounding.Down, OnePercentGrid.GRID)  // largest
                    // tick with B <= spot
                    : TickMath._calcTickAtPrice(spotBefore, TickMath.Rounding.Up, OnePercentGrid.GRID); // smallest
                // tick with B >= spot
                uint256 b = TickMath._calcPriceAtTick(t, OnePercentGrid.GRID);
                bool inWindow = fallingRepeg ? (b < spotBefore && b > spotAfter) : (b > spotBefore && b < spotAfter);
                if (inWindow) {
                    n.gapTick = t;
                    n.bGap = b;
                    n.landSpot = spotAfter;
                    n.landPs = psAfter;
                    found = true;
                    break; // state == pre-round: the caller places the wall, then runs the dust swap for real
                }
            }
            _swap(1e18, !fallingRepeg); // no usable window this round: advance for real, keep scanning
        }
        assertTrue(found, "a committing repeg round with a tick strictly inside its spot window exists (geometry pin)");
    }

    /// @dev Repeg-nudge phase 1 (own frame): churn + displace, scan for the committing round, place the 50k wall
    /// strictly
    /// on the resting side, run the OPPOSITE-grid dust swap for real, and pin the traversal: the committing swap
    /// filled NOTHING, landed byte-identical to the wall-free preview (the wall is inert to it — the spot crossed B
    /// via {UniPoolPairRepeg._tryRepeg} alone), and the post-commit spot is strictly past B.
    function _repegNudgeCross(RepegNudge memory n, bool fallingRepeg) internal {
        _accrueRepegProfit();
        // displace the spot past the 0.2% `adjustmentStep` floor away from `price_scale` so `_tryRepeg`'s
        // `norm > adjustmentStep` gate can pass once the oracle converges (the scan asserts an actual commit).
        if (fallingRepeg) _swap(150_000e18, true);
        else _swap(60_000e18, false);
        _repegGapTick(n, fallingRepeg);
        uint256 psBefore = _priceScale();
        assertTrue(n.landPs != psBefore, "preview sanity: the scanned round commits a repeg");

        // legal placement: B strictly on the resting side of the current spot (scan-guaranteed).
        n.wallId = _place(maker, fallingRepeg, 50_000e18, n.gapTick);

        // the REPEG NUDGE: the dust swap's sweep sees only the (empty) opposite grid; the committed repeg then
        // moves the spot through B. Landing byte-identical to the wall-free preview ⇒ the wall was completely
        // inert to the committing swap (neither filled nor perturbing).
        vm.recordLogs();
        _swap(1e18, !fallingRepeg);
        Fill[] memory fills1 = _decodeFills();
        assertEq(fills1.length, 0, "the committing swap filled nothing");
        assertEq(_priceScale(), n.landPs, "the repeg committed (price_scale stepped exactly as previewed)");
        assertEq(pair.spotWad(), n.landSpot, "wall-free-preview-identical landing (the wall is inert to the nudge)");
        if (fallingRepeg) {
            assertLt(pair.spotWad(), n.bGap, "the committed repeg traversed the wall (spot below B)");
        } else {
            assertGt(pair.spotWad(), n.bGap, "the committed repeg traversed the wall (spot above B)");
        }
    }

    /// @dev Repeg-nudge phase 2 / assert (a) (own frame): the crossed wall is AT REST — not skipped (still populated
    /// +
    /// senior), not consumed (virgin bucket, full factor, no output accrued), not cancelled — and CANCELLABLE right
    /// now, inside the cooldown (the traversed exemption), for its FULL escrow (L == RAY throughout: no borrows
    /// ⇒ the two-leg resting value == the raw deposit). The cancel runs on a snapshot so the harvest phase still
    /// finds the wall resting.
    function _repegNudgeAssertAtRest(RepegNudge memory n, bool wallIsToken0) internal {
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(n.gapTick, wallIsToken0), 0, "version unchanged (no consume)"
        );
        ExecBucket memory bkt = IUniPoolPair(address(pair)).getExecBucket(n.gapTick, wallIsToken0);
        assertEq(bkt.count, 1, "the order is still resting in the bucket");
        assertEq(bkt.remainingFactor, ExecMath._fullFactor(), "zero consumption (full factor)");
        assertEq(bkt.outputOwed, 0, "no fill output accrued");
        assertEq(IUniPoolPair(address(pair)).getOrder(n.wallId).owner, maker, "order alive");

        uint256 snap = vm.snapshotState();
        MockERC20 tin = wallIsToken0 ? token0 : token1;
        uint256 balBefore = tin.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(n.wallId, 0, false, address(0));
        assertEq(cancelled, 50_000e18, "the FULL resting escrow is cancellable (state intact)");
        assertEq(tin.balanceOf(maker) - balBefore, 50_000e18, "cancel paid real");
        vm.revertToState(snap);
    }

    /// @dev Repeg-nudge phase 3 / asserts (b)+(c) (own frame): the NEXT opposing flow fills the stale wall FIRST at
    /// exactly
    /// B — the whole 50k wall in ONE WALL-LIMITED fill (the sizing puts the net-at-B flow above the wall: ~56k
    /// token0 falling / ~52k token1 rising vs the 50k resting), only the residual then reaches the AMM. The maker
    /// leg is fee-free at the raw B (`filledOutput` == the wall valued at exactly B), the taker pays the whole-input
    /// fee on its WHOLE `amountIn2` and strictly beats the same-size pure-curve swap (best-price-first: the stale
    /// wall's B is on the taker-favourable side of the post-repeg market), and the maker then COLLECTS exactly B's
    /// proceeds real. WALL-LIMITED ON PURPOSE: the single full-consume fill keeps the reserved-pot split
    /// integer-exact at L == RAY (numerators == denominators in {UniPoolPairLimitOrderExit._drawFilledSlices} — the
    /// {test_makerCollectRealUnutilized} discipline). A sole-maker PARTIAL-fill collect is parity-fragile today:
    /// the maker's factor-recomputed filled legs can exceed the bucket's DOWN-accrued denominators by 1 wei and
    /// over-draw the pot (`bucket.outputOwed -= makerOutput_` panics) — a pre-existing `_drawFilledSlices` issue
    /// tracked separately, deliberately not exercised here (this pins the repeg traversal, not that seam).
    function _repegNudgeHarvest(RepegNudge memory n, bool fallingRepeg) internal {
        n.amountIn2 = fallingRepeg ? 30_000e18 : 110_000e18; // token1 in (falling) / token0 in (rising)
        {
            (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
            n.protocolFee2 = uint256(n.amountIn2) * protocolSwapFeePips / PIPS;
            n.net2 = uint256(n.amountIn2) * (PIPS - (uint256(lpSwapFeePips) + protocolSwapFeePips)) / PIPS;
        }
        // the taker IN side (grows by residualNet + lpFee, accrues protocolFee, reserves the maker output) and the OUT
        // side (pays only the residual curve output — the wall fill leaves it via the makers' own escrow).
        Ledger memory inBefore = fallingRepeg ? pair.ledger1() : pair.ledger0();
        Ledger memory outBefore = fallingRepeg ? pair.ledger0() : pair.ledger1();
        uint128 pure2 = pair.pureCurveOut(fallingRepeg, n.amountIn2); // same-size pure-curve control

        vm.recordLogs();
        uint256 out2 = _swap(n.amountIn2, fallingRepeg);
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 1, "the stale wall harvested first");
        assertEq(fills2[0].tick, n.gapTick, "at the wall's tick");
        assertEq(fills2[0].priceB, n.bGap, "at exactly B");
        assertEq(fills2[0].filledInput, 50_000e18, "the WHOLE wall filled (wall-limited, one full consume)");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(n.gapTick, fallingRepeg),
            1,
            "full consume bumped the version"
        );

        // (b) best price first: the wall's B is on the taker-favourable side of the post-repeg market, so the
        // taker strictly beats the same-size pure-curve swap — no flow reached the AMM before the wall was done.
        assertGt(out2, uint256(pure2), "taker strictly beats the pure-curve control (stale wall filled first)");

        // (c) FEES: the maker leg runs at the raw B (fee-free — receives EXACTLY the wall valued at B),
        // while the taker's fee is charged on the WHOLE amountIn like a pure swap; conservation to the wei.
        uint256 makerOut = fallingRepeg
            ? uint256(50_000e18).fullMulDiv(WAD, n.bGap)  // falling: maker sells token0, output token1 = wall·WAD/B
            : uint256(50_000e18).fullMulDiv(n.bGap, WAD); // rising: maker sells token1, output token0 = wall·B/WAD
        assertEq(fills2[0].filledOutput, makerOut, "maker output == the wall valued at EXACTLY B (fee-free leg)");
        {
            Ledger memory inAfter = fallingRepeg ? pair.ledger1() : pair.ledger0();
            assertEq(
                uint256(inAfter.protocolFeesAccumulated) - inBefore.protocolFeesAccumulated,
                n.protocolFee2,
                "protocol fee on the WHOLE amountIn"
            );
            assertEq(
                uint256(inAfter.pricingReserve) - inBefore.pricingReserve,
                uint256(n.amountIn2) - n.protocolFee2 - _takerPaid(fills2[0]),
                "in-side reserve grew by amountIn - protocolFee - takerPaid (residual net + retained lpFee)"
            );
            assertEq(
                uint256(inAfter.fillClaimsOwed) - inBefore.fillClaimsOwed,
                makerOut,
                "the maker output reserved 1:1 on the output side"
            );
        }
        {
            // taker out == wall fill + residual curve output (the OUT-side reserve drop pays only the residual).
            Ledger memory outAfter = fallingRepeg ? pair.ledger0() : pair.ledger1();
            uint256 residualOut = uint256(outBefore.pricingReserve) - outAfter.pricingReserve;
            assertEq(out2, uint256(50_000e18) + residualOut, "taker out == wall fill + residual curve output");
        }

        // ...and the maker COLLECTS exactly B's proceeds, real (sole maker, single full fill ⇒ the whole reserved
        // pot; ±2 wei is the suite's collect-split tolerance).
        MockERC20 tout = fallingRepeg ? token1 : token0; // the maker OUTPUT token == the taker IN token
        uint256 makerBalBefore = tout.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(n.wallId, address(0));
        assertEq(claimed, 0, "fill-backed payout is real, never a claim");
        assertApproxEqAbs(collected, makerOut, 2, "maker collected exactly B's proceeds");
        assertEq(tout.balanceOf(maker) - makerBalBefore, collected, "paid in real tokens");
        _assertWedgeBoth();
    }

    function _enableDynamicFee(uint24 outPips, uint64 gamma) internal {
        IUniPoolPair[] memory pairsArr = new IUniPoolPair[](1);
        pairsArr[0] = IUniPoolPair(address(pair));
        factory.setDynamicFee(outPips, gamma, pairsArr);
    }

    /* ─────────────────── STALE-PRIORITY FUZZ: filled-or-resting,
    never leaked ─────────────────── */

    /// @dev The lone wall's CURRENTLY-RESTING input shares on `isToken0` grid at `tick` (0 once fully consumed / a
    /// fresh version). `bucketResting = orderNormShares · remainingFactor / RAY`; a partial fill shrinks
    /// `remainingFactor`, a
    /// full consume bumps the version so the current-version bucket reads empty. Either way a fill STRICTLY shrinks
    /// this.
    function _wallResting(int24 tick, bool isToken0) internal view returns (uint256) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, isToken0);
        return ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
    }

    /* ─────────────────── tight borrow helper
    ─────────────────── */

    /// @dev The token0-loan pricing tick (token1-per-token0, the INVERTED direction — it RISES as the raw spot
    /// falls), read the same way {_borrowToken0} prices a new loan.
    function _invertedTick0() internal returns (int24) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        return IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
    }

    /// @dev The protocol's live token0-loan LIQUIDATION-basis current tick: the WAD reciprocal (rounded up, as in
    /// {UniPoolPairPriceEma._lendingPriceCore}) of the MARGINAL spot ({UniPoolPairPriceEma.spotWad}) — the quantity
    /// the spot-space band tracks and `priceBuy` decays onto — with the same round-DOWN price→tick as
    /// {UniPoolPairPriceEma.lendingTicks}. A token0 loan is liquidatable once its liquidation tick is <= this
    /// AFTER the band's decay window has elapsed. Drives loans to liquidation on the real (marginal, NOT the
    /// flat-curve-amplified raw reserve ratio) basis.
    function _marginalLiqTick0() internal returns (int24) {
        pair.updateState();
        return IUniPoolPair(address(pair))
            .calcTickAtPrice(
                WAD.fullMulDivUp(WAD, pair.spotWadUp()),
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                false
            );
    }

    /// @dev Open a token1-collateralised TOKEN0 loan with the liquidation tick only `margin` ticks past the minimum
    /// buffer distance (vs {_borrowToken0}'s +6), so a modest raw-spot fall makes it liquidatable. Returns the loan's
    /// liquidation tick (inverted units) so the caller can stop its price push right past it.
    function _borrowToken0Tight(uint128 borrowAmount, int16 margin) internal returns (int24 liqTick) {
        liqTick = _invertedTick0() + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /* ══════ fill-backing accounting: utilized-collect e2e, class seniority, identity fuzz, principal-exact
    cancel ══════ */

    /// @dev Open a loan of `amount` on either side with `margin` extra ticks past the minimum buffer distance
    /// (direction-generic mirror of {_borrowToken0}). The fill-backing tests borrow AFTER a large fill swap, where the
    /// displaced
    /// curve + the 5% default fee push the equivalent-swap cost above the +6-tick collateral {_borrowToken0} posts —
    /// a wider margin simply posts more collateral (the tests only need the UTILIZATION, not a tight liquidation).
    /// Named `_r3Borrow` after the fill-backing accounting identity these tests assert.
    function _r3Borrow(bool isToken0, uint128 amount, int16 margin) internal returns (LoanId loanId) {
        pair.updateState();
        // SPOT-SPACE BAND: the protocol prices borrows off the marginal spot in the band's orientation, NOT the raw
        // reserve ratio (they diverge off-peg — these tests borrow FAR off-peg after a large fill). The band anchors
        // track that marginal spot and, since every caller warps the decay window first, have collapsed onto it — so
        // they are the exact borrow-price basis: `WAD^2/priceSell` for a token0 loan (`WAD^2/min(priceSell, spot)`),
        // `priceBuy` for a token1 loan (`max(priceBuy, spot)`), matching {UniPoolPairPriceEma._lendingPriceCore}.
        // Scoped in a block to keep the frame off stack-too-deep (legacy codegen).
        int24 liqTick;
        {
            (uint256 priceBuy, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
            uint256 price = isToken0 ? (WAD * WAD) / priceSell : priceBuy; // collateral per borrowed (marginal)
            uint256 m = isToken0
                ? IUniPoolPair(address(pair)).getInterestMultiplier0()
                : IUniPoolPair(address(pair)).getInterestMultiplier1();
            uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(isToken0); // the collateral side's
            // supply index
            liqTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m, yieldAcc, true)
                + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        }
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: isToken0, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        MockERC20 collat = isToken0 ? token1 : token0;
        collat.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        collat.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev A strict gate's value on one side — `balanceOf − (pricingReserve + fees + collateral +
    /// orderBalance)`, zero-floored, WITHOUT netting `totalBorrowed` and WITHOUT reserving `fillClaimsOwed` (the base a
    /// real-or-claim payout gate would pay from). Used to prove a scenario BITES: such a gate would defer a fill payout
    /// (value < owed) or hand fill backing to a shortfall claimant (value > 0).
    function _preFoldStrictFree(bool isToken0) internal view returns (uint256 free_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 bal = (isToken0 ? token0 : token1).balanceOf(address(pair));
        uint256 owed = uint256(l.pricingReserve) + l.protocolFeesAccumulated + l.collateralBalance + l.orderBalance;
        free_ = bal > owed ? bal - owed : 0;
    }

    /// @dev THE fill-backing accounting identity on one side: the physical balance always covers the netted reserve +
    /// the REALIZED protocol fee pot + the SPILL-NETTED
    /// collateral + order escrows + the FILL-BACKED reservations. The fee term nets out the protocol's interest cut
    /// accrued on OUTSTANDING unpaid debt (booked continuously at accrual, cash only at repay). Exact — every op
    /// rounds pool-favourably.
    ///
    /// SPILL EXTENSION (the restatement of the earlier `pricingReserve >= totalBorrowed`
    /// line): borrows now legitimately SPILL past the reserve through the lendable escrow capacity (sideCap), so
    /// the reserve term is zeroFloorSub'd and the escrow terms are netted by the spill in the WATERFALL order
    /// (reserve → orders → collateral). The netting is the PHYSICAL attribution against the FULL pools — i.e.
    /// `availOrderEscrow`/`availCollatEscrow` CLAMPED to their physically-backed part: the views' `min(spill,
    /// f·pool)` deliberately re-floors availability at the dead leg for fill/cancel LIVENESS (ledger optimism,
    /// always >= these terms), but once the available part has LEFT while the debt stayed (utilization > 100% —
    /// a sanctioned state) that optimism exceeds the physical balance by construction (e.g. after a half-fill:
    /// balance 0 vs availOrderEscrow 125), so asserting the raw views here would demand phantom
    /// backing. Reduces bit-for-bit to the earlier form whenever `totalBorrowed <= pricingReserve`.
    function _assertR3Identity(Ledger memory l, uint256 bal, bool isToken0, string memory side) internal view {
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0);
        // fronting is a phantom addition to totalBorrowed at every reserve-netting site (frontedYield); realizedFees
        // stays bare (it IS the accrued-receivable cap on fronting).
        uint256 grossBorrowed = l.totalBorrowed + l.frontedYield;
        uint256 escrowSpill = grossBorrowed.zeroFloorSub(l.pricingReserve);
        // spill-netted escrow SUM across the 3 lendable classes (order + collateral + supply) — the
        // attribution-agnostic form that equals the waterfall and matches {UniPoolPairClaim._fillPayoutBase};
        // byte-identical at supplyBalance 0.
        uint256 reserved = uint256(l.pricingReserve).zeroFloorSub(grossBorrowed) + realizedFees
            + (uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance).zeroFloorSub(escrowSpill)
            + l.fillClaimsOwed;
        assertGe(bal, reserved, string.concat("fill-backing identity violated on ", side));
    }

    function _assertR3IdentityBoth() internal view {
        _assertR3Identity(pair.ledger0(), token0.balanceOf(address(pair)), true, "token0");
        _assertR3Identity(pair.ledger1(), token1.balanceOf(address(pair)), false, "token1");
        // the flagship fill-backing guarantee asserted DIRECTLY on the
        // CONTRACT's base — the netted fill base must cover the fill-backed aggregate on both sides. The
        // base's reserved terms are identical to the identity's non-fill terms, so algebraically this is the
        // identity restated per-class (`bal >= reserved ⟺ fillPayoutBase >= fillClaimsOwed`) — but read through
        // {UniPoolPairClaim._fillPayoutBase} itself, so a regression in the BASE formula (e.g. re-introducing the
        // ledger-optimistic availability terms) fails HERE even while the balance identity still holds. EXACT — no
        // dust bound: the zeroFloorSub in the base only ever helps the inequality.
        assertGe(pair.fillPayoutBase(true), pair.ledger0().fillClaimsOwed, "fillPayoutBase < fillClaimsOwed: token0");
        assertGe(pair.fillPayoutBase(false), pair.ledger1().fillClaimsOwed, "fillPayoutBase < fillClaimsOwed: token1");
    }

    /* ──────────── randomized-op identity fuzz: the accounting identity survives any op
    sequence ──────────── */

    /// @dev Loan stack for the identity fuzz (only the TOP is ever repaid).
    LoanId[] internal r3Loans;

    bool[] internal r3LoanIsToken0;

    OrderLists internal r3Orders;

    /// @dev Ghost coverage counters for the write-off-tail op — read by {test_r3LiquidationTailSoak}'s coverage
    /// floor (a fuzz run cannot aggregate across runs, so the soak pins a deterministic sequence instead).
    uint256 internal r3LiquidatedPositions;

    /// @dev Sanctioned identity gaps (per side) for the liquidation-aware fuzz asserts — see
    /// {_r3AssertIdentityRatchet}.
    uint256 internal r3SanctionedGap0;

    uint256 internal r3SanctionedGap1;

    /// @dev SPILL op guard: the spill crank runs once per fuzz run (factory knob churn is not the target).
    bool internal r3Cranked;

    /* ──────── per-pair sweep tick-fill cap + caller override ──────── */

    function _swapCapped(uint128 amountIn, bool isToken0Out, uint16 maxFillTicks) internal returns (uint256 out) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 balOutBefore = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }),
            maxFillTicks
        );
        vm.stopPrank();
        out = tout.balanceOf(taker) - balOutBefore;
    }

    function _setFillTicks(uint16 minT, uint16 maxT) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setFillTicks(minT, maxT, pairs);
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}

/// @title End-to-end proof of the V3 swap-hook limit-order FILL.
/// @notice Drives real `swap` + `placeOrder` + `collectOrder` against a deployed pair and asserts the load-bearing
/// fill properties on the live ledgers: fee-free exact-B fills, orders-first-then-residual, wedge neutrality,
/// maker real-or-claim collect, multi-tick per-B fills, pro-rata within a tick, the rising-direction mirror, and the
/// maxTicks cap. See {UniPoolPairSweep}'s header for the (code-pinned, spec-corrected) direction model:
///  - genesis is 2:1 ⇒ spot = 2 RAY (token0-per-token1); token0-OUT swaps push spot DOWN and fill token0-sell orders
///    resting AT-OR-BELOW spot; token1-OUT swaps push spot UP and fill token1-sell orders resting ABOVE spot.
contract UniPoolPairSwapFillTest is UniPoolPairSwapFillFixture {
    using FixedPointMathLib for uint256;

    using OrderListsLib for OrderLists;

    /* ───────────────────────────── (1) exact-B fill,
    maker-fee-free ───────────────────────────── */

    /// @notice (1) A token0-out swap crossing ONE token0-sell wall fills it at EXACTLY B: the OrderFilled leg's output
    /// == filledInput·RAY/B to the wei, and the MAKER pays nothing (its exchange is at the raw B). Under the
    /// whole-input fee model the TAKER pays the SAME fee as a plain swap on the WHOLE `amountIn` (the wall leg is no
    /// longer fee-privileged), yet the taker's TOTAL output still STRICTLY beats the same-size pure-curve swap by
    /// (curve − B) on the filled volume — the fee no longer distinguishes wall vs curve.
    function test_exactBFeeFreeSingleFill() public {
        _assertWedgeBoth();
        // token0-sell wall at the first tick below spot (spot tick ~69, B ~1.987). The deep 2M/1M pool needs ~96k
        // token1 (net) just to move the price the ~1% down to B; the swap must be big enough to reach the wall AND fill
        // it.
        int24 tick = _spotTick(); // B(spotTick) <= spot ⇒ the falling price reaches it after a short curve segment
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 200_000e18; // token0 resting to sell
        _place(maker, true, wall, tick);

        uint128 protocolFeeT1Before = pair.ledger1().protocolFeesAccumulated; // token1 is the IN side (token0-out)
        Ledger memory t1Before = pair.ledger1(); // OUTPUT side (maker sells token0 ⇒ output token1); reserved here
        uint128 amountIn = 300_000e18; // token1 in: enough to reach B (~96k net + fee) then fill the whole 200k wall
        uint128 pure_ = pair.pureCurveOut(true, amountIn); // control: same-size pure-curve swap (no fill)

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true); // token0 out, spot falls, fills the token0 wall
        Fill[] memory fills = _decodeFills();

        // exactly one wall filled, at this tick, token0 grid, at exactly B
        assertEq(fills.length, 1, "exactly one wall filled");
        assertEq(fills[0].tick, tick, "filled at the wall's tick");
        assertTrue(fills[0].inputIsToken0, "filled the token0 grid (token0-sellers)");
        assertEq(fills[0].priceB, b, "fill price == B");
        // the wall fully fills (the flow past B exceeds the 200k wall), so filledInput == the whole wall.
        assertEq(fills[0].filledInput, wall, "the whole 200k wall filled");

        // EXACT-B, MAKER-fee-free: maker output (token1) == filledInput(token0) · WAD / B, to the wei (round DOWN, as
        // the impl). The maker's exchange is at the raw B — the taker's fee (below) is skimmed BEFORE the net reaches
        // it.
        uint256 expectedMakerOut = uint256(wall).fullMulDiv(WAD, b);
        assertEq(fills[0].filledOutput, expectedMakerOut, "wall leg == filledInput * WAD / B (maker fee-free, exact)");

        // the filled output is a RESERVED, NO-YIELD claim on the OUTPUT side (token1), NOT a supply
        // share.
        // token1 is here ALSO the taker IN side, so the RESIDUAL mirror grows token1's reserveShares AND
        // totalSupplyShares by the SAME amount (see UniPoolPairSwap._mirrorSwapShares). The fill adds NOTHING to
        // either. So the no-yield proof is: token1.totalSupplyShares grew by EXACTLY as much as token1.reserveShares
        // (i.e. only the residual mirror — the maker output did NOT join the share pool). The OLD (yielding) model
        // would have grown totalSupplyShares by an EXTRA toShares(makerOutput) beyond reserveShares.
        Ledger memory t1After = pair.ledger1();
        assertEq(
            t1After.totalSupplyShares - t1Before.totalSupplyShares,
            uint256(t1After.reserveShares) - t1Before.reserveShares,
            "output did NOT join totalSupplyShares beyond the residual mirror (no yield)"
        );
        // it grew the output side's fillClaimsOwed by EXACTLY the aggregate output (reserved, senior, non-borrowable).
        assertEq(
            t1After.fillClaimsOwed - t1Before.fillClaimsOwed,
            expectedMakerOut,
            "output reserved via fillClaimsOwed (senior, non-borrowable)"
        );
        // the wall fully consumed ⇒ version bumped to 1; the accumulators live on the PRE-bump slot (version 0).
        ExecBucket memory filledBucket = pair.getExecBucket0AtVersion(tick, 0);
        assertEq(filledBucket.outputOwed, expectedMakerOut, "bucket.outputOwed == reserved maker output");
        assertGt(filledBucket.yieldFillAcc, 0, "bucket.yieldFillAcc accrued the reserved output per unit of weight");

        // TOTAL taker output strictly exceeds the same-size pure-curve swap — the wall portion filled at B
        // (maker-side
        // fee-free), which is strictly better than grinding down the curve for that portion; the taker's fee is now the
        // same on both, so the whole (curve − B) edge on the filled volume flows to the taker.
        assertGt(
            takerOut, pure_, "orders-first output strictly beats the pure-curve same-size swap (better price at B)"
        );

        // whole-input fee model: the protocol fee is charged on the WHOLE amountIn, EXACTLY like a plain swap
        // — the wall leg is no longer fee-privileged. token1 (the IN side) protocolFeesAccumulated grew by EXACTLY
        // amountIn·protocolSwapFeePips/PIPS (to the wei), not merely the residual's fee.
        uint128 protocolFeeT1After = pair.ledger1().protocolFeesAccumulated;
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 fullInputFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        assertEq(protocolFeeT1After - protocolFeeT1Before, fullInputFee, "protocol fee charged on the WHOLE amountIn");

        _assertWedgeBoth();
    }

    /* ───────────────────────────── (2)
    orders-first-then-residual (fee on whole input)
    ───────────────────────────── */

    /// @notice (2) A swap larger than the wall capacity fully fills the wall (its exec version bumps, its bitmap bit
    /// clears) and moves the pricing curve by ONLY the residual + the retained LP fee. The taker pays
    /// the fee on the WHOLE amountIn, so the IN-side pricing reserve grows by EXACTLY `amountIn − protocolFee − Σ
    /// taker-paid flows` (the residual net PLUS the retained lpFee). Taker out == wall fill + residual curve output.
    function test_ordersFirstThenResidual() public {
        int24 tick = _spotTick();
        uint128 wall = 150_000e18;
        _place(maker, true, wall, tick);

        Ledger memory t0Before = pair.ledger0(); // OUT side (token0) — the reserve that pays the residual output
        Ledger memory t1Before = pair.ledger1(); // IN side (token1) — the reserve that grows by residual net + lpFee
        uint128 amountIn = 400_000e18;
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();

        assertEq(fills.length, 1, "one wall filled");
        assertEq(fills[0].filledInput, wall, "wall 100% filled");
        // version bumped + bitmap bit cleared (full consume)
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "exec version bumped on full fill");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(tick, true).count,
            0,
            "bucket reset (fresh version) after full fill"
        );

        uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        uint256 expectedResInDelta = uint256(amountIn) - protocolFee - _takerPaid(fills[0]);
        assertEq(
            uint256(pair.ledger1().pricingReserve) - t1Before.pricingReserve,
            expectedResInDelta,
            "IN-side pricing reserve grew by amountIn - protocolFee - takerPaid (residual net + retained lpFee)"
        );
        assertLe(_takerPaid(fills[0]) - fills[0].filledOutput, 1, "the wall-limited crumb stays in the pair");
        // and the protocol fee accrued on the WHOLE amountIn (to the wei).
        assertEq(
            uint256(pair.ledger1().protocolFeesAccumulated) - t1Before.protocolFeesAccumulated,
            protocolFee,
            "protocol fee accrued on the whole amountIn"
        );

        // taker out == wall fill (token0) + residual curve output (token0). Residual out = OUT-side reserve drop.
        uint256 residualOut = uint256(t0Before.pricingReserve) - pair.ledger0().pricingReserve;
        assertEq(takerOut, uint256(wall) + residualOut, "taker out == wall fill + residual curve output");

        _assertWedgeBoth();
    }

    /* ───────────────────────────── (3) wedge preserved
    across a fill-heavy swap ───────────────────────────── */

    /// @notice (3) The wedge holds on BOTH sides across a fill-heavy multi-wall swap; the fill legs contribute ZERO
    /// wedge movement (they never touch reserveShares/pricingReserve), only the residual's mirror dust does. We assert
    /// the wedge before and after, and that the OUT (maker-input) side's reserveShares is UNCHANGED by the fills (only
    /// the residual's out-side debit moves it).
    function test_wedgePreservedAcrossFillHeavySwap() public {
        // three token0-sell walls straddling below spot
        int24 st = _spotTick();
        _place(maker, true, 120_000e18, st);
        _place(maker, true, 120_000e18, st - 3);
        _place(maker, true, 120_000e18, st - 6);
        _assertWedgeBoth();

        Ledger memory t0Before = pair.ledger0();

        // a big token0-out swap that crosses all three walls + leaves a residual
        _swap(900_000e18, true);

        // wedge holds on both sides (dust budget absorbs the residual mirror's floor)
        _assertWedgeBoth();

        // the OUT (token0, maker-input) side's reserveShares only moved by the residual's out-side debit — never by
        // the
        // fills. Since the residual debits reserveShares DOWN, the post value is <= pre; and the wedge still holds.
        Ledger memory t0After = pair.ledger0();
        assertLe(t0After.reserveShares, t0Before.reserveShares, "OUT-side reserveShares only debited by the residual");
        // the fills moved token0's orderBalance (maker input left) down by the total filled input.
        assertLt(t0After.orderBalance, t0Before.orderBalance, "maker input left the OUT side's orderBalance on fills");
    }

    /* ───────────────────────────── (4a) maker collect real
    (unutilized) ───────────────────────────── */

    /// @notice (4a) After a fill, the maker collects the FULL filled output as REAL tokens when the output side is
    /// unutilized (no borrows). The collected output == filledInput·RAY/B (token0-seller), no claim recorded, and the
    /// order is pruned once fully collected.
    function test_makerCollectRealUnutilized() public {
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 150_000e18;
        uint256 orderId = _place(maker, true, wall, tick);

        _swap(400_000e18, true); // fully fills the wall (400k > reach + wall)

        // invariant: before collect, the output side's fillClaimsOwed equals the bucket's reserved
        // outputOwed (the fill reserved it there, 1:1) — the maker's claim is fully backed and NOT yet drawn.
        uint256 reservedBefore = pair.ledger1().fillClaimsOwed;
        uint256 bucketOwedBefore = pair.getExecBucket0AtVersion(tick, 0).outputOwed;
        assertEq(reservedBefore, bucketOwedBefore, "fillClaimsOwed == bucket outputOwed before collect (invariant)");
        assertGt(reservedBefore, 0, "output was reserved by the fill");

        // the maker's output side is token1; collect it. Unutilized ⇒ full real payout, no claim.
        uint256 t1Before = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));

        assertEq(claimed, 0, "no claim on an unutilized output side (reserved so always real)");
        assertEq(token1.balanceOf(maker) - t1Before, collected, "maker received the real output");
        // collected == filledInput·RAY/B (the whole wall filled; at genesis-ish L the input underlying == wall)
        assertApproxEqAbs(collected, uint256(wall).fullMulDiv(WAD, b), 2, "collected == filledInput * WAD / B");
        // the reservation was fully released (single maker collected the whole reserved pool, ≤ DOWN dust).
        assertApproxEqAbs(pair.ledger1().fillClaimsOwed, 0, 2, "reservation released on collect");
        assertApproxEqAbs(pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, 2, "bucket outputOwed drained");
        // fully filled + collected ⇒ order pruned
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "fully-collected order pruned");

        _assertWedgeBoth();
    }

    /* ──────────────────────── (4b) maker collect pays REAL even under
    utilization ──────────────────────── */

    /// @notice (4b) With the maker's OUTPUT side heavily utilized BEFORE the fill, collect still pays the FULL
    /// reserved slice REAL — the taker's payment arrived
    /// with the fill and is reserved (never borrowable), so the netted `fillPayoutBase` recognizes it even while
    /// `totalBorrowed > 0`. A strict base, reserving the FULL pricingReserve without netting totalBorrowed, would defer
    /// this exact scenario to a claim although the backing is present. The maker sells TOKEN1 (output token0); we DRAIN
    /// token0 first (borrow token0 out at the genesis price — a borrow leaves spot unmoved), then fill the
    /// token1-sell wall with a rising swap, then collect ⇒ 100%
    /// real.
    function test_makerCollectRealOrClaimUtilized() public {
        // (1) drain token0 out of the pair (borrow leaves the spot ratio unchanged, so the later fill still validates).
        // Bounded by the per-tick borrow cap (~18k here); 15k comfortably exceeds the small wall's ~10k token0 output.
        LoanId loanId = _borrowToken0(15_000e18);

        // (2) place a token1-sell wall ABOVE spot (output is token0) and fill it with a rising (token1-out) swap.
        int24 tick = _spotTick() + 1;
        uint128 wall = 20_000e18; // token1 resting to sell (output token0 ~10k at B~2.0)
        uint256 orderId = _place(maker, false, wall, tick);
        _swap(400_000e18, false); // token1-out, spot rises through `tick`, fills the token1-sell wall
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, false), 1, "wall fully filled (version bumped)");

        // the fill reserved the maker's token0 output in the fill-backed class (single maker ⇒ the whole pool).
        uint256 reserved = pair.getExecBucket1AtVersion(tick, 0).outputOwed;
        assertGt(reserved, 0, "output reserved at fill");
        assertEq(pair.ledger0().fillClaimsOwed, reserved, "fillClaimsOwed == bucket outputOwed (class invariant)");
        assertGt(pair.ledger0().totalBorrowed, 0, "token0 side utilized at collect time");

        // (3) collect the token0 output: paid 100% REAL to the wei despite the utilization (a strict gate would pay 0
        // real + the whole slice as a deferred claim in this exact state).
        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(claimed, 0, "no deferral: fill-backed payout is never gated by utilization");
        assertEq(collected, reserved, "collected the FULL reserved slice, to the wei");
        assertEq(token0.balanceOf(maker) - t0Before, collected, "paid in real tokens");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "fill reservation fully released");

        _repayToken0(loanId);

        _assertWedgeBoth();
    }

    /* ───────────────────────────── (5) multi-tick: each
    fills at its own B ───────────────────────────── */

    /// @notice (5) Three token0-sell walls at distinct ticks, one large token0-out swap ⇒ each fills at ITS OWN B
    /// (not
    /// an average), the fill prices are strictly DECREASING across the sweep (monotone falling), and Σ maker outputs
    /// is
    /// consistent with per-wall filledInput·RAY/B.
    function test_multiTickEachAtOwnB() public {
        int24 st = _spotTick();
        int24[3] memory ticks = [st, st - 4, st - 8];
        for (uint256 i = 0; i < 3; i++) {
            _place(maker, true, 100_000e18, ticks[i]);
        }

        vm.recordLogs();
        _swap(900_000e18, true); // big enough to reach and fill all three
        Fill[] memory fills = _decodeFills();

        assertEq(fills.length, 3, "all three walls filled");
        // fills are emitted in crossing order (descending tick for a falling sweep) and each at its own B.
        for (uint256 i = 0; i < 3; i++) {
            assertEq(fills[i].tick, ticks[i], "filled in descending-tick crossing order");
            assertEq(
                fills[i].priceB, TickMath._calcPriceAtTick(ticks[i], OnePercentGrid.GRID), "each fill at ITS OWN B"
            );
            // each maker output == its filledInput·RAY/B, fee-free exact
            assertEq(
                fills[i].filledOutput, fills[i].filledInput.fullMulDiv(WAD, fills[i].priceB), "per-wall exact-B output"
            );
        }
        // price monotone falling across the sweep: B strictly decreasing
        assertGt(fills[0].priceB, fills[1].priceB, "B decreasing 0>1");
        assertGt(fills[1].priceB, fills[2].priceB, "B decreasing 1>2");

        _assertWedgeBoth();
    }

    /* ───────────────────────────── (6) pro-rata within a
    tick ───────────────────────────── */

    /// @notice (6) Two makers on the SAME tick+side, a partial-fill swap ⇒ each collects its objectResting-split
    /// pro-rata; a late joiner (placed after a first partial fill) is immune to the pre-join fill. End-to-end through
    /// real swaps + collects.
    function test_proRataWithinTick() public {
        int24 tick = _spotTick();
        // two makers share the tick with different sizes
        uint256 idA = _place(maker, true, 100_000e18, tick); // 100k
        uint256 idB = _place(maker2, true, 300_000e18, tick); // 300k → B holds 3x A's share

        // a swap that PARTIALLY fills the shared 400k wall (reach ~96k + ~104k into the wall ⇒ ~104k of 400k filled).
        vm.recordLogs();
        _swap(200_000e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "one (shared) tick filled");
        assertLt(fills[0].filledInput, 400_000e18, "partial fill of the shared wall");
        assertGt(fills[0].filledInput, 0, "some of the shared wall filled");

        // the partial fill reserved its output on the SAME (unbumped) bucket version 0 (not fully
        // consumed).
        uint256 reservedAtFill = IUniPoolPair(address(pair)).getExecBucket(tick, true).outputOwed;
        assertEq(pair.ledger1().fillClaimsOwed, reservedAtFill, "reserved == fillClaimsOwed (partial fill)");

        // both makers collect; each gets 1/4 and 3/4 of the filled output respectively (pro-rata by resting share).
        vm.prank(maker);
        (uint256 collA,) = pair.collectOrder(idA, address(0));
        vm.prank(maker2);
        (uint256 collB,) = pair.collectOrder(idB, address(0));

        // B's output ≈ 3× A's (same tick, same B, 3× the resting share). Tolerance for share-floor dust.
        assertApproxEqRel(collB, collA * 3, 1e14, "pro-rata: maker2 (3x) collects ~3x maker's output");
        // Σ collected ≈ the total filled output (both makers split it, no leakage). Compare to filledInput·RAY/B.
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertApproxEqAbs(
            uint256(collA) + collB, fills[0].filledInput.fullMulDiv(WAD, b), 8, "sum collected == total filled output"
        );
        // drift-free: Σ collected == the reserved-at-fill pool (each maker drew a fixed pro-rata slice), and the
        // reservation is fully released (≤ DOWN dust).
        assertApproxEqAbs(uint256(collA) + collB, reservedAtFill, 4, "sum collected == reserved pool (drift-free)");
        assertApproxEqAbs(pair.ledger1().fillClaimsOwed, 0, 4, "reservation released after both collects");

        _assertWedgeBoth();
    }

    /* ───────────── (10) adversarial drift: grow the INPUT index, collect ⇒ no
    over-draw, no drift ───────── */

    /// @notice (10) A maker-output valuation-drift adversarial test for the reserved-claim
    /// model. Two makers fill a token0-sell tick (output token1, RESERVED at fill). We then GROW the token0 INPUT index
    /// (borrow token0 out + warp so interest accrues into token0.supplyIndex), then both makers collect. Under the OLD
    /// model collect re-valued `toUnderlying(filledShares, L_token0_grown) · RAY/B`, so a grown input index INFLATED
    /// the payout ⇒ Σ collected > escrowed ⇒ over-draw / a forced shortfall for the second collector. Under the
    /// reserved-claim model
    /// each maker draws a FIXED pro-rata slice of the bucket's reserved `outputOwed` (index-independent), so: (a) NO
    /// over-draw — Σ collected ≤ the output reserved at fill; (b) NO forced shortfall claim — the token1 output
    /// side is
    /// untouched by the token0 borrow, so both collects pay fully REAL (claimed == 0); and (c) the drift is GONE —
    /// the
    /// collected total equals the reserved-at-fill output, NOT the (larger) grown-index re-valuation.
    function test_adversarialInputIndexDriftGone() public {
        int24 tick = _spotTick();
        uint256 idA = _place(maker, true, 100_000e18, tick); // token0-sell
        uint256 idB = _place(maker2, true, 300_000e18, tick); // 3x A

        // fully fill the shared 400k wall (400k reach + wall ≪ 900k), reserving token1 output for the two makers.
        vm.recordLogs();
        _swap(900_000e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "one shared tick filled");
        assertEq(fills[0].filledInput, 400_000e18, "whole shared wall filled");

        // the output reserved at fill (fixed, index-independent) — the drift-free target for the two collects.
        uint256 reservedAtFill = pair.getExecBucket0AtVersion(tick, 0).outputOwed;
        assertEq(pair.ledger1().fillClaimsOwed, reservedAtFill, "fillClaimsOwed == reserved outputOwed after fill");
        assertGt(reservedAtFill, 0, "output reserved");

        // ADVERSARIAL: grow the token0 (INPUT) index by borrowing token0 out + warping a year so interest accrues.
        // The 900k fill moved the curve, shrinking token0's per-tick borrow cap, so borrow a modest amount that fits
        // (the goal is only to GROW token0.supplyIndex via a year of accrued interest, not to drain the side).
        uint256 idxBefore = pair.ledger0().supplyIndex;
        LoanId loanId = _borrowToken0(8000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertGt(pair.ledger0().supplyIndex, idxBefore, "token0 INPUT index grew (adversarial drift setup)");
        loanId; // silence unused (repay path not needed — the output side is what we assert on)

        // ADVERSARIAL PROOF the drift is REAL (not merely absent): show a live re-valuation would OVER-DRAW the
        // reserved pool at the grown index (the exact leak the reserved-claim model closes). Factored out to keep this
        // frame shallow.
        _assertOldModelWouldOverDraw(idA, idB, tick, reservedAtFill);

        // both makers collect their token1 output. The token0-index growth must NOT inflate the payout.
        uint256 t1A = token1.balanceOf(maker);
        uint256 t1B = token1.balanceOf(maker2);
        vm.prank(maker);
        (uint256 collA, uint256 claimedA) = pair.collectOrder(idA, address(0));
        vm.prank(maker2);
        (uint256 collB, uint256 claimedB) = pair.collectOrder(idB, address(0));

        // (b) NO forced shortfall claim — the token1 output side is untouched by the token0 borrow ⇒ fully real.
        assertEq(claimedA, 0, "maker A: no shortfall claim (output side fully backed)");
        assertEq(claimedB, 0, "maker B: no shortfall claim (output side fully backed)");
        assertEq(token1.balanceOf(maker) - t1A, collA, "A paid real");
        assertEq(token1.balanceOf(maker2) - t1B, collB, "B paid real");

        // (a) NO over-draw — Σ collected ≤ the output reserved at fill (DOWN-rounding ⇒ ≤, dust only).
        assertLe(collA + collB, reservedAtFill, "no over-draw: sum collected <= reserved");
        // (c) DRIFT GONE — Σ collected equals the reserved-at-fill output (NOT an inflated grown-index
        // re-valuation),
        // to within DOWN-rounding dust. The reserved pool is fully released.
        assertApproxEqAbs(collA + collB, reservedAtFill, 4, "drift gone: sum == reserved-at-fill");
        // pro-rata preserved on the reserved pool: B (3x share) collects ~3x A.
        assertApproxEqRel(collB, uint256(collA) * 3, 1e14, "reserved pool split pro-rata (B == 3x A)");
        assertApproxEqAbs(pair.ledger1().fillClaimsOwed, 0, 4, "reservation fully released after both collects");

        _assertWedgeBoth();
    }

    /// @dev A drift-prone model would pay the filled output re-valued at the CURRENT input index. After the input index
    /// grew, that phantom payout STRICTLY EXCEEDS the amount reserved at fill — i.e. such a model would over-draw the
    /// escrow (a forced shortfall for the last collector). The wall was placed and fully consumed at L == RAY (no
    /// borrow precedes it) and both makers joined at the full factor, so their records' summed
    /// `inputShares` EQUAL the yield leg's consumed shares; the old-model reconstruction is
    /// `toUnderlying(yield shares, L_now)·RAY/B` — this wall is fully LENT, so it carries no dead leg at all and the
    /// whole drift lives on the yield leg (still strictly > reserved as long as L grew).
    /// Asserting `oldWouldPay > reservedAtFill` proves the drift is a real leak the reserved-claim model closes. Split
    /// out to keep
    /// {test_adversarialInputIndexDriftGone} off stack-too-deep (legacy codegen).
    function _assertOldModelWouldOverDraw(uint256 idA, uint256 idB, int24 tick, uint256 reservedAtFill) private view {
        uint256 yieldShares = uint256(IUniPoolPair(address(pair)).getOrder(idA).inputShares)
            + IUniPoolPair(address(pair)).getOrder(idB).inputShares;
        uint256 lNow = pair.ledger0().supplyIndex; // grown token0 (input) index
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        // toUnderlying(yield shares, L_now), valued at B — the live re-valuation basis (both joined at the full
        // factor); the LENT sub-bucket books no dead principal.
        uint256 oldWouldPay = (yieldShares * lNow / RAY).fullMulDiv(WAD, b);
        assertGt(
            oldWouldPay,
            reservedAtFill,
            "a live re-valuation over-draws vs reserved (the drift the reserved claim closes)"
        );
    }

    /* ───────────── (11) near-spot-first falling walk: >MAX_FILL_TICKS below spot fill
    nearest-first ───────────── */

    /// @notice (11) Ordering lock: with MORE than MAX_FILL_TICKS (64) token0-sell walls clustered JUST BELOW spot (all
    /// in-path: no stale prefix), a falling (token0-out) swap fills the ones NEAREST spot first (the true crossing
    /// order == best price first for the falling taker), in strictly descending-tick order — never the deepest. The
    /// top-down walk from the MAX_TICK edge yields exactly this order when the stale region is empty. We place 70
    /// contiguous walls at spot..spot-69 and do a swap sized to EXHAUST mid-cluster (taker-limited on the last filled
    /// wall): the emitted fills start at spot and descend contiguously (nearest-first), the deep walls stay resting.
    /// FEES ARE SET TO ZERO here so the retained `lpFee` does not traverse the next contiguous unfilled wall (which
    /// would just leave it stale — see {test_epsilonStaleAfterPinnedFill}); this isolates the fill ORDER.
    function test_nearSpotFirstFallingWalk() public {
        _setFeesZero(); // isolate the fill ORDER from the lpFee-retention spot move (tested elsewhere)
        int24 st = _spotTick();
        // 70 > 64 = MAX_FILL_TICKS walls, contiguous, just below spot. Small size so many are physically reachable.
        for (uint256 i = 0; i < 70; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }

        vm.recordLogs();
        // a token0-out swap sized to run the budget out MID-cluster (taker-limited on the last wall ⇒ zero residual,
        // and fee-free ⇒ no retained lpFee move ⇒ no wall goes stale), so the single-swap fill ORDER is the
        // observable.
        uint256 takerOut = _swap(450_000e18, true);
        Fill[] memory fills = _decodeFills();

        assertGt(takerOut, 0, "swap produced output (no revert)");
        assertGt(fills.length, 0, "some ticks filled");
        assertLt(fills.length, 70, "not all walls filled (budget exhausted mid-cluster)");
        assertLe(fills.length, 64, "at most MAX_FILL_TICKS filled");

        // the FIRST fill is the tick nearest spot (highest tick <= spot), and fills descend contiguously by tick —
        // the
        // near-spot cluster, never a deep tick. (Locks the near-spot-first ordering the FALLING walk now guarantees.)
        assertEq(fills[0].tick, st, "first fill is the tick NEAREST spot (near-spot-first)");
        for (uint256 i = 1; i < fills.length; i++) {
            assertEq(fills[i].tick, st - int16(int256(i)), "fills descend contiguously from spot (nearest-first order)");
        }
        // and the DEEPEST populated ticks (below the filled window) were NOT touched — their exec version is still 0
        // (never filled), proving the near-spot batch filled first and the deep end was left resting.
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(st - 69, true),
            0,
            "deepest wall left resting, not filled (near-spot-first)"
        );

        _assertWedgeBoth();
    }

    /* ───────────── (12) boundPrice plumbing: a wall past the bound is not planned
    ───────────── */

    /// @notice (12) boundPrice plumbing lock. Production keeps the bound INERT (a token0-out swap passes bound
    /// 0), but the sweep threads a `boundPrice` for a future MEV overlay. We drive the internal sweep directly (via the
    /// harness) with a REAL intermediate bound BETWEEN two token0-sell walls and assert it fills the wall at-or-above
    /// the bound and leaves the beyond-bound wall RESTING. The bound is a planning cutoff only: it does not cap the
    /// curve residual, which may still move the price past it. Locks the plumbing before the overlay lands.
    function test_boundPricePlumbing() public {
        int24 near = _spotTick(); // B(near) <= spot — reached first by a falling price
        int24 far = near - 6; // a deeper wall the falling price would reach only PAST the bound
        _place(maker, true, 80_000e18, near);
        _place(maker2, true, 80_000e18, far);

        // bound = a price strictly BETWEEN B(far) and B(near): B(far) < bound <= B(near). The falling sweep may fill
        // `near` (at/above the bound) but must NOT plan `far` (below the bound).
        uint256 bFar = TickMath._calcPriceAtTick(far, OnePercentGrid.GRID);
        uint256 bNear = TickMath._calcPriceAtTick(near, OnePercentGrid.GRID);
        uint256 bound = (bFar + bNear) / 2;
        assertLt(bFar, bound, "bound above the far wall");
        assertLe(bound, bNear, "bound at-or-below the near wall");

        vm.recordLogs();
        // run the sweep with the real bound (token0-out ⇒ falling). Big input so only the bound (not the budget)
        // keeps the far wall out of the plan.
        pair.sweepWithBound(true, 900_000e18, bound);
        Fill[] memory fills = _decodeFills();

        // the near wall (at/above the bound) filled; the far wall (below the bound) did NOT (left resting).
        assertEq(fills.length, 1, "only the at/above-bound wall filled");
        assertEq(fills[0].tick, near, "the near (at/above-bound) wall filled");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(far, true),
            0,
            "the beyond-bound wall left resting (version unbumped)"
        );
        assertGt(
            IUniPoolPair(address(pair)).getExecBucket(far, true).count, 0, "beyond-bound wall still holds its order"
        );
    }

    /* ───────────── (13) a fully-filled cancel skips the cooldown (settles reserved
    output) ───────────── */

    function test_fullyFilledCancelSettlesOutput() public {
        int24 tick = _spotTick();
        uint256 orderId = _place(maker, true, 150_000e18, tick);

        _swap(400_000e18, true);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "wall fully filled");

        uint256 t1Before = token1.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));

        assertGt(token1.balanceOf(maker) - t1Before, 0, "fully-filled cancel delivered the reserved output real");
        assertEq(
            IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order pruned after fully-filled cancel"
        );
        assertApproxEqAbs(pair.ledger1().fillClaimsOwed, 0, 2, "reservation released by the cancel-settle");

        _assertWedgeBoth();
    }

    /* ───────────────────────────── (7) rising-direction
    mirror of test 1 ───────────────────────────── */

    /// @notice (7) The rising mirror of (1): a token1-out swap pushes spot UP and fills a token1-sell wall resting
    /// ABOVE spot at exactly B, fee-free — proving the findLastSet ASCENDING up-walk. Maker output (token0) ==
    /// filledInput
    /// (token1) · B / WAD.
    function test_risingDirectionMirror() public {
        int24 tick = _spotTick() + 1; // strictly above spot ⇒ the rising sweep reaches it
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 100_000e18; // token1 resting to sell
        _place(maker, false, wall, tick);

        uint128 amountIn = 300_000e18; // token0 in, spot rises through `tick`
        uint128 pure_ = pair.pureCurveOut(false, amountIn);

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, false); // token1 out
        Fill[] memory fills = _decodeFills();

        assertEq(fills.length, 1, "one wall filled (rising)");
        assertEq(fills[0].tick, tick, "filled at the rising wall's tick");
        assertTrue(!fills[0].inputIsToken0, "filled the token1 grid (token1-sellers)");
        assertEq(fills[0].priceB, b, "fill price == B");
        // token1-seller output == filledInput(token1) · B / WAD, fee-free (±1 wei: the taker-limited leg spends the
        // exact remaining budget, which differs from the recomputed filledInput·B/RAY by the two conversions' floor).
        assertApproxEqAbs(
            fills[0].filledOutput,
            fills[0].filledInput.fullMulDiv(b, WAD),
            2,
            "rising wall leg == filledInput * B / WAD"
        );
        assertGt(takerOut, pure_, "rising orders-first output beats the pure-curve same-size swap");

        _assertWedgeBoth();
    }

    /* ───────────────────────────── (8) maxTicks cap
    ───────────────────────────── */

    /// @notice (8) More populated exec ticks than could be filled: the sweep fills at most MAX_FILL_TICKS and routes
    /// the rest to the AMM residual without reverting. We place many small token0-sell walls close together and do a
    /// large
    /// token0-out swap; the swap succeeds and fills a bounded number of ticks (the deep pool + the reach cost limit how
    /// many are physically reachable anyway, which is the point — no revert, remaining ticks stay resting).
    function test_maxTicksCapNoRevert() public {
        // place 40 token0-sell walls at consecutive ticks below spot
        int24 st = _spotTick();
        for (uint256 i = 0; i < 40; i++) {
            _place(maker, true, 20_000e18, st - int16(int256(i)));
        }

        vm.recordLogs();
        // a large token0-out swap; must NOT revert regardless of how many ticks are populated.
        uint256 takerOut = _swap(1_500_000e18, true);
        Fill[] memory fills = _decodeFills();

        assertGt(takerOut, 0, "swap produced output (no revert)");
        assertLe(fills.length, 64, "at most MAX_FILL_TICKS filled");
        assertGt(fills.length, 0, "some ticks filled");
        // the swap consumed the full input (fills + residual); the pair received exactly amountIn (checked in swap()).
        _assertWedgeBoth();
    }

    /* ───────────────────────────── (9) collect-then-cancel +
    double-collect guard ───────────────────────────── */

    /// @notice (9) Re-anchor / double-collect guard: after collecting a partially-filled order, a SECOND collect
    /// reverts (nothing left to collect — filled was reset to 0 by the re-anchor), and a later cancel returns the
    /// still-resting
    /// input. Also proves cancel of a partially-filled order settles the filled output first (no lost output).
    function test_collectReAnchorAndCancel() public {
        int24 tick = _spotTick();
        uint256 orderId = _place(maker, true, 400_000e18, tick);

        // partial fill
        _swap(200_000e18, true);
        assertGt(IUniPoolPair(address(pair)).getExecBucket(tick, true).count, 0, "order still partially resting");

        // first collect pays the filled output and re-anchors (filled → 0)
        vm.prank(maker);
        (uint256 collected1,) = pair.collectOrder(orderId, address(0));
        assertGt(collected1, 0, "first collect paid the filled output");

        // second collect reverts: nothing left filled (re-anchored)
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(orderId, address(0));

        // the order still holds the unfilled remainder; cancel returns it real-or-claim.
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, maker, "order still resting after collect");
        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        assertGt(token0.balanceOf(maker) - t0Before, 0, "cancel returned the still-resting input");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order removed after cancel");

        _assertWedgeBoth();
    }

    /* ───────────── (14) fee parity: one wall + residual charges the WHOLE-input fee,
    maker fee-free ───────── */

    /// @notice (14) whole-input fee model parity. A token0-out swap that fills ONE wall + a residual charges
    /// the taker EXACTLY the whole-input fee, IDENTICALLY to a plain swap: (a) the protocol part
    /// `protocolFee = amountIn·protocolSwapFeePips/PIPS` accrued to protocolFeesAccumulated to the wei; (b) the LP
    /// part is RETAINED in the
    /// in-side reserve — the in-reserve grew by EXACTLY `amountIn − protocolFee − takerPaid`; (c) INPUT
    /// CONSERVATION `protocolFee + takerPaid + reserveInDelta == amountIn`; (d) the MAKER is fee-free — its output ==
    /// the floor of filledInput·WAD/B; (e) the taker
    /// still
    /// BEATS a same-size pure-curve swap (the wall leg prices at B, better than the curve) while paying the SAME fee.
    function test_feeParityOneWallPlusResidual() public {
        int24 tick = _spotTick();
        uint128 wall = 150_000e18;
        _place(maker, true, wall, tick);

        Ledger memory t1Before = pair.ledger1(); // IN side (token1): protocolFee accrues here + reserve grows here
        uint128 amountIn = 400_000e18;
        uint128 pure_ = pair.pureCurveOut(true, amountIn); // same-size pure-curve control (identical fee, no fill)

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "one wall filled");
        assertEq(fills[0].filledInput, wall, "wall 100% filled");

        // (e) the taker still BEATS the same-size pure-curve swap (wall priced at B), paying the identical fee.
        assertGt(takerOut, pure_, "fill output beats the pure-curve swap (better price at B, same fee)");
        // the exact fee/reserve arithmetic (a)-(d) is asserted in a helper to keep this frame shallow (legacy codegen).
        _assertFeeParity(amountIn, tick, wall, fills[0].filledOutput, _takerPaid(fills[0]), t1Before);

        _assertWedgeBoth();
    }

    /// @dev The exact whole-input fee identities for {test_feeParityOneWallPlusResidual}, in a helper to keep the test
    /// frame off stack-too-deep (legacy codegen): (a) protocolFee == amountIn·protocolSwapFeePips/PIPS; (b) in-reserve
    /// += amountIn − protocolFee − takerPaid (lpFee retained); (c) input conservation protocolFee + takerPaid +
    /// reserveInDelta == amountIn; (d) maker fee-free (output == wall·WAD/B, floored). `makerNet` is the emitted maker
    /// output, `takerPaid` the ceiling the taker paid; `t1Before` the pre-swap IN side.
    function _assertFeeParity(
        uint128 amountIn,
        int24 tick,
        uint128 wall,
        uint256 makerNet,
        uint256 takerPaid,
        Ledger memory t1Before
    ) private view {
        Ledger memory t1After = pair.ledger1();
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        uint256 reserveInDelta = uint256(t1After.pricingReserve) - t1Before.pricingReserve;

        // (a) protocol fee accrued on the WHOLE amountIn (to the wei) — identical to a plain swap.
        assertEq(
            t1After.protocolFeesAccumulated - t1Before.protocolFeesAccumulated,
            protocolFee,
            "protocolFee == amountIn*protocolSwapFeePips/PIPS"
        );
        // (d) MAKER fee-free: output == filledInput*RAY/B to the wei.
        assertEq(
            makerNet,
            uint256(wall).fullMulDiv(WAD, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID)),
            "maker output fee-free (wall*WAD/B)"
        );
        assertEq(
            reserveInDelta,
            uint256(amountIn) - protocolFee - takerPaid,
            "in-reserve += amountIn - protocolFee - takerPaid"
        );
        assertLe(takerPaid - makerNet, 1, "the taker pays the ceiling, the maker is credited the floor");
        assertEq(
            protocolFee + takerPaid + reserveInDelta,
            uint256(amountIn),
            "protocolFee + takerPaid + reserveInDelta == amountIn"
        );
        // the total fee the taker paid == amountIn*totalSwapFeePips/PIPS (protocol protocolFee + retained lpFee =
        // amountIn - net).
        uint256 net = uint256(amountIn) * (PIPS - (uint256(lpSwapFeePips) + protocolSwapFeePips)) / PIPS;
        assertEq(
            uint256(amountIn) - net,
            uint256(amountIn) * (uint256(lpSwapFeePips) + protocolSwapFeePips) / PIPS,
            "total fee == whole-input fee"
        );
    }

    /* ───────────── (15) zero-wall: a swap with NO orders is byte-equivalent to a plain
    getAmountOut swap ─────── */

    /// @notice (15) NO-REGRESSION on the fee-only path: a swap that crosses NO exec walls must be BYTE-EQUIVALENT to a
    /// plain single-shot `getAmountOut` swap. With zero walls the sweep dumps the whole NET budget as the residual, so:
    /// the taker output == `getAmountOut(amountIn)` to the wei; the in-side reserve grows by EXACTLY `amountIn −
    /// protocolFee` (LP fee retained, protocol fee skimmed); the out-side reserve falls by EXACTLY the output;
    /// protocolFeesAccumulated
    /// grows by EXACTLY `amountIn·protocolSwapFeePips/PIPS`; and NO OrderFilled event is emitted. This is the
    /// byte-for-byte proof
    /// that the whole-input fee model did not perturb the ordinary (order-free) swap.
    function test_zeroWallSwapEqualsPlainGetAmountOut() public {
        // NO orders placed ⇒ the sweep has zero walls to fill; the whole net budget is the residual.
        Ledger memory t0Before = pair.ledger0(); // OUT side (token0)
        Ledger memory t1Before = pair.ledger1(); // IN side (token1)
        uint128 amountIn = 300_000e18;
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();

        uint128 expectedOut = pair.pureCurveOut(true, amountIn); // == FeesLib.getAmountOut on the live reserves

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();

        assertEq(fills.length, 0, "no walls => no OrderFilled events");
        // (1) output byte-equivalent to a plain getAmountOut swap.
        assertEq(takerOut, expectedOut, "zero-wall output == getAmountOut(amountIn) (byte-equivalent)");
        // (2) OUT-side reserve fell by EXACTLY the output.
        assertEq(uint256(t0Before.pricingReserve) - pair.ledger0().pricingReserve, expectedOut, "out reserve -= output");
        // (3) IN-side reserve grew by EXACTLY amountIn − protocolFee (LP fee retained). Byte-equivalent to a plain
        // swap.
        uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        assertEq(
            uint256(pair.ledger1().pricingReserve) - t1Before.pricingReserve,
            uint256(amountIn) - protocolFee,
            "in reserve += amountIn - protocolFee"
        );
        // (4) protocol fee accrued EXACTLY amountIn·protocolSwapFeePips/PIPS.
        assertEq(
            uint256(pair.ledger1().protocolFeesAccumulated) - t1Before.protocolFeesAccumulated,
            protocolFee,
            "protocolFee accrued exactly"
        );

        _assertWedgeBoth();
    }

    function test_swap_fallingShortOfARestingWallEqualsPlainGetAmountOut() public {
        int24 tick = _spotTick() - 20;
        _place(maker, true, 20_000e18, tick, false);
        ExecBucket memory before = pair.getExecBucketDead0AtVersion(tick, 0);
        uint128 amountIn = 50_000e18;
        uint128 expectedOut = pair.pureCurveOut(true, amountIn);
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true);

        assertEq(_decodeFills().length, 0, "no fill");
        assertEq(takerOut, expectedOut, "pure curve output");
        assertEq(takerOut, quotedOut, "quote matches");
        ExecBucket memory afterSwap = pair.getExecBucketDead0AtVersion(tick, 0);
        assertEq(afterSwap.remainingFactor, before.remainingFactor, "factor untouched");
        assertEq(afterSwap.count, before.count, "members untouched");
        assertGt(pair.spotWad(), TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), "spot stops above the wall");
    }

    function test_swap_risingShortOfARestingWallEqualsPlainGetAmountOut() public {
        int24 tick = _spotTick() + 20;
        _place(maker, false, 10_000e18, tick, false);
        ExecBucket memory before = pair.getExecBucketDead1AtVersion(tick, 0);
        uint128 amountIn = 100_000e18;
        uint128 expectedOut = pair.pureCurveOut(false, amountIn);
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, false);

        assertEq(_decodeFills().length, 0, "no fill");
        assertEq(takerOut, expectedOut, "pure curve output");
        assertEq(takerOut, quotedOut, "quote matches");
        ExecBucket memory afterSwap = pair.getExecBucketDead1AtVersion(tick, 0);
        assertEq(afterSwap.remainingFactor, before.remainingFactor, "factor untouched");
        assertEq(afterSwap.count, before.count, "members untouched");
        assertLt(pair.spotWad(), TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), "spot stops below the wall");
    }

    /* ───────────── (16) wedge: lpFee injection is mirrored even when walls absorb the
    whole flow ───────────── */

    /// @notice (16) The retained-lpFee injection is wedge-safe. We fill a wall large enough that the walls absorb
    /// (near) ALL the net flow, so the in-side reserve grows PRINCIPALLY by the retained `lpFee` (a one-sided add with
    /// ~zero
    /// residual out). The wedge must still hold on BOTH sides: the lpFee injection is mirrored into the supply/claim
    /// ledger (in-side reserveShares grow), so `reserveShares·L/RAY >= pricingReserve` is preserved. Proves the
    /// whole-input fee model's one-sided lpFee add does not invert the solvency wedge.
    function test_wedgeHoldsWithLpFeeInjectionWallHeavy() public {
        int24 tick = _spotTick();
        // a wall much larger than the swap can consume ⇒ the swap reaches B, partially fills the wall
        // (taker-limited),
        // and the whole net flow is absorbed by the wall at B ⇒ residual ~0 ⇒ the in-reserve grows mostly by lpFee.
        // Non-lent (pure custody): this scenario is lend-agnostic and a 5M lent wall would exceed the default budget.
        _place(maker, true, 5_000_000e18, tick, false);
        Ledger memory t1Before = pair.ledger1(); // IN side (token1) — lpFee lands here
        _assertWedgeBoth();

        vm.recordLogs();
        _swap(500_000e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "the (large) wall partially filled, absorbing the flow at B");
        assertLt(fills[0].filledInput, 5_000_000e18, "wall only partially filled (taker-limited)");

        // the in-side reserve STILL grew (retained lpFee injected even though the walls absorbed the flow) and
        // both-side wedges hold — the lpFee one-sided add was mirrored into the share ledger.
        assertGt(
            uint256(pair.ledger1().pricingReserve), t1Before.pricingReserve, "in-reserve grew by the retained lpFee"
        );
        _assertWedgeBoth();
    }

    /* ───────────── (17) STALE-PRIORITY at the fill cap: leftovers stay resting,
    next swap harvests ───── */

    /// @notice (17) CAP LEFTOVER. With MORE than MAX_FILL_TICKS (64) token0-sell walls below spot and a
    /// taker budget large enough to fill the cap-worth AND traverse deeper walls, the swap fills EXACTLY the 64
    /// best-priced walls (near-spot first here — no stale region), the residual proceeds (NO revert — the cap is a
    /// pure GAS cap; the old never-skip model reverted here), and the leftover walls stay RESTING. The residual's
    /// traversal makes them STALE, and the NEXT opposing swap harvests them FIRST, best price first, at their exact B.
    function test_capLeftoverStaleThenHarvested() public {
        int24 st = _spotTick();
        // 70 > 64 walls, contiguous below spot. Small size so >64 are physically reachable within a big budget.
        for (uint256 i = 0; i < 70; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }

        // swap 1 (DEFAULT fees): fills the 64-cap and dumps the leftover residual THROUGH the deeper walls.
        vm.recordLogs();
        uint256 out1 = _swap(3_000_000e18, true);
        Fill[] memory fills1 = _decodeFills();
        assertGt(out1, 0, "cap-hit swap succeeds (pure gas cap, no revert)");
        assertEq(fills1.length, 64, "exactly MAX_FILL_TICKS walls filled");
        for (uint256 i = 0; i < 64; i++) {
            assertEq(fills1[i].tick, st - int16(int256(i)), "the 64 BEST-priced (nearest) walls filled, in order");
        }
        // the leftovers (st-64..st-69) stayed resting, and the residual traversed at least the first of them.
        for (uint256 i = 64; i < 70; i++) {
            assertEq(
                IUniPoolPair(address(pair)).getExecTickVersion(st - int16(int256(i)), true),
                0,
                "leftover wall stayed resting"
            );
        }
        assertLe(
            pair.spotWad(),
            TickMath._calcPriceAtTick(st - 64, OnePercentGrid.GRID),
            "residual traversed the leftover region (stale)"
        );
        _assertWedgeBoth(); // wedge intact across the cap-hit + traversal

        // swap 2: harvests the stale leftovers FIRST (they are now the best-priced populated ticks), at exact B.
        vm.recordLogs();
        uint256 out2 = _swap(400_000e18, true);
        Fill[] memory fills2 = _decodeFills();
        assertGt(out2, 0, "follow-up swap succeeds");
        assertGt(fills2.length, 0, "follow-up harvested the leftovers");
        for (uint256 i = 0; i < fills2.length; i++) {
            assertEq(fills2[i].tick, st - 64 - int16(int256(i)), "leftovers harvested best-price-first (descending)");
            assertEq(
                fills2[i].priceB,
                TickMath._calcPriceAtTick(fills2[i].tick, OnePercentGrid.GRID),
                "each harvest at its exact B"
            );
        }
        _assertWedgeBoth();
    }

    /// @notice (17b) Cap-exact grid: EXACTLY MAX_FILL_TICKS (64) walls contiguous below spot (nothing deeper), and a
    /// huge swap fills as many as are reachable and dumps the rest on the curve — no revert, and nothing is left
    /// behind to go stale (the whole populated set was offered the flow before the residual ran).
    function test_capExactGridResidualDumps() public {
        int24 st = _spotTick();
        // EXACTLY 64 walls, contiguous below spot, nothing deeper.
        for (uint256 i = 0; i < 64; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }

        vm.recordLogs();
        // a large token0-out swap: fills the reachable near-spot walls and dumps the residual freely.
        uint256 takerOut = _swap(3_000_000e18, true);
        Fill[] memory fills = _decodeFills();

        assertGt(takerOut, 0, "swap produced output (no revert)");
        assertLe(fills.length, 64, "at most MAX_FILL_TICKS filled");
        assertGt(fills.length, 0, "some near-spot walls filled");
        _assertWedgeBoth();
    }

    /* ── (17c/17d) OUT-OF-BRACKET wall: traversed by a draining swap, self-heals on the next swap
    ── */

    /// @notice (17c, FALLING) A SINGLE token0-sell wall at the HIGHEST tick OUT of
    /// {UniPoolPairSweepPlan._curveInputToPrice}'s reconstruction bracket ([D/64, 4D] on x0): the fill loop cannot
    /// POSITION it (`!ok` ⇒ break) and the final residual's WIDER-domain `getDy` dump traverses it — a MECHANICAL
    /// traversal, NO revert (the old never-skip model reverted this exact repro). The wall stays RESTING as a STALE
    /// wall, and the NEXT opposing swap harvests it OFF-CURVE at exactly B, with NO bracket involvement — the stale
    /// branch calls `_fillTick` directly, which is MANDATORY here: post-drain the wall's B is far above the new spot
    /// and outside the new bracket, so the in-path path would break the loop and re-strand it. Self-heals in one swap.
    function test_outOfBracketWallSelfHealsFalling() public {
        (uint256 pLoWad,) = pair.reconRangeWad();
        int24 lowestInRange = TickMath._calcTickAtPrice(pLoWad, TickMath.Rounding.Up, OnePercentGrid.GRID); // smallest
        // tick with B >= pLo
        int24 wallTick = lowestInRange - 1; // one below ⇒ B < pLo ⇒ out of the reconstruction bracket
        assertLt(
            TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID),
            pLoWad,
            "wall B is below the reconstruction floor (out of range)"
        );
        assertLt(wallTick, _spotTick(), "the out-of-range wall is far below spot");
        _place(maker, true, 50_000e18, wallTick);

        // the pool-draining swap (the old revert repro): the residual dump lands the spot BELOW the wall's B.
        uint256 bWall = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        vm.recordLogs();
        uint256 out1 = _swap(20_000_000e18, true);
        Fill[] memory fills1 = _decodeFills();
        assertGt(out1, 0, "draining swap succeeds (no revert under stale-priority)");
        assertEq(fills1.length, 0, "the out-of-bracket wall did NOT fill during the drain (loop broke on !ok)");
        assertLe(pair.spotWad(), bWall, "the drain traversed the wall (spot at-or-below B)");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(wallTick, true), 0, "wall stayed resting (stale)");
        assertGt(IUniPoolPair(address(pair)).getExecBucket(wallTick, true).count, 0, "wall still holds its order");

        // the NEXT opposing (token0-out) swap harvests it OFF-curve at exactly B: taker-limited vs the wall's
        // capacity at B ⇒ zero residual ⇒ the OUT-side pricing reserve does not move at all.
        Ledger memory t0Before = pair.ledger0();
        vm.recordLogs();
        uint256 out2 = _swap(100_000e18, true);
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 1, "stale wall harvested by the next opposing swap");
        assertEq(fills2[0].tick, wallTick, "harvest at the stale wall's tick");
        assertEq(fills2[0].priceB, bWall, "harvest at exactly B (off-curve, no bracket involvement)");
        assertEq(pair.ledger0().pricingReserve, t0Before.pricingReserve, "zero residual: no curve movement");
        assertEq(out2, fills2[0].filledInput, "taker output == the wall fill only");
        _assertWedgeBoth(); // wedge intact after the deep stale fill
    }

    /// @notice (17d, RISING mirror) A single token1-sell wall at the LOWEST tick ABOVE the
    /// reconstruction
    /// ceiling, traversed by a huge rising (token1-out) swap's residual — stays resting (no revert), then the next
    /// rising swap harvests it off-curve at exactly B via the mandatory stale branch.
    function test_outOfBracketWallSelfHealsRising() public {
        (, uint256 pHiWad) = pair.reconRangeWad();
        int24 highestInRange = TickMath._calcTickAtPrice(pHiWad, TickMath.Rounding.Down, OnePercentGrid.GRID); // largest
        // tick with B <= pHi
        int24 wallTick = highestInRange + 1; // one above ⇒ B > pHi ⇒ out of the reconstruction bracket
        assertGt(
            TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID),
            pHiWad,
            "wall B is above the reconstruction ceiling"
        );
        assertGt(wallTick, _spotTick(), "the out-of-range wall is far above spot");
        _place(maker, false, 50_000e18, wallTick);

        uint256 bWall = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        vm.recordLogs();
        uint256 out1 = _swap(30_000_000e18, false); // token0 in, spot rises past the wall
        Fill[] memory fills1 = _decodeFills();
        assertGt(out1, 0, "draining rising swap succeeds (no revert under stale-priority)");
        assertEq(fills1.length, 0, "the out-of-bracket wall did NOT fill during the drain");
        assertGe(pair.spotWad(), bWall, "the drain traversed the wall (spot at-or-above B)");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(wallTick, false), 0, "wall stayed resting (stale)");

        // harvest: the next rising swap fills it off-curve at B. Taker-limited ⇒ zero residual ⇒ the OUT side
        // (token1) pricing reserve does not move.
        Ledger memory t1Before = pair.ledger1();
        vm.recordLogs();
        uint256 out2 = _swap(200_000e18, false);
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 1, "stale wall harvested by the next opposing swap");
        assertEq(fills2[0].tick, wallTick, "harvest at the stale wall's tick");
        assertEq(fills2[0].priceB, bWall, "harvest at exactly B");
        assertEq(pair.ledger1().pricingReserve, t1Before.pricingReserve, "zero residual: no curve movement");
        assertEq(out2, fills2[0].filledInput, "taker output == the wall fill only");
        _assertWedgeBoth(); // wedge intact after the deep stale fill
    }

    /// @notice A sub-threshold swap that neither fills nor traverses an out-of-bracket wall must be BYTE-IDENTICAL to
    /// the same-size swap with NO wall: the wall is collected + classified in-path, the segment reports `!ok`, the
    /// loop breaks and the residual dumps exactly as if the wall were absent — the collection/classification must not
    /// perturb the swap. (Migrated from the guard-era simulation test; the property "an unreached wall is inert"
    /// survives the model change.)
    function test_unreachedOutOfBracketWallInert() public {
        (uint256 pLoWad,) = pair.reconRangeWad();
        int24 lowestInRange = TickMath._calcTickAtPrice(pLoWad, TickMath.Rounding.Up, OnePercentGrid.GRID);
        int24 wallTick = lowestInRange - 1; // out of the reconstruction bracket (B < pLo)

        // control: a plain token0-out swap with NO orders. 15M token1 is sub-threshold (does not reach B(wallTick),
        // which needs ~18M+ on this pool).
        uint128 amountIn = 15_000_000e18;
        uint256 controlSpot;
        uint256 controlOut;
        {
            uint256 snap = vm.snapshotState();
            controlOut = _swap(amountIn, true);
            controlSpot = pair.spotWad();
            vm.revertToState(snap);
        }

        // now with the lone out-of-range wall present: collected, classified in-path, `!ok`, residual dumps.
        _place(maker, true, 50_000e18, wallTick);
        uint256 out = _swap(amountIn, true);

        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(wallTick, true),
            0,
            "sub-threshold: wall neither filled nor crossed"
        );
        assertEq(out, controlOut, "taker out == no-wall control (the unreached wall is inert)");
        assertEq(pair.spotWad(), controlSpot, "resulting spot == no-wall control");

        _assertWedgeBoth();
    }

    /// @notice (FALLING) A wall traversed
    /// WITHOUT fill by the retained-lpFee push (the flow-less nudge) stays resting and is filled FIRST, at its exact
    /// B, by the NEXT opposing (token0-out) swap: the taker gets the above-market bonus (B is above the post-nudge
    /// market), NO curve movement happens while the wall absorbs the whole flow, and the price path stays monotone.
    /// A second wall ONE TICK BEYOND the nudge's landing is NOT traversed and stays untouched
    /// (landing-past-wall ⇒ stale+harvest; landing-short-of-wall ⇒ resting).
    function test_stalePriorityHarvestFalling() public {
        uint128 amountIn = 200_000e18;
        int24 gapTick = _lpFeeGapTickFalling(amountIn);
        uint256 bGap = TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID);
        int24 beyondTick = gapTick - 1; // B < realLanding: the nudge stops ABOVE it (never traversed here)
        _place(maker, true, 50_000e18, gapTick);
        _place(maker2, true, 50_000e18, beyondTick);

        // the NUDGE: the net budget lands short of the wall (no fill), the retained lpFee pushes the spot past it.
        vm.recordLogs();
        uint256 out1 = _swap(amountIn, true);
        Fill[] memory fills1 = _decodeFills();
        assertGt(out1, 0, "nudge swap succeeds (no revert under stale-priority)");
        assertEq(fills1.length, 0, "the wall was NOT filled by the nudge (net landed short of B)");
        uint256 spotAfterNudge = pair.spotWad();
        assertLe(spotAfterNudge, bGap, "the lpFee push traversed the gap wall (spot at-or-below B)");
        assertGt(
            spotAfterNudge,
            TickMath._calcPriceAtTick(beyondTick, OnePercentGrid.GRID),
            "the beyond wall was NOT traversed"
        );
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(gapTick, true),
            0,
            "gap wall fully resting after the traversal"
        );

        // the HARVEST: the next opposing swap fills the stale wall FIRST at exactly B — taker-limited sizing so the
        // wall absorbs the WHOLE flow: zero residual ⇒ no curve movement at all on the OUT side.
        uint128 amountIn2 = 20_000e18;
        uint128 pure2 = pair.pureCurveOut(true, amountIn2); // the curve alternative at the post-nudge spot
        Ledger memory t0Before = pair.ledger0();
        vm.recordLogs();
        uint256 out2 = _swap(amountIn2, true);
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 1, "stale wall harvested first");
        assertEq(fills2[0].tick, gapTick, "harvest at the stale wall's tick");
        assertEq(fills2[0].priceB, bGap, "harvest at exactly B");
        assertEq(pair.ledger0().pricingReserve, t0Before.pricingReserve, "no curve movement before the wall is done");
        assertEq(out2, fills2[0].filledInput, "taker output == the wall fill only");
        // the ABOVE-MARKET BONUS: B is above the post-nudge market, so the wall pays more than the curve would.
        assertGt(out2, uint256(pure2), "taker beats the same-size curve swap (stale wall at an above-market B)");
        // monotone price path: the harvest itself moved nothing; only the follow-up's own lpFee nudges further down.
        assertLe(pair.spotWad(), spotAfterNudge, "price path monotone after the harvest");
        // the beyond wall is still fully resting and untraversed.
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(beyondTick, true), 0, "beyond wall untouched");
        assertGt(IUniPoolPair(address(pair)).getExecBucket(beyondTick, true).count, 0, "beyond wall still resting");
        _assertWedgeBoth();
    }

    /// @notice (RISING mirror). Find an `amountIn` whose lpFee push traverses a token1-sell wall placed
    /// between the net-only and real landings of a RISING swap; the nudge leaves it resting+stale, and the next
    /// rising swap harvests it at exactly B with the above-market bonus (B below the post-nudge market) and no curve
    /// movement while the wall absorbs the flow.
    function test_stalePriorityHarvestRising() public {
        // scan candidate sizes until the (netLand, realLand] gap contains a tick B (the 1%-tick lattice vs the
        // ~0.4-0.9% lpFee push makes this size-dependent; assert one candidate works so the scenario stays pinned).
        uint128 amountIn;
        int24 gapTick;
        bool found;
        uint128[5] memory candidates = [uint128(200_000e18), 300_000e18, 400_000e18, 500_000e18, 600_000e18];
        for (uint256 i = 0; i < 5 && !found; i++) {
            uint256 netLandWad = pair.netOnlyLandedWad(false, candidates[i]);
            uint256 realLandWad;
            {
                uint256 snap = vm.snapshotState();
                _swap(candidates[i], false);
                realLandWad = pair.spotWad();
                vm.revertToState(snap);
            }
            assertGt(realLandWad, netLandWad, "rising: lpFee moves the real landing above the net-only landing");
            int24 t = TickMath._calcTickAtPrice(realLandWad, TickMath.Rounding.Down, OnePercentGrid.GRID); // largest
            // tick with B <= realLand
            if (TickMath._calcPriceAtTick(t, OnePercentGrid.GRID) > netLandWad && t > _spotTick()) {
                (amountIn, gapTick, found) = (candidates[i], t, true);
            }
        }
        assertTrue(found, "a nudge size with a tick inside the lpFee gap exists (geometry pin)");
        uint256 bGap = TickMath._calcPriceAtTick(gapTick, OnePercentGrid.GRID);
        _place(maker, false, 50_000e18, gapTick);

        // the NUDGE (rising): net lands below B, lpFee pushes the spot at-or-past it.
        vm.recordLogs();
        uint256 out1 = _swap(amountIn, false);
        Fill[] memory fills1 = _decodeFills();
        assertGt(out1, 0, "rising nudge succeeds");
        assertEq(fills1.length, 0, "the wall was NOT filled by the nudge");
        uint256 spotAfterNudge = pair.spotWad();
        assertGe(spotAfterNudge, bGap, "the lpFee push traversed the wall (spot at-or-above B)");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(gapTick, false), 0, "wall fully resting after the traversal"
        );

        // the HARVEST: taker-limited rising swap; the stale wall absorbs everything at exactly B.
        uint128 amountIn2 = 80_000e18; // token0 in; ~76k net at B≈2 eats ~37k of the 50k token1 wall
        uint128 pure2 = pair.pureCurveOut(false, amountIn2);
        Ledger memory t1Before = pair.ledger1();
        vm.recordLogs();
        uint256 out2 = _swap(amountIn2, false);
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 1, "stale wall harvested first");
        assertEq(fills2[0].tick, gapTick, "harvest at the stale wall's tick");
        assertEq(fills2[0].priceB, bGap, "harvest at exactly B");
        assertEq(pair.ledger1().pricingReserve, t1Before.pricingReserve, "no curve movement before the wall is done");
        assertEq(out2, fills2[0].filledInput, "taker output == the wall fill only");
        assertGt(out2, uint256(pure2), "taker beats the same-size curve swap (stale wall below the market)");
        assertGe(pair.spotWad(), spotAfterNudge, "price path monotone after the harvest");
        _assertWedgeBoth();
    }

    /// @notice A wall LARGER than the swap pins the
    /// price at B (taker-limited partial fill, zero residual), then the retained lpFee pushes the spot EPSILON past B
    /// — the partially-filled wall goes stale; NO revert anywhere.
    /// The next opposing swap harvests the REMAINDER directly at B (stale branch), again with no curve movement.
    function test_epsilonStaleAfterPinnedFill() public {
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        // wall >> swap ⇒ pinned partial fill. Sized WITHIN the token0 lend budget (lendFactorBps·pricingReserve/BPS
        // == 1x·2M == 2M) so the order is admitted LENT and its yield-leg resting (`_wallResting`) is nonzero.
        _place(maker, true, 1_500_000e18, tick);

        vm.recordLogs();
        uint256 out1 = _swap(500_000e18, true);
        Fill[] memory fills1 = _decodeFills();
        assertGt(out1, 0, "pinned swap succeeds");
        assertEq(fills1.length, 1, "pinned partial fill");
        assertLt(fills1[0].filledInput, 1_500_000e18, "partial (taker-limited)");
        // the lpFee push moved the spot strictly past B ⇒ the (still mostly resting) wall is now epsilon-stale.
        assertLt(pair.spotWad(), b, "lpFee pushed the spot epsilon past B (wall stale)");
        uint256 restingAfter1 = _wallResting(tick, true);
        assertGt(restingAfter1, 0, "wall still resting (stale)");

        // harvest: the next opposing swap fills the REMAINDER directly at B, before any curve movement.
        Ledger memory t0Before = pair.ledger0();
        vm.recordLogs();
        uint256 out2 = _swap(300_000e18, true); // still smaller than the remaining wall ⇒ taker-limited again
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 1, "stale remainder harvested");
        assertEq(fills2[0].tick, tick, "at the same tick");
        assertEq(fills2[0].priceB, b, "at exactly B");
        assertEq(pair.ledger0().pricingReserve, t0Before.pricingReserve, "zero residual: no curve movement");
        assertLt(_wallResting(tick, true), restingAfter1, "the remainder shrank");
        assertGt(out2, 0, "taker got the wall fill");
        _assertWedgeBoth();
    }

    /// @notice (FALLING) A COMMITTED REPEG that moves the spot down THROUGH a resting token0-sell wall leaves
    /// the wall AT REST — not skipped, not consumed, not cancelled (the "repeg" entry of the stale-priority
    /// traversal list, {UniPoolPairSweep}'s header). The committing swap is an OPPOSITE-grid (rising) dust swap
    /// whose sweep runs only the token1 grid, so its flow cannot touch the token0 wall by construction — the spot
    /// crosses B via {UniPoolPairRepeg._tryRepeg} alone (pinned by the byte-identical wall-free preview landing).
    /// Then: (a) the wall is fully resting AND cancellable within the cooldown with its intact escrow (the
    /// traversed exemption); (b) the NEXT opposing flow fills it FIRST at exactly B, before any residual reaches
    /// the AMM (stale-priority, best price first — strictly beats the pure-curve control); (c) the maker's
    /// exchange is fee-free at the raw B (receives exactly B) while the taker pays the whole-input fee on its WHOLE
    /// amountIn.
    function test_repegNudgeLeavesWallAtRestFalling() public {
        RepegNudge memory n;
        _repegNudgeCross(n, true);
        _repegNudgeAssertAtRest(n, true); // the crossed grid is token0 (token0-sellers fill on a falling spot)
        _repegNudgeHarvest(n, true);
    }

    /// @notice (RISING mirror) A COMMITTED REPEG that moves the spot up THROUGH a resting token1-sell wall
    /// leaves the wall AT REST, and the next opposing (rising) flow harvests it first at exactly B with the
    /// whole-input taker fee and the fee-free maker leg — the upward mirror of
    /// {test_repegNudgeLeavesWallAtRestFalling} (the repeg crosses in BOTH directions; the trigger here is a
    /// FALLING dust swap, whose sweep runs only the token0 grid).
    function test_repegNudgeLeavesWallAtRestRising() public {
        RepegNudge memory n;
        _repegNudgeCross(n, false);
        _repegNudgeAssertAtRest(n, false); // the crossed grid is token1 (token1-sellers fill on a rising spot)
        _repegNudgeHarvest(n, false);
    }

    /* ─────────── (19) placement gates + the traversed-cancel exemption
    ─────────── */

    /// @notice BORN-STALE placement reverts {UniPoolPairOrderWouldCross}: a token0-sell wall must rest
    /// strictly BELOW spot, a token1-sell wall strictly ABOVE (raw-spot units, the pinned direction model). Both
    /// crossed sides revert — at the first tick past spot AND deep into the crossed region — while the resting
    /// sides
    /// still place. The exact `B == spot` boundary is INCLUSIVE-crossed, pinned on the exposed predicate (the raw
    /// spot lattice never lands exactly on a tick B end-to-end, so e2e equality is unconstructible).
    function test_bornStalePlacementReverts() public {
        int24 st = _spotTick();
        uint256 spot = pair.spotWad();
        assertLt(
            TickMath._calcPriceAtTick(st, OnePercentGrid.GRID), spot, "B(st) strictly below spot (generic genesis)"
        );
        assertGt(TickMath._calcPriceAtTick(st + 1, OnePercentGrid.GRID), spot, "B(st+1) strictly above spot");

        token0.mint(maker, 10_000e18);
        token1.mint(maker, 10_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        // token0-sell on the crossed side (B >= spot): the first tick above spot and a far one both revert.
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrderTracked(true, st + 1, 1000e18, true, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrderTracked(true, st + 40, 1000e18, true, address(0));
        // token1-sell on the crossed side (B <= spot): the first tick below spot and a far one both revert.
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrderTracked(false, st, 1000e18, true, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrderTracked(false, st - 40, 1000e18, true, address(0));
        // the RESTING sides still place fine (the gate does not over-reject).
        pair.placeOrderTracked(true, st, 1000e18, true, address(0)); // B(st) < spot: token0-sell rests below
        pair.placeOrderTracked(false, st + 1, 1000e18, true, address(0)); // B(st+1) > spot: token1-sell rests above
        vm.stopPrank();

        // the INCLUSIVE boundary B == spot, pinned on the predicate seam (both grids), with one-wei sensitivity.
        assertTrue(pair.isTraversedAt(true, spot, spot), "token0 grid: B == spot is crossed (inclusive)");
        assertTrue(pair.isTraversedAt(false, spot, spot), "token1 grid: B == spot is crossed (inclusive)");
        assertFalse(pair.isTraversedAt(true, spot - 1, spot), "token0 grid: B one wei below spot rests");
        assertFalse(pair.isTraversedAt(false, spot + 1, spot), "token1 grid: B one wei above spot rests");
    }

    function test_createPairWithConfig_leavesTheCurveAndBothSupplyIndicesInitialized() public view {
        (,,, uint256 invariantD,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertGt(invariantD, 0, "the genesis mint seeds D in the creation call");
        assertGe(pair.ledger0().supplyIndex, RAY, "token0 supply index seeded by initialize");
        assertGe(pair.ledger1().supplyIndex, RAY, "token1 supply index seeded by initialize");
    }

    /// @notice A dust order below the token side's raw minimum reverts {UniPoolPairOrderBelowMinimum}; exactly
    /// the floor passes. Anti dust-grief: under stale-priority a wall imposes a fill on the next taker.
    function test_orderMinimumEnforced() public {
        int24 tick = _spotTick(); // legal resting tick for a token0-sell
        token0.mint(maker, 1e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(true, tick, uint128(1e15 - 1), true, address(0)); // one wei below the raw token0 floor
        // (precision == 1)
        (uint256 id,) = pair.placeOrderTracked(true, tick, uint128(1e15), true, address(0)); // exactly the floor passes
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, maker, "floor-sized order placed");
    }

    /// @notice `setMinTokenAmount` gates: the deploy default is the prior fixed constant byte-exact on both raw
    /// per-token floors, the pair setter is factory-only and typed-rejects a below-value-floor set (the live
    /// security floor since the clamp), a valid set emits `MinTokenAmountUpdated` and sticks on ONLY the chosen side,
    /// and the factory passthrough enforces the configurator role + non-empty pairs (no factory-level default).
    function test_minTokenAmountSetterGatesEventPassthrough() public {
        // default preserved byte-exact on both raw per-token floors (18-dec tokens: precision 1 ⇒ raw == normalized).
        (uint128 f0, uint128 f1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(f0, DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE, "deploy default token0");
        assertEq(f1, 1e15, "the prior fixed constant's value, byte-exact token1");

        // non-factory caller cannot touch the knob.
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setMinTokenAmount(true, 1e18);

        // a below-value-floor set is typed-rejected: the floor is live security config since the clamp.
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector);
        pair.setMinTokenAmount(true, 0);

        // a valid set emits and sticks on ONLY the chosen side.
        vm.prank(address(factory));
        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.MinTokenAmountUpdated(true, 2e15);
        pair.setMinTokenAmount(true, 2e15);
        (f0, f1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(f0, 2e15, "token0 knob updated");
        assertEq(f1, 1e15, "token1 knob untouched");

        // factory passthrough: configurator-only + non-empty pairs; zero bounces off the pair through the passthrough
        // too.
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", maker, keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setMinTokenAmount(false, 3e15, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setMinTokenAmount(false, 3e15, new IUniPoolPair[](0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector);
        factory.setMinTokenAmount(false, 0, pairs);
        factory.setMinTokenAmount(false, 3e15, pairs);
        (, f1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(f1, 3e15, "factory passthrough updated the token1 floor");
    }

    /// @notice A raised per-token floor gates placement on each grid at the exact boundary (floor − 1 raw wei
    /// reverts, the floor passes, and the old 1e15 default — legal pre-raise — now reverts too); a set whose
    /// value-equivalent falls below `MIN_TOKEN_AMOUNT_VALUE_FLOOR` (raw 1 on an 18-dec side) is rejected at the
    /// setter, so the wei-order regime is no longer reachable (the floor is live security config since the clamp).
    function test_minTokenAmountNewFloorAppliedBothSidesBoundaries() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(true, 1e18, pairs); // raise the token0 floor 1000x
        factory.setMinTokenAmount(false, 1e18, pairs); // raise the token1 floor 1000x

        int24 tick0 = _spotTick(); // token0-sell wall: rests below spot
        int24 tick1 = _spotTick() + 1; // token1-sell wall: rests strictly above spot (the mirrored anti-crossed)

        // token0-sell side (18-dec token: precision == 1, raw units).
        token0.mint(maker, 3e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(true, tick0, uint128(1e18 - 1), true, address(0)); // one raw wei below the raised token0
        // floor
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(true, tick0, uint128(1e15), true, address(0)); // the OLD default, legal pre-raise, now
        // below
        // the floor
        (uint256 id0,) = pair.placeOrderTracked(true, tick0, uint128(1e18), true, address(0)); // exactly the raised
        // floor
        // passes
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getOrder(id0).owner, maker, "token0 floor-sized order placed");

        // token1-sell side: its own raw floor gates the other token's grid.
        token1.mint(maker2, 3e18);
        vm.startPrank(maker2);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(false, tick1, uint128(1e18 - 1), true, address(0));
        (uint256 id1,) = pair.placeOrderTracked(false, tick1, uint128(1e18), true, address(0));
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getOrder(id1).owner, maker2, "token1 floor-sized order placed");

        // LOWER boundary: raw 1 on an 18-dec side has value-equivalent 1 < MIN_TOKEN_AMOUNT_VALUE_FLOOR, so the
        // setter rejects it on both grids and directly through the factory passthrough.
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector);
        factory.setMinTokenAmount(true, 1, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector);
        factory.setMinTokenAmount(false, 1, pairs);
    }

    function test_setMinTokenAmount_revertsBelowValueFloor() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        uint128 floor = uint128(Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector);
        factory.setMinTokenAmount(true, floor - 1, pairs);
        factory.setMinTokenAmount(true, floor, pairs);
        (uint128 f0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(f0, floor, "exactly the value floor is admitted on the 18-dec side");
    }

    /// @notice (anti-poison) A new order may only join a live exec sub-bucket whose factor is at or above
    /// {UniPoolPairExecMath.MIN_ENTRY_FACTOR}, so a later dust fill can't mass-close it. Just below the threshold the
    /// join reverts {UniPoolPairOrderTickExhausted}; exactly at it the join succeeds — pinned on BOTH sub-buckets
    /// (non-lent dead, lent), since the shared join path selects the bucket by the lend flag before the gate.
    function test_placeOrder_revertsJoiningBucketBelowMinEntryFactor() public {
        int24 tick = _spotTick() - 2; // token0-sell wall, strictly below spot (legal resting side)
        uint256 minFactor = ExecMath.MIN_ENTRY_FACTOR;

        _place(maker, true, 1e18, tick, false); // NON-LENT (dead) sub-bucket
        pair.pokeExecFactor(tick, true, false, minFactor - 1);
        token0.mint(maker2, 1e18);
        vm.startPrank(maker2);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector);
        pair.placeOrderTracked(true, tick, 1e18, false, address(0));
        vm.stopPrank();
        pair.pokeExecFactor(tick, true, false, minFactor);
        uint256 okDead = _place(maker2, true, 1e18, tick, false);
        assertEq(
            IUniPoolPair(address(pair)).getOrder(okDead).owner,
            maker2,
            "join at exactly MIN_ENTRY_FACTOR admitted (dead)"
        );

        int24 tickL = _spotTick() - 3; // LENT sub-bucket (its own factor; default lend budget admits these)
        _place(maker, true, 1e18, tickL, true);
        pair.pokeExecFactor(tickL, true, true, minFactor - 1);
        token0.mint(maker2, 1e18);
        vm.startPrank(maker2);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector);
        pair.placeOrderTracked(true, tickL, 1e18, true, address(0));
        vm.stopPrank();
        pair.pokeExecFactor(tickL, true, true, minFactor);
        uint256 okLent = _place(maker2, true, 1e18, tickL, true);
        assertEq(
            IUniPoolPair(address(pair)).getOrder(okLent).owner,
            maker2,
            "join at exactly MIN_ENTRY_FACTOR admitted (lent)"
        );
    }

    /// @notice (fund-loss prevention) A tick whose live bucket has been poisoned down to factor 1 cannot
    /// absorb a victim's large order: the placement reverts at the door, so the victim never deposits into a bucket a
    /// single dust fill could mass-close. Joining at `entryFactor == 1`, the victim would have nearly its whole deposit
    /// orphaned by a 1-wei fill that bumps the version. Here the victim keeps every wei.
    function test_poisonedTickRejectsVictimLargeOrder() public {
        address victim = address(0x5155);
        int24 tick = _spotTick() - 2;
        _place(maker, true, 1e18, tick, false); // attacker's seed order opens the dead bucket
        pair.pokeExecFactor(tick, true, false, 1); // drive it to the poisoned factor a near-full grind reaches

        uint128 victimSize = 1e24; // a large deposit a poisoned factor would mass-close for dust
        token0.mint(victim, victimSize);
        vm.startPrank(victim);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector);
        pair.placeOrderTracked(true, tick, victimSize, false, address(0));
        vm.stopPrank();

        assertEq(token0.balanceOf(victim), victimSize, "victim kept the whole deposit (never entered escrow)");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucketDead(tick, true).count, 1, "only the attacker's seed order rests"
        );
    }

    /* ─────────── (20) liquidation interleave, dominance/conservation, fee
    invariance ─────────── */

    /// @notice INTRA-TX ordering: {swap} runs `liquidateUntilStable` BEFORE the sweep and the sweep
    /// captures `spot0` AFTER it, so a wall the liquidation's collateral sell traverses inside the SAME tx is already
    /// classified stale by that tx's sweep and harvested immediately at B (a free property of the ordering — pinned
    /// here: LiquidatedTick and the wall's OrderFilled(B) in ONE swap call).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidationThenSweepHarvestsSameTx() public {
        // (1) six token0 loans on adjacent tight margins (+2..+7; ~15k each, within the per-tick borrow cap). Token0
        // loans liquidate on the INVERTED reserve-ratio tick, which RISES as the raw spot falls; their token1
        // collateral (~47k aggregate) is SOLD into the pool at liquidation, pushing the CURVE spot down ~0.8% — more
        // than the ≤0.55% wall gap below, so the sale deterministically traverses the wall. The margins stay TIGHT so
        // the liquidations fire barely past their level (a deeply-underwater seizure trades far off-market, shrinks
        // D, and trips tweakPrice's virtual-price monotonicity — a pre-existing liquidation property out of scope).
        int24 liqTarget;
        for (int16 m = 2; m <= 7; m++) {
            liqTarget = _borrowToken0Tight(15_000e18, m);
        }

        // (2) push the MARGINAL-basis liquidation tick past the deepest liquidation level with sequential falling
        // (token0-out) swaps. The protocol prices liquidation off the marginal spot (the band's orientation), NOT the
        // raw reserve ratio, so this drives the spot-space band's tracked quantity ({_marginalLiqTick0}). The band
        // is frozen within the block — nothing liquidates during the pushes; step (4)'s decay warp lets `priceBuy`
        // catch up to the pushed spot, making the loans liquidatable in step (5).
        for (uint256 i = 0; i < 400 && _marginalLiqTick0() < liqTarget; i++) {
            _swap(10_000e18, true);
        }
        assertGe(_marginalLiqTick0(), liqTarget, "push loop drove the marginal spot past every liquidation level");

        // (2b) if needed, shrink the gap between the curve spot and the first tick below it to ≤ 0.55% with tiny
        // nudges (the ~0.8% liquidation sale must cross it).
        for (uint256 i = 0; i < 30; i++) {
            uint256 spotNow = pair.spotWad();
            if (spotNow - TickMath._calcPriceAtTick(_spotTick(), OnePercentGrid.GRID) <= spotNow * 55 / 10_000) {
                break;
            }
            _swap(5000e18, true);
        }
        {
            uint256 spotNow = pair.spotWad();
            assertLe(
                spotNow - TickMath._calcPriceAtTick(_spotTick(), OnePercentGrid.GRID),
                spotNow * 55 / 10_000,
                "wall gap nudged to <= 0.55%"
            );
        }

        // (3) place a token0-sell wall at the FIRST tick below the (now lower) spot — legal (B < spot).
        int24 wallTick = _spotTick();
        uint256 bWall = TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID);
        _place(maker, true, 30_000e18, wallTick);

        // (4) let the blend catch up so the loans become detectably liquidatable.
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);

        // (5) ONE tiny token0-out swap: its own flow (~0.03% of the reserve) cannot reach the wall — only the
        // liquidation's collateral sell can. swap() liquidates first (spot falls through the wall), then sweeps:
        // the wall is stale wrt the post-liquidation spot and harvested at exactly B, same tx.
        vm.recordLogs();
        uint256 out = _swap(1000e18, true);
        assertGt(out, 0, "trigger swap succeeded");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 liqSig = IUniPoolPairCore.LiquidatedTick.selector;
        bytes32 fillSig = IUniPoolPairCore.OrderFilled.selector;
        bool sawLiquidation;
        bool sawHarvest;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == liqSig) sawLiquidation = true;
            if (logs[i].topics[0] == fillSig) {
                assertTrue(sawLiquidation, "the harvest fill came AFTER the liquidation in the same tx");
                assertEq(
                    int24(uint24(uint256(logs[i].topics[1]) >> 232)), wallTick, "harvested the liquidation-crossed wall"
                );
                OrderFilledData memory fd = abi.decode(logs[i].data, (OrderFilledData));
                assertEq(fd.makerOutput, Sweep._outToIn(true, fd.filledInput, bWall, 1, 1), "harvest at exactly B");
                sawHarvest = true;
            }
        }
        assertTrue(sawLiquidation, "the trigger swap liquidated (setup sanity)");
        assertTrue(sawHarvest, "the same tx's sweep harvested the just-traversed wall");
        _assertWedgeBoth();
    }

    /// @notice Dominance + conservation on a mixed wall+curve swap, as WEAK inequalities/exact sums:
    /// (i) the taker's output with a wall in the path >= the same-size pure-curve output (the wall at B weakly
    /// dominates the curve at/beyond B — the whole-input fee model's soundness fact; 1-wei pool-favoring rounding
    /// dust
    /// allowed);
    /// (ii) EXACT input conservation `protocolFee + Σ takerPaid + reserveInDelta == amountIn` (equivalently
    /// `net == Σ takerPaid + residualNetIn`; the makers are credited the floors, the crumbs stay in the pair).
    function test_dominanceAndConservation() public {
        int24 tick = _spotTick();
        _place(maker, true, 150_000e18, tick);
        Ledger memory t1Before = pair.ledger1();
        uint128 amountIn = 400_000e18;
        uint128 pure_ = pair.pureCurveOut(true, amountIn);

        vm.recordLogs();
        uint256 takerOut = _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();
        assertGt(fills.length, 0, "the wall participated");

        // (i) weak dominance (strict in practice: the wall prices the filled volume at B, above the curve's path).
        assertGe(takerOut + 1, uint256(pure_), "wall-path output >= pure-curve output (weak dominance)");
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 protocolFee = uint256(amountIn) * protocolSwapFeePips / PIPS;
        uint256 makerNet;
        uint256 takerPaid;
        for (uint256 i = 0; i < fills.length; i++) {
            makerNet += fills[i].filledOutput;
            takerPaid += _takerPaid(fills[i]);
        }
        uint256 reserveInDelta = uint256(pair.ledger1().pricingReserve) - t1Before.pricingReserve;
        assertEq(protocolFee + takerPaid + reserveInDelta, uint256(amountIn), "input conservation exact");
        assertLe(takerPaid - makerNet, fills.length, "under one raw unit per wall-limited fill stays in the pair");
        _assertWedgeBoth();
    }

    /// @notice (the KEYSTONE) whole-input fee-invariance LOCK: the fee charged is a function of
    /// `amountIn` ONLY, identical whether the flow lands on walls or the curve. Same swap with and without a wall:
    /// (a) identical `protocolFeesAccumulated` delta (protocol leg, to the wei); (b) identical retained `lpFee`,
    /// measured as `reserveInDelta + Σ takerPaid == amountIn − protocolFee` on BOTH runs (no walls ⇒ Σ
    /// takerPaid = 0).
    /// This
    /// invariance is the soundness fact stale-priority rests on (a wall at B weakly dominates the curve at/beyond B
    /// only because the fee does not discriminate the legs); any future per-leg fee trips this test.
    function test_feeInvarianceOptionALock() public {
        uint128 amountIn = 400_000e18;

        // control run: NO walls.
        uint256 protocolFeeDeltaNoWalls;
        uint256 reserveDeltaNoWalls;
        {
            uint256 snap = vm.snapshotState();
            Ledger memory before = pair.ledger1();
            _swap(amountIn, true);
            protocolFeeDeltaNoWalls = pair.ledger1().protocolFeesAccumulated - before.protocolFeesAccumulated;
            reserveDeltaNoWalls = uint256(pair.ledger1().pricingReserve) - before.pricingReserve;
            vm.revertToState(snap);
        }

        // wall run: one wall in the path absorbs part of the flow.
        _place(maker, true, 150_000e18, _spotTick());
        Ledger memory w1Before = pair.ledger1();
        vm.recordLogs();
        _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "the wall filled in the wall run");
        uint256 protocolFeeDeltaWalls = pair.ledger1().protocolFeesAccumulated - w1Before.protocolFeesAccumulated;
        uint256 reserveDeltaWalls = uint256(pair.ledger1().pricingReserve) - w1Before.pricingReserve;

        // (a) protocol fee identical to the wei: fee = f(amountIn) only.
        assertEq(protocolFeeDeltaWalls, protocolFeeDeltaNoWalls, "protocolFee delta invariant to walls");
        assertEq(reserveDeltaNoWalls, uint256(amountIn) - protocolFeeDeltaNoWalls, "no-wall run: lpFee fully retained");
        assertEq(
            reserveDeltaWalls + _takerPaid(fills[0]),
            uint256(amountIn) - protocolFeeDeltaWalls,
            "wall run: same whole-input fee (the maker leg is the only difference)"
        );
    }

    /// @notice The whole-input fee-invariance LOCK holds with the DYNAMIC fee ON: the rate is resolved once from the
    /// pre-swap state and the gross `amountIn` ({UniPoolPairFees.swapFeePips}), so the charged fee stays identical
    /// whether the flow lands on walls or the curve — the same (a)/(b) assertions as
    /// {test_feeInvarianceOptionALock}, under an imbalance-scaled LP rate.
    function test_feeInvarianceOptionALock_dynamicFeeOn() public {
        _enableDynamicFee(140_000, 23e14);
        uint128 amountIn = 400_000e18;

        uint256 protocolFeeDeltaNoWalls;
        uint256 reserveDeltaNoWalls;
        {
            uint256 snap = vm.snapshotState();
            Ledger memory before = pair.ledger1();
            _swap(amountIn, true);
            protocolFeeDeltaNoWalls = pair.ledger1().protocolFeesAccumulated - before.protocolFeesAccumulated;
            reserveDeltaNoWalls = uint256(pair.ledger1().pricingReserve) - before.pricingReserve;
            vm.revertToState(snap);
        }

        _place(maker, true, 150_000e18, _spotTick());
        Ledger memory w1Before = pair.ledger1();
        vm.recordLogs();
        _swap(amountIn, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "the wall filled in the wall run");
        uint256 protocolFeeDeltaWalls = pair.ledger1().protocolFeesAccumulated - w1Before.protocolFeesAccumulated;
        uint256 reserveDeltaWalls = uint256(pair.ledger1().pricingReserve) - w1Before.pricingReserve;

        assertEq(protocolFeeDeltaWalls, protocolFeeDeltaNoWalls, "protocolFee delta invariant to walls (dynamic rate)");
        assertEq(reserveDeltaNoWalls, uint256(amountIn) - protocolFeeDeltaNoWalls, "no-wall run: lpFee fully retained");
        assertEq(
            reserveDeltaWalls + _takerPaid(fills[0]),
            uint256(amountIn) - protocolFeeDeltaWalls,
            "wall run: same whole-input dynamic fee (the maker leg is the only difference)"
        );
    }

    /// @notice The wall-aware quote contract survives the DYNAMIC fee: `quoteAmountOut` == the same-state `swap` to the
    /// wei on
    /// a wall-bearing sweep (both resolve the rate through the one {UniPoolPairFees.swapFeePips} on the same
    /// pre-swap state).
    function test_quoteAmountOutMatchesSwap_dynamicFeeOnWithWall() public {
        _enableDynamicFee(140_000, 23e14);
        _place(maker, true, 150_000e18, _spotTick());

        uint128 amountIn = 400_000e18;
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        uint256 actualOut = _swap(amountIn, true);
        assertEq(actualOut, quotedOut, "wall-aware quote == execution with the dynamic fee on");
    }

    /// @dev One fuzz step: try the swap; on success assert every fill leg priced at exactly its tick's B (no value
    /// leak, ±2 wei for the taker-limited double-conversion floor) and that the wall only ever SHRANK; on a revert
    /// (the curve-liquidity domain limit — the only revert left on this path) assert the full rollback. Returns the
    /// wall's resting shares after the step.
    function _fuzzSwapStep(uint128 amountIn, bool isToken0Out, int24 wallTick, uint256 restingIn)
        private
        returns (uint256 restingOut)
    {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            vm.stopPrank();
            Fill[] memory fills = _decodeFills();
            for (uint256 i = 0; i < fills.length; i++) {
                uint256 b = TickMath._calcPriceAtTick(fills[i].tick, OnePercentGrid.GRID);
                assertEq(fills[i].priceB, b, "fill leg priced at its exact B");
                uint256 expectedOut =
                    isToken0Out ? fills[i].filledInput.fullMulDiv(WAD, b) : fills[i].filledInput.fullMulDiv(b, WAD);
                // taker-limited legs spend the exact remaining budget, whose round-trip through the two B-conversions
                // floors by up to one unit of the price ratio each way: tolerance = 2 + b/WAD + WAD/b (wei).
                assertApproxEqAbs(
                    fills[i].filledOutput, expectedOut, 2 + b / WAD + WAD / b, "maker leg == filledInput valued at B"
                );
            }
            restingOut = _wallResting(wallTick, isToken0Out);
            assertLe(restingOut, restingIn, "the wall only ever shrinks (never value-created)");
        } catch {
            vm.stopPrank();
            restingOut = _wallResting(wallTick, isToken0Out);
            assertEq(restingOut, restingIn, "revert rolled back whole (wall untouched)");
        }
    }

    /// @notice STALE-PRIORITY FUZZ (the invariant is
    /// filled-or-resting). Fuzz {wall tick offset from spot, swap amountIn, direction}: place a LONE wall on its
    /// resting side, run the swap, then ONE opposing follow-up swap (the harvest direction). On EVERY input: no
    /// stale-priority revert exists (the only accepted revert is the curve-liquidity domain limit, in which case the
    /// state rolled back whole); every fill leg prices at exactly its B (never value-leaked); the wall only ever
    /// SHRINKS — after the follow-up it is either fully filled at B or still resting (possibly partially) — and the
    /// wedge holds on both sides throughout. The offset spans in- AND out-of-reconstruction-bracket ticks and the
    /// amountIn spans unreached / exact / partial / traversed (lpFee push included: DEFAULT fees), so every stop
    /// condition and the stale harvest are exercised.
    function testFuzz_stalePriorityLoneWall(uint16 rawOffset, uint128 rawAmountIn, bool isToken0Out) public {
        int16 offset = int16(int256(uint256(rawOffset % 40) + 1));
        int24 st = _spotTick();
        int24 wallTick = isToken0Out ? st - offset : st + offset;
        uint128 amountIn = uint128(bound(rawAmountIn, 1000e18, 4_000_000e18));

        _place(maker, isToken0Out, 50_000e18, wallTick);
        uint256 resting0 = _wallResting(wallTick, isToken0Out);
        assertGt(resting0, 0, "lone wall placed with resting shares");

        // the fuzzed swap, then ONE opposing follow-up (same taker direction == the wall's fill direction).
        uint256 resting1 = _fuzzSwapStep(amountIn, isToken0Out, wallTick, resting0);
        uint256 resting2 = _fuzzSwapStep(200_000e18, isToken0Out, wallTick, resting1);

        // terminal state: fully filled (version bumped, nothing resting) OR still resting (possibly partially) —
        // never anything else; and the ledgers stayed wedge-sound.
        if (IUniPoolPair(address(pair)).getExecTickVersion(wallTick, isToken0Out) != 0) {
            assertEq(resting2, 0, "fully-consumed wall has nothing resting");
        }
        _assertWedgeBoth();
    }

    /// @notice (FALLING) Fill first, HEAVY borrow of the OUTPUT side AFTER the fill, then collect: the maker is
    /// paid the FULL reserved token1 slice REAL, to the wei. The borrow is sized so a strict gate's value is below the
    /// owed slice (asserted) — such a gate would defer this exact payout to a claim even though the taker's payment
    /// had physically arrived at fill time and was never borrowable.
    function test_r3CollectPaysRealAfterPostFillBorrowFalling() public {
        int24 tick = _spotTick();
        uint256 orderId = _place(maker, true, 8000e18, tick); // token0-sell wall; output ≈ 4k token1 at B ≈ 2.0
        _swap(400_000e18, true); // falling swap reaches B and fully fills the wall
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "wall fully filled (version bumped)");

        uint256 reserved = pair.getExecBucket0AtVersion(tick, 0).outputOwed;
        assertGt(reserved, 0, "output reserved at fill");
        assertEq(pair.ledger1().fillClaimsOwed, reserved, "fillClaimsOwed == bucket outputOwed (class invariant)");

        // HEAVY borrow AFTER the fill: drain token1 (the maker's output side) past the reserved amount. The borrow
        // gate prices on the LAGGED virtual reserves, so let the blend decay past the big swap first (no loans are
        // open ⇒ no interest accrues ⇒ the reserved fixed claim and all exact assertions below are unaffected).
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        _r3Borrow(false, 6000e18, 24);
        assertGt(pair.ledger1().totalBorrowed, reserved, "output side utilized beyond the reservation");
        // the scenario BITES: a strict gate's value cannot cover the owed slice.
        assertLt(_preFoldStrictFree(false), reserved, "a strict gate would defer this payout");
        _assertR3IdentityBoth(); // and yet the netted base covers it — the backing never left

        uint256 t1Before = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(claimed, 0, "no deferral: filled = set aside = 100% claimable, always");
        assertEq(collected, reserved, "collected the FULL reserved slice, to the wei");
        assertEq(token1.balanceOf(maker) - t1Before, collected, "paid in real tokens");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "fill reservation fully released");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @notice (RISING mirror) Same guarantee in the rising direction: token1-sell wall filled by a rising
    /// swap, then a HEAVY token0 borrow AFTER the fill, then collect ⇒ the full reserved token0 slice, real, to the
    /// wei (a strict gate's value is asserted below the owed slice).
    function test_r3CollectPaysRealAfterPostFillBorrowRising() public {
        int24 tick = _spotTick() + 1;
        uint256 orderId = _place(maker, false, 4000e18, tick); // token1-sell wall; output ≈ 8k token0 at B ≈ 2.0
        _swap(400_000e18, false); // rising swap crosses the tick and fully fills the wall
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, false), 1, "wall fully filled (version bumped)");

        uint256 reserved = pair.getExecBucket1AtVersion(tick, 0).outputOwed;
        assertGt(reserved, 0, "output reserved at fill");
        assertEq(pair.ledger0().fillClaimsOwed, reserved, "fillClaimsOwed == bucket outputOwed (class invariant)");

        // HEAVY borrow AFTER the fill: drain token0 (the maker's output side) past the reserved amount (virtual
        // reserves decayed first — see the falling test's note; no loans open ⇒ nothing accrues).
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        _r3Borrow(true, 15_000e18, 24);
        assertGt(pair.ledger0().totalBorrowed, reserved, "output side utilized beyond the reservation");
        assertLt(_preFoldStrictFree(true), reserved, "a strict gate would defer this payout");
        _assertR3IdentityBoth();

        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(claimed, 0, "no deferral");
        assertEq(collected, reserved, "collected the FULL reserved slice, to the wei");
        assertEq(token0.balanceOf(maker) - t0Before, collected, "paid in real tokens");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "fill reservation fully released");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @notice Cancel-with-yield keeps `orderBalance` PRINCIPAL-EXACT: two makers rest 1000 each,
    /// interest accrues (token0 loans) and is REALIZED by a repay, then A cancels — A is PAID principal + yield (all
    /// real, the yield leg out of the realized surplus) but the aggregate is debited by A's PRINCIPAL only, leaving
    /// exactly B's 1000 booked. The earlier booking debited principal+yield (the smear), under-counting B's escrow in
    /// every surplus gate by A's yield.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_r3CancelKeepsOrderBalancePrincipalExact() public {
        uint256 idA = _place(maker, true, 1000e18, 60);
        uint256 idB = _place(maker2, true, 1000e18, 58);
        assertEq(pair.ledger0().orderBalance, 2000e18, "both principals booked");

        // interest accrues on token0 for a year and is REALIZED into the side's physical surplus by the full repay.
        LoanId loanId = _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0(loanId);

        // BINARY payout arithmetic (both orders LENT, L was RAY at placement): the whole input is the yield leg, so
        // the maker is owed `1000 · L` (no dead leg) — the full supplier payout on the admitted-lent principal.
        uint256 supplyIdx = pair.ledger0().supplyIndex;
        uint256 yieldLeg = 1000e18; // LENT ⇒ the whole input is the yield leg (shares == principal at L == RAY)
        uint256 expectPayout = (1000e18 - yieldLeg) + (yieldLeg * supplyIdx) / RAY; // 0 dead + 1000·L, floor
        assertGt(expectPayout, 1000e18, "yield leg non-zero (a lent order earns supplier yield)");

        // A cancels: paid principal + yield REAL (realized surplus covers the yield leg), booking debit = principal.
        uint256 balA = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(idA, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - balA, expectPayout, "A paid principal + yield, all real");
        assertEq(pair.ledger0().orderBalance, 1000e18, "aggregate principal-exact: B's full principal intact");

        // B cancels identically; the aggregate drains to exactly zero (no smear residue in either direction).
        uint256 balB = token0.balanceOf(maker2);
        vm.prank(maker2);
        pair.cancelOrder(idB, 0, false, address(0));
        assertEq(token0.balanceOf(maker2) - balB, expectPayout, "B paid principal + yield, all real");
        assertEq(pair.ledger0().orderBalance, 0, "aggregate drained to exactly zero");

        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @notice A cancel with accrued-but-UNREALIZED yield is BLOCKED, then pays
    /// the maker WHOLE once the growth realizes. In the L > RAY, realized-surplus == 0 state (the NORMAL accrued state:
    /// interest booked in `L`, cash not yet repaid) the cancel base is exactly the raw custody (`orderBalance == 1000`)
    /// while the resting VALUE carries the growth (`dead + shares·L > 1000`), so `base < r.value` ⇒ the cancel
    /// REVERTS
    /// {UniPoolPairInsufficientLiquidity} (the block-and-retry model removed the partial-re-anchor path; the unfunded
    /// growth is not
    /// physically present, so no partial pay is possible). The maker RETRIES after a repay REALIZES the growth into the
    /// side's physical surplus: the base now covers the full value and the whole order cancels REAL, paying exactly the
    /// original deposit's dead principal + yield-leg growth, to wei dust — no claim, custody fully unwound.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCancelFrontsUnrealizedGrowthThenUnwindsOnRepay() public {
        uint256 orderId = _place(maker, true, 1000e18, 60); // B(60) ≈ 1.82 < spot ≈ 2: legal resting side

        // accrue a year of UNREALIZED token0 interest (borrow, warp, NO repay): `L` grows while the side's realized
        // surplus stays 0, so the LENT order's grown resting value `shares·L > 1000` exceeds present physical.
        LoanId loanId = _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        uint256 supplyIdx = pair.ledger0().supplyIndex;
        uint256 yieldLeg = 1000e18; // LENT ⇒ the whole input is the yield leg (shares minted at L == RAY)
        uint256 entitled = (1000e18 - yieldLeg) + yieldLeg * supplyIdx / RAY; // == r.value (0 dead + yield·L, floor)
        assertGt(entitled, 1000e18 + 1e12, "unrealized growth is material");

        // ROUTE-BY-STATUS FRONT: a LENT cancel is a grown-value exit — the reserve ADVANCES the unrealized
        // yield,
        // so the cancel SUCCEEDS immediately and pays the full grown value; the advance is recorded in `frontedYield`
        // (never block-and-retry while the reserve can cover it, never a deferred claim).
        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 paid = pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - balBefore, paid, "paid real (no claim)");
        assertApproxEqAbs(uint256(paid), entitled, 4, "paid the grown value (principal + fronted yield)");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order cancelled in full (pruned)");
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the reserve fronted the unrealized yield");
        assertLe(
            uint256(uint128(IUniPoolPair(address(pair)).getFrontedYield(true))),
            entitled,
            "the front never exceeds the grown value paid"
        );
        assertEq(pair.ledger0().orderBalance, 0, "custody fully unwound (principal-exact debit, no smear)");
        _assertWedgeBoth();
        _assertR3IdentityBoth();

        // UNWIND: the counterparty's full repay lands the interest cash in the reserve, so the front is unwound to 0
        // (a full unwind ⇒ `totalBorrowed == 0` ⇒ `frontedYield` forced to 0), the reserve made whole.
        _repayToken0(loanId);
        assertLe(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "no positive front survives the repay");
        _assertWedgeBoth();
        _assertR3IdentityBoth();
    }

    /// @notice (root cause of an identity-fuzz counterexample) A LIQUIDATION writes
    /// off
    /// the loan's accrued-but-unpaid interest (principal-only debt model), but the protocol's fee cut on that interest
    /// was already booked into `protocolFeesAccumulated` at accrual — a PHANTOM with no cash behind it (the cash only
    /// ever arrives at repay). The phantom-cut write-off happens INSIDE the liquidation itself:
    /// {UniPoolPairLiquidate._settleTickLedger} removes the tick's EXACT entry-basis `scaledDebt` (so no orphaned
    /// interest residual survives to fabricate supplier yield) AND writes the phantom cut off `protocolFeesAccumulated`
    /// in the SAME step, keeping {UniPoolPairClaim._realizedFeeReserve} invariant across the settle. If the phantom is
    /// not written off, it counts as realized/distributable and the fill-backing identity breaks by exactly its amount
    /// (the fill backing becomes
    /// drainable
    /// through `distributeProtocolFees`).
    function test_r3PhantomFeeCutWrittenOffAtLiquidation() public {
        // (1) a TIGHT token0 loan, then drive the price past its liquidation level. SPOT-SPACE BAND: the protocol
        //     liquidates off the MARGINAL spot (the band's orientation), which moves far less than the raw reserve
        //     ratio off-peg — so push token0-out until the marginal-basis current tick reaches the loan's liq tick
        //     (each step drains r0 further, steepening the curve so the marginal move accelerates). The lagged band
        //     anchor keeps the loan alive within the block until the decay warp below lets `priceBuy` catch up.
        int24 liqTick = _borrowToken0Tight(4000e18, 2);
        for (uint256 i = 0; i < 64 && _marginalLiqTick0() < liqTick; i++) {
            _swap(120_000e18, true); // liquidatable once _marginalLiqTick0() >= liqTick (see lendingTicks)
        }
        // (2) 7 days: interest accrues — the accrual books the protocol's cut on the loan's UNPAID interest into
        //     `protocolFeesAccumulated` (phantom: no cash arrived) — and the band's `priceBuy` decays onto the moved
        // spot.
        vm.warp(vm.getBlockTimestamp() + 7 days);
        pair.updateState();
        uint256 phantomProtocolFee = pair.ledger0().protocolFeesAccumulated;
        assertGt(phantomProtocolFee, 0, "accrual booked the interest cut (no token0-in swap fees: pure phantom)");
        _assertR3IdentityBoth(); // covered: unpaidInterest nets the phantom out of realizedFeeReserve
        // (3) THE ROOT-CAUSE BOUNDARY: liquidation removes the tick's EXACT entry-basis scaled debt
        //     (`scaledBorrow -> 0`, no orphaned interest residual) AND writes the phantom cut off
        // `protocolFeesAccumulated`
        //     in the same step, so the phantom is gone the instant the loan is liquidated.
        pair.liquidate();
        assertEq(pair.ledger0().totalBorrowed, 0, "loan liquidated (debt written off, never repaid)");
        assertEq(pair.ledger0().scaledBorrow, 0, "exact entry-basis removal leaves no interest residual");
        assertEq(pair.ledger0().protocolFeesAccumulated, 0, "the phantom cut was written off at liquidation");
        _assertR3IdentityBoth(); // the reserved amount does not jump by the phantom
        // (4) the follow-up `updateState` resets M0 (`totalBorrowed == 0`); the reset guard is a no-op: the liquidation
        // already cleared both the tracker and the phantom cut.
        pair.updateState();
        assertEq(pair.ledger0().scaledBorrow, 0, "scaledBorrow stays 0 (nothing left for the reset guard to wipe)");
        assertEq(pair.ledger0().protocolFeesAccumulated, 0, "protocolFeesAccumulated stays 0 across the reset");
        _assertR3IdentityBoth();
        // (5) the phantom is not physically extractable; the identity and wedge hold.
        pair.distributeProtocolFees();
        _assertR3IdentityBoth();
        _assertWedgeBoth();
    }

    /* ──────────── sole-maker partial fill: settle numerators must never over-draw the
    reserved pots ──────────── */

    /// @dev Sole-maker partial-fill fixture — a LONE token1-sell wall of 50k at spotTick+1, partially
    /// filled TAKER-LIMITED by an `amountIn`-token0 rising swap (the curve positions to `B`, the leftover net fills
    /// the wall off-curve). This is the sole-maker rounding corner: the fill accrues the bucket denominators DOWN
    /// (`toShares(yieldFilled)` / floored `fixedFilled`) while the settle reconstructs the maker numerators from the
    /// factor ratio with the RESTING side floored (⇒ filled rounds UP), so a numerator can dust-exceed its live
    /// denominator — unclamped, the ceil-over-1 pro-rata slices would over-draw `outputOwed` and BOTH collect and
    /// cancel would panic 0x11 in {UniPoolPairLimitOrderExit._drawFilledSlices}, bricking the maker's escrow + owed
    /// output.
    function _soleMakerPartialFill(uint128 amountIn)
        private
        returns (uint256 orderId_, int24 tick_, Fill memory fill_, uint256 pot_)
    {
        // position the spot near the next tick's B first (pure-curve swap, no walls resting yet): the fresh pool's
        // genesis spot sits ~0.34% below B(spotTick+1) — ~600k token0 away on the peg-deep curve — so a bare
        // 40k swap could never reach a wall there. After this move the gap is ~0.4%-of-a-tick (~4300 ppm), within
        // the 40k swap's reach, and the wall still rests at spotTick+1.
        _swap(560_000e18, false);
        tick_ = _spotTick() + 1;
        orderId_ = _place(maker, false, 50_000e18, tick_);
        vm.recordLogs();
        _swap(amountIn, false); // token0 in, spot rises onto the wall
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "exactly one wall leg");
        fill_ = fills[0];
        assertGt(fill_.filledInput, 0, "the wall absorbed some flow");
        assertLt(fill_.filledInput, 50_000e18, "taker-limited partial fill");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick_, false), 0, "bucket not mass-consumed (partial)");
        pot_ = pair.getExecBucket1AtVersion(tick_, 0).outputOwed;
        assertEq(pot_, fill_.filledOutput, "pot == the fill's reserved maker output");
    }

    /// @notice (collect leg) `collectOrder` after the sole-maker partial fill must SUCCEED (no panic 0x11) and pay the
    /// maker the reserved pot to <= 2 wei IN THE PROTOCOL'S FAVOUR (the numerator clamp sweeps the remaining sub-pots,
    /// never beyond them), releasing the reservation.
    function test_soleMakerPartialFillCollectNoPanic() public {
        (uint256 orderId, int24 tick, Fill memory fill, uint256 pot) = _soleMakerPartialFill(40_000e18);

        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));

        assertEq(claimed, 0, "fill-backed payout is real, never deferred");
        assertEq(token0.balanceOf(maker) - t0Before, collected, "paid in real tokens");
        // the dust rule: never above the reserved pot; at most 2 wei below it (one per leg's clamp/floor).
        assertLe(collected, pot, "never over-draws the reserved pot");
        assertGe(collected + 2, pot, "maker short at most 2 wei (protocol keeps the dust)");
        // pots decremented without underflow.
        ExecBucket memory bkt = pair.getExecBucket1AtVersion(tick, 0);
        assertEq(bkt.outputOwed, pot - collected, "pot decremented by exactly the payout");
        assertLe(pair.ledger0().fillClaimsOwed, 2, "output-side reservation released (<= dust)");
        // the order re-anchored to its resting remainder: a second collect has nothing filled.
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(orderId, address(0));
        // the resting remainder stays cancellable (the escrow is NOT bricked): the maker exits.
        uint256 t1Before = token1.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(token1.balanceOf(maker) - t1Before, cancelled, "resting escrow paid real on the exit");
        uint256 restingDue = 50_000e18 - fill.filledInput;
        assertLe(cancelled, restingDue, "resting payout never above the un-filled principal");
        assertGe(uint256(cancelled) + 2, restingDue, "resting payout short at most 2 wei");
        _assertWedgeBoth();
    }

    /// @notice (cancel leg) `cancelOrder` after the sole-maker partial fill must SUCCEED (no panic 0x11 through the
    /// same `_settleFilledOutput`): the maker receives the reserved filled OUTPUT (token0) AND the resting escrow
    /// (token1), each short at most 2 wei in the protocol's favour, and the order prunes.
    function test_soleMakerPartialFillCancelNoPanic() public {
        (uint256 orderId,, Fill memory fill, uint256 pot) = _soleMakerPartialFill(40_000e18);

        uint256 t0Before = token0.balanceOf(maker);
        uint256 t1Before = token1.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));

        uint256 got0 = token0.balanceOf(maker) - t0Before; // the filled-output settle leg
        uint256 got1 = token1.balanceOf(maker) - t1Before; // the resting-escrow return leg
        assertEq(got1, cancelled, "reported cancel == real resting payout");
        assertLe(got0, pot, "settle never over-draws the reserved pot");
        assertGe(got0 + 2, pot, "filled output short at most 2 wei");
        uint256 restingDue = 50_000e18 - fill.filledInput;
        assertLe(got1, restingDue, "resting payout never above the un-filled principal");
        assertGe(got1 + 2, restingDue, "resting payout short at most 2 wei");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "fully-cancelled order pruned");
        _assertWedgeBoth();
    }

    /// @notice (parity scan) every swap size in ±10 wei around the repro's 40k must leave BOTH
    /// settle paths green (unclamped, ALL of them panic: not a rare parity corner).
    function test_soleMakerScanAroundReproAllGreen() public {
        for (uint256 d = 0; d <= 20; d++) {
            uint128 amountIn = uint128(uint256(40_000e18) - 10 + d);
            // collect leg
            uint256 snap = vm.snapshotState();
            (uint256 orderId,,, uint256 pot) = _soleMakerPartialFill(amountIn);
            vm.prank(maker);
            (uint256 collected,) = pair.collectOrder(orderId, address(0));
            assertLe(collected, pot, "scan: collect never over-draws");
            assertGe(collected + 2, pot, "scan: collect short at most 2 wei");
            vm.revertToState(snap);
            // cancel leg
            snap = vm.snapshotState();
            (orderId,,,) = _soleMakerPartialFill(amountIn);
            vm.prank(maker);
            pair.cancelOrder(orderId, 0, false, address(0));
            assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "scan: cancel prunes");
            vm.revertToState(snap);
        }
    }

    /// @notice (two-makers control) the SAME geometry split across two equal makers stays exact:
    /// both collects green, the pot splits evenly, and the sum never exceeds (nor leaks beyond DOWN dust below) the
    /// reserved pot — the clamp only ever binds on the LAST drawer's reconstruction dust.
    function test_twoMakersPartialFillStaysExact() public {
        _swap(560_000e18, false); // the fixture's positioning move (see {_soleMakerPartialFill})
        int24 tick = _spotTick() + 1;
        uint256 idA = _place(maker, false, 25_000e18, tick);
        uint256 idB = _place(maker2, false, 25_000e18, tick);
        _swap(40_000e18, false);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, false), 0, "two-makers: partial fill");
        uint256 pot = pair.getExecBucket1AtVersion(tick, 0).outputOwed;
        assertGt(pot, 0, "two-makers: output reserved");

        vm.prank(maker);
        (uint256 collA,) = pair.collectOrder(idA, address(0));
        vm.prank(maker2);
        (uint256 collB,) = pair.collectOrder(idB, address(0));

        // even-split bound derivation: per leg the FIRST drawer's slice floors (≤ 1 wei down) and its numerator
        // reconstructs within ±1 share/principal unit of the exact half, while the LAST drawer sweeps the leg's
        // remainder (the first drawer's dust included) — ≤ 3 wei asymmetry per leg, two legs ⇒ ≤ 8 wei with
        // margin.
        assertApproxEqAbs(collA, collB, 8, "two-makers: equal makers split the pot evenly (floor dust only)");
        assertLe(uint256(collA) + collB, pot, "two-makers: sum never over the pot");
        assertGe(uint256(collA) + collB + 4, pot, "two-makers: no leak beyond DOWN dust");
        _assertWedgeBoth();
    }

    /// @notice (identity fuzz, spill-extended) A randomized sequence of place / swap / borrow / warp / cancel
    /// / collect / repay / redeem / distributeProtocolFees / burn / mint ops PLUS the sanctioned spill/cancel extension
    /// ops
    /// {borrow-to-spill (escrow-backed sideCap pushes `totalBorrowed`
    /// past `pricingReserve`), availability-capped fill (small swaps across walls while spilled — only stale
    /// absorption within availability succeeds there), partial/zero cancel (the full/partial/no-op cancel ladder),
    /// age-and-liquidate (the write-off tail — {_r3TryLiquidate}, called bare: liquidation must never revert)} —
    /// every op best-effort (legitimate reverts like born-stale placements, per-tick borrow caps or the typed
    /// utilization gate are swallowed) — must preserve, AFTER EVERY OP, the WATERFALL-RESTATED accounting identity
    /// (see {_assertR3Identity} — the reserve term zeroFloorSub'd, the escrow terms spill-netted) and the solvency
    /// wedge — on BOTH sides. The fee-distribution ops (the permissionless entrypoint AND the mint/burn-internal
    /// runs) are the adversarial leg: the accrual books the protocol's cut on OUTSTANDING unpaid interest into
    /// `protocolFeesAccumulated` before the cash arrives, so an unclamped distribution would physically pull that
    /// unrealized phantom out of the very balance the identity (and {fillPayoutBase}) counts.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_r3IdentityUnderRandomOps(uint256 seed) public {
        _cutDriftStart();
        for (uint256 i = 0; i < 10; i++) {
            vm.recordLogs();
            _r3FuzzOp((seed >> (i * 8)) & 0xff, i);
            _r3AssertIdentityRatchet();
            _assertWedgeBoth();
        }
    }

    /// @dev One best-effort fuzz op (own frame keeps the fuzz body shallow — legacy codegen).
    function _r3FuzzOp(uint256 rand, uint256 i) private {
        uint256 op = rand % 20;
        // DEAD-CURVE TERMINAL GUARD (reachable since the age-and-liquidate op): the tick/price-deriving op
        // preambles (`_spotTick`, the borrow liq-tick basis) live OUTSIDE the best-effort try/catch and revert
        // {TickMathInvalidPrice} on a written-off curve. Skip those; the terminal's own live set — the
        // terminal-revival
        // mint (re-seed only the solvent side), burn, settle/repay, liquidate, lend/unlend, warp, fee distribution —
        // keeps running, matching
        // the proven terminal semantics.
        {
            (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
            if ((r0 == 0 || r1 == 0) && (op <= 5 || op == 11 || op == 12 || op == 14)) return;
        }
        if (op == 19) {
            _r3TryLiquidate(rand, i);
        } else if (op == 17) {
            _r3TryLend(i % 2 == 0, 8000e18);
        } else if (op == 18) {
            _r3TryUnlend(i % 2 == 0, 5000e18);
        } else if (op == 0) {
            _r3TryPlace(true, _spotTick() - 1 - int16(int256(i % 3)), 5000e18);
        } else if (op == 14) {
            i % 2 == 0
                ? _r3TryPlace(true, _spotTick() - 1 - int16(int256(i % 3)), 5000e18, false)
                : _r3TryPlace(false, _spotTick() + 1 + int16(int256(i % 3)), 3000e18, false);
        } else if (op == 15) {
            _r3TryToggleCollateralLend(rand, true);
        } else if (op == 16) {
            _r3TryToggleCollateralLend(rand, false);
        } else if (op == 1) {
            _r3TryPlace(false, _spotTick() + 1 + int16(int256(i % 3)), 3000e18);
        } else if (op == 2) {
            _r3TrySwap(60_000e18, true);
        } else if (op == 3) {
            _r3TrySwap(60_000e18, false);
        } else if (op == 4) {
            _r3TryBorrow(true, 4000e18);
        } else if (op == 5) {
            _r3TryBorrow(false, 2000e18);
        } else if (op == 6) {
            vm.warp(vm.getBlockTimestamp() + 7 days);
            pair.updateState();
        } else if (op == 7) {
            _r3TrySettle(rand, i % 2 == 0);
        } else if (op == 8) {
            pair.distributeProtocolFees(); // permissionless — anyone can force a distribution at any time
        } else if (op == 9) {
            _r3TryBurn();
        } else if (op == 10) {
            _r3TryMint();
        } else if (op == 11) {
            _r3TryBorrowToSpill();
        } else if (op == 12) {
            // availability-capped fill: small swaps in both directions. While the token0 side is spilled, the
            // falling leg only succeeds by absorbing STALE walls within their availability (residualOut == 0 —
            // the spill escape); anything needing curve residual rolls back whole on the typed utilization
            // gate (caught). Either way the identity/wedge asserts after the op are the acceptance line.
            _r3TrySwap(15_000e18, true);
            _r3TrySwap(15_000e18, false);
        } else {
            _r3TryCancel(rand);
        }
    }

    /// @dev COLLATERAL-LEND op: LEND/UNLEND a random loan's collateral post-placement. Best-effort — the outcome is
    /// either a clean
    /// toggle (conservation asserted after the op) or a typed gate: the no-op {UniPoolPairCollateralLendUnchanged}, the
    /// FCFS {UniPoolPairLendBudgetExhausted} or the parked fence {UniPoolPairLiquidationParked} on lend (admission
    /// only), the block-and-retry {UniPoolPairInsufficientLiquidity} on an
    /// unlend of borrowed-out collateral, or {UniPoolPairLoanNotFound}/{UniPoolPairLoanLiquidated} on a
    /// repaid/liquidated loan. Anything else fails the run (the identity/wedge asserts are the acceptance line).
    function _r3TryToggleCollateralLend(uint256 rand, bool wantLend) private {
        if (r3Loans.length == 0) return;
        LoanId loanId = r3Loans[rand % r3Loans.length];
        vm.prank(borrower);
        if (wantLend) {
            try pair.lendCollateral(loanId, LoanBook.batchOf(address(pair), loanId)) returns (bytes memory lbBatch1) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            } catch (bytes memory reason) {
                _r3AssertToggleRevert(reason, "lendCollateral", true);
            }
        } else {
            try pair.unlendCollateral(loanId, LoanBook.batchOf(address(pair), loanId)) returns (bytes memory lbBatch2) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            } catch (bytes memory reason) {
                _r3AssertToggleRevert(reason, "unlendCollateral", false);
            }
        }
    }

    function _r3AssertToggleRevert(bytes memory reason, string memory op, bool isAdmission) private pure {
        bytes4 sel = bytes4(reason);
        assertTrue(
            sel == IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector
                || sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                || sel == IUniPoolPairCore.UniPoolPairLoanNotFound.selector
                || sel == IUniPoolPairCore.UniPoolPairLoanLiquidated.selector
                || (isAdmission && sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector),
            string.concat(op, ": unexpected revert")
        );
    }

    /// @dev The fill-backing identity restated as the two-bucket capacity doctrine, machine-checked (the liquidation
    /// ops make full defaults
    /// reachable, where the STRICT identity is sanctioned-false by design — the healed terminal keeps
    /// `orderBalance` intact as the makers' senior ledger while the defaulted slice is physically gone):
    /// (1) RATCHET — the physical shortfall `reserved − bal` may be CREATED or WIDENED only by an op that emitted a
    ///     liquidation event ({LiquidatedTick}/{LiquidationCommitted}, preamble cascades included) — the disclosed
    ///     INVOLUNTARY channel. Any other op widening it (the fee-cut leak class) fails the run.
    /// (2) The gap ratchets DOWN as inflows heal it — an old sanction can never shelter a fresh leak.
    /// Strict-mode equivalence: while no liquidation ever ran, the sanctioned gap is 0 and (1) IS the exact
    /// pre-existing identity.
    function _r3AssertIdentityRatchet() private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool liq;
        for (uint256 k = 0; k < logs.length; k++) {
            bytes32 t = logs[k].topics[0];
            if (t == IUniPoolPairCore.LiquidatedTick.selector || t == IUniPoolPairCore.LiquidationCommitted.selector) {
                liq = true;
                break;
            }
        }
        r3SanctionedGap0 = _r3RatchetSide(pair.ledger0(), token0.balanceOf(address(pair)), true, liq, r3SanctionedGap0);
        r3SanctionedGap1 = _r3RatchetSide(pair.ledger1(), token1.balanceOf(address(pair)), false, liq, r3SanctionedGap1);
        // the strict per-class fill guarantee holds in EVERY regime (fillClaimsOwed is senior-most, backed by the
        // taker's same-tx payment — never part of any sanctioned hole)
        assertGe(pair.fillPayoutBase(true), pair.ledger0().fillClaimsOwed, "fillPayoutBase < fillClaimsOwed: token0");
        assertGe(pair.fillPayoutBase(false), pair.ledger1().fillClaimsOwed, "fillPayoutBase < fillClaimsOwed: token1");
        _cutDriftFold(logs);
        _cutDriftCheck("r3 op");
    }

    /// @dev One side of {_r3AssertIdentityRatchet}: computes the identity gap, applies the sanction/disclosure
    /// asserts, returns the updated sanctioned gap.
    function _r3RatchetSide(Ledger memory l, uint256 bal, bool isToken0, bool liq, uint256 sanctioned)
        private
        view
        returns (uint256 newSanctioned_)
    {
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0);
        uint256 grossBorrowed = l.totalBorrowed + l.frontedYield;
        // the JUNIOR tranche's claim on this side's balance: the un-borrowed free reserve. A physical shortfall is
        // absorbed here FIRST (silent share dilution) before any senior claim is touched.
        uint256 juniorFreeReserve = uint256(l.pricingReserve).zeroFloorSub(grossBorrowed);
        // escrowSpill (= grossBorrowed zfs pricingReserve) inlined into the escrow term
        uint256 reserved = juniorFreeReserve + realizedFees
            + (uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance)
            .zeroFloorSub(grossBorrowed.zeroFloorSub(l.pricingReserve)) + l.fillClaimsOwed;
        uint256 gap = reserved.zeroFloorSub(bal);
        newSanctioned_ = liq ? FixedPointMathLib.max(sanctioned, gap) : sanctioned;
        assertLe(
            gap,
            newSanctioned_,
            isToken0 ? "gap widened outside a liquidation: token0" : "gap widened outside a liquidation: token1"
        );
        newSanctioned_ = FixedPointMathLib.min(newSanctioned_, gap);
    }

    /// @dev WRITE-OFF-TAIL op: age the book (the interest multiplier sits in the liquidation-tick entry basis —
    /// {_r3Borrow}'s `calcTickAtPrice(price, m, …)` — so a long warp walks live loans toward their ticks), then run
    /// the standalone cascade. `liquidate` is called BARE deliberately: the doctrine is that liquidation must NEVER
    /// revert, so any revert under this random state fails the run. This is the sole op that exercises
    /// {UniPoolPairLiquidate._writeDownJuniorSlice}'s front write-off (`frontLoss = zfs(frontedYield,
    /// survivingInterest)` → `pricingReserve` impaired tranche-neutrally → junior share write-down) under the
    /// per-op identity/wedge asserts — the reconciliation the whole `frontedYield` model hinges on.
    function _r3TryLiquidate(uint256 rand, uint256 i) private {
        if (r3Loans.length == 0) return;
        // deterministic warp spread (90d..~2y): small enough to sometimes cross nothing, large enough to reach
        // the capped-rate default regimes. `rand` is 8-bit — remix with the op index.
        vm.warp(vm.getBlockTimestamp() + 90 days + (uint256(keccak256(abi.encode(rand, i))) % 640) * 1 days);
        pair.updateState();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        r3LiquidatedPositions += res.totalPositions0 + res.totalPositions1;
    }

    /// @notice Deterministic long-horizon soak of the SAME op set on ONE evolving pair (32 pinned 10-op segments),
    /// with the full per-op assert battery, plus the COVERAGE FLOOR the fuzz cannot express: the sequence must
    /// actually liquidate positions. If a
    /// code change silently makes this tail unreachable (op ordering, gate reshuffle, RNG drift), this test fails
    /// LOUDLY instead of the coverage evaporating unnoticed.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_r3LiquidationTailSoak() public {
        _cutDriftStart();
        uint256 seed = uint256(keccak256("r3-liquidation-tail-soak"));
        for (uint256 s = 0; s < 32; s++) {
            uint256 word = uint256(keccak256(abi.encode(seed, s)));
            for (uint256 i = 0; i < 10; i++) {
                vm.recordLogs();
                _r3FuzzOp((word >> (i * 8)) & 0xff, i);
                _r3AssertIdentityRatchet();
                _assertWedgeBoth();
            }
        }
        assertGt(r3LiquidatedPositions, 0, "soak coverage floor: no position was ever liquidated");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_r3IdentityHoldsOnAccrualAfterLiquidationRoundsSurvivingCutUp() public {
        _cutDriftStart();
        uint256 seed =
            35_073_181_319_308_921_059_920_039_151_473_468_651_789_469_692_319_241_235_330_638_917_974_439_436_379;
        for (uint256 i = 0; i < 10; i++) {
            vm.recordLogs();
            _r3FuzzOp((seed >> (i * 8)) & 0xff, i);
            _r3AssertIdentityRatchet();
            _assertWedgeBoth();
            if (i == 7) {
                assertGt(r3LiquidatedPositions, 0, "the sequence liquidates before its accrual");
                assertGt(pair.ledger0().unrealizedInterestCut, 0, "the survivors carry a tracked cut into the accrual");
            }
        }
    }

    /// @dev SPILL op: BORROW-TO-SPILL — crank the caps (borrow limit 99.99%, roomy per-tick caps), rest a large
    /// token0 order (the capacity, placed `wantsLent = true` so it fully joins the sideCap), then ladder-borrow
    /// token0 until `totalBorrowed > pricingReserve` — every wei past the reserve exists only because the escrow
    /// joined the sideCap. Best-effort: individual chunk rejections (per-tick caps, lagged pricing after big swaps)
    /// are fine; the spill loans join the normal loan stack so later repay ops unwind the spill organically.
    function _r3TryBorrowToSpill() private {
        Ledger memory l0 = pair.ledger0();
        if (uint256(l0.totalBorrowed) > l0.pricingReserve) return; // already spilled
        if (!r3Cranked) {
            IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
            pairs[0] = IUniPoolPair(address(pair));
            factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs); // the factory maxima
            factory.setBorrowLimitBps(9999, pairs);
            r3Cranked = true;
        }
        _r3TryPlace(true, _spotTick() - 2, 800_000e18);
        // the proven ladder geometry: 80k chunks at consecutive near-spot ticks (curve liquidity —
        // and with it the per-tick caps — decays fast away from spot).
        for (uint256 j = 0; j < 40; j++) {
            Ledger memory l = pair.ledger0();
            if (uint256(l.totalBorrowed) > l.pricingReserve) break;
            _r3TryBorrowAtMargin(true, 80_000e18, int16(int256(6 + j)));
        }
    }

    /// @dev {_r3TryBorrow} with a caller-chosen tick margin (the spill ladder spreads chunks across ticks so the
    /// per-tick/range caps admit them).
    function _r3TryBorrowAtMargin(bool isToken0, uint128 amount, int16 margin) private {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m = isToken0
            ? IUniPoolPair(address(pair)).getInterestMultiplier0()
            : IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(isToken0);
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1; // collateral per borrowed
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: isToken0, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        MockERC20 collat = isToken0 ? token1 : token0;
        collat.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        collat.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId loanId, uint128, bytes memory lbBatch3) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            r3Loans.push(loanId);
            r3LoanIsToken0.push(isToken0);
        } catch { } // per-tick caps / tick-range caps / lagged pricing are fine
        vm.stopPrank();
    }

    /// @dev SPILL op: CANCEL — cancel a random live maker order. Under block-and-retry the outcome is either
    /// FULL (order pruned, paid real) or REVERT {UniPoolPairInsufficientLiquidity} when the lent escrow is currently
    /// borrowed out (the maker simply retries later). {UniPoolPairLentCapacityExceeded} is the other legitimate
    /// revert: the two-bucket cap blocks a lent-order exit while the borrow side leans on the lent bucket. Both are
    /// tolerated STRICTLY — anything else (a panic above all) fails the run (a catch-all would silently swallow a
    /// settle panic 0x11).
    function _r3TryCancel(uint256 rand) private {
        uint256 count = r3Orders.count(maker);
        if (count == 0) return;
        uint256 orderId = r3Orders.at(maker, rand % count);
        vm.prank(maker);
        try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            r3Orders.sync(IUniPoolPair(address(pair)), maker, orderId);
        } catch (bytes memory reason) {
            if (bytes4(reason) != IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector) {
                _r3AssertOnlyRevert(reason, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "cancel");
            }
        }
    }

    /// @dev A best-effort settle op may ONLY revert with its expected typed gate — anything
    /// else (a panic above all) must FAIL the run instead of vanishing into a catch-all.
    function _r3AssertOnlyRevert(bytes memory reason, bytes4 expected, string memory op) private pure {
        assertEq(bytes4(reason), expected, string.concat(op, ": unexpected revert (only the typed gate is fine)"));
    }

    /// @dev Best-effort proportional LP burn of ~2% of the LP's stake — exercises the burn-INTERNAL fee
    /// distribution (plus the interest-leg claim path). Utilization-gate / min-liquidity reverts are fine.
    function _r3TryBurn() private {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 50;
        if (lpAmount == 0) {
            return;
        }
        vm.startPrank(lp);
        try pair.burn(lpAmount, lp) { } catch { } // utilization gate / zero-side payouts are fine
        vm.stopPrank();
    }

    /// @dev Best-effort proportional LP mint — exercises the mint-INTERNAL fee distribution. Amounts are computed
    /// pro-rata off the CURRENT pricing reserves; a pending liquidation inside `mint` can shift them and trip the
    /// proportionality gate, which is fine (best-effort).
    function _r3TryMint() private {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 amount0 = 20_000e18;
        // dead-curve terminal (the age-and-liquidate op can write one side's reserve off to 0): a mint there is a
        // RESEED, whose proportional ratio is undefined — seed both legs with a fixed amount instead of dividing by
        // the dead reserve, keeping op 10 live to exercise the terminal-revival path rather than skipping it
        uint128 amount1 = (r0 == 0 || r1 == 0) ? amount0 : uint128((uint256(amount0) * r1) / r0);
        if (amount1 == 0) {
            return;
        }
        token0.mint(lp, amount0);
        token1.mint(lp, amount1);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(amount0, amount1, lp, "") { } catch { } // proportionality gate is fine
        vm.stopPrank();
    }

    /// @dev SUPPLY op: `maker` standalone-lends one side — best-effort (tolerates the FCFS budget / borrow-disabled
    /// gates). Supply joins the sideCap + the shared budget + the 3rd escrow class, so `_r3TryBorrowToSpill` can borrow
    /// it out (spilled), making the later unlend block-and-retry. The identity/wedge asserts after are the acceptance.
    function _r3TryLend(bool isToken0, uint128 amount) private {
        MockERC20 tin = isToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        try pair.lendAssets(isToken0, amount, address(0)) { } catch { }
        vm.stopPrank();
    }

    /// @dev SUPPLY op: `maker` withdraws standalone supply (up to the position's principal) — best-effort (tolerates
    /// the block-and-retry {UniPoolPairInsufficientLiquidity} when the supply is borrowed out / the yield is
    /// unrealized).
    function _r3TryUnlend(bool isToken0, uint128 amount) private {
        (uint128 raw, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, isToken0);
        if (raw == 0) return;
        uint128 w = amount < raw ? uint128((uint256(amount) * held + raw - 1) / raw) : held;
        vm.prank(maker);
        try pair.unlendShares(isToken0, w, address(0)) { } catch { }
    }

    function _r3TryPlace(bool inputIsToken0, int24 tick, uint128 amt) private {
        _r3TryPlace(inputIsToken0, tick, amt, true);
    }

    function _r3TryPlace(bool inputIsToken0, int24 tick, uint128 amt, bool wantsLent) private {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amt);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, amt, wantsLent, address(0)) returns (
            uint256 orderId, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            r3Orders.add(maker, orderId);
        } catch { } // born-stale / not-initialized rejections are fine
        vm.stopPrank();
    }

    function _r3TrySwap(uint128 amountIn, bool isToken0Out) private {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
            catch { } // curve-domain liquidity limits roll back whole — fine
        vm.stopPrank();
    }

    function _r3TryBorrow(bool isToken0, uint128 amount) private {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m = isToken0
            ? IUniPoolPair(address(pair)).getInterestMultiplier0()
            : IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(isToken0);
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1; // collateral per borrowed
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + 24;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: isToken0, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        MockERC20 collat = isToken0 ? token1 : token0;
        collat.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        collat.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId loanId, uint128, bytes memory lbBatch4) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            r3Loans.push(loanId);
            r3LoanIsToken0.push(isToken0);
        } catch { } // per-tick caps / tick-range caps are fine
        vm.stopPrank();
    }

    /// @dev Cancel-or-collect a random live maker order, or repay the top loan — the settlement legs of the fuzz.
    function _r3TrySettle(uint256 rand, bool preferOrders) private {
        uint256 count = r3Orders.count(maker);
        if (preferOrders && count > 0) {
            uint256 orderId = r3Orders.at(maker, rand % count);
            _r3AssertClampDustOnly(orderId);
            vm.startPrank(maker);
            // only the expected typed gates may revert here — a settle panic must fail the fuzz
            // (a catch-all would swallow a `_drawFilledSlices` panic 0x11).
            if (rand % 3 == 0) {
                try pair.collectOrder(orderId, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
                    uint256, uint256, bytes memory bookBatch
                ) {
                    OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                    r3Orders.sync(IUniPoolPair(address(pair)), maker, orderId);
                } catch (bytes memory reason) {
                    _r3AssertOnlyRevert(reason, IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "collect");
                }
            } else {
                try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
                    uint256, bytes memory bookBatch
                ) {
                    OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                    r3Orders.sync(IUniPoolPair(address(pair)), maker, orderId);
                } catch (bytes memory reason) {
                    if (bytes4(reason) != IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector) {
                        _r3AssertOnlyRevert(
                            reason, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "cancel"
                        );
                    }
                }
            }
            vm.stopPrank();
            return;
        }
        if (r3Loans.length > 0) {
            _r3RepayTop();
        }
    }

    /// @dev SETTLE CANARY (conservation-lens hardening): the {UniPoolPairLimitOrderExit._drawFilledSlices} numerator
    /// clamp may only ever absorb RECONSTRUCTION dust — the settling order's reconstructed filled numerators must
    /// stay within object-count units (#makers + #fills, bounded 16 here) of the bucket's live DOWN-accrued
    /// denominators. A larger divergence is an upstream conservation bug that the clamp would otherwise silently
    /// convert into "first settler sweeps the sub-pot, later settlers collect 0" — such a mis-allocation is
    /// zero-sum inside the reserved pot, so the identity/wedge asserts CANNOT see it. A panic 0x11 would only be an
    /// accidental canary for that class; this assert is the deliberate one, checked before every fuzzed settle. Both
    /// legs are reward-debt reconstructions in OUTPUT units: the yield leg (registered weight
    /// times the accumulator advance) is matched against the slot's yield sub-pot, the dead leg (per plain fixed
    /// norm) against its dead slot's pot — neither settles off a denominator, so a unit-of-input
    /// canary would test a quantity nothing divides by.
    function _r3AssertClampDustOnly(uint256 orderId) private view {
        Order memory o = IUniPoolPair(address(pair)).getOrder(orderId);
        // route to the order's OWN sub-bucket: a non-lent order (`lendBps == 0`) lives in the DEAD sub-bucket, whose
        // version/factor the reconstruction must read — reading the lent bucket would diverge by design, not by bug.
        bool lent = o.isLent;
        ExecBucket memory b;
        if (o.inputIsToken0) {
            b = lent
                ? pair.getExecBucket0AtVersion(o.tick, o.bucketVersion)
                : pair.getExecBucketDead0AtVersion(o.tick, o.bucketVersion);
        } else {
            b = lent
                ? pair.getExecBucket1AtVersion(o.tick, o.bucketVersion)
                : pair.getExecBucketDead1AtVersion(o.tick, o.bucketVersion);
        }
        uint256 output = pair.memberOutput(orderId);
        if (lent) assertLe(output, b.outputOwed + 16, "settle canary: yield-leg draw beyond its sub-pot");
        else assertLe(output, b.outputOwed + 16, "settle canary: dead-leg draw beyond its sub-pot");
    }

    /// @dev Fully repay the TOP of the loan stack.
    function _r3RepayTop() private {
        LoanId loanId = r3Loans[r3Loans.length - 1];
        bool isToken0 = r3LoanIsToken0[r3Loans.length - 1];
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        if (loan.owner == address(0)) {
            // liquidated underneath the stack: just drop it
            r3Loans.pop();
            r3LoanIsToken0.pop();
            return;
        }
        uint256 m = isToken0
            ? IUniPoolPair(address(pair)).getInterestMultiplier0()
            : IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m);
        MockERC20 tin = isToken0 ? token0 : token1;
        tin.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        tin.approve(address(pair), type(uint256).max);
        RepayParams memory lbRepay5 = RepayParams({
            loanId: loanId,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay5, LoanBook.batchOf(address(pair), lbRepay5.loanId)) returns (
            bool, uint256, bytes memory lbBatch5
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
            r3Loans.pop();
            r3LoanIsToken0.pop();
        } catch { } // a refused repay is fine — the loan just stays open
        vm.stopPrank();
    }

    function test_fillTicks_bornAtTheFactoryDefault_thenRaisedByThisFixture() public {
        MockERC20 c = new MockERC20("Mock C", "MCKC");
        MockERC20 d = new MockERC20("Mock D", "MCKD");
        (MockERC20 lo, MockERC20 hi) = address(c) < address(d) ? (c, d) : (d, c);
        lo.mint(owner, 2_000_000e18);
        hi.mint(owner, 1_000_000e18);
        lo.approve(address(factory), type(uint256).max);
        hi.approve(address(factory), type(uint256).max);
        (IUniPoolPair fresh,) =
            createOpenPair(factory, address(lo), address(hi), 10_000, 2_000_000e18, 1_000_000e18, lp);
        (uint16 bornMin, uint16 bornMax) = fresh.getFillTicks();
        assertEq(bornMin, 0, "born min");
        assertEq(bornMax, DefaultPairConfig.MAX_FILL_TICKS, "a pair must be born at the cap of its creation config");
        assertLt(
            DefaultPairConfig.MAX_FILL_TICKS,
            PairConstants.HARD_MAX_FILL_TICKS,
            "the default is the ceiling again - the born cap buys nothing"
        );

        (uint16 minT, uint16 maxT) = IUniPoolPair(address(pair)).getFillTicks();
        assertEq(minT, 0, "fixture min");
        assertEq(maxT, PairConstants.HARD_MAX_FILL_TICKS, "this suite's setUp raises the cap to the hard ceiling");
    }

    /// @notice The factory-gated setter updates the band, emits, and the getter reflects it.
    function test_setFillTicks_updatesBandAndEmits() public {
        vm.prank(address(factory));
        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.FillTicksUpdated(4, 32);
        pair.setFillTicks(4, 32);
        (uint16 minT, uint16 maxT) = IUniPoolPair(address(pair)).getFillTicks();
        assertEq(minT, 4, "min updated");
        assertEq(maxT, 32, "max updated");
    }

    /// @notice The setter is factory-only and rejects `max==0`, `min>max`, and `max>HARD_MAX`; `min==0` and
    /// `max==HARD_MAX` are accepted (pure-curve opt-in floor, ceiling-exact cap).
    function test_setFillTicks_boundsAndAuth() public {
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setFillTicks(1, 8);

        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        pair.setFillTicks(0, 0);

        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        pair.setFillTicks(10, 5);

        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        pair.setFillTicks(1, uint16(PairConstants.HARD_MAX_FILL_TICKS) + 1);

        vm.prank(address(factory));
        pair.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS);
        (uint16 minT, uint16 maxT) = IUniPoolPair(address(pair)).getFillTicks();
        assertEq(minT, 0, "min 0 accepted (pure-curve opt-in)");
        assertEq(maxT, PairConstants.HARD_MAX_FILL_TICKS, "max at the ceiling accepted");
    }

    /// @notice The factory passthrough is configurator-only and forwards the band to the pair.
    function test_factorySetFillTicks_configuratorForwards() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));

        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", maker, keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setFillTicks(2, 16, pairs);

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setFillTicks(2, 16, new IUniPoolPair[](0));

        factory.setFillTicks(2, 16, pairs);
        (uint16 minT, uint16 maxT) = IUniPoolPair(address(pair)).getFillTicks();
        assertEq(minT, 2, "passthrough min");
        assertEq(maxT, 16, "passthrough max");
    }

    /// @notice A caller cap below the wall count fills EXACTLY the cap-worth of best-priced walls; the rest stay
    /// resting (harvestable), no revert.
    function test_swapCapped_fillsExactlyCap_restStayResting() public {
        int24 st = _spotTick();
        for (uint256 i = 0; i < 40; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        vm.recordLogs();
        uint256 out = _swapCapped(300_000e18, true, 10);
        Fill[] memory fills = _decodeFills();
        assertGt(out, 0, "no revert, output produced");
        assertEq(fills.length, 10, "exactly the caller cap filled");
        for (uint256 i = 0; i < 10; i++) {
            assertEq(fills[i].tick, st - int16(int256(i)), "the 10 best-priced walls, in order");
        }
        for (uint256 i = 10; i < 40; i++) {
            assertEq(
                IUniPoolPair(address(pair)).getExecTickVersion(st - int16(int256(i)), true),
                0,
                "beyond-cap wall stays resting"
            );
        }
        _assertWedgeBoth();
    }

    /// @notice A request below the pair floor clamps UP to `minFillTicks`.
    function test_swapCapped_clampsUpToMin() public {
        _setFillTicks(8, 64);
        int24 st = _spotTick();
        for (uint256 i = 0; i < 20; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        vm.recordLogs();
        uint256 out = _swapCapped(300_000e18, true, 2);
        Fill[] memory fills = _decodeFills();
        assertGt(out, 0, "no revert");
        assertEq(fills.length, 8, "request 2 clamped up to the floor 8");
        _assertWedgeBoth();
    }

    /// @notice A request above the pair max clamps DOWN to `maxFillTicks`.
    function test_swapCapped_clampsDownToMax() public {
        _setFillTicks(1, 8);
        int24 st = _spotTick();
        for (uint256 i = 0; i < 20; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        vm.recordLogs();
        uint256 out = _swapCapped(300_000e18, true, 40);
        Fill[] memory fills = _decodeFills();
        assertGt(out, 0, "no revert");
        assertEq(fills.length, 8, "request 40 clamped down to the max 8");
        _assertWedgeBoth();
    }

    /// @notice With the floor at 0, a cap of 0 makes a PURE-CURVE swap: zero wall fills, every wall stays resting.
    function test_swapCapped_zeroIsPureCurve() public {
        _setFillTicks(0, 64);
        int24 st = _spotTick();
        for (uint256 i = 0; i < 10; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        vm.recordLogs();
        uint256 out = _swapCapped(200_000e18, true, 0);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 0, "cap 0 fills no walls (pure curve)");
        assertGt(out, 0, "curve still delivered output");
        for (uint256 i = 0; i < 10; i++) {
            assertEq(
                IUniPoolPair(address(pair)).getExecTickVersion(st - int16(int256(i)), true),
                0,
                "every wall stays resting"
            );
        }
        _assertWedgeBoth();
    }

    /// @notice The no-arg swap equals the swap capped at `maxFillTicks` (default == max), fill-for-fill and to the wei.
    function test_swapDefault_equalsCappedAtMax() public {
        int24 st = _spotTick();
        for (uint256 i = 0; i < 20; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        uint256 outDefault = _swap(500_000e18, true);
        uint256 fillsDefault = _decodeFills().length;

        vm.revertToState(snap);

        vm.recordLogs();
        uint256 outCapped = _swapCapped(500_000e18, true, PairConstants.HARD_MAX_FILL_TICKS);
        uint256 fillsCapped = _decodeFills().length;

        assertEq(outCapped, outDefault, "default swap == capped-at-max output");
        assertEq(fillsCapped, fillsDefault, "default swap == capped-at-max fill count");
    }

    /// @notice Quote/exec parity under a caller cap: `quoteAmountOut(dir, amt, n)` matches `swap(params, n)` to the
    /// wei.
    function test_quoteAmountOutCapped_matchesSwapCapped() public {
        int24 st = _spotTick();
        for (uint256 i = 0; i < 30; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        uint128 amt = 200_000e18;
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amt, 12);
        uint256 realizedOut = _swapCapped(amt, true, 12);
        assertEq(realizedOut, uint256(quotedOut), "capped quote matches capped execution");
    }

    /// @notice Fuzz: the sweep never fills more than the clamped cap (nor the wall count), never reverts, wedge holds.
    function testFuzz_swapCapped_neverExceedsClampedCap(uint16 requested, uint128 amountIn) public {
        amountIn = uint128(bound(amountIn, 1000e18, 300_000e18));
        int24 st = _spotTick();
        for (uint256 i = 0; i < 30; i++) {
            _place(maker, true, 5000e18, st - int16(int256(i)));
        }
        (uint16 minT, uint16 maxT) = IUniPoolPair(address(pair)).getFillTicks();
        uint256 clamped = requested < minT ? minT : (requested > maxT ? maxT : requested);

        vm.recordLogs();
        uint256 out = _swapCapped(amountIn, true, requested);
        Fill[] memory fills = _decodeFills();
        assertLe(fills.length, clamped, "fills never exceed the clamped cap");
        assertLe(fills.length, 30, "fills never exceed the wall count");
        assertGt(out, 0, "swap never reverts, always outputs");
        _assertWedgeBoth();
    }

    /// @notice The caller cap binds in the RISING (token1-out) direction too. The shallow token1 side reaches fewer
    /// walls per budget than the falling side, so the test measures the uncapped reach and caps one below it: the
    /// rising sweep then fills exactly the cap-worth of best-priced (ascending-from-spot) walls, the remainder resting.
    function test_swapCapped_risingCapBindsAndRestsRemainder() public {
        int24 st = _spotTick();
        for (uint256 i = 0; i < 40; i++) {
            _place(maker, false, 5000e18, st + 1 + int16(int256(i)));
        }
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        _swap(300_000e18, false);
        uint256 uncapped = _decodeFills().length;
        vm.revertToState(snap);

        assertGt(uncapped, 1, "setup reaches multiple rising walls so a cap can bind");
        uint16 cap = uint16(uncapped - 1);

        vm.recordLogs();
        uint256 out = _swapCapped(300_000e18, false, cap);
        Fill[] memory fills = _decodeFills();
        assertGt(out, 0, "no revert, output produced");
        assertEq(fills.length, cap, "rising cap truncates to exactly the cap");
        for (uint256 i = 0; i < fills.length; i++) {
            assertEq(fills[i].tick, st + 1 + int16(int256(i)), "best-priced rising walls, ascending from spot");
        }
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(st + 1 + int16(int256(uint256(cap))), false),
            0,
            "the truncated wall stays resting"
        );
        _assertWedgeBoth();
    }

    /// @notice Rising-direction quote/exec parity under a caller cap.
    function test_quoteAmountOutCapped_matchesSwapCapped_rising() public {
        int24 st = _spotTick();
        for (uint256 i = 0; i < 30; i++) {
            _place(maker, false, 5000e18, st + 1 + int16(int256(i)));
        }
        uint128 amt = 200_000e18;
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amt, 12);
        uint256 realizedOut = _swapCapped(amt, false, 12);
        assertEq(realizedOut, uint256(quotedOut), "capped quote matches capped execution (rising)");
    }
}
