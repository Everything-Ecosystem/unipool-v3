// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, console } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLendBudgetFixture } from "./UniPoolPairLendBudgetFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

contract LendBudgetHandler is Test {
    using FixedPointMathLib for uint256;

    UniPoolPairFillHarness internal pair;
    UniPoolFactory internal factory;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address internal lp;

    address[3] internal lenders = [address(0x5099), address(0x509A), address(0x509B)];
    LoanId[] internal loans;
    uint256[] internal orderIds;

    uint256 public capBreaches;
    string public capBreachWhere;
    uint256 public splitViolations;
    string public splitViolationWhere;
    uint256 public numAccruals;
    uint256 public numPastBudgetAccruals;
    uint256 public numBorrow;
    uint256 public numLend;
    uint256 public numUnlend;
    uint256 public numPlace;
    uint256 public numCancel;
    uint256 public numLendCollat;
    uint256 public numUnlendCollat;
    uint256 public numRepay;
    uint256 public numSwap;
    uint256 public numFill;
    uint256 public numMint;
    uint256 public numBurn;
    uint256 public numMove;
    uint256 public numFactor;
    uint256 public numLiquidate;
    uint256 public numPastBudgetStates;

    constructor(UniPoolPairFillHarness pair_, UniPoolFactory factory_, MockERC20 t0, MockERC20 t1, address lp_) {
        pair = pair_;
        factory = factory_;
        token0 = t0;
        token1 = t1;
        lp = lp_;
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function lenderCount() external pure returns (uint256 count_) {
        count_ = 3;
    }

    function lenderAt(uint256 i) external view returns (address lender_) {
        lender_ = lenders[i];
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _lentTotal(Ledger memory l) internal pure returns (uint256 total_) {
        total_ = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
    }

    function _budget(bool isToken0, Ledger memory l) internal view returns (uint256 budget_) {
        budget_ = Availability._calcCountedLent(l.pricingReserve, _p().getLendFactor(isToken0), type(uint256).max);
    }

    function _strict(bool isToken0, string memory where) internal {
        Ledger memory l = _ledger(isToken0);
        if (_lentTotal(l) > _budget(isToken0, l)) ++numPastBudgetStates;
        if (uint256(l.totalBorrowed) + l.frontedYield > pair.committedSideCap(isToken0)) {
            ++capBreaches;
            capBreachWhere = where;
        }
    }

    function _validTick(bool isToken0, uint256 marginSeed) internal returns (bool ok_, int24 tick_) {
        try pair.updateState() { }
        catch {
            return (false, 0);
        }
        (uint256 r0, uint256 r1) = _p().getReserves();
        if (r0 == 0 || r1 == 0) return (false, 0);
        uint256 price = isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1;
        uint256 m = isToken0 ? _p().getInterestMultiplier0() : _p().getInterestMultiplier1();
        try _p().calcTickAtPrice(price, m, _p().previewYieldAccumulator(isToken0), true) returns (int24 t) {
            tick_ = t + _p().getTickBuffer() + int16(int256(_bound(marginSeed, 1, 60)));
            ok_ = true;
        } catch { }
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _borrowOne(bool isToken0, uint256 amount, uint256 marginSeed) internal returns (bool ok_) {
        (bool valid, int24 tick) = _validTick(isToken0, marginSeed);
        if (!valid || amount == 0) return false;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
            ++numBorrow;
            ok_ = true;
            _strict(isToken0, "borrow");
        } catch { }
    }

    function h_borrow(bool isToken0, uint256 amountSeed, uint256 marginSeed) external {
        _borrowOne(isToken0, _bound(amountSeed, 1e15, 300e18), marginSeed);
    }

    function h_borrowLadder(bool isToken0, uint256 targetSeed) external {
        uint256 cap;
        try _p().getSideCap(isToken0) returns (uint256 c) {
            cap = c;
        } catch {
            return;
        }
        uint256 target = _bound(targetSeed, 0, cap + 20e18);
        for (uint256 j; j < 12; ++j) {
            Ledger memory l = _ledger(isToken0);
            uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
            if (gross >= target) break;
            (bool valid, int24 tick) = _validTick(isToken0, 6 + 4 * j);
            if (!valid) break;
            uint256 amount;
            try _p().getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
                amount = FixedPointMathLib.min(target - gross, FixedPointMathLib.min(onTick, inRange));
            } catch {
                break;
            }
            if (amount < 1e15) continue;
            _borrowOne(isToken0, amount, 6 + 4 * j);
        }
    }

    function h_mint(uint256 sizeSeed) external {
        uint256 basis0;
        uint256 basis1;
        try _p().previewMintBasis() returns (uint256 b0, uint256 b1) {
            (basis0, basis1) = (b0, b1);
        } catch {
            return;
        }
        if (basis0 == 0 || basis1 == 0) return;
        uint256 amount0 = basis0 * _bound(sizeSeed, 10, 3000) / BPS + 1;
        uint256 amount1 = amount0.fullMulDiv(basis1, basis0);
        try pair.mint(uint128(amount0), uint128(amount1), address(this), "") {
            ++numMint;
        } catch { }
    }

    function h_burn(uint256 sizeSeed, bool fromLp) external {
        address who = fromLp ? lp : address(this);
        uint256 balance = lpOf(address(pair)).balanceOf(who);
        if (balance == 0) return;
        uint256 amount = _bound(sizeSeed, 1, balance);
        vm.prank(who);
        try pair.burn(amount, who) {
            ++numBurn;
        } catch { }
    }

    function h_lend(uint256 actorSeed, bool isToken0, uint256 amountSeed) external {
        address who = lenders[actorSeed % 3];
        MockERC20 asset = isToken0 ? token0 : token1;
        uint256 amount = _bound(amountSeed, 1e15, 2000e18);
        asset.mint(who, amount);
        vm.startPrank(who);
        asset.approve(address(pair), type(uint256).max);
        try pair.lendAssets(isToken0, uint128(amount), address(0)) {
            ++numLend;
        } catch { }
        vm.stopPrank();
    }

    function h_unlend(uint256 actorSeed, bool isToken0, uint256 shareSeed) external {
        address who = lenders[actorSeed % 3];
        (, uint128 held,) = _p().getSupplyPosition(who, isToken0);
        if (held == 0) return;
        vm.prank(who);
        try pair.unlendShares(isToken0, uint128(_bound(shareSeed, 1, held)), address(0)) {
            ++numUnlend;
            _strict(isToken0, "unlend");
        } catch { }
    }

    function h_placeOrder(bool inputIsToken0, uint256 tickSeed, uint256 amountSeed, bool isLent) external {
        int24 tick;
        try this.spotTickExternal() returns (int24 t) {
            tick = t + int24(int256(_bound(tickSeed, 0, 20))) - 10;
        } catch {
            return;
        }
        try pair.placeOrder(
            inputIsToken0, tick, uint128(_bound(amountSeed, 1e15, 200e18)), isLent, address(0)
        ) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            orderIds.push(id);
            ++numPlace;
        } catch { }
    }

    function spotTickExternal() external view returns (int24 tick_) {
        tick_ = _spotTick();
    }

    function h_cancelOrder(uint256 idxSeed, bool requireCash) external {
        if (orderIds.length == 0) return;
        uint256 id = orderIds[_bound(idxSeed, 0, orderIds.length - 1)];
        try pair.cancelOrder(id, 0, requireCash, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            ++numCancel;
        } catch { }
    }

    function h_lendCollateral(uint256 idxSeed) external {
        if (loans.length == 0) return;
        LoanId id = loans[_bound(idxSeed, 0, loans.length - 1)];
        try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ++numLendCollat;
        } catch { }
    }

    function h_unlendCollateral(uint256 idxSeed) external {
        if (loans.length == 0) return;
        LoanId id = loans[_bound(idxSeed, 0, loans.length - 1)];
        LoanInfo memory loan = _p().getLoan(id);
        try pair.unlendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ++numUnlendCollat;
            _strict(!loan.isToken0, "unlendCollateral");
        } catch { }
    }

    function h_moveLoanLower(uint256 idxSeed, uint256 stepSeed) external {
        if (loans.length == 0) return;
        LoanId id = loans[_bound(idxSeed, 0, loans.length - 1)];
        LoanInfo memory loan = _p().getLoan(id);
        if (loan.owner == address(0)) return;
        MoveLoanTickParams memory move = MoveLoanTickParams({
            loanId: id,
            tick: loan.tick - int24(int256(_bound(stepSeed, 1, 5))),
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });
        try pair.moveLoanTick(move, LoanBook.batchOf(address(pair), id)) returns (uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ++numMove;
            _strict(loan.isToken0, "moveLoanTick");
        } catch { }
    }

    function h_repay(uint256 idxSeed) external {
        if (loans.length == 0) return;
        LoanId id = loans[_bound(idxSeed, 0, loans.length - 1)];
        LoanInfo memory loan = _p().getLoan(id);
        if (loan.owner == address(0)) return;
        RepayParams memory params = RepayParams({
            loanId: id,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(params, LoanBook.batchOf(address(pair), id)) returns (bool, uint256, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ++numRepay;
        } catch { }
    }

    function h_swap(bool isToken0Out, uint256 amountSeed) external {
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 reserveIn = isToken0Out ? r1 : r0;
        if (reserveIn < 1e16) return;
        uint256 amount = _bound(amountSeed, 1e15, reserveIn / 2);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amount), amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        ) {
            ++numSwap;
        } catch { }
    }

    function h_fillTick(bool isToken0Out, uint256 tickSeed, uint256 amountSeed) external {
        int24 tick;
        try this.spotTickExternal() returns (int24 t) {
            tick = t + int24(int256(_bound(tickSeed, 0, 20))) - 10;
        } catch {
            return;
        }
        try pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out,
                tick: tick,
                amountIn: uint128(_bound(amountSeed, 1e15, 300e18)),
                amountOut: 0,
                to: address(this)
            })
        ) {
            ++numFill;
        } catch { }
    }

    function h_setLendFactor(bool isToken0, uint256 pick, uint256 freeSeed) external {
        uint32[5] memory factors = [uint32(0), 5000, 10_000, 20_000, PairConstants.MAX_LEND_FACTOR_BPS];
        uint256 i = pick % 6;
        uint32 factor = i < 5 ? factors[i] : uint32(_bound(freeSeed, 0, PairConstants.MAX_LEND_FACTOR_BPS));
        vm.prank(address(factory));
        try pair.setLendFactor(isToken0, factor) {
            ++numFactor;
        } catch { }
    }

    function h_setLendBorrow(uint256 pick) external {
        uint16[4] memory lendBorrows = [uint16(0), 5000, 9000, 10_000];
        vm.prank(address(factory));
        try pair.setLendBorrowBps(lendBorrows[pick % 4]) { } catch { }
    }

    function h_liquidate() external {
        try pair.liquidate() {
            ++numLiquidate;
        } catch { }
    }

    function h_warp(uint256 dtSeed) external {
        vm.warp(vm.getBlockTimestamp() + _bound(dtSeed, 1 hours, 30 days));
        Ledger memory b0 = pair.ledger0();
        Ledger memory b1 = pair.ledger1();
        uint256 m0 = _p().previewInterestMultiplier0(vm.getBlockTimestamp());
        uint256 m1 = _p().previewInterestMultiplier1(vm.getBlockTimestamp());
        try pair.updateState() { }
        catch {
            return;
        }
        _judge(true, b0, m0);
        _judge(false, b1, m1);
    }

    function _reserveValue(Ledger memory l) internal pure returns (uint256 value_) {
        value_ = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY) + l.reserveDust;
    }

    function _violation(string memory where) internal {
        ++splitViolations;
        splitViolationWhere = where;
    }

    function _judge(bool isToken0, Ledger memory b, uint256 mNew) internal {
        if (mNew <= b.interestMultiplier || b.totalSupplyShares == 0 || b.scaledBorrow == 0) return;
        Ledger memory a = _ledger(isToken0);
        (uint256 uncapped,,) = SupplyIndex._accrueSupplyIndex(
            b.supplyIndex,
            b.interestMultiplier,
            mNew,
            b.scaledBorrow,
            b.totalSupplyShares,
            b.protocolInterestFeePips,
            b.interestCutFraction
        );
        uint256 supplierStep = uint256(b.totalSupplyShares).fullMulDiv(uncapped - b.supplyIndex, RAY);
        uint256 reserveGain = _reserveValue(a) - _reserveValue(b);
        uint256 lentShares = b.totalSupplyShares - b.reserveShares;
        uint256 lentGain = lentShares.fullMulDiv(a.supplyIndex, RAY) - lentShares.fullMulDiv(b.supplyIndex, RAY);
        ++numAccruals;
        if (reserveGain + lentGain > supplierStep + 3) _violation("the split created interest");
        if (reserveGain + lentGain + 16 < supplierStep) _violation("the split lost interest");
        uint256 lentTotal = _lentTotal(b);
        uint256 budget =
            Availability._calcCountedLent(b.pricingReserve, _p().getLendFactor(isToken0), type(uint256).max);
        if (lentTotal <= budget) {
            if (a.reserveShares != b.reserveShares) _violation("a reserve credit within the budget");
            return;
        }
        ++numPastBudgetAccruals;
        if (b.reserveShares == 0 || lentGain < 1e9) return;
        uint256 counted = lentShares.fullMulDivUp(budget, lentTotal);
        uint256 lhs = reserveGain * (uint256(b.reserveShares) + counted);
        uint256 rhs = (reserveGain + lentGain) * b.reserveShares;
        uint256 diff = lhs > rhs ? lhs - rhs : rhs - lhs;
        if (diff > rhs / 1e9 + (uint256(b.reserveShares) + counted) * 8) {
            _violation("the LP part is not reserve / (reserve + counted)");
        }
    }
}

abstract contract UniPoolPairLendBudgetInvariantBase is UniPoolPairLendBudgetFixture {
    LendBudgetHandler internal handler;

    function _curve() internal pure virtual returns (uint256 curve_);

    function setUp() public override {
        super.setUp();
        if (_curve() != openedCurve) _open(_curve());
        _setFactor(true, 20_000);
        _setFactor(false, 20_000);
        handler = new LendBudgetHandler(pair, factory, token0, token1, lp);
        _seed();
        bytes4[] memory sel = new bytes4[](24);
        sel[0] = LendBudgetHandler.h_borrow.selector;
        sel[1] = LendBudgetHandler.h_borrowLadder.selector;
        sel[2] = LendBudgetHandler.h_borrowLadder.selector;
        sel[3] = LendBudgetHandler.h_mint.selector;
        sel[4] = LendBudgetHandler.h_burn.selector;
        sel[5] = LendBudgetHandler.h_burn.selector;
        sel[6] = LendBudgetHandler.h_lend.selector;
        sel[7] = LendBudgetHandler.h_lend.selector;
        sel[8] = LendBudgetHandler.h_unlend.selector;
        sel[9] = LendBudgetHandler.h_unlend.selector;
        sel[10] = LendBudgetHandler.h_placeOrder.selector;
        sel[11] = LendBudgetHandler.h_cancelOrder.selector;
        sel[12] = LendBudgetHandler.h_lendCollateral.selector;
        sel[13] = LendBudgetHandler.h_unlendCollateral.selector;
        sel[14] = LendBudgetHandler.h_moveLoanLower.selector;
        sel[15] = LendBudgetHandler.h_repay.selector;
        sel[16] = LendBudgetHandler.h_swap.selector;
        sel[17] = LendBudgetHandler.h_fillTick.selector;
        sel[18] = LendBudgetHandler.h_setLendFactor.selector;
        sel[19] = LendBudgetHandler.h_setLendFactor.selector;
        sel[20] = LendBudgetHandler.h_setLendBorrow.selector;
        sel[21] = LendBudgetHandler.h_liquidate.selector;
        sel[22] = LendBudgetHandler.h_warp.selector;
        sel[23] = LendBudgetHandler.h_warp.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sel }));
        targetContract(address(handler));
    }

    function _seed() internal {
        handler.h_lend(0, true, 1500e18);
        handler.h_lend(1, false, 600e18);
        handler.h_placeOrder(true, 7, 100e18, true);
        for (uint256 i; i < 4; ++i) {
            handler.h_borrow(false, 20e18, 12 + 8 * i);
            handler.h_lendCollateral(i);
        }
        handler.h_borrowLadder(true, _p().getSideCap(true) * 6 / 10);
        handler.h_borrowLadder(false, _p().getSideCap(false) * 3 / 10);
        handler.h_setLendFactor(true, 2, 0);
        handler.h_setLendFactor(false, 2, 0);
    }

    function test_seed_startsEveryRunPastTheBudgetWithDebtOnBothSides() public view {
        for (uint256 side; side < 2; ++side) {
            Ledger memory l = _ledger(side == 0);
            assertGt(_lentTotal(l), _budget(side == 0, l), "the lent sits past the budget");
            assertGt(l.totalBorrowed, 0, "the side carries debt");
        }
        assertGt(pair.ledger0().lentOrderTotal, 0, "a lent order rests");
        assertGt(pair.ledger0().lentCollatTotal, 0, "a loan's collateral is lent");
    }

    function invariant_poolIsNeverShort() public {
        _check("invariant");
    }

    function invariant_debtAdmittingActionsStayWithinTheCountedCap() public view {
        assertEq(handler.capBreaches(), 0, handler.capBreachWhere());
    }

    function invariant_interestSplitCreatesAndLosesNothing() public view {
        assertEq(handler.splitViolations(), 0, handler.splitViolationWhere());
    }

    function invariant_lendersNeverLosePrincipal() public view {
        for (uint256 i; i < handler.lenderCount(); ++i) {
            for (uint256 side; side < 2; ++side) {
                (uint128 raw,, uint256 value) = _p().getSupplyPosition(handler.lenderAt(i), side == 0);
                assertGe(value, raw, "a lender's position is worth its principal");
            }
        }
    }

    function invariant_getSideCapIsTheGateCap() public {
        uint256 view0 = _p().getSideCap(true);
        uint256 view1 = _p().getSideCap(false);
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        assertEq(view0, pair.committedSideCap(true), "token0: the view is the cap the gates read");
        assertEq(view1, pair.committedSideCap(false), "token1: the view is the cap the gates read");
        vm.revertToStateAndDelete(snap);
    }

    function invariant_rateIsPricedOnDebtOverTheCountedCap() public view {
        for (uint256 side; side < 2; ++side) {
            bool isToken0 = side == 0;
            Ledger memory l = _ledger(isToken0);
            uint256 cap = Availability._calcSideCap(
                l.pricingReserve,
                _p().getBorrowLimitBps(),
                _p().getLendBorrowBps(),
                _p().getLendFactor(isToken0),
                l.lentOrderTotal,
                l.lentCollatTotal,
                l.supplyBalance,
                false
            );
            assertEq(cap, pair.committedSideCap(isToken0), "the committed cap counts the lent up to the budget");
            assertEq(
                _rate(isToken0),
                State._calcInterestRate(uint256(l.totalBorrowed) + l.frontedYield, cap, _params(isToken0)),
                "the rate prices the debt over the counted cap"
            );
        }
    }

    function test_driverReachesEveryActionAndThePastBudgetRegime() public {
        handler.h_lend(0, true, 1500e18);
        handler.h_lend(1, false, 400e18);
        handler.h_burn(1e18, true);
        handler.h_placeOrder(true, 7, 100e18, true);
        for (uint256 i; i < 6; ++i) {
            handler.h_borrow(false, (30e18 >> i) + 1e18, 10 + 8 * i);
            handler.h_lendCollateral(i);
        }
        handler.h_borrowLadder(true, type(uint256).max);
        handler.h_warp(2 days);
        handler.h_setLendFactor(true, 2, 0);
        handler.h_warp(3 days);
        handler.h_unlend(0, true, 1);
        handler.h_unlendCollateral(0);
        handler.h_cancelOrder(0, false);
        handler.h_swap(false, 5e18);
        handler.h_swap(true, 5e18);
        handler.h_fillTick(true, 7, 20e18);
        handler.h_mint(500);
        handler.h_moveLoanLower(1, 1);
        handler.h_warp(200 days);
        handler.h_liquidate();
        handler.h_repay(2);
        assertGt(handler.numLend(), 0, "lend");
        assertGt(handler.numBorrow(), 1, "borrow");
        assertGt(handler.numPlace(), 0, "place");
        assertGt(handler.numLendCollat(), 0, "lendCollateral");
        assertGt(handler.numFactor(), 0, "setLendFactor");
        assertGt(handler.numAccruals(), 1, "accrual");
        assertGt(handler.numPastBudgetAccruals(), 0, "an accrual past the budget");
        assertGt(handler.numUnlend() + handler.numUnlendCollat() + handler.numCancel(), 0, "a lent exit");
        assertGt(handler.numSwap() + handler.numFill(), 0, "a swap or a fill");
        assertGt(handler.numBurn(), 0, "a burn");
        assertGt(handler.numMint(), 0, "a mint");
        invariant_poolIsNeverShort();
        invariant_debtAdmittingActionsStayWithinTheCountedCap();
        invariant_interestSplitCreatesAndLosesNothing();
        invariant_lendersNeverLosePrincipal();
        invariant_getSideCapIsTheGateCap();
        invariant_rateIsPricedOnDebtOverTheCountedCap();
    }

    function afterInvariant() external view {
        console.log("borrow / lend / unlend:", handler.numBorrow(), handler.numLend(), handler.numUnlend());
        console.log("place / cancel / fill:", handler.numPlace(), handler.numCancel(), handler.numFill());
        console.log(
            "lendCollat / unlendCollat / move:", handler.numLendCollat(), handler.numUnlendCollat(), handler.numMove()
        );
        console.log("repay / swap / liquidate:", handler.numRepay(), handler.numSwap(), handler.numLiquidate());
        console.log("mint / burn / factor:", handler.numMint(), handler.numBurn(), handler.numFactor());
        console.log("accruals / past the budget:", handler.numAccruals(), handler.numPastBudgetAccruals());
        console.log("debt-admitting states past the budget:", handler.numPastBudgetStates());
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLendBudgetInvariantDefaultCurveTest is UniPoolPairLendBudgetInvariantBase {
    function _curve() internal pure override returns (uint256 curve_) {
        curve_ = 4;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLendBudgetInvariantFlattestCurveTest is UniPoolPairLendBudgetInvariantBase {
    function _curve() internal pure override returns (uint256 curve_) {
        curve_ = 0;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLendBudgetInvariantSmallGammaEdgeTest is UniPoolPairLendBudgetInvariantBase {
    function _curve() internal pure override returns (uint256 curve_) {
        curve_ = 6;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLendBudgetInvariantConcentratedTest is UniPoolPairLendBudgetInvariantBase {
    function _curve() internal pure override returns (uint256 curve_) {
        curve_ = 8;
    }
}
