// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    FillTickParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    Order,
    OrderValue,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { BackingSurplusOracle } from "../integration/BackingSurplusOracle.t.sol";
import { MockERC20 } from "../integration/UniPoolPairOrders.t.sol";
import { SharedLentTickFixture } from "../integration/UniPoolPairSharedLentTickFillsProRata.t.sol";
import { SharedLentTickParkedFixture } from "../integration/UniPoolPairSharedLentTickFillsProRataParked.t.sol";
import { Ledger } from "../integration/UniPoolPairSwapFill.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecRoundingFixture } from "./HumanSpecRounding.t.sol";

abstract contract HumanSpecSkimJudge is BackingSurplusOracle {
    address internal constant ADMIN_WALLET = address(0xAD517);

    struct Skim {
        bytes4 err;
        int256 ownerless;
        uint256 shown;
        uint256 credit;
        int256 cover;
        uint256 asked;
        uint256 taken;
        uint256 received;
        uint256 emitted;
        uint256 events;
        int256 ownerlessAfter;
        uint256 shownAfter;
        bytes32 stateBefore;
        bytes32 stateAfter;
    }

    struct Tally {
        uint256 cases;
        uint256 token1Cases;
        uint256 zeroRateCases;
        uint256 crowdedCases;
        uint256 lentCollateralLoans;
        uint256 skims;
        uint256 skimsThatTook;
        uint256 parkedRefusals;
        uint256 underCredit;
        uint256 heldBack;
        uint256 largestHeldBack;
        uint256 largestSkim;
        uint256 oneMoreAsks;
        uint256 exitsCompared;
        uint256 underView;
        uint256 overView;
        uint256 filledOrders;
        uint256 flippedCells;
        uint256 protocolSweeps;
        uint256 lentCollateralReturns;
        uint256 lenderExits;
        uint256 lentOrderExits;
        uint256 closedCells;
        uint256 noLentTick;
        uint256 burnSteps;
        uint256 largestPhantom;
        uint256 blockedSides;
        uint256 largestBlocked;
        uint256 largestCreditLeft;
        uint256 burnStepsLostToAFreedSurplus;
        uint256 largestBlockedOverCredit;
        uint256 largestEarlyOverLate;
        uint256 largestLateOverEarly;
    }

    function _skimPair() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(_oraclePair()));
    }

    function _stateHash() internal view returns (bytes32 hash_) {
        IUniPoolPair p = _skimPair();
        (uint256 r0, uint256 r1) = p.getReserves();
        (uint256 f0, uint256 f1) = p.getAccumulatedProtocolFees();
        bytes32 fees = keccak256(
            abi.encode(
                f0,
                f1,
                p.getRealizedFeeReserve(true),
                p.getRealizedFeeReserve(false),
                p.getFrontedYield(true),
                p.getFrontedYield(false)
            )
        );
        hash_ = keccak256(abi.encode(r0, r1, fees, _oraclePair().ledger0(), _oraclePair().ledger1()));
    }

    function _settledStateHash() internal returns (bytes32 hash_) {
        uint256 snap = vm.snapshotState();
        _skimPair().updateState();
        hash_ = _stateHash();
        vm.revertToStateAndDelete(snap);
    }

    function _skimRead(bool isT0, uint256 ask) internal returns (Skim memory k_) {
        IUniPoolPair p = _skimPair();
        p.stabilize();
        (k_.ownerless, k_.shown) = p.getRoundingSurplus(isT0);
        k_.credit = _credit(isT0);
        k_.cover = _creditCover(isT0);
        k_.asked = ask;
        k_.stateBefore = _settledStateHash();
        uint256 before = _oracleToken(isT0).balanceOf(ADMIN_WALLET);
        IUniPoolFactory admin = p.getFactory();
        vm.recordLogs();
        try admin.skimSurplus(p, isT0, ADMIN_WALLET, ask) returns (uint256 taken) {
            k_.taken = taken;
        } catch (bytes memory err) {
            k_.err = bytes4(err);
            vm.getRecordedLogs();
            return k_;
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(p) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.SurplusSkimmed.selector) continue;
            ++k_.events;
            k_.emitted += abi.decode(logs[i].data, (uint256));
        }
        k_.received = _oracleToken(isT0).balanceOf(ADMIN_WALLET) - before;
        (k_.ownerlessAfter, k_.shownAfter) = p.getRoundingSurplus(isT0);
        k_.stateAfter = _stateHash();
    }

    function _agrees(Skim memory k) internal pure returns (bool agrees_) {
        agrees_ = k.err == bytes4(0) && k.taken <= k.shown && k.taken == FixedPointMathLib.min(k.shown, k.asked)
            && k.received == k.taken && k.emitted == k.taken && k.events == (k.taken == 0 ? 0 : 1)
            && k.ownerlessAfter == k.ownerless - int256(k.taken) && k.shownAfter == k.shown - k.taken
            && k.stateAfter == k.stateBefore;
    }

    function _skim(bool isT0, uint256 ask, Tally memory t) internal returns (Skim memory k_) {
        k_ = _skimRead(isT0, ask);
        if (k_.err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) {
            ++t.parkedRefusals;
            return k_;
        }
        assertEq(k_.err, bytes4(0), "the skim refused for another reason than a parked side");
        assertEq(
            k_.taken, FixedPointMathLib.min(k_.shown, ask), "the skim took other than the view showed, up to the ask"
        );
        assertEq(k_.received, k_.taken, "the admin received other than what the skim returned");
        assertEq(k_.emitted, k_.taken, "the event names other than what the skim sent");
        assertEq(k_.events, k_.taken == 0 ? 0 : 1, "a skim of nothing emitted, or a skim emitted twice");
        assertEq(
            k_.ownerlessAfter, k_.ownerless - int256(k_.taken), "the ownerless surplus fell by other than the skim"
        );
        assertEq(k_.shownAfter, k_.shown - k_.taken, "the view shows other than what the skim left");
        assertEq(k_.stateAfter, k_.stateBefore, "the skim moved the reserves, the protocol fees or a side's ledger");
        _check("after a skim");
        ++t.skims;
        if (k_.taken != 0) ++t.skimsThatTook;
        if (k_.taken > t.largestSkim) t.largestSkim = k_.taken;
        if (k_.credit != 0) ++t.underCredit;
        if (k_.ownerless > 0 && uint256(k_.ownerless) > k_.shown) {
            ++t.heldBack;
            uint256 held = uint256(k_.ownerless) - k_.shown;
            if (held > t.largestHeldBack) t.largestHeldBack = held;
        }
    }

    function _logSkim(string memory what, Skim memory k) internal {
        emit log_string(what);
        emit log_named_int("  ownerless surplus", k.ownerless);
        emit log_named_uint("  shown by the view", k.shown);
        emit log_named_uint("  prepaid credit", k.credit);
        emit log_named_int("  backing surplus past the prepaid credit", k.cover);
        emit log_named_uint("  taken", k.taken);
    }

    function _logTally(Tally memory t) internal {
        emit log_named_uint("cases", t.cases);
        emit log_named_uint("  without a shared lent tick", t.noLentTick);
        emit log_named_uint("  token1", t.token1Cases);
        emit log_named_uint("  lendBorrowBps 0", t.zeroRateCases);
        emit log_named_uint("  with every other claimant", t.crowdedCases);
        emit log_named_uint("  lent collateral loans", t.lentCollateralLoans);
        emit log_named_uint("skims", t.skims);
        emit log_named_uint("  that took something", t.skimsThatTook);
        emit log_named_uint("  refused on a parked side", t.parkedRefusals);
        emit log_named_uint("  under a prepaid credit", t.underCredit);
        emit log_named_uint("  holding back part of the ownerless surplus", t.heldBack);
        emit log_named_uint("  largest hold-back (wei)", t.largestHeldBack);
        emit log_named_uint("  largest skim (wei)", t.largestSkim);
        emit log_named_uint("  asked one unit past the view", t.oneMoreAsks);
        emit log_named_uint("exits compared with and without the skim", t.exitsCompared);
        emit log_named_uint("  largest payout under its view (wei)", t.underView);
        emit log_named_uint("  largest payout over its view (wei)", t.overView);
        emit log_named_uint("  filled orders collected", t.filledOrders);
        emit log_named_uint("  liquidity orders closed in the other token", t.flippedCells);
        emit log_named_uint("  protocol fee sweeps that paid", t.protocolSweeps);
        emit log_named_uint("  lent collateral returned", t.lentCollateralReturns);
        emit log_named_uint("  lender unlends", t.lenderExits);
        emit log_named_uint("  lent order exits", t.lentOrderExits);
        emit log_named_uint("  liquidity orders closed", t.closedCells);
        emit log_named_uint("burn steps past a skim", t.burnSteps);
        emit log_named_uint(
            "  waiting for the next repays once a skim took a refilled advance", t.burnStepsLostToAFreedSurplus
        );
        emit log_named_uint("largest ownerless surplus over X - credit at a skim (wei)", t.largestPhantom);
        emit log_named_uint("sides with an ownerless surplus left once everyone left", t.blockedSides);
        emit log_named_uint("  largest left (wei)", t.largestBlocked);
        emit log_named_uint("  largest prepaid credit left (wei)", t.largestCreditLeft);
        emit log_named_uint("  largest left over the credit (wei)", t.largestBlockedOverCredit);
        emit log_named_uint("early skims over one late skim, largest (wei)", t.largestEarlyOverLate);
        emit log_named_uint("one late skim over early skims, largest (wei)", t.largestLateOverEarly);
    }
}

abstract contract HumanSpecSkimFixture is SharedLentTickFixture, HumanSpecSkimJudge {
    uint256 internal constant ACT_FILL = 0;
    uint256 internal constant ACT_HANDS = 1;
    uint256 internal constant ACT_SWAP = 2;
    uint256 internal constant ACT_PART = 3;
    uint256 internal constant ACT_NONE = 4;
    uint256 internal constant REPAY_NONE = 0;
    uint256 internal constant REPAY_HALF = 1;
    uint256 internal constant REPAY_ALL = 2;
    uint256 internal constant ASK_ALL = 0;
    uint256 internal constant ASK_ONE_MORE = 1;
    uint256 internal constant ASK_A_THIRD = 2;
    uint256 internal constant BURN_STEPS = 40;
    uint256 internal constant RECEIPTS = 1024;
    uint256 internal constant MATRIX = 20;
    uint256 internal constant SKIM_ROUNDING = 32;

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0BB);
    address internal carol = address(0xCA401);

    int24[] internal cells;
    bool[] internal cellIsToken0;
    uint256 internal lentCollateralLoans;

    struct Plan {
        uint256 act;
        uint256 repay;
        bool crowd;
        uint256 ask;
    }

    struct Receipts {
        uint256[] paid;
        uint256 n;
        uint256 exits;
        uint256 underView;
        uint256 overView;
        uint256 filledOrders;
        uint256 flippedCells;
        uint256 protocolPaid;
        uint256 lentCollateralReturns;
        uint256 lenderExits;
        uint256 lentOrderExits;
        uint256 closedCells;
    }

    function _sized(bool isT0, uint256 amount) internal pure returns (uint256 sized_) {
        sized_ = isT0 ? amount : amount / 2;
    }

    function _skimTakesTheViewNow(bool isT0) internal returns (uint256 taken_) {
        IUniPoolPair p = _views();
        (int256 ownerless, uint256 shown) = p.getRoundingSurplus(isT0);
        taken_ = p.getFactory().skimSurplus(p, isT0, ADMIN_WALLET, type(uint256).max);
        assertEq(taken_, shown, "the skim right after the action took other than the view showed");
        (int256 ownerlessAfter, uint256 shownAfter) = p.getRoundingSurplus(isT0);
        assertEq(ownerlessAfter, ownerless - int256(taken_), "the ownerless surplus fell by other than the skim");
        assertEq(shownAfter, shown - taken_, "the view shows other than what the skim left");
        _check("after a skim right after the action");
    }

    function _skimAsPlanned(bool isT0, uint256 ask, Tally memory t) internal returns (uint256 taken_) {
        _views().stabilize();
        (, uint256 shown) = _views().getRoundingSurplus(isT0);
        if (ask == ASK_ONE_MORE) {
            Skim memory k = _skim(isT0, shown + 1, t);
            if (k.err != bytes4(0)) return 0;
            ++t.oneMoreAsks;
            assertEq(k.taken, shown, "a skim asked one unit past what the view showed took other than what it showed");
            assertEq(_skim(isT0, 1, t).taken, 0, "a skim right after the maximum took one unit more");
            return k.taken;
        }
        if (ask == ASK_A_THIRD) taken_ = _skim(isT0, shown / 3, t).taken;
        taken_ += _skim(isT0, type(uint256).max, t).taken;
    }

    function _phantom(bool isT0) internal view returns (uint256 phantom_) {
        (int256 ownerless,) = _views().getRoundingSurplus(isT0);
        int256 gap = ownerless - _creditCover(isT0);
        if (gap > 0) phantom_ = uint256(gap);
    }

    function _lendAs(address who, bool isT0, uint256 amount) internal {
        amount = FixedPointMathLib.min(amount, _views().getMaxLendAssets(isT0) / 2);
        if (amount == 0) return;
        MockERC20 t = _oracleToken(isT0);
        t.mint(who, amount);
        vm.startPrank(who);
        t.approve(address(pair), type(uint256).max);
        try pair.lendAssets(isT0, uint128(amount), address(0)) { } catch { }
        vm.stopPrank();
    }

    function _placeOther(address who, int24 tick, uint256 size) internal {
        bool isT0 = !sideIs0;
        MockERC20 t = _oracleToken(isT0);
        t.mint(who, size);
        vm.startPrank(who);
        t.approve(address(pair), type(uint256).max);
        try pair.placeOrder(isT0, tick, uint128(size), false, address(0)) returns (uint256, uint128, bytes memory b) {
            OrderBook.keep(OrderBook.BOOK, address(pair), b);
        } catch { }
        vm.stopPrank();
    }

    function _cell(address who, bool isT0, int24 tick, uint256 amount) internal {
        MockERC20 t = _oracleToken(isT0);
        t.mint(who, amount);
        vm.startPrank(who);
        t.approve(address(pair), type(uint256).max);
        try pair.placeLiquidity(tick, isT0 ? uint128(amount) : 0, isT0 ? 0 : uint128(amount), 0, address(0)) returns (
            uint128, uint128, uint128
        ) {
            cells.push(tick);
            cellIsToken0.push(isT0);
        } catch { }
        vm.stopPrank();
    }

    function _lendCollateralOf(LoanId id) internal {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.prank(borrower);
        try pair.lendCollateral(id, batch) returns (bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ++lentCollateralLoans;
        } catch { }
    }

    function _crowd() internal {
        int24 spot = _spotTick();
        _lendAs(theLender, sideIs0, _sized(sideIs0, 40e18));
        _lendAs(theLender, !sideIs0, _sized(!sideIs0, 40e18));
        _borrowToCap(sideIs0);
        _placeAs(bob, sideIs0 ? spot - 5 : spot + 5, _sized(sideIs0, 9e18), false);
        _placeOther(bob, sideIs0 ? spot + 4 : spot - 4, _sized(!sideIs0, 9e18));
        _cell(carol, sideIs0, sideIs0 ? spot - 4 : spot + 4, _sized(sideIs0, 7e18));
        _cell(carol, !sideIs0, sideIs0 ? spot + 5 : spot - 5, _sized(!sideIs0, 7e18));
        if (debts.length != 0) _lendCollateralOf(debts[0]);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.stabilize();
        _check("the other claimants, in");
    }

    function _perform(uint256 act, uint256 seed) internal {
        if (act == ACT_FILL) {
            _act(WHOLE_OFFER, FILL_ALL);
        } else if (act == ACT_HANDS) {
            uint256[] memory order = _ratioOrder(_members(), true);
            for (uint256 i; i < order.length; ++i) {
                _handTake(order[i], _handMax(order[i]));
            }
        } else if (act == ACT_SWAP || act == ACT_PART) {
            uint256 mode = act == ACT_SWAP ? SWAP : PART_OFFER;
            uint128 amountIn = _offer(mode, seed);
            if (amountIn != 0) _act(mode, amountIn);
        }
        _check("after the lent exit at the ceiling");
    }

    function _repayPart(uint256 repay) internal {
        if (repay == REPAY_NONE) return;
        uint256 n = repay == REPAY_ALL ? debts.length : debts.length / 2;
        for (uint256 i; i < n; ++i) {
            _repayWhole(debts[i]);
        }
        _check("after the repays");
    }

    function _swapTry(bool isToken0Out, uint128 amountIn) internal {
        MockERC20 tin = _oracleToken(!isToken0Out);
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
            catch { }
        vm.stopPrank();
    }

    function _receipts() internal pure returns (Receipts memory r_) {
        r_.paid = new uint256[](RECEIPTS);
    }

    function _note(Receipts memory r, uint256 amount) internal pure {
        r.paid[r.n++] = amount;
    }

    function _versusView(Receipts memory r, uint256 got, uint256 due) internal pure {
        if (got < due && due - got > r.underView) r.underView = due - got;
        if (got > due && got - due > r.overView) r.overView = got - due;
    }

    function _windDown(Receipts memory r) internal {
        for (uint256 i; i < debts.length; ++i) {
            _repayNoted(debts[i], r);
        }
        _unlendNoted(borrower, true, r);
        _unlendNoted(borrower, false, r);
        _sweepNoted(r);
        _unlendNoted(theLender, true, r);
        _unlendNoted(theLender, false, r);
        _exitOrdersNoted(r);
        _closeCellsNoted(r);
        _burnNoted(r);
    }

    function _repayNoted(LoanId id, Receipts memory r) internal {
        IUniPoolPairViews v = IUniPoolPairViews(address(pair));
        if (!LoanBook.getIsLoanActive(v, id)) {
            _note(r, 0);
            _note(r, 0);
            return;
        }
        LoanInfo memory l = LoanBook.getLoan(v, id);
        MockERC20 debt = _oracleToken(l.isToken0);
        MockERC20 coll = _oracleToken(!l.isToken0);
        debt.mint(borrower, FUNDS);
        uint256 owedBefore = debt.balanceOf(borrower);
        uint256 heldBefore = coll.balanceOf(borrower);
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        RepayParams memory params = RepayParams({
            loanId: id,
            amount: l.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        vm.startPrank(borrower);
        debt.approve(address(pair), type(uint256).max);
        (bool repaid,, bytes memory kept) = pair.repay(params, batch);
        vm.stopPrank();
        LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        uint256 returned = coll.balanceOf(borrower) - heldBefore;
        _note(r, owedBefore - debt.balanceOf(borrower));
        _note(r, returned);
        if (repaid) {
            if (l.isLent) ++r.lentCollateralReturns;
            else _versusView(r, returned, l.collateral);
            ++r.exits;
        }
        assertFalse(LoanBook.getIsLoanActive(v, id), "a borrower's whole repay left the loan open");
        _check("after a borrower's repay");
    }

    function _unlendNoted(address who, bool isT0, Receipts memory r) internal {
        (, uint128 shares, uint256 value) = _views().getSupplyPosition(who, isT0);
        if (shares == 0) return;
        MockERC20 t = _oracleToken(isT0);
        uint256 before = t.balanceOf(who);
        vm.prank(who);
        (uint256 withdrawn,) = pair.unlendShares(isT0, shares, who);
        uint256 got = t.balanceOf(who) - before;
        assertEq(got, withdrawn, "a lender received other than what the unlend returned");
        _versusView(r, got, value);
        _note(r, got);
        ++r.exits;
        ++r.lenderExits;
        _check("after a lender's unlend");
    }

    function _sweepNoted(Receipts memory r) internal {
        address collector = _views().getFeeCollector();
        pair.stabilize();
        uint256 due0 = _views().getRealizedFeeReserve(true);
        uint256 due1 = _views().getRealizedFeeReserve(false);
        uint256 before0 = token0.balanceOf(collector);
        uint256 before1 = token1.balanceOf(collector);
        pair.distributeProtocolFees();
        uint256 got0 = token0.balanceOf(collector) - before0;
        uint256 got1 = token1.balanceOf(collector) - before1;
        _versusView(r, got0, due0);
        _versusView(r, got1, due1);
        _note(r, got0);
        _note(r, got1);
        r.protocolPaid += got0 + got1;
        ++r.exits;
        _check("after the protocol fee sweep");
    }

    function _exitOrdersNoted(Receipts memory r) internal {
        IUniPoolPairViews v = IUniPoolPairViews(address(pair));
        uint256 next = v.getNextOrderId();
        for (uint256 id = 1; id < next; ++id) {
            Order memory o = OrderBook.getOrder(v, id);
            if (o.owner == address(0)) continue;
            _cancelNoted(id, o, OrderBook.getOrderValue(v, id), r);
        }
    }

    function _openOrders() internal view returns (uint256 open_) {
        IUniPoolPairViews v = IUniPoolPairViews(address(pair));
        uint256 next = v.getNextOrderId();
        for (uint256 id = 1; id < next; ++id) {
            if (OrderBook.getOrder(v, id).owner != address(0)) ++open_;
        }
    }

    function _cancelNoted(uint256 id, Order memory o, OrderValue memory due, Receipts memory r) internal {
        MockERC20 tin = _oracleToken(o.inputIsToken0);
        MockERC20 tout = _oracleToken(!o.inputIsToken0);
        uint256 beforeIn = tin.balanceOf(o.owner);
        uint256 beforeOut = tout.balanceOf(o.owner);
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(o.owner);
        (, bytes memory kept) = pair.cancelOrder(id, 0, true, address(0), batch);
        OrderBook.keep(OrderBook.BOOK, address(pair), kept);
        uint256 gotIn = tin.balanceOf(o.owner) - beforeIn;
        uint256 gotOut = tout.balanceOf(o.owner) - beforeOut;
        _versusView(r, gotIn, due.value);
        _versusView(r, gotOut, due.fixedOutput + due.yieldOutput);
        if (gotOut != 0) ++r.filledOrders;
        if (o.isLent) ++r.lentOrderExits;
        _note(r, gotIn);
        _note(r, gotOut);
        ++r.exits;
        _check("after an order's exit");
    }

    function _closeCellsNoted(Receipts memory r) internal {
        for (uint256 i; i < cells.length; ++i) {
            int24 tick = cells[i];
            if (_views().getLiquidityPosition(carol, tick).shares == 0) continue;
            (uint256 due0, uint256 due1) = _views().previewLiquidityClose(carol, tick, 1e18);
            uint256 before0 = token0.balanceOf(carol);
            uint256 before1 = token1.balanceOf(carol);
            vm.prank(carol);
            (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, 1e18, address(0));
            uint256 got0 = token0.balanceOf(carol) - before0;
            uint256 got1 = token1.balanceOf(carol) - before1;
            assertEq(got0, paid0, "a liquidity order received other token0 than its close returned");
            assertEq(got1, paid1, "a liquidity order received other token1 than its close returned");
            _versusView(r, got0, due0);
            _versusView(r, got1, due1);
            if ((cellIsToken0[i] ? got1 : got0) != 0) ++r.flippedCells;
            _note(r, got0);
            _note(r, got1);
            ++r.exits;
            ++r.closedCells;
            _check("after a liquidity order's close");
        }
    }

    function _burnNoted(Receipts memory r) internal {
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        if (held == 0) return;
        address collector = _views().getFeeCollector();
        uint256 fee0 = token0.balanceOf(collector);
        uint256 fee1 = token1.balanceOf(collector);
        uint256 before0 = token0.balanceOf(lp);
        uint256 before1 = token1.balanceOf(lp);
        vm.prank(lp);
        (uint128 paid0, uint128 paid1) = pair.burn(held, lp);
        assertEq(token0.balanceOf(lp) - before0, paid0, "the LP received other token0 than its burn returned");
        assertEq(token1.balanceOf(lp) - before1, paid1, "the LP received other token1 than its burn returned");
        _note(r, paid0);
        _note(r, paid1);
        _note(r, token0.balanceOf(collector) - fee0);
        _note(r, token1.balanceOf(collector) - fee1);
        ++r.exits;
        _check("after the LP's whole burn");
    }

    function _sameReceipts(Receipts memory without, Receipts memory with) internal {
        assertEq(with.n, without.n, "the skim changed how many exits paid");
        assertEq(with.exits, without.exits, "the skim changed how many claimants exited");
        for (uint256 i; i < with.n; ++i) {
            if (with.paid[i] == without.paid[i]) continue;
            assertEq(
                with.paid[i],
                without.paid[i],
                string.concat("exit leg ", vm.toString(i), " paid other after the skim than without it")
            );
        }
    }

    function _tallyReceipts(Receipts memory r, Tally memory t) internal pure {
        t.exitsCompared += r.exits;
        if (r.underView > t.underView) t.underView = r.underView;
        if (r.overView > t.overView) t.overView = r.overView;
        t.filledOrders += r.filledOrders;
        t.flippedCells += r.flippedCells;
        if (r.protocolPaid != 0) ++t.protocolSweeps;
        t.lentCollateralReturns += r.lentCollateralReturns;
        t.lenderExits += r.lenderExits;
        t.lentOrderExits += r.lentOrderExits;
        t.closedCells += r.closedCells;
    }

    function _afterEveryoneLeft(Tally memory t) internal returns (uint256 sideTaken_) {
        for (uint256 i; i < 2; ++i) {
            bool isT0 = i == 0;
            uint256 creditBefore = _credit(isT0);
            Skim memory k = _skim(isT0, type(uint256).max, t);
            if (k.err != bytes4(0)) continue;
            if (isT0 == sideIs0) sideTaken_ = k.taken;
            assertEq(_credit(isT0), creditBefore, "the skim moved the prepaid credit");
            uint256 blocked = k.ownerlessAfter > 0 ? uint256(k.ownerlessAfter) : 0;
            if (blocked != 0) ++t.blockedSides;
            if (blocked > t.largestBlocked) t.largestBlocked = blocked;
            if (creditBefore > t.largestCreditLeft) t.largestCreditLeft = creditBefore;
            if (blocked > creditBefore && blocked - creditBefore > t.largestBlockedOverCredit) {
                t.largestBlockedOverCredit = blocked - creditBefore;
            }
        }
    }

    function _skimThenEveryoneLeaves(uint256 ask, Tally memory t) internal {
        pair.stabilize();
        uint256 root = vm.snapshotState();
        Receipts memory without = _receipts();
        _windDown(without);
        Tally memory scratch;
        uint256 late = _skim(sideIs0, type(uint256).max, scratch).taken;
        vm.revertToState(root);
        uint256 early = _skimAsPlanned(sideIs0, ask, t);
        _skim(!sideIs0, type(uint256).max, t);
        Receipts memory with = _receipts();
        _windDown(with);
        _sameReceipts(without, with);
        _tallyReceipts(with, t);
        early += _afterEveryoneLeft(t);
        if (early > late && early - late > t.largestEarlyOverLate) t.largestEarlyOverLate = early - late;
        if (late > early && late - early > t.largestLateOverEarly) t.largestLateOverEarly = late - early;
        vm.revertToStateAndDelete(root);
    }

    function _logCase(Case memory c, uint256 act, uint256 repay) internal {
        emit log_named_uint("case curve", c.curve);
        emit log_named_uint("case token0 side", c.isToken0 ? 1 : 0);
        emit log_named_uint("case lendBorrowBps", c.lendBorrowBps);
        emit log_named_uint("case act", act);
        emit log_named_uint("case repay", repay);
    }

    function _built(Case memory c, Tally memory t) internal {
        _build(c);
        ++t.cases;
        if (!c.isToken0) ++t.token1Cases;
        if (c.lendBorrowBps == 0) ++t.zeroRateCases;
        if (memberIds.length == 0) {
            ++t.noLentTick;
            emit log_named_uint("no shared lent tick on this shape, curve", c.curve);
            emit log_named_uint("  token0 side", c.isToken0 ? 1 : 0);
        }
    }

    function _runCase(Case memory c, Plan memory p, Tally memory t) internal {
        _logCase(c, p.act, p.repay);
        _built(c, t);
        if (p.crowd) {
            _crowd();
            ++t.crowdedCases;
            t.lentCollateralLoans += lentCollateralLoans;
        }
        _fundTo(c.fundingBps);
        _perform(p.act, c.seed);
        _repayPart(p.repay);
        _skimThenEveryoneLeaves(p.ask, t);
    }

    function _restsThenBurns(Tally memory t) internal {
        for (uint256 k; k < memberIds.length; ++k) {
            if (_value(memberIds[k]).value == 0) continue;
            _tryCancel(k, 0);
            _check("after a member's rest tried to exit past the skim");
        }
        uint256 step = lpOf(address(pair)).balanceOf(lp) / BURN_STEPS;
        for (uint256 j; j < BURN_STEPS && step != 0; ++j) {
            vm.prank(lp);
            try pair.burn(step, lp) {
                ++t.burnSteps;
            } catch {
                break;
            }
            _check("after a burn step past the skim");
        }
        _restExitsInFull(false);
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        pair.burn(held, lp);
        _check("after the last LP burn");
    }

    function _burnStepsWithoutASkim() internal returns (uint256 steps_) {
        uint256 snap = vm.snapshotState();
        Tally memory scratch;
        _restsThenBurns(scratch);
        steps_ = scratch.burnSteps;
        vm.revertToStateAndDelete(snap);
    }

    function _runCeilingCase(Case memory c, uint256 act, Tally memory t) internal {
        _logCase(c, act, REPAY_HALF);
        _built(c, t);
        _fundTo(c.fundingBps);
        _perform(act, c.seed);
        _repayPart(REPAY_HALF);
        uint256 phantom = _phantom(sideIs0);
        if (phantom > t.largestPhantom) t.largestPhantom = phantom;
        uint256 stepsWithout = _burnStepsWithoutASkim();
        uint256 stepsBefore = t.burnSteps;
        uint256 taken = _skim(sideIs0, type(uint256).max, t).taken;
        _skim(!sideIs0, type(uint256).max, t);
        _restsThenBurns(t);
        uint256 stepsWith = t.burnSteps - stepsBefore;
        if (taken <= SKIM_ROUNDING) assertEq(stepsWith, stepsWithout, "a skim of rounding cost the LP a burn step");
        assertLe(stepsWith, stepsWithout, "the skim gave the LP a burn step");
        t.burnStepsLostToAFreedSurplus += stepsWithout - stepsWith;
        Receipts memory r = _receipts();
        _windDown(r);
        _tallyReceipts(r, t);
        _afterEveryoneLeft(t);
    }

    function _matrixCase(uint256 i) internal pure returns (Case memory c_, Plan memory p_) {
        uint256 curve = i % 10;
        uint256 pass = (i / 10) % 2;
        uint16[3] memory lent = [uint16(100), 10_000, 1];
        c_.curve = curve;
        c_.isToken0 = pass == 0;
        c_.lendBorrowBps = (curve / 2 + pass) % 2 == 0 ? 0 : lent[(curve + pass) % 3];
        c_.members = 2 + (curve + pass) % 3;
        c_.seed = uint256(keccak256(abi.encode("human spec skim", i)));
        c_.withNonLent = (curve + pass) % 3 != 1;
        c_.pastBudget = (curve / 3 + pass) % 2 == 1;
        c_.fundingBps = 1000 + (i * 2711) % 8000;
        p_.act = (curve + 2 * pass) % 5;
        p_.repay = (curve / 2 + pass) % 3;
        p_.crowd = true;
        p_.ask = (curve + pass) % 3;
    }

    function _clearCase() internal {
        delete memberIds;
        delete memberOwners;
        delete debts;
        delete cells;
        delete cellIsToken0;
        nonLentId = 0;
        lentCollateralLoans = 0;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimTest is HumanSpecSkimFixture {
    function _atTheCeiling(bool isToken0, uint256 act) internal {
        Case memory c = _case(2);
        c.isToken0 = isToken0;
        _build(c);
        _fundTo(c.fundingBps);
        if (act == ACT_FILL) assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the lent fill at the ceiling did not land");
        else _perform(act, c.seed);
        _check("after the lent exit at the ceiling");
    }

    function _assertTakesTheCashPastTheCredit(Skim memory k, bool isT0) internal view {
        assertGt(k.credit, 0, "no prepaid credit stood at the skim");
        assertGt(k.ownerless, k.cover, "the ownerless surplus did not run past the cash over the credit");
        assertEq(int256(k.taken), k.cover, "the skim took other than the backing surplus past the prepaid credit");
        assertEq(_creditCover(isT0), 0, "the skim left other than the prepaid credit's cash behind");
    }

    function _pinLeftOnceEveryoneLeft(Tally memory t, uint256 blocked, uint256 credit) internal pure {
        assertEq(t.blockedSides, 1, "other than one side kept an ownerless surplus once everyone left");
        assertEq(t.largestBlocked, blocked, "the ownerless surplus no skim can take once everyone left moved");
        assertEq(t.largestCreditLeft, credit, "the prepaid credit left once everyone left moved");
        assertEq(t.largestBlockedOverCredit, 0, "an ownerless amount past the prepaid credit stayed out of reach");
    }

    function test_skim_lentFillAtTheCeilingThenHalfTheRepays_neverLeavesThePoolShortThroughEveryExitAndBurn() public {
        Tally memory t;
        _atTheCeiling(true, ACT_FILL);
        _repayPart(REPAY_HALF);
        uint256 phantom = _phantom(true);
        uint256 stepsWithout = _burnStepsWithoutASkim();
        Skim memory k = _skim(true, type(uint256).max, t);
        _logSkim("token0, lent fill at the ceiling, half the repays", k);
        emit log_named_uint("ownerless surplus past the cash over the credit", phantom);
        _assertTakesTheCashPastTheCredit(k, true);
        assertEq(k.ownerless, 1_901_450_636_386_133_628, "the ownerless surplus at the skim moved");
        assertEq(k.credit, 29_846_906_076_731_001_241, "the prepaid credit at the skim moved");
        assertEq(k.taken, 1_901_450_636_386_133_626, "the skim took other than the refilled advance past the credit");
        assertEq(phantom, 2, "the ownerless surplus past the cash over the credit moved");
        _skim(false, type(uint256).max, t);
        _restsThenBurns(t);
        emit log_named_uint("burn steps past the skim", t.burnSteps);
        emit log_named_uint("burn steps without the skim", stepsWithout);
        Receipts memory r = _receipts();
        _windDown(r);
        _tallyReceipts(r, t);
        _afterEveryoneLeft(t);
        _logTally(t);
        assertEq(t.burnSteps, stepsWithout, "the skim cost the LP a burn step");
        assertEq(t.burnSteps, 22, "the LP's burn steps before the outstanding loans stop them moved");
        assertEq(t.underView, 0, "the LP or another claimant was paid under its view once the loans repaid");
        assertEq(t.overView, 0, "a claimant was paid over its view");
        assertEq(t.blockedSides, 1, "other than one side kept an ownerless surplus once everyone left");
        assertEq(t.largestBlockedOverCredit, 0, "an ownerless amount past the prepaid credit stayed out of reach");
    }

    function test_skim_lentFillAtTheCeilingThenEveryRepay_takesOnlyTheCashPastThePrepaidCredit() public {
        Tally memory t;
        _atTheCeiling(true, ACT_FILL);
        _repayEveryDebt();
        uint256 phantom = _phantom(true);
        Skim memory k = _skim(true, type(uint256).max, t);
        _logSkim("token0, lent fill at the ceiling, every repay", k);
        emit log_named_uint("ownerless surplus past the cash over the credit", phantom);
        _assertTakesTheCashPastTheCredit(k, true);
        assertEq(k.ownerless, 1_901_450_636_386_133_633, "the ownerless surplus at the skim moved");
        assertEq(k.credit, 55_714_800_290_855_612_323, "the prepaid credit at the skim moved");
        assertEq(k.taken, 1_901_450_636_386_133_626, "the skim took other than the refilled advance past the credit");
        assertEq(phantom, 7, "the ownerless surplus past the cash over the credit moved");
        assertEq(int256(phantom), k.ownerless - k.cover, "the view after the last repay showed other than the skim's");
        _skim(false, type(uint256).max, t);
        Receipts memory r = _receipts();
        _windDown(r);
        _afterEveryoneLeft(t);
        _logTally(t);
        _pinLeftOnceEveryoneLeft(t, 8, 1082);
    }

    function test_skim_handCancelsAtTheCeilingThenEveryRepay_takesOnlyTheCashPastThePrepaidCredit() public {
        Tally memory t;
        _atTheCeiling(true, ACT_HANDS);
        _repayEveryDebt();
        uint256 phantom = _phantom(true);
        Skim memory k = _skim(true, type(uint256).max, t);
        _logSkim("token0, hand cancels at the ceiling, every repay", k);
        emit log_named_uint("ownerless surplus past the cash over the credit", phantom);
        _assertTakesTheCashPastTheCredit(k, true);
        assertEq(k.ownerless, 1_901_450_636_386_133_633, "the ownerless surplus at the skim moved");
        assertEq(k.credit, 56_679_758_474_355_543_984, "the prepaid credit at the skim moved");
        assertEq(k.taken, 1_901_450_636_386_133_626, "the skim took other than the cash past the prepaid credit");
        assertEq(phantom, 7, "the ownerless surplus past the cash over the credit moved");
        assertEq(int256(phantom), k.ownerless - k.cover, "the view after the last repay showed other than the skim's");
        _skim(false, type(uint256).max, t);
        Receipts memory r = _receipts();
        _windDown(r);
        _afterEveryoneLeft(t);
        _logTally(t);
        _pinLeftOnceEveryoneLeft(t, 8, 1082);
    }

    function test_skim_token1LentFillAtTheCeilingThenEveryRepay_takesOnlyTheCashPastThePrepaidCredit() public {
        Tally memory t;
        _atTheCeiling(false, ACT_FILL);
        _repayEveryDebt();
        uint256 phantom = _phantom(false);
        Skim memory k = _skim(false, type(uint256).max, t);
        _logSkim("token1, lent fill at the ceiling, every repay", k);
        emit log_named_uint("ownerless surplus past the cash over the credit", phantom);
        _assertTakesTheCashPastTheCredit(k, false);
        assertEq(k.ownerless, 950_725_318_193_066_820, "the ownerless surplus at the skim moved");
        assertEq(k.credit, 27_857_400_145_427_806_167, "the prepaid credit at the skim moved");
        assertEq(k.taken, 950_725_318_193_066_813, "the skim took other than the refilled advance past the credit");
        assertEq(phantom, 7, "the ownerless surplus past the cash over the credit moved");
        assertEq(int256(phantom), k.ownerless - k.cover, "the view after the last repay showed other than the skim's");
        _skim(true, type(uint256).max, t);
        Receipts memory r = _receipts();
        _windDown(r);
        _afterEveryoneLeft(t);
        _logTally(t);
        _pinLeftOnceEveryoneLeft(t, 8, 546);
    }

    function test_skim_onceEveryoneLeft_noOwnerlessPrepaidCreditPastRoundingIsLeftOutOfReach() public {
        Tally memory t;
        _atTheCeiling(true, ACT_FILL);
        _repayEveryDebt();
        _skim(true, type(uint256).max, t);
        _skim(false, type(uint256).max, t);
        Receipts memory r = _receipts();
        _windDown(r);
        assertEq(lpOf(address(pair)).balanceOf(lp), 0, "the LP has not left");
        assertEq(_views().getTotalBorrowed0(), 0, "a token0 loan is still open");
        assertEq(_openOrders(), 0, "an order did not exit");
        uint256 credit = _credit(true);
        Skim memory k = _skim(true, type(uint256).max, t);
        _logSkim("token0, once everyone left", k);
        uint256 blocked = k.ownerlessAfter > 0 ? uint256(k.ownerlessAfter) : 0;
        emit log_named_uint("ownerless surplus no skim can take (wei)", blocked);
        emit log_named_uint("pair balance (wei)", _bal(true));
        assertEq(credit, 1082, "the prepaid credit left once everyone left moved");
        assertEq(blocked, 8, "the amount no skim can take moved");
        assertEq(k.taken, 2, "the skim once everyone left took other than its two wei of rounding");
        assertLe(blocked, credit, "the skim left more than the prepaid credit out of reach");
        assertEq(_credit(true), credit, "the skim moved the prepaid credit");
        assertEq(k.shownAfter, 0, "the view still shows something to skim");
        assertEq(_skim(true, type(uint256).max, t).taken, 0, "a second skim took part of the blocked amount");
        assertGe(_bal(true), blocked, "the pair no longer holds the blocked amount");
    }

    function test_skim_takesExactlyWhatTheViewShows_andAnAskOneUnitPastItTakesNothingMore() public {
        Tally memory t;
        _atTheCeiling(true, ACT_FILL);
        _repayPart(REPAY_HALF);
        _views().stabilize();
        (, uint256 before) = _views().getRoundingSurplus(true);
        uint256 donation = 4e18 + 7;
        token0.mint(address(pair), donation);
        _views().stabilize();
        (, uint256 shown) = _views().getRoundingSurplus(true);
        emit log_named_uint("shown before the donation", before);
        emit log_named_uint("shown by the view", shown);
        assertEq(shown, before + donation, "the view does not show a donation whole");
        Skim memory k = _skim(true, shown + 1, t);
        assertEq(k.taken, shown, "a skim asked one unit past the view took other than what it showed");
        assertEq(k.received, shown, "the admin received other than what the view showed");
        assertEq(k.emitted, shown, "the event names other than what the view showed");
        (, uint256 left) = _views().getRoundingSurplus(true);
        assertEq(left, 0, "the view still shows something after the maximum");
        Skim memory again = _skim(true, 1, t);
        assertEq(again.taken, 0, "a skim right after the maximum took one unit more");
        assertEq(again.received, 0, "a skim right after the maximum paid the admin");
        assertEq(again.events, 0, "a skim right after the maximum emitted");
    }

    function test_skim_aViewReadBeforeTimePasses_neverLetsTheAdminTakeMoreThanItShowed() public {
        Tally memory t;
        _atTheCeiling(true, ACT_FILL);
        _repayPart(REPAY_HALF);
        token0.mint(address(pair), 4e18 + 7);
        _views().stabilize();
        (, uint256 shownThen) = _views().getRoundingSurplus(true);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (, uint256 stale) = _views().getRoundingSurplus(true);
        assertEq(stale, shownThen, "the committed view moved without a transaction");
        uint256 snap = vm.snapshotState();
        _views().stabilize();
        (, uint256 shownNow) = _views().getRoundingSurplus(true);
        vm.revertToStateAndDelete(snap);
        emit log_named_uint("shown before a day passed", shownThen);
        emit log_named_uint("shown once the day is accrued", shownNow);
        Skim memory k = _skim(true, shownThen, t);
        assertEq(k.shown, shownNow, "the skim's own read differs from the view once accrued");
        assertEq(k.taken, FixedPointMathLib.min(shownNow, shownThen), "the skim took other than both reads allow");
        assertLe(k.taken, shownThen, "the skim took more than the view showed the admin");
    }

    function test_skim_aDonationWithNoCreditStanding_isTakenWholeAndNothingMore() public {
        Tally memory t;
        _atTheCeiling(true, ACT_FILL);
        assertEq(_credit(true), 0, "a prepaid credit stood before any repay");
        _skim(true, type(uint256).max, t);
        uint256 donation = 5e18 + 3;
        token0.mint(address(pair), donation);
        Skim memory k = _skim(true, type(uint256).max, t);
        assertEq(k.taken, donation, "the skim took other than the donation nobody is owed");
    }

    function _assertNothingOwedWasTaken(Tally memory t) internal pure {
        assertEq(t.underView, 0, "a claimant was paid under what its view showed");
        assertEq(t.overView, 0, "a claimant was paid over what its view showed");
        assertEq(t.largestBlockedOverCredit, 0, "an ownerless amount past the prepaid credit stayed out of reach");
        assertEq(t.largestEarlyOverLate, 0, "skimming before the exits gave the admin more than one skim at the end");
        assertEq(t.largestLateOverEarly, 0, "skimming before the exits gave the admin less than one skim at the end");
    }

    function test_skim_maxSkimLeavesEveryClaimantTheirWholeExit_everyCurveBothTokensAndLendRatios() public {
        Tally memory t;
        for (uint256 i; i < MATRIX; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            (Case memory c, Plan memory p) = _matrixCase(i);
            _runCase(c, p, t);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        _logTally(t);
        _assertNothingOwedWasTaken(t);
        assertEq(t.cases, MATRIX, "a case was lost");
        assertEq(t.noLentTick, 2, "the shapes without a shared lent tick moved");
        assertEq(t.token1Cases, MATRIX / 2, "the token1 cases moved");
        assertEq(t.zeroRateCases, MATRIX / 2, "the lendBorrowBps 0 cases moved");
        assertEq(t.crowdedCases, t.cases, "a case ran without the other claimants");
        assertEq(t.exitsCompared, 389, "the exits compared with and without the skim moved");
        assertEq(t.largestBlocked, 15, "the largest amount no skim can take moved");
        assertGt(t.underCredit, 0, "no skim ran under a prepaid credit");
        assertGt(t.oneMoreAsks, 0, "no skim was asked one unit past the view");
        assertGt(t.filledOrders, 0, "no filled order was collected past a skim");
        assertGt(t.flippedCells, 0, "no liquidity order closed in the other token past a skim");
        assertGt(t.closedCells, 0, "no liquidity order closed past a skim");
        assertGt(t.lentOrderExits, 0, "no lent order exited past a skim");
        assertGt(t.lenderExits, 0, "no lender unlent past a skim");
        assertGt(t.protocolSweeps, 0, "no protocol fee sweep paid past a skim");
        assertGt(t.lentCollateralReturns, 0, "no lent collateral came back past a skim");
    }

    function test_skim_afterALentExitAtTheCeilingAndHalfTheRepays_neverLeavesThePoolShort_everyCurveAndToken() public {
        Tally memory t;
        for (uint256 i; i < MATRIX; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            (Case memory c,) = _matrixCase(i);
            _runCeilingCase(c, (i + i / 10) % 2 == 0 ? ACT_FILL : ACT_HANDS, t);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        _logTally(t);
        assertEq(t.underView, 0, "a claimant was paid under what its view showed");
        assertEq(t.overView, 0, "a claimant was paid over what its view showed");
        assertEq(t.largestBlockedOverCredit, 0, "an ownerless amount past the prepaid credit stayed out of reach");
        assertEq(t.cases, MATRIX, "a case was lost");
        assertEq(t.noLentTick, 2, "the shapes without a shared lent tick moved");
        assertEq(t.token1Cases, MATRIX / 2, "the token1 cases moved");
        assertEq(t.burnSteps, 487, "the LP burn steps past the skims moved");
        assertEq(t.burnStepsLostToAFreedSurplus, 3, "the LP burn steps that wait for the next repays moved");
        assertEq(t.largestPhantom, 6, "the largest surplus past the cash over the credit moved");
        assertEq(t.largestBlocked, 18, "the largest amount no skim can take moved");
    }

    function testFuzz_skim_maxSkimLeavesEveryClaimantTheirWholeExit(
        uint256 curve,
        uint256 seed,
        uint256 knobs,
        uint256 fundingBps
    ) public {
        Case memory c;
        c.curve = curve % CurvePresets.every().length;
        c.lendBorrowBps = _rate(knobs >> 1);
        c.isToken0 = (knobs >> 3) & 1 == 0;
        c.members = 1 + (knobs >> 4) % 4;
        c.seed = seed;
        c.withNonLent = (knobs >> 6) & 1 == 0;
        c.pastBudget = (knobs >> 7) & 1 == 1;
        c.fundingBps = bound(fundingBps, 500, 9500);
        Plan memory p = Plan({
            act: (knobs >> 8) % 5, repay: (knobs >> 11) % 3, crowd: (knobs >> 13) & 1 == 0, ask: (knobs >> 14) % 3
        });
        Tally memory t;
        _runCase(c, p, t);
        _logTally(t);
        _assertNothingOwedWasTaken(t);
    }
}

contract HumanSpecSkimHandler {
    HumanSpecSkimInvariantBase internal immutable SUITE;

    constructor(HumanSpecSkimInvariantBase suite) {
        SUITE = suite;
    }

    function skim(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actSkim, (seed)));
    }

    function donate(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actDonate, (seed)));
    }

    function repay(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actRepay, (seed)));
    }

    function borrow(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actBorrow, (seed)));
    }

    function fill(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actFill, (seed)));
    }

    function swap(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actSwap, (seed)));
    }

    function cancel(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actCancel, (seed)));
    }

    function lend(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actLend, (seed)));
    }

    function unlend(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actUnlend, (seed)));
    }

    function wait(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actWait, (seed)));
    }

    function _run(bytes memory data) internal {
        (bool ok, bytes memory err) = address(SUITE).call(data);
        if (!ok && err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract HumanSpecSkimInvariantBase is HumanSpecSkimFixture {
    HumanSpecSkimHandler internal handler;
    bool public skimDisagreed;
    uint256 public skims;
    uint256 public skimsThatTook;
    uint256 public skimsRefusedParked;

    function _invariantCase() internal pure virtual returns (Case memory c_);

    function setUp() public virtual override {
        super.setUp();
        Case memory c = _invariantCase();
        _build(c);
        _crowd();
        _fundTo(c.fundingBps);
        handler = new HumanSpecSkimHandler(this);
        targetContract(address(handler));
    }

    function actSkim(uint256 seed) external {
        bool isT0 = seed % 2 == 0;
        _views().stabilize();
        (, uint256 shown) = _views().getRoundingSurplus(isT0);
        uint256 mode = (seed >> 1) % 4;
        uint256 ask =
            mode == 0 ? type(uint256).max : mode == 1 ? shown + 1 : mode == 2 ? shown / 3 : (seed >> 8) % (shown + 1);
        Skim memory k = _skimRead(isT0, ask);
        if (k.err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) {
            ++skimsRefusedParked;
            return;
        }
        ++skims;
        if (k.taken != 0) ++skimsThatTook;
        if (!_agrees(k)) skimDisagreed = true;
    }

    function actDonate(uint256 seed) external {
        uint256 amount = bound(seed >> 1, 1, 3e18);
        _oracleToken(seed % 2 == 0).mint(address(pair), amount);
    }

    function actRepay(uint256 seed) external {
        if (debts.length == 0) return;
        _repayWhole(debts[seed % debts.length]);
    }

    function actBorrow(uint256 seed) external {
        (bool ok, int24 liqTick) = _liqTick(sideIs0, int16(int256(40 + seed % 40)));
        if (!ok) return;
        uint256 amount = bound(seed >> 8, 0, _borrowRoom(liqTick, sideIs0));
        if (amount < 1e15) return;
        _borrowAt(sideIs0, amount, liqTick);
    }

    function actFill(uint256 seed) external {
        uint128 amountIn = _offer(PART_OFFER, seed);
        if (amountIn != 0) _act(PART_OFFER, amountIn);
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 amount = bound(seed >> 1, 1e15, (isToken0Out ? r1 : r0) / 10 + 1e15);
        _swapTry(isToken0Out, uint128(amount));
    }

    function actCancel(uint256 seed) external {
        if (memberIds.length == 0) return;
        uint256 k = seed % memberIds.length;
        if (_value(memberIds[k]).value == 0) return;
        _tryCancel(k, 0);
    }

    function actLend(uint256 seed) external {
        uint256 amount = bound(seed >> 1, 1e16, 20e18);
        _lendAs(theLender, seed % 2 == 0, amount);
    }

    function actUnlend(uint256 seed) external {
        bool isT0 = seed % 2 == 0;
        uint128 most = _views().getMaxUnlendShares(theLender, isT0);
        if (most == 0) return;
        uint128 shares = uint128(bound(seed >> 1, 1, most));
        vm.prank(theLender);
        pair.unlendShares(isT0, shares, theLender);
    }

    function actWait(uint256 seed) external {
        uint256 pause = bound(seed, 1 hours, 3 days);
        vm.warp(vm.getBlockTimestamp() + pause);
    }

    function afterInvariant() public {
        uint256 root = vm.snapshotState();
        Receipts memory without = _receipts();
        _windDown(without);
        vm.revertToState(root);
        Tally memory t;
        _skim(sideIs0, type(uint256).max, t);
        _skim(!sideIs0, type(uint256).max, t);
        if (t.parkedRefusals == 0) {
            Receipts memory with = _receipts();
            _windDown(with);
            _sameReceipts(without, with);
            assertEq(with.underView, 0, "a claimant was paid under what its view showed");
            assertEq(with.overView, 0, "a claimant was paid over what its view showed");
        }
        vm.revertToStateAndDelete(root);
        console2.log("INVARIANT|skims, that took, refused parked", skims, skimsThatTook, skimsRefusedParked);
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everySkimTakesWhatTheViewShows_andThePoolIsNeverShort() public {
        assertFalse(skimDisagreed, "a skim took other than the view showed, up to the ask");
        _check("invariant");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimInvariantFlattestCurveToken0 is HumanSpecSkimInvariantBase {
    function _invariantCase() internal pure override returns (Case memory c_) {
        c_ = _case(2);
    }

    function test_skim_campaignCounterexample_theJudgesStabilizeLiquidatesTheLastDebt_theSkimTakesTheView() public {
        handler.fill(80_338_914_634_798_940_041_049_693_358_181_256_687_399_110_670);
        handler.repay(type(uint256).max - 1);
        handler.swap(18);
        handler.swap(18);
        handler.swap(18);
        handler.swap(18);
        handler.wait(69_308_600_270_378_450_374_330_067_240_669_129);
        handler.wait(28);
        invariant_everySkimTakesWhatTheViewShows_andThePoolIsNeverShort();
        afterInvariant();
        assertGt(pair.ledger0().totalBorrowed, 0, "no debt left for the judge's stabilize to liquidate");
        pair.stabilize();
        Ledger memory l = pair.ledger0();
        assertEq(l.totalBorrowed, 0, "the judge's stabilize left a loan open");
        assertGt(l.interestCutFraction, 0, "the judge's stabilize left no carried cut for the view to leave out");
        _skimTakesTheViewNow(true);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimInvariantFlattestCurveToken1 is HumanSpecSkimInvariantBase {
    function _invariantCase() internal pure override returns (Case memory c_) {
        c_ = _case(2);
        c_.isToken0 = false;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimInvariantToken1ZeroRate is HumanSpecSkimInvariantBase {
    function _invariantCase() internal pure override returns (Case memory c_) {
        c_ = _case(2);
        c_.curve = 8;
        c_.isToken0 = false;
        c_.lendBorrowBps = 0;
        c_.members = 3;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimInvariantFullRatePastTheBudget is HumanSpecSkimInvariantBase {
    function _invariantCase() internal pure override returns (Case memory c_) {
        c_ = _case(2);
        c_.curve = 5;
        c_.lendBorrowBps = 10_000;
        c_.pastBudget = true;
        c_.members = 3;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimPendingResetTest is HumanSpecSkimFixture {
    uint256 internal constant RESET_CASES = 40;
    uint256 internal constant RESET_DAYS = 400;

    struct Resets {
        uint256 eves;
        uint256 token1Eves;
        uint256 keeperDrains;
        uint256 keeperResetsLeft;
        uint256 carriedUnits;
        uint256 sweeps;
        uint256 sweepsThatPaid;
        uint256 sweepResetsLeft;
        uint256 loneSkims;
        uint256 loneSkimsShort;
        uint256 largestLoneGap;
        uint256 loneBorrows;
        uint256 borrowsAfterAStabilize;
    }

    function _resetCase(uint256 i) internal pure returns (Case memory c_) {
        c_ = _case(2);
        c_.curve = i % 10;
        c_.isToken0 = (i / 10) % 2 == 0;
        c_.lendBorrowBps = _rate(i + 2 * (i / 20));
    }

    function _sideLedger() internal view returns (Ledger memory l_) {
        l_ = _ledger(sideIs0);
    }

    function _atTheEve(Case memory c, Resets memory r) internal returns (bool reached_) {
        _build(c);
        _crowd();
        _fundTo(c.fundingBps);
        if (_sideLedger().totalBorrowed == 0) return false;
        for (uint256 d; d < RESET_DAYS && !reached_; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            uint256 snap = vm.snapshotState();
            pair.stabilize();
            reached_ = _sideLedger().totalBorrowed == 0;
            if (reached_) vm.revertToStateAndDelete(snap);
            else vm.deleteStateSnapshot(snap);
        }
        if (!reached_) return false;
        ++r.eves;
        if (!c.isToken0) ++r.token1Eves;
        emit log_named_uint("  at the eve of the last liquidation, token0 side", c.isToken0 ? 1 : 0);
        assertGt(_sideLedger().interestMultiplier, RAY, "no interest accrued on the last debt");
    }

    function _publishedMultiplier() internal returns (bool found_, uint256 m_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.AccrualSync.selector) continue;
            (uint256 m0, uint256 m1,,,,,) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
            (found_, m_) = (true, sideIs0 ? m0 : m1);
        }
    }

    function _liveMultiplier() internal view returns (uint256 m_) {
        uint256 at = vm.getBlockTimestamp();
        m_ = sideIs0 ? _views().previewInterestMultiplier0(at) : _views().previewInterestMultiplier1(at);
    }

    function _sweep() internal returns (uint256 paid0_, uint256 paid1_) {
        address collector = _views().getFeeCollector();
        uint256 before0 = token0.balanceOf(collector);
        uint256 before1 = token1.balanceOf(collector);
        pair.distributeProtocolFees();
        paid0_ = token0.balanceOf(collector) - before0;
        paid1_ = token1.balanceOf(collector) - before1;
    }

    function _skimNow() internal returns (bool ok_, uint256 taken_) {
        IUniPoolPair p = _views();
        try p.getFactory().skimSurplus(p, sideIs0, ADMIN_WALLET, type(uint256).max) returns (uint256 taken) {
            (ok_, taken_) = (true, taken);
        } catch { }
    }

    function _borrowOnce() internal returns (bool borrowed_) {
        int16[3] memory margins = [int16(40), 400, 4000];
        uint256 n = debts.length;
        for (uint256 k; k < margins.length && !borrowed_; ++k) {
            (bool ok, int24 liqTick) = _liqTick(sideIs0, margins[k]);
            if (!ok) continue;
            _borrowAt(sideIs0, _sized(sideIs0, 1e18), liqTick);
            borrowed_ = debts.length > n;
        }
    }

    function _keeperDrain() internal {
        for (uint256 k; k < 8 && _sideLedger().totalBorrowed != 0; ++k) {
            LiquidationResult memory res = pair.liquidate();
            if (res.liquidatedTicks0 + res.liquidatedTicks1 == 0) break;
        }
    }

    function _keeper(Resets memory r, Tally memory t) internal {
        uint256 snap = vm.snapshotState();
        _keeperDrain();
        Ledger memory l = _sideLedger();
        if (l.totalBorrowed == 0) {
            ++r.keeperDrains;
            if (l.interestMultiplier != RAY) ++r.keeperResetsLeft;
            uint256 drained = vm.snapshotState();
            _skimTakesTheViewNow(sideIs0);
            vm.revertToStateAndDelete(drained);
            _skim(sideIs0, type(uint256).max, t);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _feeSweep(Resets memory r) internal {
        uint256 snap = vm.snapshotState();
        (uint256 alone0, uint256 alone1) = _sweep();
        Ledger memory l = _sideLedger();
        uint256 realized = _views().getRealizedFeeReserve(sideIs0);
        if (l.totalBorrowed == 0) _skimTakesTheViewNow(sideIs0);
        vm.revertToState(snap);
        pair.stabilize();
        (uint256 settled0, uint256 settled1) = _sweep();
        if (l.totalBorrowed == 0) {
            ++r.sweeps;
            if (l.interestMultiplier != RAY) ++r.sweepResetsLeft;
            if (l.interestCutFraction != 0) ++r.carriedUnits;
            if (alone0 + alone1 != 0) ++r.sweepsThatPaid;
            assertEq(
                alone0, settled0, "the fee sweep that settled the last debt paid other token0 than after a stabilize"
            );
            assertEq(
                alone1, settled1, "the fee sweep that settled the last debt paid other token1 than after a stabilize"
            );
            assertEq(
                realized,
                _views().getRealizedFeeReserve(sideIs0),
                "the fee sweep that settled the last debt left another realized reserve than after a stabilize"
            );
        }
        vm.revertToStateAndDelete(snap);
    }

    function _loneSkim(Resets memory r) internal {
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 lone) = _skimNow();
        if (ok && _sideLedger().totalBorrowed == 0) {
            uint256 more = _skimTakesTheViewNow(sideIs0);
            vm.revertToState(snap);
            _views().stabilize();
            uint256 once = _skimTakesTheViewNow(sideIs0);
            assertLe(lone, once, "a skim whose own walk settled the last debt took more than one after a stabilize");
            assertEq(lone + more, once, "a lone skim and the next one took other than one skim after a stabilize");
            ++r.loneSkims;
            if (lone < once) ++r.loneSkimsShort;
            if (once - lone > r.largestLoneGap) r.largestLoneGap = once - lone;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _loneBorrow(Resets memory r) internal {
        uint256 snap = vm.snapshotState();
        uint256 live = _liveMultiplier();
        if (_borrowOnce()) {
            ++r.loneBorrows;
            assertGt(live, RAY, "the live view showed no interest on the last debt");
            assertEq(
                _sideLedger().interestMultiplier, live, "a lone borrow ran on another multiplier than the live view"
            );
            uint256 lone = _sideLedger().totalBorrowed;
            vm.revertToState(snap);
            pair.stabilize();
            assertEq(_liveMultiplier(), RAY, "the live view shows a multiplier other than RAY on a side with no loan");
            if (_borrowOnce()) {
                ++r.borrowsAfterAStabilize;
                assertEq(_sideLedger().interestMultiplier, RAY, "a borrow after a stabilize ran on a stale multiplier");
                assertEq(_sideLedger().totalBorrowed, lone, "a lone borrow's walk left other debt than a stabilize");
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _logResets(Resets memory r) internal {
        emit log_named_uint("cases at the eve of the last liquidation", r.eves);
        emit log_named_uint("  token1", r.token1Eves);
        emit log_named_uint("keeper drains of the last debt", r.keeperDrains);
        emit log_named_uint("  leaving the reset to the next entry", r.keeperResetsLeft);
        emit log_named_uint("fee sweeps that settled the last debt", r.sweeps);
        emit log_named_uint("  that paid", r.sweepsThatPaid);
        emit log_named_uint("  leaving the reset to the next entry", r.sweepResetsLeft);
        emit log_named_uint("  with the carried cut counted as a unit", r.carriedUnits);
        emit log_named_uint("lone skims that settled the last debt", r.loneSkims);
        emit log_named_uint("  that took less than one after a stabilize", r.loneSkimsShort);
        emit log_named_uint("  largest gap (wei)", r.largestLoneGap);
        emit log_named_uint("lone borrows that settled the last debt", r.loneBorrows);
        emit log_named_uint("  borrows after a stabilize", r.borrowsAfterAStabilize);
    }

    function test_skim_rightAfterAStabilizeThatLiquidatesTheLastDebt_takesTheView_everyCurveBothTokens() public {
        Tally memory t;
        Resets memory r;
        for (uint256 i; i < RESET_CASES; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            if (_atTheEve(_resetCase(i), r)) {
                uint256 eve = vm.snapshotState();
                vm.recordLogs();
                pair.stabilize();
                (bool published, uint256 m) = _publishedMultiplier();
                Ledger memory l = _sideLedger();
                assertTrue(published, "the stabilize published no accrual sync");
                assertEq(m, l.interestMultiplier, "the stabilize's accrual sync published other than the stored one");
                assertGt(m, RAY, "the stabilize published no interest on the last debt it liquidated");
                assertEq(l.totalBorrowed, 0, "the stabilize left a loan open");
                assertEq(l.scaledBorrow, 0, "the stabilize left scaled debt on a side with no loan");
                assertEq(l.unrealizedInterestCut, 0, "the stabilize left a cut booked on no debt");
                if (l.interestCutFraction != 0) ++r.carriedUnits;
                _skimTakesTheViewNow(sideIs0);
                vm.revertToStateAndDelete(eve);
                _skim(sideIs0, type(uint256).max, t);
            }
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        _logResets(r);
        _logTally(t);
        assertEq(r.eves, 22, "the cases at the eve of the last liquidation moved");
        assertEq(r.token1Eves, 11, "the token1 cases at the eve of the last liquidation moved");
        assertEq(r.carriedUnits, r.eves, "a stabilize that settled the last debt left no carried cut to leave out");
        assertEq(t.skims, r.eves, "a skim at the eve was refused on a parked side");
    }

    function test_skim_aResetLeftDueByTheKeeperTheFeeSweepALoneSkimOrALoneBorrow_movesNoPayment_everyCurveBothTokens()
        public
    {
        Tally memory t;
        Resets memory r;
        for (uint256 i; i < RESET_CASES; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            if (_atTheEve(_resetCase(i), r)) {
                _keeper(r, t);
                _feeSweep(r);
                _loneSkim(r);
                _loneBorrow(r);
            }
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        _logResets(r);
        _logTally(t);
        assertEq(r.eves, 22, "the cases at the eve of the last liquidation moved");
        assertEq(r.token1Eves, 11, "the token1 cases at the eve of the last liquidation moved");
        assertEq(r.keeperDrains, r.eves, "a keeper left the last debt open");
        assertEq(r.keeperResetsLeft, r.keeperDrains, "a keeper drain ran the reset the next entry owes");
        assertEq(t.skims, r.keeperDrains, "a skim after a keeper drain was refused on a parked side");
        assertEq(r.sweeps, r.eves, "a fee sweep left the last debt open");
        assertEq(r.sweepsThatPaid, r.sweeps, "a fee sweep paid nothing");
        assertEq(r.sweepResetsLeft, r.sweeps, "a fee sweep ran the reset the next entry owes");
        assertEq(r.carriedUnits, r.sweeps, "the carried cut moved");
        assertEq(r.loneSkims, r.eves, "a lone skim left the last debt open or was refused");
        assertEq(r.loneSkimsShort, 0, "a skim whose own walk settled the last debt took less than after a stabilize");
        assertEq(r.largestLoneGap, 0, "a skim whose own walk settled the last debt left a unit to the next skim");
        assertEq(r.loneBorrows, 17, "the lone borrows that settled the last debt moved");
        assertEq(r.borrowsAfterAStabilize, r.loneBorrows, "a borrow after a stabilize was refused");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimParkedTest is SharedLentTickParkedFixture, HumanSpecSkimJudge {
    uint256 internal constant PARKED_CASES = 20;

    function _parkedCase(uint256 index, Tally memory t) internal {
        uint16[2] memory rates = [uint16(0), 100];
        uint256 curve = index % 10;
        uint256 pass = index / 10;
        _reopen(curve, rates[(curve / 2 + pass) % 2]);
        if (!_parkSpec(_spec(index * 7919 + 13, 2 + index % 3, 5000, index % 3 == 0, false))) return;
        ++t.cases;
        if (rates[(curve / 2 + pass) % 2] == 0) ++t.zeroRateCases;
        uint256 refused = t.parkedRefusals;
        _skim(true, type(uint256).max, t);
        _skim(false, type(uint256).max, t);
        assertEq(t.parkedRefusals, refused + 2, "a skim ran on a side while liquidations were parked");
        _healBacklog();
        _skim(true, type(uint256).max, t);
        _skim(false, type(uint256).max, t);
        _fundByRepay();
        assertEq(
            _skim(true, type(uint256).max, t).err, bytes4(0), "the skim still refused once the backlog was settled"
        );
        _restExitsInFull("past the skim");
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        pair.burn(held, lp);
        _check("after the last LP burn past the skim");
        _skim(true, type(uint256).max, t);
        _skim(false, type(uint256).max, t);
    }

    function test_skim_whileLiquidationsAreParked_isRefused_andOnceSettledTakesOnlyTheSurplus_everyCurve() public {
        Tally memory t;
        for (uint256 index; index < PARKED_CASES; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _parkedCase(index, t);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clear();
        }
        _logTally(t);
        assertEq(t.cases, 16, "the shapes that park their liquidations moved");
        assertEq(t.zeroRateCases, 8, "the lendBorrowBps 0 cases moved");
        assertEq(t.parkedRefusals, 2 * t.cases, "a skim ran while parked, or refused once the backlog was settled");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSkimRoundingFractionTest is HumanSpecRoundingFixture {
    uint256 internal constant FRACTION_CASES = 8 * CURVES;
    uint256 internal constant LEGS = 512;
    uint256 internal constant EXIT_PARTIAL = 0;
    uint256 internal constant EXIT_WHOLE_FILL = 1;
    uint256 internal constant EXIT_HAND_SLICE = 2;
    address internal constant SKIM_TO = address(0xAD517);

    struct Cfg {
        Shape shape;
        bool isT0;
        uint256 members;
        uint256 seed;
        bool donate;
        uint256 exit;
        uint256 wait;
        uint256 f1;
        uint256 f2;
        uint256 f3;
        int24 tick;
    }

    struct World {
        int256 post;
        int256 least;
        int256 end;
        uint256 taken;
        uint256 reverts;
        uint256 n;
        uint256[] legs;
    }

    struct Fractions {
        uint256 exercised;
        uint256 skims;
        uint256 legs;
        uint256 dips;
        int256 deepestDip;
        int256 least;
        int256 leastEnd;
    }

    function _member(uint256 k) internal pure returns (address who_) {
        who_ = address(uint160(0x5E1000 + k));
    }

    function _surplusView(bool isT0) internal returns (int256 v_) {
        try pair.stabilize() { } catch { }
        (v_,) = _p().getRoundingSurplus(isT0);
    }

    function _track(World memory w, bool isT0) internal {
        int256 v = _surplusView(isT0);
        if (v < w.least) w.least = v;
    }

    function _leg(World memory w, uint256 amount) internal pure {
        w.legs[w.n++] = amount;
    }

    function _noLegs(World memory w, uint256 count) internal pure {
        for (uint256 i; i < count; ++i) {
            _leg(w, 0);
        }
    }

    function _fractionCase(uint256 i) internal pure returns (Cfg memory c_) {
        uint256 seed = uint256(keccak256(abi.encode("skim of a rounding fraction", i)));
        uint8 decimals = (i / (4 * CURVES)) % 2 == 0 ? 6 : 18;
        c_.shape =
            Shape({ tier: 10_000, curve: i % CURVES, fee: uint8(i % 4), decimals0: decimals, decimals1: decimals });
        c_.isT0 = (i / (2 * CURVES)) % 2 == 0;
        c_.members = 1 + i % 3;
        c_.seed = seed;
        c_.donate = i % 4 != 0;
        c_.exit = (i + i / 4) % 3;
        c_.wait = i % 3 == 0 ? 1 hours + (seed >> 40) % 2 days : 0;
        c_.f1 = 1 + (seed >> 8) % 95;
        c_.f2 = 1 + (seed >> 16) % 95;
        c_.f3 = 1 + (seed >> 24) % 95;
    }

    function _seededFractionCase(uint256 seed, uint256 knobs) internal pure returns (Cfg memory c_) {
        uint8[2][4] memory decimals = [[18, 18], [6, 6], [6, 18], [18, 6]];
        c_ = _fractionCase(knobs % FRACTION_CASES);
        c_.shape.decimals0 = decimals[(knobs >> 8) % 4][0];
        c_.shape.decimals1 = decimals[(knobs >> 8) % 4][1];
        c_.members = 1 + (knobs >> 10) % 4;
        c_.seed = seed;
        c_.donate = (knobs >> 12) % 4 != 0;
        c_.exit = (knobs >> 14) % 3;
        c_.wait = (knobs >> 16) % 3 == 0 ? 1 hours + (seed >> 40) % 2 days : 0;
        c_.f1 = 1 + (seed >> 8) % 95;
        c_.f2 = 1 + (seed >> 16) % 95;
        c_.f3 = 1 + (seed >> 24) % 95;
    }

    function _placeMember(address who, Cfg memory c, uint256 amount) internal returns (uint256 id_) {
        _pay(who, c.isT0, amount);
        vm.prank(who);
        try pair.placeOrder(c.isT0, c.tick, uint128(amount), true, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            id_ = id;
        } catch { }
    }

    function _lentTick(Cfg memory c) internal view returns (bool found_) {
        for (uint256 off = 5; off < 14 && !found_; ++off) {
            c.tick = _orderTick(c.isT0, off);
            found_ = _availableLentOrder(c.tick, c.isT0) >= 8 * _minAmount(c.isT0) * c.members;
        }
    }

    function _fractionOpen(Cfg memory c) internal returns (uint256[] memory ids_) {
        _openSeasoned(c.shape);
        _crowd(c.seed % 997);
        if (!_lentTick(c)) {
            why = "no tick admits the lent members";
            return ids_;
        }
        ids_ = new uint256[](c.members);
        uint256 placed;
        for (uint256 k; k < c.members; ++k) {
            uint256 w = uint256(keccak256(abi.encode(c.seed, "member", k)));
            uint256 size = FixedPointMathLib.min(
                _availableLentOrder(c.tick, c.isT0) / (c.members - k + 1), _odd(c.isT0, 100 + w % 2000, w % 1000)
            );
            if (size < 4 * _minAmount(c.isT0)) continue;
            uint256 id = _placeMember(_member(k), c, size);
            if (id == 0) continue;
            ids_[placed++] = id;
            _nextBlock(1 days + (w >> 128) % 3 days);
            try pair.stabilize() { } catch { }
        }
        assembly ("memory-safe") {
            mstore(ids_, placed)
        }
        if (placed == 0) why = "no lent member could be placed";
        if (c.donate) _token(c.isT0).mint(address(pair), _odd(c.isT0, 50, c.seed % 7919));
        try pair.stabilize() { } catch { }
    }

    function _fillInput(Cfg memory c, uint256 pct) internal returns (uint256 amountIn_) {
        try pair.stabilize() { } catch { }
        try _p().quoteFillTick(c.isT0, c.tick, uint128(1e30)) returns (uint128, uint128 used) {
            amountIn_ = pct >= 100 ? uint256(used) + uint256(used) / 100 + 10 : uint256(used) * pct / 100;
        } catch { }
    }

    function _fillLeg(Cfg memory c, uint256 pct, World memory w) internal {
        uint256 amountIn = _fillInput(c, pct);
        if (amountIn == 0) {
            _noLegs(w, 3);
            return;
        }
        _pay(arb, !c.isT0, amountIn);
        uint256 outBefore = _token(c.isT0).balanceOf(arb);
        uint256 inBefore = _token(!c.isT0).balanceOf(arb);
        bool ok;
        vm.prank(arb);
        try pair.fillTick(
            FillTickParams({ isToken0Out: c.isT0, tick: c.tick, amountIn: uint128(amountIn), amountOut: 0, to: arb })
        ) returns (
            uint128, uint128
        ) {
            ok = true;
        } catch {
            ++w.reverts;
        }
        _leg(w, ok ? 1 : 0);
        _leg(w, _token(c.isT0).balanceOf(arb) - outBefore);
        _leg(w, inBefore - _token(!c.isT0).balanceOf(arb));
    }

    function _cancelBy(address who, uint256 id, uint256 amountOut, World memory w) internal returns (bool ok_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(who);
        try pair.cancelOrder(id, amountOut, false, address(0), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch {
            ++w.reverts;
        }
    }

    function _makerLeg(uint256 id, bool isT0, bool slice, World memory w) internal {
        address who = OrderBook.getOrder(_views(), id).owner;
        if (who == address(0)) {
            _noLegs(w, 6);
            return;
        }
        OrderValue memory due = OrderBook.getOrderValue(_views(), id);
        _leg(w, due.value);
        _leg(w, due.fixedOutput + due.yieldOutput);
        uint256 inBefore = _token(isT0).balanceOf(who);
        uint256 outBefore = _token(!isT0).balanceOf(who);
        (uint256 sharesBefore,) = _position(who, isT0);
        _leg(w, _cancelBy(who, id, slice ? due.value / 2 : 0, w) ? 1 : 0);
        (uint256 sharesAfter,) = _position(who, isT0);
        _leg(w, _token(isT0).balanceOf(who) - inBefore);
        _leg(w, _token(!isT0).balanceOf(who) - outBefore);
        _leg(w, sharesAfter - sharesBefore);
    }

    function _orderLeg(uint256 id, World memory w) internal {
        Order memory o = OrderBook.getOrder(_views(), id);
        if (o.owner == address(0)) {
            _noLegs(w, 3);
            return;
        }
        uint256 inBefore = _token(o.inputIsToken0).balanceOf(o.owner);
        uint256 outBefore = _token(!o.inputIsToken0).balanceOf(o.owner);
        _leg(w, _cancelBy(o.owner, id, 0, w) ? 1 : 0);
        _leg(w, _token(o.inputIsToken0).balanceOf(o.owner) - inBefore);
        _leg(w, _token(!o.inputIsToken0).balanceOf(o.owner) - outBefore);
    }

    function _repayLeg(LoanId id, World memory w) internal {
        if (!LoanBook.getIsLoanActive(_views(), id)) {
            _noLegs(w, 3);
            return;
        }
        LoanInfo memory l = LoanBook.getLoan(_views(), id);
        uint256 held = _token(!l.isToken0).balanceOf(l.owner);
        bool ok = _repayJudged(id);
        if (!ok) ++w.reverts;
        _leg(w, ok ? 1 : 0);
        _leg(w, _token(!l.isToken0).balanceOf(l.owner) - held);
        _leg(w, _token(l.isToken0).balanceOf(l.owner));
    }

    function _sweepLeg(World memory w) internal {
        address collector = _p().getFeeCollector();
        uint256 before0 = token0.balanceOf(collector);
        uint256 before1 = token1.balanceOf(collector);
        try pair.distributeProtocolFees() { } catch { }
        _leg(w, token0.balanceOf(collector) - before0);
        _leg(w, token1.balanceOf(collector) - before1);
    }

    function _closeLeg(address who, int24 tick, World memory w) internal {
        if (_p().getLiquidityPosition(who, tick).shares == 0) {
            _noLegs(w, 3);
            return;
        }
        uint256 before0 = token0.balanceOf(who);
        uint256 before1 = token1.balanceOf(who);
        bool ok;
        vm.prank(who);
        try pair.closeLiquidity(tick, 1e18, address(0)) returns (uint256, uint256) {
            ok = true;
        } catch {
            ++w.reverts;
        }
        _leg(w, ok ? 1 : 0);
        _leg(w, token0.balanceOf(who) - before0);
        _leg(w, token1.balanceOf(who) - before1);
    }

    function _unlendLeg(address who, bool isT0, World memory w) internal {
        uint256 shares = _maxUnlendShares(who, isT0);
        uint256 before = _token(isT0).balanceOf(who);
        if (shares != 0) {
            vm.prank(who);
            try pair.unlendShares(isT0, uint128(shares), address(0)) returns (uint256, uint128) { }
            catch {
                ++w.reverts;
            }
        }
        (uint256 left,) = _position(who, isT0);
        _leg(w, _token(isT0).balanceOf(who) - before);
        _leg(w, left);
    }

    function _burnLeg(address who, World memory w) internal {
        uint256 amount = lpOf(address(pair)).balanceOf(who);
        for (uint256 t; t < 8 && amount != 0; ++t) {
            uint256 before0 = token0.balanceOf(who);
            uint256 before1 = token1.balanceOf(who);
            vm.prank(who);
            try pair.burn(amount, who) returns (uint128, uint128) {
                _leg(w, amount);
                _leg(w, token0.balanceOf(who) - before0);
                _leg(w, token1.balanceOf(who) - before1);
                return;
            } catch {
                amount /= 2;
            }
        }
        _noLegs(w, 3);
    }

    function _windDownLegs(Cfg memory c, World memory w) internal {
        for (uint256 i; i < loans.length; ++i) {
            _repayLeg(loans[i], w);
            _track(w, c.isT0);
        }
        _sweepLeg(w);
        for (uint256 i; i < orders.length; ++i) {
            _orderLeg(orders[i], w);
            _track(w, c.isT0);
        }
        for (uint256 i; i < positionOwners.length; ++i) {
            _closeLeg(positionOwners[i], positionTicks[i], w);
            _track(w, c.isT0);
        }
        _unlendLeg(theLender, true, w);
        _unlendLeg(theLender, false, w);
        _unlendLeg(bob, true, w);
        _unlendLeg(bob, false, w);
        for (uint256 k; k < c.members; ++k) {
            _unlendLeg(_member(k), c.isT0, w);
        }
        _track(w, c.isT0);
        _burnLeg(lp2, w);
        _track(w, c.isT0);
        _burnLeg(lp, w);
        _track(w, c.isT0);
        _sweepLeg(w);
        _track(w, c.isT0);
    }

    function _skimAll(bool isT0) internal returns (uint256 taken_) {
        try pair.stabilize() { } catch { }
        try factory.skimSurplus(_p(), isT0, SKIM_TO, type(uint256).max) returns (uint256 taken) {
            taken_ = taken;
        } catch { }
        _check("after the skim");
    }

    function _world(Cfg memory c, uint256[] memory ids, bool skims) internal returns (World memory w_) {
        w_.legs = new uint256[](LEGS);
        _fillLeg(c, c.f1, w_);
        if (skims) w_.taken = _skimAll(c.isT0);
        w_.post = _surplusView(c.isT0);
        w_.least = w_.post;
        if (c.wait != 0) {
            _nextBlock(c.wait);
            _track(w_, c.isT0);
        }
        _fillLeg(c, c.f2, w_);
        _track(w_, c.isT0);
        if (c.exit == EXIT_HAND_SLICE) {
            _makerLeg(ids[0], c.isT0, true, w_);
            _track(w_, c.isT0);
        }
        for (uint256 j; j < 5; ++j) {
            _fillLeg(c, 10 + (c.seed >> (32 + 8 * j)) % 50, w_);
            _track(w_, c.isT0);
        }
        _fillLeg(c, c.exit == EXIT_WHOLE_FILL ? 100 : c.f3, w_);
        _track(w_, c.isT0);
        for (uint256 k; k < ids.length; ++k) {
            _makerLeg(ids[k], c.isT0, false, w_);
            _track(w_, c.isT0);
        }
        _windDownLegs(c, w_);
        w_.end = _surplusView(c.isT0);
        _check("once everyone left");
    }

    function _sameWorlds(World memory without, World memory with) internal pure {
        assertEq(with.n, without.n, "the skim changed how many payments were made");
        assertEq(with.reverts, without.reverts, "the skim made an exit revert");
        for (uint256 i; i < with.n; ++i) {
            if (with.legs[i] == without.legs[i]) continue;
            assertEq(
                with.legs[i],
                without.legs[i],
                string.concat("payment leg ", vm.toString(i), " paid other after the skim than without it")
            );
        }
        assertGe(without.least, -VIEW_ROUNDING, "without a skim the view went under its own rounding");
        assertGe(with.least, -VIEW_ROUNDING, "after the skim the view went under its own rounding");
        assertGe(without.end, 0, "without a skim the view ended under zero once everyone left");
        assertGe(with.end, 0, "after the skim the view ended under zero once everyone left");
        assertEq(without.end - with.end, int256(with.taken), "the end views differ by other than what the skim took");
    }

    function _fractionRun(Cfg memory c, Fractions memory t) internal returns (bool exercised_) {
        uint256[] memory ids = _fractionOpen(c);
        if (ids.length == 0) return false;
        uint256 base = vm.snapshotState();
        World memory without = _world(c, ids, false);
        vm.revertToState(base);
        World memory with = _world(c, ids, true);
        vm.revertToStateAndDelete(base);
        _sameWorlds(without, with);
        t.legs += with.n;
        if (with.taken != 0) ++t.skims;
        int256 dip = with.post - with.least;
        if (dip > 0) ++t.dips;
        if (dip > t.deepestDip) t.deepestDip = dip;
        if (with.least < t.least) t.least = with.least;
        if (with.end < t.leastEnd) t.leastEnd = with.end;
        exercised_ = true;
    }

    function _fractionCaseRun(Cfg memory c, Fractions memory t) internal {
        why = "";
        uint256 freePointer = FrameMemory.mark();
        uint256 root = vm.snapshotState();
        bool ok = _fractionRun(c, t);
        string memory reason = ok ? "" : string.concat("|", why);
        vm.revertToStateAndDelete(root);
        console2.log(
            string.concat(
                ok ? "EXERCISED|" : "SKIPPED|",
                "skim of a rounding fraction|",
                _shapeName(c.shape),
                c.isT0 ? ", token0" : ", token1",
                reason
            )
        );
        if (ok) ++t.exercised;
        FrameMemory.release(freePointer);
    }

    function test_skim_ofAPartialLentFillsFraction_paysNobodyLess_theViewDipsAtMostItsRounding_everyCurve() public {
        Fractions memory t;
        (t.least, t.leastEnd) = (type(int256).max, type(int256).max);
        for (uint256 i; i < FRACTION_CASES; ++i) {
            _fractionCaseRun(_fractionCase(i), t);
        }
        console2.log("FRACTION|cases exercised, skims that took, payment legs compared", t.exercised, t.skims, t.legs);
        console2.log("FRACTION|dips under the view after the skim", t.dips);
        console2.log(
            string.concat(
                "FRACTION|deepest dip ",
                vm.toString(t.deepestDip),
                "|lowest view ",
                vm.toString(t.least),
                "|lowest end view ",
                vm.toString(t.leastEnd)
            )
        );
        assertGt(t.dips, 0, "no view dipped under its level after the skim: the handback is never exercised");
        assertGt(t.leastEnd, 0, "a view did not end positive once everyone left");
        assertEq(t.exercised, 72, "the cases reach nine curves, both tokens, 6 and 18 decimals");
        assertEq(t.skims, 70, "the cases whose skim took something moved");
        assertEq(t.legs, 6042, "the payment legs compared with and without the skim moved");
        assertEq(t.deepestDip, 2, "the deepest dip under the view after the skim moved");
        assertEq(t.least, -2, "the lowest view after the skim moved");
    }

    function testFuzz_skim_ofAPartialLentFillsFraction_paysNobodyLess_theViewDipsAtMostItsRounding(
        uint256 seed,
        uint256 knobs
    ) public {
        Fractions memory t;
        _fractionRun(_seededFractionCase(seed, knobs), t);
    }
}
