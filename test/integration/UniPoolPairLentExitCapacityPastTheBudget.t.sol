// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderValue,
    PairCreationConfig,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitCapacityPastTheBudgetTest is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    uint256 internal constant CURVES = 10;
    uint256 internal constant BELOW = 0;
    uint256 internal constant AT = 1;
    uint256 internal constant PAST = 2;
    uint256 internal constant HALF_CAP = 1;
    uint256 internal constant FULL_CAP = 2;
    uint256 internal constant OVER_CAP = 3;
    uint256 internal constant PAST_LENT = 1500e18;
    uint256 internal constant LADDER_STEPS = 40;
    uint32 internal constant WIDE = PairConstants.MAX_LEND_FACTOR_BPS;

    address internal supplier = address(0x5099);

    uint256 internal lentOrderId;
    LoanId internal lentLoan;

    struct Combo {
        uint256 curve;
        uint32 factor;
        uint16 lendBorrow;
        uint256 lent;
        uint256 debt;
    }

    struct Seen {
        bool overCap;
        bool fullCap;
        bool binding;
        bool excessQuoted;
        bool orderDoor;
        bool collateralDoor;
    }

    struct Tally {
        uint256 states;
        uint256 overCap;
        uint256 fullCap;
        uint256 binding;
        uint256 excessQuoted;
        uint256 orderDoor;
        uint256 collateralDoor;
    }

    function setUp() public override {
        super.setUp();
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = _p();
    }

    function _factorAt(uint256 i) internal pure returns (uint32 factor_) {
        uint32[4] memory factors = [uint32(0), 5000, 10_000, 20_000];
        factor_ = factors[i % 4];
    }

    function _lendBorrowAt(uint256 i) internal pure returns (uint16 lendBorrow_) {
        uint16[4] memory lendBorrows = [uint16(0), 5000, 9000, 10_000];
        lendBorrow_ = lendBorrows[i % 4];
    }

    function _seededCombo(uint256 seed) internal pure returns (Combo memory c_) {
        c_ = Combo({
            curve: seed % CURVES,
            factor: _factorAt(seed >> 16),
            lendBorrow: _lendBorrowAt(seed >> 24),
            lent: (seed >> 32) % 3,
            debt: (seed >> 40) % 4
        });
    }

    function _name(Combo memory c) internal view returns (string memory name_) {
        name_ = string.concat(
            CurvePresets.every()[c.curve].name,
            ", lendFactor ",
            vm.toString(uint256(c.factor)),
            ", lendBorrow ",
            vm.toString(uint256(c.lendBorrow)),
            ", lent ",
            vm.toString(c.lent),
            ", debt ",
            vm.toString(c.debt)
        );
    }

    function _open(uint256 curve) internal {
        delete loans;
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        CurvePreset memory preset = CurvePresets.every()[curve];
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = (preset.ann, preset.gamma);
        config = atMinTickBuffer(factory, 10_000, config);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function _configure(Combo memory c) internal {
        vm.prank(address(factory));
        pair.setLendBorrowBps(c.lendBorrow);
    }

    function _setFactor(uint32 factor) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, factor);
    }

    function _lentTotal() internal view returns (uint256 total_) {
        Ledger memory l = pair.ledger0();
        total_ = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
    }

    function _gross() internal view returns (uint256 gross_) {
        Ledger memory l = pair.ledger0();
        gross_ = l.totalBorrowed + l.frontedYield;
    }

    function _lendAs(address who, uint256 amount) internal returns (bool ok_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        try pair.lendAssets(true, uint128(amount), address(0)) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _liqTick(bool isToken0, int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        IUniPoolPair p = _p();
        (uint256 r0, uint256 r1) = p.getReserves();
        tick_ = isToken0
            ? p.calcTickAtPrice((r1 * WAD) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            : p.calcTickAtPrice((r0 * WAD) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true);
        tick_ += p.getTickBuffer() + margin;
    }

    function _tryBorrow(bool isToken0, uint256 amount, int24 tick) internal returns (bool ok_) {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _ladder(uint256 target) internal returns (uint256 reached_) {
        for (uint256 j; j < LADDER_STEPS; ++j) {
            reached_ = _gross();
            if (reached_ >= target) break;
            int24 tick = _liqTick(true, int16(int256(6 + 3 * j)));
            (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, true);
            uint256 amount = FixedPointMathLib.min(target - reached_, FixedPointMathLib.min(onTick, inRange));
            for (uint256 k; k < 4 && amount >= 1e15; ++k) {
                if (_tryBorrow(true, amount, tick)) break;
                amount /= 4;
            }
        }
        reached_ = _gross();
    }

    function _seedLentCollateral() internal {
        for (uint256 i; i < 20 && LoanId.unwrap(lentLoan) == 0; ++i) {
            int24 tick = _liqTick(false, int16(int256(6 + 3 * i)));
            (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, false);
            uint256 amount = FixedPointMathLib.min(30e18, FixedPointMathLib.min(onTick, inRange));
            if (amount < 1e18 || !_tryBorrow(false, amount, tick)) continue;
            LoanId id = loans[loans.length - 1];
            vm.prank(borrower);
            try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                lentLoan = id;
            } catch { }
        }
    }

    function _seedLentOrder(uint256 amount) internal {
        int24 spot = _spotTick();
        for (int24 k = 2; k < 60 && lentOrderId == 0; ++k) {
            (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(spot - k, true);
            if (FixedPointMathLib.min(onTick, inRange) < amount) continue;
            lentOrderId = _place(maker, true, uint128(amount), spot - k, true);
        }
    }

    function _seedLent(Combo memory c, uint256 dust) internal {
        uint256 budget = uint256(c.factor) * pair.ledger0().pricingReserve / BPS;
        uint256 target = c.lent == BELOW ? budget / 2 : c.lent == PAST ? budget + PAST_LENT : budget;
        if (target == 0) return;
        if (c.lent != AT) target += dust;
        _setFactor(WIDE);
        _seedLentCollateral();
        _seedLentOrder(20e18 + dust);
        uint256 seeded = _lentTotal();
        assertGt(target, seeded, "the supply tops the lent total up");
        if (c.lent != AT) assertTrue(_lendAs(supplier, target - seeded), "the supply lands at the widest factor");
        _setFactor(c.factor);
        if (c.lent == AT) {
            uint256 room = _p().getMaxLendAssets(true);
            assertGt(room, 0, "the budget has room left");
            assertTrue(_lendAs(supplier, room), "the supply fills the budget exactly");
            assertEq(_p().getMaxLendAssets(true), 0, "the lent total sits at the budget");
        }
    }

    function _drainReserve() internal {
        uint256[3] memory sizes = [uint256(50e18), 10e18, 2e18];
        for (uint256 i; i < 3; ++i) {
            token1.mint(taker, sizes[i]);
            vm.startPrank(taker);
            token1.approve(address(pair), type(uint256).max);
            try pair.swap(
                SwapParams({
                    amountIn: uint128(sizes[i]), amountOut: 0, isToken0Out: true, to: taker, callBackData: ""
                })
            ) {
                vm.stopPrank();
                return;
            } catch {
                vm.stopPrank();
            }
        }
    }

    function _build(Combo memory c, uint256 dust) internal {
        _configure(c);
        _seedLent(c, dust);
        uint256 cap = _p().getSideCap(true);
        if (c.debt == HALF_CAP) _ladder(cap / 2);
        if (c.debt >= FULL_CAP) _ladder(cap);
        if (c.debt == OVER_CAP) _drainReserve();
        pair.stabilize();
        _check(_name(c));
    }

    function _assertSupplyExits(uint256 quote, string memory name) internal {
        (uint128 raw,,) = _p().getSupplyPosition(supplier, true);
        if (raw == 0) return;
        uint256 out = FixedPointMathLib.min(quote, raw);
        uint256 snap = vm.snapshotState();
        if (out != 0) {
            vm.prank(supplier);
            pair.unlendAssets(true, uint128(out), address(0));
            assertLe(_gross(), pair.committedSideCap(true), string.concat(name, ": the quoted unlend keeps the cap"));
            _check(name);
            vm.revertToState(snap);
        }
        if (quote < raw) {
            vm.prank(supplier);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
            pair.unlendAssets(true, uint128(quote + 1), address(0));
        }
        vm.deleteStateSnapshot(snap);
    }

    function _assertCancelExit(uint256 quote, string memory name, bool exact) internal {
        if (lentOrderId == 0) return;
        bytes memory batch = OrderBook.batchOf(address(pair), lentOrderId);
        OrderValue memory v = _p().getOrderValue(batch, lentOrderId);
        if (v.closed || v.principal == 0) return;
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        try pair.cancelOrder(lentOrderId, 0, true, address(0), batch) returns (uint256 paid, bytes memory) {
            if (exact) {
                assertLe(v.principal, quote, string.concat(name, ": a lent cancel past the quote is refused"));
            }
            assertEq(paid, v.value, string.concat(name, ": the whole resting order in cash"));
            assertLe(_gross(), pair.committedSideCap(true), string.concat(name, ": the quoted cancel keeps the cap"));
            _check(name);
        } catch (bytes memory e) {
            assertGt(v.principal, quote, string.concat(name, ": a lent cancel within the quote pays cash"));
            if (exact) {
                assertEq(
                    bytes4(e),
                    IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    string.concat(name, ": the cancel stops at the capacity gate")
                );
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertCollateralExit(uint256 quote, string memory name, bool exact) internal {
        if (LoanId.unwrap(lentLoan) == 0) return;
        LoanInfo memory loan = _p().getLoan(lentLoan);
        if (loan.owner == address(0) || !loan.isLent) return;
        uint256 principal = loan.collateral - loan.collateralWedge;
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        try pair.unlendCollateral(lentLoan, LoanBook.batchOf(address(pair), lentLoan)) {
            if (exact) {
                assertLe(principal, quote, string.concat(name, ": an unlend of collateral past the quote is refused"));
            }
            assertLe(_gross(), pair.committedSideCap(true), string.concat(name, ": the quoted unlend keeps the cap"));
            _check(name);
        } catch (bytes memory e) {
            assertGt(principal, quote, string.concat(name, ": an unlend of collateral within the quote passes"));
            if (exact) {
                assertEq(
                    bytes4(e),
                    IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    string.concat(name, ": the unlend of collateral stops at the capacity gate")
                );
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertSmallestExitRefused(string memory name) internal {
        (uint128 raw,,) = _p().getSupplyPosition(supplier, true);
        if (raw == 0) return;
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendAssets(true, 1, address(0));
    }

    function _assertQuoteIsTheGateEdge(Combo memory c) internal returns (Seen memory seen_) {
        string memory name = _name(c);
        uint256 quote = _p().getLentExitCapacity(true);
        uint256 gross = _gross();
        uint256 cap = pair.committedSideCap(true);
        uint256 lent = _lentTotal();
        if (gross > cap) {
            assertEq(quote, 0, string.concat(name, ": over the cap the quote is zero"));
            _assertSmallestExitRefused(name);
            seen_.overCap = true;
            return seen_;
        }
        if (c.lendBorrow == 0) {
            assertEq(quote, type(uint256).max, string.concat(name, ": capacity-neutral exits are unbounded"));
        } else {
            assertLe(quote, lent, string.concat(name, ": never past the lent total"));
        }
        seen_.fullCap = gross != 0 && gross == cap;
        seen_.binding = quote < lent;
        _assertSupplyExits(quote, name);
        _assertCancelExit(quote, name, true);
        _assertCollateralExit(quote, name, true);
        assertLe(
            _p().getMaxUnlendAssets(supplier, true),
            quote,
            string.concat(name, ": the supply sizer never admits past the side quote")
        );
        seen_.excessQuoted = seen_.fullCap && quote != 0;
        seen_.orderDoor = lentOrderId != 0;
        seen_.collateralDoor = LoanId.unwrap(lentLoan) != 0;
    }

    function _count(Tally memory t, Seen memory seen) internal pure {
        ++t.states;
        if (seen.overCap) ++t.overCap;
        if (seen.fullCap) ++t.fullCap;
        if (seen.binding) ++t.binding;
        if (seen.excessQuoted) ++t.excessQuoted;
        if (seen.orderDoor) ++t.orderDoor;
        if (seen.collateralDoor) ++t.collateralDoor;
    }

    function _assertNoOverQuoteWithYield(string memory name) internal {
        uint256 quote = _p().getLentExitCapacity(true);
        if (_gross() > pair.committedSideCap(true)) {
            assertEq(quote, 0, string.concat(name, ": over the cap the quote is zero"));
            return;
        }
        _assertCancelExit(quote, name, false);
        _assertCollateralExit(quote, name, false);
        (uint128 raw, uint128 held,) = _p().getSupplyPosition(supplier, true);
        assertEq(raw, held, string.concat(name, ": the supply was booked at a unit index"));
        uint256 out = FixedPointMathLib.min(quote, raw);
        if (out == 0) return;
        uint256 headroom = pair.committedSideCap(true) - _gross();
        vm.prank(supplier);
        (uint256 withdrawn, uint128 principal) = pair.unlendShares(true, uint128(out), address(0));
        assertLe(
            withdrawn - principal, headroom, string.concat(name, ": the quoted exit's yield fits the capacity headroom")
        );
        assertLe(_gross(), pair.committedSideCap(true), string.concat(name, ": the quoted exit keeps the cap"));
        _check(name);
    }

    function _repayPart(uint256 amount) internal {
        for (uint256 j = loans.length; j > 0 && amount != 0; --j) {
            LoanId id = loans[j - 1];
            LoanInfo memory loan = _p().getLoan(id);
            if (loan.owner == address(0) || !loan.isToken0) continue;
            uint256 slice = FixedPointMathLib.min(amount, loan.amount);
            if (loan.amount - slice < 1e18) slice = loan.amount;
            token0.mint(borrower, 2 * slice + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            (,, bytes memory batch) = pair.repay(
                RepayParams({
                    loanId: id,
                    amount: uint128(slice),
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                }),
                LoanBook.batchOf(address(pair), id)
            );
            vm.stopPrank();
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            amount = FixedPointMathLib.zeroFloorSub(amount, slice);
        }
    }

    function test_getLentExitCapacity_isTheGateEdgeWhenTheCapFloorsItsLentTerm() public {
        Combo memory c = Combo({ curve: 4, factor: 10_000, lendBorrow: 5000, lent: BELOW, debt: FULL_CAP });
        _open(c.curve);
        _build(c, 1);
        uint256 quote = _p().getLentExitCapacity(true);
        emit log_named_uint("lent total", _lentTotal());
        emit log_named_uint("getLentExitCapacity", quote);
        assertEq(_lentTotal() % 2, 1, "an odd lent total leaves half a wei under the cap's floor");
        assertEq(_gross(), pair.committedSideCap(true), "the debt sits at the full cap");
        assertGt(quote, 0, "the wei the cap's floor leaves is quoted");
        assertTrue(_assertQuoteIsTheGateEdge(c).binding, "the gate binds");
    }

    function test_getLentExitCapacity_chargesTheUnrealizedYieldOfTheLentPastTheBudget() public {
        Combo memory c = Combo({ curve: 4, factor: 10_000, lendBorrow: 9000, lent: PAST, debt: FULL_CAP });
        _open(c.curve);
        _build(c, 0);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.stabilize();
        uint256 over = FixedPointMathLib.zeroFloorSub(_gross(), pair.committedSideCap(true));
        assertGt(over, 0, "the accrued interest left the debt over the cap");
        _repayPart(over + 1e18);
        uint256 quote = _p().getLentExitCapacity(true);
        (uint128 raw,,) = _p().getSupplyPosition(supplier, true);
        emit log_named_decimal_uint("headroom", pair.committedSideCap(true) - _gross(), 18);
        emit log_named_decimal_uint("getLentExitCapacity", quote, 18);
        emit log_named_decimal_uint("supply principal", raw, 18);
        assertLt(quote, raw, "the fronted yield of the lent past the budget binds first");
        _assertNoOverQuoteWithYield(_name(c));
    }

    function test_getLentExitCapacity_quotesTheLentPastTheBudgetAtAFullCap() public {
        Combo memory c = Combo({ curve: 4, factor: 10_000, lendBorrow: 9000, lent: PAST, debt: FULL_CAP });
        _open(c.curve);
        _build(c, 0);
        Ledger memory l = pair.ledger0();
        uint256 lent = _lentTotal();
        uint256 past = lent - Availability._calcCountedLent(l.pricingReserve, c.factor, lent);
        uint256 quote = _p().getLentExitCapacity(true);
        emit log_named_decimal_uint("lent total", lent, 18);
        emit log_named_decimal_uint("lent past the budget", past, 18);
        emit log_named_decimal_uint("debt", _gross(), 18);
        emit log_named_decimal_uint("side cap", pair.committedSideCap(true), 18);
        emit log_named_decimal_uint("getLentExitCapacity", quote, 18);
        emit log_named_decimal_uint("getMaxUnlendAssets", _p().getMaxUnlendAssets(supplier, true), 18);
        assertEq(_gross(), pair.committedSideCap(true), "the debt sits at the full counted cap");
        assertGt(past, 0, "the lent sits past the budget");
        assertGt(quote, 0, "the lent past the budget is quoted at a full cap");
        Seen memory seen = _assertQuoteIsTheGateEdge(c);
        assertTrue(seen.fullCap && seen.binding, "the gate binds at the full cap");
    }

    function test_getLentExitCapacity_isZeroOnceASwapDrainsTheReservePastTheCap() public {
        Combo memory c = Combo({ curve: 4, factor: 10_000, lendBorrow: 9000, lent: PAST, debt: OVER_CAP });
        _open(c.curve);
        _build(c, 0);
        assertGt(_gross(), pair.committedSideCap(true), "the swap left the debt over the cap");
        assertTrue(_assertQuoteIsTheGateEdge(c).overCap, "the side is over its cap");
    }

    function test_getLentExitCapacity_matrixIsTheGateEdgeAtAFullCapAndZeroOverIt() public {
        Tally memory full;
        Tally memory over;
        for (uint256 curve; curve < CURVES; ++curve) {
            _open(curve);
            for (uint256 k; k < 16; ++k) {
                Combo memory c = Combo({
                    curve: curve, factor: _factorAt(k), lendBorrow: _lendBorrowAt(k / 4), lent: PAST, debt: FULL_CAP
                });
                uint256 snap = vm.snapshotState();
                _build(c, 7 * curve + k);
                _count(full, _assertQuoteIsTheGateEdge(c));
                c.debt = OVER_CAP;
                _drainReserve();
                pair.stabilize();
                _check(_name(c));
                _count(over, _assertQuoteIsTheGateEdge(c));
                vm.revertToStateAndDelete(snap);
            }
        }
        emit log_named_uint("combos", full.states);
        emit log_named_uint("at the full counted cap", full.fullCap);
        emit log_named_uint("the gate binds", full.binding);
        emit log_named_uint("the lent past the budget quoted at a full cap", full.excessQuoted);
        emit log_named_uint("over the cap after the swap", over.overCap);
        emit log_named_uint("with a lent order to cancel", full.orderDoor);
        emit log_named_uint("with lent collateral to unlend", full.collateralDoor);
        assertEq(full.states, CURVES * 16, "every combo ran");
        assertGe(full.fullCap, CURVES * 12, "most combos reach the full counted cap");
        assertGe(full.excessQuoted, CURVES * 12, "the lent past the budget is quoted at a full cap");
        assertGe(over.overCap, CURVES * 12, "most swaps leave the side over its cap");
        assertGe(full.orderDoor, CURVES * 12, "most combos rest a lent order");
        assertGe(full.collateralDoor, CURVES * 12, "most combos lend a loan's collateral");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_getLentExitCapacity_isTheGateEdgeWithNoAccruedYield(uint256 seed, uint256 dust) public {
        Combo memory c = _seededCombo(seed);
        _open(c.curve);
        _build(c, bound(dust, 0, 1e9));
        _assertQuoteIsTheGateEdge(c);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_getLentExitCapacity_neverOverQuotesWithAccruedYield(uint256 seed, uint256 dust, uint256 elapsed)
        public
    {
        Combo memory c = _seededCombo(seed);
        c.debt = c.debt % 3;
        _open(c.curve);
        _build(c, bound(dust, 0, 1e9));
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1 hours, 365 days));
        pair.stabilize();
        _assertNoOverQuoteWithYield(_name(c));
    }
}
