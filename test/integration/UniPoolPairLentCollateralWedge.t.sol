// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    LiquidationCommittedData,
    LoanId,
    LoanInfo,
    LoanParams,
    LoanRepaidData,
    RepayParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairInterestRayPrecisionFixture } from "./UniPoolPairInterestRayPrecision.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;

abstract contract UniPoolPairLentCollateralWedgeFixture is UniPoolPairInterestRayPrecisionFixture {
    struct Toggle {
        bool isToken0;
        bool isLent;
        uint128 collateral;
        uint128 collateralShares;
        uint128 yieldCrystallized;
        uint128 fronted;
        uint128 lentCollatTotalAfter;
        uint128 collateralBalanceAfter;
        uint256 collateralWedge;
    }

    struct Close {
        uint256 back;
        LoanRepaidData data;
        bool found;
    }

    uint256 internal constant SIGNER_PK = 0x51A7E;

    address internal seasoner = address(0x5EA5);
    address internal heir = address(0x4E1A);
    address internal keeper = address(0x6EE9);

    uint256 internal optIndex;

    function _collateralConfig() internal pure virtual returns (uint256 pick_);

    function setUp() public virtual override {
        super.setUp();
        _open(_config(_collateralConfig()));
        _seasonCollateral(3 * RAY);
    }

    function _lc() internal view returns (uint256 index_) {
        index_ = ipair.previewYieldAccumulator(false);
    }

    function _img(uint256 shares) internal view returns (uint256 image_) {
        image_ = SupplyIndex._toUnderlying(shares, _lc());
    }

    function _price(uint256 shares, uint256 index) internal pure returns (uint256 price_) {
        price_ = SupplyIndex._priceOfShares(shares, index);
    }

    function _loan(LoanId id) internal view returns (LoanInfo memory loan_) {
        loan_ = ipair.getLoan(id);
    }

    function _reserve(bool isToken0) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = ipair.getReserves();
        reserve_ = isToken0 ? r0 : r1;
    }

    function _seasonCollateral(uint256 target) internal {
        _rates(true, 0, 100_000, 0, 0);
        (LoanId[] memory ids, uint256 n) = _borrowSpread(_reserve(true) / 20, 450);
        for (uint256 i; i < 60 && _ledger(true).supplyIndex < target; ++i) {
            _accrueChecked(30 days + 17);
        }
        _repaySpread(ids, n);
        assertGe(_ledger(true).supplyIndex, target, "setup: the collateral index was seasoned by real accrual");
    }

    function _growCollateralIndex(uint256 span) internal {
        uint256 before = _ledger(true).supplyIndex;
        (LoanId[] memory ids, uint256 n) = _borrowSpread(_reserve(true) / 40, 300);
        _accrueChecked(span);
        _repaySpread(ids, n);
        assertGt(_ledger(true).supplyIndex, before, "setup: the collateral index grew between the toggles");
    }

    function _borrowSpread(uint256 want, int16 offset) internal returns (LoanId[] memory ids_, uint256 n_) {
        ids_ = new LoanId[](24);
        uint256 got;
        for (uint256 j; j < 24 && got < want; ++j) {
            int16 tickOffset = offset + int16(int256(j));
            (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(true, tickOffset), true);
            uint256 room = (onTick < inRange ? onTick : inRange) / 2;
            if (room > want - got) room = want - got;
            if (room < uint256(_minOrder(true)) * 4) continue;
            ids_[n_] = _borrowFor(seasoner, true, uint128(room - 3), tickOffset);
            got += room - 3;
            ++n_;
        }
        assertGt(n_, 0, "setup: the collateral side lent to the seasoner");
    }

    function _repaySpread(LoanId[] memory ids, uint256 n) internal {
        for (uint256 j = n; j > 0; --j) {
            LoanId id = ids[j - 1];
            if (_loan(id).owner == seasoner) _repayFor(seasoner, id, _loan(id).amount, address(0), false);
        }
    }

    function _borrowFor(address who, bool isToken0, uint128 amountOut, int16 offset) internal returns (LoanId id_) {
        DecimalMockERC20 collateral = _token(!isToken0);
        collateral.mint(who, type(uint128).max / 8);
        int24 tick = _loanTick(isToken0, offset);
        vm.startPrank(who);
        collateral.approve(address(pair), type(uint256).max);
        (id_,) = ipair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
        _backedBoth();
    }

    function _openLent(address who, uint128 amountOut, int16 offset) internal returns (LoanId id_) {
        id_ = _borrowFor(who, false, amountOut, offset);
        optIndex = _lc();
        vm.prank(who);
        ipair.lendCollateral(id_);
        _backedBoth();
    }

    function _openWedged(address who, uint128 amountOut, int16 offset, uint256 minWedge) internal returns (LoanId id_) {
        for (uint256 i; i < 32; ++i) {
            id_ = _openLent(who, amountOut + uint128(i) * (amountOut / 89 + 977), offset);
            if (_loan(id_).collateralWedge >= minWedge) return id_;
            _repayFor(who, id_, _loan(id_).amount, address(0), false);
        }
        revert("setup: no opt-in left the wanted wedge");
    }

    function _repayFor(address who, LoanId id, uint128 amount, address to, bool requireCash)
        internal
        returns (uint256 back_)
    {
        back_ = _repayRaw(who, id, amount, to, requireCash);
        _backedBoth();
    }

    function _repayRaw(address who, LoanId id, uint128 amount, address to, bool requireCash)
        internal
        returns (uint256 back_)
    {
        LoanInfo memory loan = _loan(id);
        DecimalMockERC20 debtToken = _token(loan.isToken0);
        DecimalMockERC20 collateralToken = _token(!loan.isToken0);
        uint256 multiplier = loan.isToken0 ? ipair.getInterestMultiplier0() : ipair.getInterestMultiplier1();
        debtToken.mint(
            who,
            Repay._calcAmountToRepay(FixedPointMathLib.fullMulDiv(loan.scaledDebt, amount, loan.amount), multiplier)
                + 10 ** debtToken.decimals()
        );
        address receiver = to == address(0) ? who : to;
        uint256 before = collateralToken.balanceOf(receiver);
        vm.startPrank(who);
        debtToken.approve(address(pair), type(uint256).max);
        ipair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: to,
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: requireCash,
                callbackData: ""
            })
        );
        vm.stopPrank();
        back_ = collateralToken.balanceOf(receiver) - before;
    }

    function _repayRecorded(address who, LoanId id, uint128 amount) internal returns (Close memory c_) {
        c_ = _repayLogged(who, id, amount);
        assertTrue(c_.found, "LoanRepaid emitted");
        _backedBoth();
    }

    function _repayLogged(address who, LoanId id, uint128 amount) internal returns (Close memory c_) {
        vm.recordLogs();
        c_.back = _repayRaw(who, id, amount, address(0), false);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.LoanRepaid.selector) continue;
            c_.data = abi.decode(logs[i].data, (LoanRepaidData));
            c_.found = true;
        }
    }

    function _lendRecorded(address who, LoanId id) internal returns (Toggle memory t_) {
        optIndex = _lc();
        vm.recordLogs();
        vm.prank(who);
        ipair.lendCollateral(id);
        t_ = _toggleLog();
        _backedBoth();
    }

    function _unlendRecorded(address who, LoanId id) internal returns (Toggle memory t_) {
        vm.recordLogs();
        vm.prank(who);
        ipair.unlendCollateral(id);
        t_ = _toggleLog();
        _backedBoth();
    }

    function _toggleLog() internal returns (Toggle memory t_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.CollateralLendToggled.selector) continue;
            t_ = abi.decode(logs[i].data, (Toggle));
            found = true;
        }
        assertTrue(found, "CollateralLendToggled emitted");
    }

    function _backedBoth() internal view {
        _assertNotShort();
        assertGe(_excess(true), 0, "token0: the claims never exceed the cash and the receivable");
        assertGe(_excess(false), 0, "token1: the claims never exceed the cash and the receivable");
        assertLe(_ledger(true).frontedYield, _receivable(true), "token0: the front never exceeds the receivable");
        assertLe(_ledger(false).frontedYield, _receivable(false), "token1: the front never exceeds the receivable");
    }

    function _accrueChecked(uint256 span) internal {
        vm.warp(vm.getBlockTimestamp() + span);
        ipair.updateState();
        _backedBoth();
    }

    function _excess(bool isToken0) internal view returns (int256 x_) {
        Ledger memory l = _ledger(isToken0);
        uint256 assets = _token(isToken0).balanceOf(address(pair)) + l.totalBorrowed + l.frontedYield;
        uint256 claims = uint256(l.pricingReserve) + l.orderBalance + l.collateralBalance + l.supplyBalance
            + ipair.getRealizedFeeReserve(isToken0) + l.fillClaimsOwed;
        x_ = int256(assets) - int256(claims);
    }

    function _tick(LoanInfo memory loan) internal view returns (TickData memory td_) {
        td_ = loan.isToken0
            ? ipair.getTickData0(loan.tick, uint232(loan.tickVersion))
            : ipair.getTickData1(loan.tick, uint232(loan.tickVersion));
    }

    function _assertPriceCovered(LoanId id) internal view {
        LoanInfo memory loan = _loan(id);
        if (!loan.isLent) {
            assertEq(loan.collateralWedge, 0, "a non-lent loan carries no wedge");
            return;
        }
        assertGt(loan.collateralShares, 0, "a live lent loan owns at least one share");
        assertGe(
            (loan.collateral - loan.collateralWedge) * RAY,
            uint256(loan.collateralShares) * optIndex,
            "the lent principal covers the price its shares cost at the opt-in"
        );
    }

    function _assertWithinCustodyAndGrowth(uint256 paid, uint256 custody, uint256 shares, string memory what)
        internal
        view
    {
        assertLe(paid * RAY, custody * RAY + shares * (_lc() - optIndex), what);
    }

    function _crashCollateral() internal {
        _swap(false, uint128(_reserve(true) * 3));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        ipair.updateState();
    }

    function _signedRepay(LoanId id, uint128 amount, address to) internal view returns (bytes memory) {
        return abi.encode(
            RepayParams({
                loanId: id,
                amount: amount,
                to: to,
                deadline: uint40(vm.getBlockTimestamp() + 1 days),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function _execute(address signer, Action[] memory actions, uint256 nonce) internal {
        Delegation memory d = Delegation({
            actions: actions,
            executor: keeper,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, ipair.hashDelegation(signer, d));
        vm.prank(keeper);
        ipair.executeFor(signer, d, abi.encodePacked(r, s, v));
    }

    function _ladderCollateralSideToCap() internal {
        _ladderTowardCap();
        assertGe(_ledger(true).totalBorrowed, ipair.getSideCap(true), "setup: the collateral side is at its cap");
    }

    function _ladderTowardCap() internal {
        for (uint256 j; j < 160; ++j) {
            uint256 cap = ipair.getSideCap(true);
            uint256 have = _ledger(true).totalBorrowed;
            if (have >= cap) break;
            int16 tickOffset = int16(int256(30 + j));
            (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(true, tickOffset), true);
            uint256 room = onTick < inRange ? onTick : inRange;
            if (room > cap - have) room = cap - have;
            if (room < uint256(_minOrder(true)) * 2) continue;
            try this.ladderBorrow(uint128(room), tickOffset) { } catch { }
        }
    }

    function ladderBorrow(uint128 amount, int16 offset) external {
        _borrowFor(seasoner, true, amount, offset);
    }
}

abstract contract UniPoolPairLentCollateralWedgeTest is UniPoolPairLentCollateralWedgeFixture {
    function _amount() internal view returns (uint128 amount_) {
        amount_ = uint128(_reserve(false) / 500 + 7);
    }

    function test_lendCollateral_booksTheSharesPriceAndStoresTheWedge() public {
        (LoanId id,) = _plainWithWedge(1);
        LoanInfo memory before = _loan(id);
        Ledger memory l0 = _ledger(true);
        TickData memory td0 = _tick(before);
        uint256 lAtLend = _lc();
        int256 x0 = _excess(true);

        Toggle memory t = _lendRecorded(borrower, id);
        LoanInfo memory loan = _loan(id);
        Ledger memory l1 = _ledger(true);
        TickData memory td1 = _tick(loan);
        uint256 lent = _price(loan.collateralShares, lAtLend);

        assertGt(lAtLend, RAY, "setup: the opt-in happens at a grown index");
        assertTrue(loan.isLent, "opted in");
        assertEq(loan.collateral, before.collateral, "the custody is untouched");
        assertEq(loan.collateralShares, SupplyIndex._toShares(before.collateral, lAtLend), "the shares are floored");
        assertEq(uint256(loan.collateralWedge), before.collateral - lent, "the wedge is the custody past the price");
        assertGt(loan.collateralWedge, 0, "COVERAGE: the custody is off the share lattice");
        assertLe(loan.collateralWedge, (lAtLend - 1) / RAY, "the wedge stays under one share price");
        assertLe(
            uint256(loan.collateralShares) * lAtLend + uint256(loan.collateralWedge) * RAY,
            uint256(loan.collateral) * RAY,
            "the borrower's claim never tops the custody"
        );
        assertLt(lent * RAY - uint256(loan.collateralShares) * lAtLend, RAY, "the pool keeps under one raw unit");
        assertEq(l1.lentCollatTotal - l0.lentCollatTotal, lent, "the lent bucket books the price");
        assertEq(td1.lentCollateral - td0.lentCollateral, lent, "the tick books the price");
        assertEq(td1.collateralShares - td0.collateralShares, loan.collateralShares, "the tick books the shares");
        assertEq(l1.collateralBalance, l0.collateralBalance, "the custody aggregate is untouched");
        assertEq(l1.totalSupplyShares - l0.totalSupplyShares, loan.collateralShares, "the mint is the loan's shares");
        assertEq(_excess(true), x0, "the opt-in moves no tokens");
        assertEq(t.collateralWedge, loan.collateralWedge, "the event carries the wedge");
        assertEq(t.lentCollatTotalAfter, l1.lentCollatTotal, "the event carries the lent occupancy");
        _assertPriceCovered(id);
    }

    function test_lendCollateral_admitsAtThePriceBoundaryWhereTheRawCustodyCannotFit() public {
        uint256 index = _lc();
        (LoanId id, LoanInfo memory loan, uint128 fill) = _plainFittingThePriceOnly();
        uint256 lent = _price(SupplyIndex._toShares(loan.collateral, index), index);
        _token(true).mint(entrant, _budgetRoom());
        vm.startPrank(entrant);
        _token(true).approve(address(pair), type(uint256).max);
        ipair.lendShares(true, fill, address(0));
        vm.stopPrank();
        uint256 left = _budgetRoom();
        assertGe(left, lent, "setup: the budget left admits the shares' price");
        assertLt(left, loan.collateral, "setup: but not the raw custody");

        vm.prank(borrower);
        ipair.lendCollateral(id);

        assertTrue(_loan(id).isLent, "the opt-in is admitted on its shares' price");
        assertEq(_budgetRoom(), left - lent, "and occupies exactly that price");
        _backedBoth();
    }

    function _budgetRoom() internal view returns (uint256 room_) {
        Ledger memory l = _ledger(true);
        room_ = pair.committedLendBudget(true) - l.lentOrderTotal - l.lentCollatTotal - l.supplyBalance;
    }

    function _plainWithWedge(uint256 wanted) internal returns (LoanId id_, LoanInfo memory loan_) {
        uint256 index = _lc();
        for (uint256 i; i < 64; ++i) {
            uint128 amount = _amount() + uint128(i) * (_amount() / 97 + 977);
            id_ = _borrowFor(borrower, false, amount, 40);
            loan_ = _loan(id_);
            uint256 shares = SupplyIndex._toShares(loan_.collateral, index);
            if (loan_.collateral - _price(shares, index) >= wanted) return (id_, loan_);
            _repayFor(borrower, id_, loan_.amount, address(0), false);
        }
        revert("setup: no custody leaves the wanted wedge");
    }

    function _plainFittingThePriceOnly() internal returns (LoanId id_, LoanInfo memory loan_, uint128 fill_) {
        uint256 index = _lc();
        uint256 room = _budgetRoom();
        for (uint256 i; i < 64; ++i) {
            uint128 amount = _amount() + uint128(i) * (_amount() / 97 + 977);
            id_ = _borrowFor(borrower, false, amount, 40);
            loan_ = _loan(id_);
            uint256 lent = _price(SupplyIndex._toShares(loan_.collateral, index), index);
            fill_ = uint128(SupplyIndex._toShares(room - lent, index));
            uint256 left = room - SupplyIndex._toUnderlying(fill_, index);
            if (left >= lent && left < loan_.collateral) return (id_, loan_, fill_);
            _repayFor(borrower, id_, loan_.amount, address(0), false);
        }
        revert("setup: no custody straddles the budget boundary");
    }

    function test_lendUnlend_atConstantIndex_neverGainsAndLosesAtMostOneRaw() public {
        (LoanId id,) = _plainWithWedge(1);
        uint128 collateral = _loan(id).collateral;
        Ledger memory l0 = _ledger(true);
        int256 x0 = _excess(true);

        _lendRecorded(borrower, id);
        LoanInfo memory lent = _loan(id);
        assertGt(lent.collateralWedge, 0, "COVERAGE: the opt-in left a wedge");
        Toggle memory t = _unlendRecorded(borrower, id);
        LoanInfo memory loan = _loan(id);
        Ledger memory l1 = _ledger(true);

        assertEq(loan.collateral, _img(lent.collateralShares) + lent.collateralWedge, "the opt-out books image + wedge");
        assertLe(loan.collateral, collateral, "the round trip never gains");
        assertGe(loan.collateral + 1, collateral, "and loses at most one raw unit");
        assertEq(loan.collateralWedge, 0, "the opt-out zeroes the wedge");
        assertEq(t.collateralWedge, 0, "the event reports no wedge after the opt-out");
        assertEq(t.yieldCrystallized, 0, "no index move, no yield");
        assertEq(l1.lentCollatTotal, l0.lentCollatTotal, "the lent bucket closes where it opened");
        assertEq(l0.collateralBalance - l1.collateralBalance, collateral - loan.collateral, "custody sheds the loss");
        assertEq(_excess(true) - x0, int256(uint256(collateral - loan.collateral)), "the pool keeps it");
        assertEq(l1.totalSupplyShares, l0.totalSupplyShares, "no share survives the round trip");
        _backedBoth();
    }

    function test_lendUnlendCycles_withAccrual_payTheGrowthAndNeverMore() public {
        (LoanId id,) = _plainWithWedge(1);
        uint128 last = _loan(id).collateral;
        uint256 wedged;
        for (uint256 i; i < 4; ++i) {
            _lendRecorded(borrower, id);
            LoanInfo memory lent = _loan(id);
            if (lent.collateralWedge > 0) wedged++;
            _growCollateralIndex(9 days + i * 3601);
            _assertPriceCovered(id);
            uint256 expected = _img(lent.collateralShares) + lent.collateralWedge;
            Toggle memory t = _unlendRecorded(borrower, id);
            LoanInfo memory loan = _loan(id);
            assertEq(loan.collateral, expected, "the opt-out books the shares' image plus the wedge");
            assertEq(
                t.yieldCrystallized,
                _img(lent.collateralShares) - (lent.collateral - lent.collateralWedge),
                "the yield is the image past the lent principal"
            );
            _assertWithinCustodyAndGrowth(
                loan.collateral, lent.collateral, lent.collateralShares, "never past the custody plus the growth"
            );
            assertGt(loan.collateral, last, "a cycle across accrual grows the custody by the shares' growth");
            last = loan.collateral;
        }
        assertGt(wedged, 0, "COVERAGE: at least one opt-in left a wedge");
    }

    function test_fullClose_cash_paysImagePlusWedge() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        _growCollateralIndex(20 days + 7);
        Ledger memory l0 = _ledger(true);
        uint256 expected = _img(loan.collateralShares) + loan.collateralWedge;

        Close memory c = _repayRecorded(borrower, id, loan.amount);
        Ledger memory l1 = _ledger(true);

        assertEq(c.back, expected, "the close pays the shares' image plus the wedge");
        assertGt(c.back, loan.collateral, "and the borrower keeps the yield on top of the custody");
        _assertWithinCustodyAndGrowth(c.back, loan.collateral, loan.collateralShares, "never past custody plus growth");
        assertEq(c.data.collateralPayout, expected, "the event reports the cash");
        assertEq(c.data.collateralWedgeWithdrawn, loan.collateralWedge, "the event reports the whole wedge");
        assertEq(c.data.collateralWithdrawn, loan.collateral, "the whole custody leaves");
        assertEq(c.data.collateralSharesWithdrawn, loan.collateralShares, "the whole share stack leaves");
        assertEq(l0.lentCollatTotal - l1.lentCollatTotal, loan.collateral - loan.collateralWedge, "lent bucket");
        assertEq(l0.collateralBalance - l1.collateralBalance, loan.collateral, "the custody aggregate sheds the loan");
        assertEq(_loan(id).owner, address(0), "the record is deleted");
    }

    function test_fullClose_rehome_leavesTheWedgeToThePoolAndRehomesThePrincipal() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        _ladderCollateralSideToCap();
        uint256 cap = ipair.getSideCap(true);
        Ledger memory l0 = _ledger(true);
        int256 x0 = _excess(true);
        (int256 ownerless0,) = ipair.getRoundingSurplus(true);
        uint256 pairBefore = token0.balanceOf(address(pair));

        Close memory c = _repayRecorded(borrower, id, loan.amount);
        Ledger memory l1 = _ledger(true);
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(borrower, true);
        (int256 ownerless1,) = ipair.getRoundingSurplus(true);

        uint256 lent = loan.collateral - loan.collateralWedge;
        assertEq(raw, FixedPointMathLib.min(lent, _img(shares)), "the position carries the lent principal, capped");
        assertEq(shares, loan.collateralShares, "and the loan's whole share stack");
        assertEq(lent, _price(shares, optIndex), "the lent principal is the price the shares cost");
        assertEq(c.back, 0, "a re-home pays no cash");
        assertEq(token0.balanceOf(address(pair)), pairBefore, "the wedge stays in the pair");
        assertEq(c.data.collateralPayout, 0, "the event reports no cash");
        assertEq(c.data.collateralWedgeWithdrawn, loan.collateralWedge, "and the whole wedge released");
        assertEq(c.data.collateralWithdrawn, loan.collateral, "the whole custody leaves the loan");
        assertEq(l0.collateralBalance - l1.collateralBalance, loan.collateral, "and the custody aggregate");
        assertEq(_excess(true) - x0, int256(uint256(loan.collateral) - raw), "the pool keeps the wedge and the cut");
        assertEq(ownerless1 - ownerless0, int256(uint256(loan.collateralWedge)), "owned by nobody, not still owed");
        assertEq(l1.totalSupplyShares, l0.totalSupplyShares, "no share is burned on a re-home");
        assertEq(l1.supplyBalance - l0.supplyBalance, raw, "the supply bucket gains the booked principal");
        assertEq(l0.lentCollatTotal - l1.lentCollatTotal, lent, "the lent bucket sheds the whole price");
        assertApproxEqAbs(ipair.getSideCap(true), cap, 1, "the re-home is cap-neutral up to the cut");
    }

    function test_partialRepay_rehome_movesTheSliceAndLeavesItsWedgeToThePool() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 2);
        LoanInfo memory loan = _loan(id);
        _ladderCollateralSideToCap();
        Ledger memory l0 = _ledger(true);
        int256 x0 = _excess(true);
        (int256 ownerless0,) = ipair.getRoundingSurplus(true);

        Close memory c = _repayRecorded(borrower, id, uint128(uint256(loan.amount) * 5 / 7 + 3));
        LoanInfo memory survivor = _loan(id);
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(borrower, true);
        uint256 released = c.data.collateralWedgeWithdrawn;

        assertGt(shares, 0, "COVERAGE: the slice re-homed shares");
        assertGt(released, 0, "COVERAGE: the slice releases part of the wedge");
        assertEq(shares, c.data.collateralSharesWithdrawn, "the position takes the released shares");
        uint256 lentOut = c.data.collateralWithdrawn - released;
        assertEq(raw, FixedPointMathLib.min(lentOut, _img(shares)), "and the lent principal they carry, capped");
        assertEq(c.back, 0, "a re-homed slice pays no cash");
        assertEq(c.data.collateralPayout, 0, "the event reports no cash");
        assertEq(survivor.collateralWedge, loan.collateralWedge - released, "the survivor keeps the rest of the wedge");
        assertEq(
            _excess(true) - x0,
            int256(uint256(c.data.collateralWithdrawn) - raw),
            "the pool keeps the wedge and the cut"
        );
        (int256 ownerless1,) = ipair.getRoundingSurplus(true);
        assertEq(ownerless1 - ownerless0, int256(released), "owned by nobody");
        assertEq(l0.lentCollatTotal - _ledger(true).lentCollatTotal, lentOut, "the lent bucket sheds the principal");
        _assertPriceCovered(id);

        Close memory last = _repayRecorded(borrower, id, survivor.amount);
        assertEq(last.back, 0, "the re-homed close pays no cash either");
        assertEq(last.data.collateralWedgeWithdrawn, survivor.collateralWedge, "and releases the rest of the wedge");
        (uint128 rawEnd,,) = ipair.getSupplyPosition(borrower, true);
        assertEq(_excess(true) - x0, int256(uint256(loan.collateral) - rawEnd), "the pool ends with the wedge and cuts");
    }

    function test_rehomedClose_onASideShortOfItsFloors_neverRevertsAndLeavesTheWedgeToThePool() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        _ladderCollateralSideToCap();
        uint256 slack = _slack(true);
        vm.prank(address(pair));
        token0.transfer(address(0xDEAD), slack + loan.collateralWedge + 10);
        uint256 balanceBefore = token0.balanceOf(address(pair));

        LoanInfo memory owed = _loan(id);
        token1.mint(borrower, uint256(owed.amount) * 8 + 1e18);
        uint256 cashBefore = token0.balanceOf(borrower);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool ok,) = ipair.repay(
            RepayParams({
                loanId: id,
                amount: owed.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(borrower, true);

        assertTrue(ok, "the repay is never blocked on a short side");
        assertEq(
            raw,
            FixedPointMathLib.min(loan.collateral - loan.collateralWedge, _img(shares)),
            "the lent principal re-homes"
        );
        assertEq(shares, loan.collateralShares, "with the whole share stack");
        assertEq(token0.balanceOf(borrower), cashBefore, "a re-home pays no cash");
        assertEq(token0.balanceOf(address(pair)), balanceBefore, "the wedge stays in the pair");
    }

    function test_rehomedClose_booksAtMostWhatTheSharesRedeem() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        uint256 lent = loan.collateral - loan.collateralWedge;
        _ladderCollateralSideToCap();
        uint256 image = _img(loan.collateralShares);
        Ledger memory l0 = _ledger(true);
        int256 x0 = _excess(true);

        _repayRecorded(borrower, id, loan.amount);
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(borrower, true);

        assertLt(image, lent, "COVERAGE: at the opt-in index the shares redeem under the price they cost");
        assertEq(shares, loan.collateralShares, "the whole share stack re-homes");
        assertEq(raw, image, "the position books the shares' image, not the price");
        assertEq(_ledger(true).supplyBalance - l0.supplyBalance, raw, "the supply bucket gains the image");
        assertEq(l0.lentCollatTotal - _ledger(true).lentCollatTotal, lent, "the lent bucket sheds the whole price");
        assertEq(_excess(true) - x0, int256(uint256(loan.collateral) - raw), "the pool keeps the wedge and the cut");
    }

    function test_rehomedClose_atAGrownIndexBooksThePrincipalNotTheGrowth() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        uint256 lent = loan.collateral - loan.collateralWedge;
        _growCollateralIndex(30 days);
        _ladderCollateralSideToCap();

        Close memory c = _repayRecorded(borrower, id, loan.amount);
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(borrower, true);

        assertEq(c.back, 0, "the close re-homed");
        assertGt(_img(shares), lent, "COVERAGE: the shares redeem past the price they cost");
        assertEq(shares, loan.collateralShares, "the whole share stack re-homes");
        assertEq(raw, lent, "the position books the lent principal, never the growth");
    }

    function test_rehomedClose_creditsTheOwnerWhateverTheRecipient() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        _ladderCollateralSideToCap();
        uint256 heirCash = token0.balanceOf(heir);

        uint256 back = _repayFor(borrower, id, loan.amount, heir, false);
        (uint128 heirRaw, uint128 heirShares,) = ipair.getSupplyPosition(heir, true);
        (uint128 raw, uint128 shares,) = ipair.getSupplyPosition(borrower, true);

        assertEq(back, 0, "a re-home pays the recipient no cash");
        assertEq(token0.balanceOf(heir), heirCash, "the recipient's balance is untouched");
        assertEq(heirShares, 0, "the recipient's position takes no shares");
        assertEq(heirRaw, 0, "and no raw");
        assertEq(shares, loan.collateralShares, "the owner's position takes the whole share stack");
        assertGt(raw, 0, "with the lent principal");
    }

    function test_partialRepay_releasesTheWedgeFlooredAndKeepsTheRest() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 2);
        LoanInfo memory loan = _loan(id);
        uint128 slice = uint128(uint256(loan.amount) * 5 / 7 + 3);

        Close memory c = _repayRecorded(borrower, id, slice);
        LoanInfo memory survivor = _loan(id);
        uint256 w = loan.collateralWedge;
        uint256 released = c.data.collateralWedgeWithdrawn;

        assertGt(released, 0, "COVERAGE: the slice releases part of the wedge");
        assertLe(released * loan.amount, w * c.data.amount, "the wedge leaves no faster than the debt");
        assertGt((released + 1) * loan.amount, w * c.data.amount, "and by its floor");
        assertEq(survivor.collateralWedge, w - released, "the survivor keeps the rest of the wedge");
        assertEq(survivor.collateral, loan.collateral - c.data.collateralWithdrawn, "the custody debit");
        assertEq(
            c.back,
            SupplyIndex._toUnderlying(c.data.collateralSharesWithdrawn, _lc()) + released,
            "the slice pays its shares' image plus its wedge"
        );
        _assertPriceCovered(id);

        uint256 expected = _img(survivor.collateralShares) + survivor.collateralWedge;
        Close memory last = _repayRecorded(borrower, id, survivor.amount);
        assertEq(last.back, expected, "the close pays the remaining image plus the remaining wedge");
        assertEq(last.data.collateralWedgeWithdrawn, survivor.collateralWedge, "and releases the rest of the wedge");
        assertLe(c.back + last.back, loan.collateral, "the two exits never return more than the custody");
        assertGe(c.back + last.back + 2, loan.collateral, "and keep at most the opt-in's and the split's units");
    }

    function test_partialRepay_neverPaysPastTheCustodyItReleases() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        uint256 kept;
        uint256 tried;
        for (uint256 k = 1; k < 400 && (kept == 0 || tried < 40); ++k) {
            uint256 snap = vm.snapshotState();
            uint128 slice = uint128(uint256(loan.amount) * (k % 97 + 1) / 101 + k);
            int256 x0 = _excess(true);
            uint256 entitlement0 = _img(loan.collateralShares) + loan.collateralWedge;
            Close memory c = _repayRecorded(borrower, id, slice);
            LoanInfo memory survivor = _loan(id);
            uint256 debit = c.data.collateralWithdrawn;
            uint256 entitlement1 = _img(survivor.collateralShares) + survivor.collateralWedge;
            assertLe(c.back, debit, "at the opt-in index a slice never pays past the custody it releases");
            assertEq(_excess(true) - x0, int256(debit - c.back), "and the pool keeps the difference");
            assertLe(c.back + entitlement1, entitlement0, "the borrower is never paid past the entitlement");
            assertGe(c.back + entitlement1 + 1, entitlement0, "and loses under one raw of it");
            _assertPriceCovered(id);
            if (debit > c.back) kept++;
            tried++;
            vm.revertToState(snap);
        }
        assertGt(kept, 0, "COVERAGE: a slice released custody past its payout");
    }

    function test_grownIndexBelowOneSharePrice_borrowerKeepsTheYield() public {
        LoanId id = _openWedged(borrower, _amount() / 50 + 7, 40, 2);
        LoanInfo memory loan = _loan(id);
        uint256 lent = loan.collateral - loan.collateralWedge;
        assertTrue(_reachSubWedgeYield(loan.collateralShares, lent, loan.collateralWedge), "setup: yield below wedge");
        uint256 image = _img(loan.collateralShares);

        Close memory c = _repayRecorded(borrower, id, loan.amount);

        assertGt(image, lent, "the shares grew past the lent principal");
        assertLt(image, loan.collateral, "but not past the whole custody");
        assertEq(c.back, image + loan.collateralWedge, "the close pays the image plus the wedge");
        assertGt(c.back, loan.collateral, "so the borrower keeps the sub-wedge yield");
    }

    function _reachSubWedgeYield(uint128 shares, uint256 lent, uint256 wedge) internal returns (bool reached_) {
        uint32[4] memory rates = [uint32(100_000), 1000, 10, 1];
        for (uint256 d; d < 3; ++d) {
            for (uint256 r; r < rates.length; ++r) {
                uint256 snap = vm.snapshotState();
                _rates(true, 0, rates[r], 0, 0);
                if (d == 0) {
                    _borrowSpread(_reserve(true) / 50, 300);
                } else {
                    _borrowFor(
                        seasoner, true, d == 1 ? uint128(_reserve(true) / 5000 + 7) : _minOrder(true) * 10 + 7, 300
                    );
                }
                if (_subWedgeWindow(shares, lent, wedge)) return true;
                vm.revertToState(snap);
            }
        }
    }

    function _subWedgeWindow(uint128 shares, uint256 lent, uint256 wedge) internal returns (bool found_) {
        uint256 t0 = vm.getBlockTimestamp();
        vm.warp(t0 + 3650 days);
        if (_img(shares) <= lent) return false;
        uint256 lo = 0;
        uint256 hi = 3650 days;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.warp(t0 + mid);
            if (_img(shares) > lent) hi = mid;
            else lo = mid;
        }
        vm.warp(t0 + hi);
        ipair.updateState();
        uint256 gain = _img(shares) - lent;
        found_ = gain > 0 && gain < wedge;
    }

    function test_transferLoan_keepsTheWedge() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory loan = _loan(id);
        vm.prank(borrower);
        ipair.transferLoan(id, heir);
        LoanInfo memory moved = _loan(id);

        assertEq(moved.owner, heir, "the loan changed hands");
        assertEq(moved.collateralWedge, loan.collateralWedge, "the wedge survives the owner write");
        assertEq(moved.collateralShares, loan.collateralShares, "and the shares too");

        uint256 expected = _img(moved.collateralShares) + moved.collateralWedge;
        Close memory c = _repayRecorded(heir, id, moved.amount);
        assertEq(c.back, expected, "the new owner is paid the image plus the wedge");
    }

    function test_borrow_and_borrowMultiple_openWithZeroWedge() public {
        LoanId single = _borrowFor(borrower, false, _amount(), 40);
        assertEq(_loan(single).collateralWedge, 0, "a single borrow opens with no wedge");

        LoanParams[] memory params = new LoanParams[](3);
        for (uint256 i; i < 3; ++i) {
            params[i] = LoanParams({
                amountOut: _amount() + uint128(i),
                liquidationTick: _loanTick(false, int16(int256(41 + i))),
                maxCollateralIn: type(uint128).max
            });
        }
        _token(true).mint(heir, type(uint128).max / 8);
        vm.startPrank(heir);
        _token(true).approve(address(pair), type(uint256).max);
        (LoanId[] memory ids,) = ipair.borrowTracked(
            BorrowMultipleParams({ isToken0: false, loanParams: params, owner: heir, to: heir, callbackData: "" })
        );
        vm.stopPrank();
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_loan(ids[i]).collateralWedge, 0, "a batch borrow opens every loan with no wedge");
            assertFalse(_loan(ids[i]).isLent, "and as plain custody");
        }
        vm.prank(heir);
        ipair.lendCollateral(ids[1]);
        assertEq(
            uint256(_loan(ids[1]).collateralWedge),
            _loan(ids[1]).collateral - _price(_loan(ids[1]).collateralShares, _lc()),
            "a batch loan opts in like any other"
        );
        assertEq(_loan(ids[0]).collateralWedge, 0, "its siblings stay untouched");
        assertEq(_loan(ids[2]).collateralWedge, 0, "on both sides");
        _backedBoth();
    }

    function test_unlend_zeroesTheWedgeAndAReLendStoresAFreshOne() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        _growCollateralIndex(11 days);
        _unlendRecorded(borrower, id);
        assertEq(_loan(id).collateralWedge, 0, "the opt-out zeroes the wedge");
        _growCollateralIndex(5 days);
        uint256 lAtLend = _lc();
        _lendRecorded(borrower, id);
        LoanInfo memory loan = _loan(id);
        assertEq(
            uint256(loan.collateralWedge),
            loan.collateral - _price(loan.collateralShares, lAtLend),
            "a fresh opt-in stores the wedge of the grown custody"
        );
        _assertPriceCovered(id);
    }

    function test_lendAfterPartialRepays_thenClose_paysEveryRemainingUnit() public {
        LoanId id = _openWedged(borrower, _amount(), 40, 1);
        LoanInfo memory start = _loan(id);
        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            paid += _repayRecorded(borrower, id, _loan(id).amount / 4 + uint128(i)).back;
            _assertPriceCovered(id);
        }
        _unlendRecorded(borrower, id);
        LoanInfo memory plain = _loan(id);
        assertFalse(plain.isLent, "opted out after the partials");
        assertEq(plain.collateralWedge, 0, "with no wedge left");
        _lendRecorded(borrower, id);
        _assertPriceCovered(id);
        LoanInfo memory relent = _loan(id);
        assertEq(relent.collateral, plain.collateral, "the re-lend keeps the custody");
        paid += _repayRecorded(borrower, id, relent.amount).back;
        assertLe(paid, start.collateral, "a constant index pays out at most the posted custody");
        assertGe(paid + 5, start.collateral, "and loses at most one raw per opt-in and per partial slice");
    }

    function test_delegatedDoors_lendRepayAndUnlend_carryTheWedge() public {
        address signer = vm.addr(SIGNER_PK);
        LoanId id = _borrowFor(signer, false, _amount(), 40);
        Action[] memory lend = new Action[](1);
        lend[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(id) });
        optIndex = _lc();
        _execute(signer, lend, 1);
        LoanInfo memory loan = _loan(id);
        assertTrue(loan.isLent, "the delegated door opted in");
        assertEq(
            uint256(loan.collateralWedge),
            loan.collateral - _price(loan.collateralShares, _lc()),
            "and stored the wedge"
        );

        _token(false).mint(keeper, uint256(loan.amount) * 8 + 1e18);
        vm.prank(keeper);
        _token(false).approve(address(pair), type(uint256).max);
        Action[] memory repay = new Action[](1);
        repay[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: _signedRepay(id, loan.amount / 3, address(0))
        });
        uint256 before = token0.balanceOf(signer);
        _execute(signer, repay, 2);
        LoanInfo memory survivor = _loan(id);
        assertLe(survivor.collateralWedge, loan.collateralWedge, "the delegated partial releases the wedge pro rata");
        assertGt(token0.balanceOf(signer), before, "and pays the signer");
        _assertPriceCovered(id);

        Action[] memory unlend = new Action[](1);
        unlend[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(id) });
        uint256 expected = _img(survivor.collateralShares) + survivor.collateralWedge;
        _execute(signer, unlend, 3);
        assertEq(_loan(id).collateral, expected, "the delegated opt-out books the image plus the wedge");
        assertEq(_loan(id).collateralWedge, 0, "and zeroes it");
        _backedBoth();
    }

    function test_liquidation_seizesTheWedgeAsNonLentAndFoldsThePoolsRounding() public {
        LoanId lentId = _openWedged(borrower, _amount(), 20, 1);
        LoanId plainId = _borrowFor(heir, false, _amount() + 11, 20);
        LoanInfo memory lentLoan = _loan(lentId);
        LoanInfo memory plainLoan = _loan(plainId);
        assertEq(lentLoan.tick, plainLoan.tick, "setup: both loans rest in one tick");
        _crashCollateral();

        Ledger memory l0 = _ledger(true);
        (uint256 basis0,) = ipair.previewMintBasis();
        vm.recordLogs();
        ipair.liquidate(100);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Ledger memory l1 = _ledger(true);

        LiquidationCommittedData memory d;
        uint128 seizedShares;
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.LiquidationCommitted.selector) {
                continue;
            }
            if (logs[i].topics[1] != bytes32(0)) continue;
            (d, seizedShares) = abi.decode(logs[i].data, (LiquidationCommittedData, uint128));
            found = true;
        }
        assertTrue(found, "COVERAGE: the token1 side committed a liquidation");
        assertEq(d.lentCollateralSeized, lentLoan.collateral - lentLoan.collateralWedge, "the lent subset is the price");
        assertEq(seizedShares, lentLoan.collateralShares, "the seized shares are the lent loan's");
        uint256 image = SupplyIndex._toUnderlying(seizedShares, l0.supplyIndex);
        assertGe(d.lentCollateralSeized, image, "the lent subset covers the seized shares' image");
        assertLe(d.lentCollateralSeized - image, 1, "by the opt-in's rounding unit at most");
        assertEq(d.collateralSeized, lentLoan.collateral + plainLoan.collateral, "the whole custody is seized");
        uint256 foldShares = _seizureFoldShares(
            l0, plainLoan.collateral + lentLoan.collateralWedge, d.lentCollateralSeized, seizedShares
        );
        assertEq(
            l1.reserveShares - l0.reserveShares,
            seizedShares + foldShares,
            "shares re-homed plus the non-lent fold and the pool's rounding unit"
        );
        assertGe(
            _lpBasis(true)
                - SupplyIndex._lpPricingBasis(l0.reserveShares, l0.supplyIndex, l0.reserveDust, l0.reserveDustFraction),
            l1.pricingReserve - l0.pricingReserve,
            "the LP basis grows by at least the seized custody"
        );
        (uint256 basis1,) = ipair.getMintBasis();
        assertEq(basis1, basis0, "the preview of the seizure matches the commit");
        assertEq(_loan(lentId).collateralWedge, lentLoan.collateralWedge, "the dead loan keeps its frozen wedge");
        assertTrue(_loan(lentId).isLent, "and its frozen lend flag");
        _backedBoth();
    }

    function _seizureFoldShares(Ledger memory l0, uint256 nonLent, uint256 lentSeized, uint128 seizedShares)
        internal
        pure
        returns (uint256 foldShares_)
    {
        (uint256 unrepresented, uint256 unrepresentedFraction) =
            SupplyIndex._unrepresented(lentSeized, seizedShares, l0.supplyIndex);
        (foldShares_,,) = SupplyIndex._foldReserveInflow(
            nonLent + unrepresented, unrepresentedFraction, l0.reserveDust, l0.reserveDustFraction, l0.supplyIndex
        );
    }

    function test_liquidationAfterPartialRepays_seizesTheSurvivingImageAndWedge() public {
        LoanId id = _openWedged(borrower, _amount(), 20, 1);
        _repayRecorded(borrower, id, _loan(id).amount / 3 + 1);
        _repayRecorded(borrower, id, _loan(id).amount / 5 + 2);
        LoanInfo memory survivor = _loan(id);
        _assertPriceCovered(id);
        _crashCollateral();
        Ledger memory l0 = _ledger(true);

        ipair.liquidate(100);
        Ledger memory l1 = _ledger(true);

        assertEq(l0.lentCollatTotal - l1.lentCollatTotal, survivor.collateral - survivor.collateralWedge, "lent seized");
        assertEq(l0.collateralBalance - l1.collateralBalance, survivor.collateral, "the whole custody seized");
        (bool ok,) = _repayLiquidated(id);
        assertFalse(ok, "the liquidated loan reports, never reverts");
        _backedBoth();
    }

    function _repayLiquidated(LoanId id) internal returns (bool ok_, uint256 remaining_) {
        vm.prank(borrower);
        (ok_, remaining_) = ipair.repay(
            RepayParams({
                loanId: id,
                amount: _loan(id).amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralWedge18Test is UniPoolPairLentCollateralWedgeTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 0;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralWedge6Test is UniPoolPairLentCollateralWedgeTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 1;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralWedge8Test is UniPoolPairLentCollateralWedgeTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 4;
    }
}

contract UniPoolPairLentCollateralWedgeExtremeIndexTest is UniPoolPairLentCollateralWedgeFixture {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 0;
    }

    function test_lendCollateral_wedgePastUint96_admitsAndStoresItWhole() public {
        _deploy(Config({ dec0: 18, dec1: 18, genesis0: 1e32, genesis1: 1e18 }));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        LoanId id = _borrowFor(borrower, false, uint128(_reserve(false) / 500 + 7), 40);
        uint128 custody = _loan(id).collateral;
        Ledger memory g = _ledger(true);
        uint256 index = uint256(custody) * RAY * 10 / 19;
        uint256 shares = SupplyIndex._toShares(custody, index);
        uint256 wedge = custody - SupplyIndex._priceOfShares(shares, index);
        assertEq(shares, 1, "setup: the custody buys one share");
        assertGt(wedge, type(uint96).max, "setup: the remainder outgrows a uint96");
        pair.forceSideLedger(true, g.pricingReserve, uint128((uint256(g.pricingReserve) * RAY) / index + 1), 0, index);

        vm.recordLogs();
        vm.prank(borrower);
        ipair.lendCollateral(id);
        Toggle memory t = _toggleLog();
        LoanInfo memory loan = _loan(id);
        assertTrue(loan.isLent, "the opt-in is admitted");
        assertEq(loan.collateralShares, 1, "with the one share");
        assertEq(loan.collateralWedge, wedge, "the whole remainder is stored");
        assertEq(t.collateralWedge, wedge, "and emitted");
        assertEq(
            _ledger(true).lentCollatTotal,
            uint256(g.lentCollatTotal) + custody - wedge,
            "only the share's price is booked as lent"
        );
    }

    function test_partialRepay_wedgeOnlySliceOnAShortSide_neverRevertsAndLeavesTheWedgeToThePool() public {
        _deploy(_config(0));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        LoanId id = _borrowFor(borrower, false, uint128(_reserve(false) / 500 + 7), 40);
        LoanInfo memory plain = _loan(id);
        Ledger memory g = _ledger(true);
        uint256 index = uint256(plain.collateral) * RAY * 10 / 19;
        pair.forceSideLedger(true, g.pricingReserve, uint128((uint256(g.pricingReserve) * RAY) / index + 1), 0, index);
        vm.prank(borrower);
        ipair.lendCollateral(id);
        LoanInfo memory loan = _loan(id);
        assertEq(loan.collateralShares, 1, "setup: the custody buys one share");
        assertGt(loan.collateralWedge, 1, "setup: the wedge is wider than the share stack");

        uint256 slack = _slack(true);
        vm.prank(address(pair));
        token0.transfer(address(0xDEAD), slack + loan.collateralWedge + 10);
        uint256 pairBefore = token0.balanceOf(address(pair));
        Ledger memory l0 = _ledger(true);
        (int256 ownerless0,) = ipair.getRoundingSurplus(true);
        Close memory c = _repayLogged(borrower, id, loan.amount / 2);
        LoanInfo memory survivor = _loan(id);
        Ledger memory l1 = _ledger(true);
        (int256 ownerless1,) = ipair.getRoundingSurplus(true);

        assertTrue(c.found, "the wedge-only slice is never blocked");
        assertEq(c.data.collateralSharesWithdrawn, 0, "setup: the slice floors to no share");
        assertGt(c.data.collateralWedgeWithdrawn, 0, "setup: but releases part of the wedge");
        assertEq(c.back, 0, "the re-homed slice pays no cash");
        assertEq(c.data.collateralPayout, 0, "and reports none");
        assertEq(token0.balanceOf(address(pair)), pairBefore, "the wedge stays in the pair");
        assertEq(ownerless1 - ownerless0, int256(uint256(c.data.collateralWedgeWithdrawn)), "owned by nobody");
        assertEq(survivor.collateralShares, 1, "the share stack is untouched");
        assertEq(survivor.collateralWedge, loan.collateralWedge - c.data.collateralWedgeWithdrawn, "the wedge shrinks");
        assertEq(l1.lentCollatTotal, l0.lentCollatTotal, "no lent principal moves");
        assertEq(l0.collateralBalance - l1.collateralBalance, c.data.collateralWedgeWithdrawn, "the custody sheds it");
    }
}
