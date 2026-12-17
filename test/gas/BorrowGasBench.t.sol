// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { BorrowMultipleParams, BorrowParams, LoanId, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { CurvePresets } from "./fixtures/CurvePresets.sol";
import { FeePresets } from "./fixtures/FeePresets.sol";
import { GasBenchCurves } from "./fixtures/GasBenchCurves.sol";
import { GasBenchFees } from "./fixtures/GasBenchFees.sol";
import { GasBenchFixture, GasBenchHintActor } from "./fixtures/GasBenchFixture.sol";
import { GasBenchGrids } from "./fixtures/GasBenchGrids.sol";

using LoanBook for IUniPoolPair;

contract GasBenchBorrowPayer is IUniPoolPairBorrowCallback {
    function borrow(IUniPoolPair pair, BorrowParams calldata params) external returns (bytes memory batch_) {
        (,, batch_) = pair.borrow(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        token.transfer(to, amount);
        if (loanFee != 0) token.transfer(feeTo, loanFee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId || id == type(IUniPoolPairBorrowCallback).interfaceId;
    }
}

contract GasBenchHintedBorrowPayer is GasBenchBorrowPayer, GasBenchHintActor { }

contract BorrowGasBenchTest is GasBenchFixture {
    uint128 internal constant LOAN = 1000e18;
    uint256 internal constant TX_GAS_CAP = 16_777_216;

    int24 internal _capSearchFirst;

    function _measureBorrow(string memory id, string memory variant, address who, bool isToken0, int24 liqTick)
        internal
    {
        BorrowParams memory params = _borrowParams(who, isToken0, _loanSize(isToken0, liqTick, LOAN, 1), liqTick);
        uint256 loansBefore = OwnedLoans.ids(pair, who).length;
        bytes memory data = _borrowCall(params);
        vm.prank(who);
        (uint256 used, bytes memory ret) = _measureCall(address(pair), data);
        (,, bytes memory batch) = abi.decode(ret, (LoanId, uint128, bytes));
        _keep(batch);
        assertEq(OwnedLoans.ids(pair, who).length, loansBefore + 1, string.concat(id, ": the loan is open"));
        _record(id, variant, used);
    }

    function _newTick(string memory id, State state) internal {
        _enterState(state);
        int24 tick0 = _liquidationTick(true, 20);
        int24 tick1 = _liquidationTick(false, 40);
        uint256 root = vm.snapshotState();
        _measureBorrow(id, "token0, new loan tick", borrower, true, tick0);
        vm.revertToState(root);
        _measureBorrow(id, "token1, new loan tick", borrower, false, tick1);
    }

    function test_gas_borrow_newLoanTick_empty() public {
        _newTick("BORROW-01", State.Empty);
    }

    function test_gas_borrow_newLoanTick_loans() public {
        _newTick("BORROW-01", State.Loans);
    }

    function test_gas_borrow_newLoanTick_due() public {
        _newTick("BORROW-01", State.Due);
    }

    function test_gas_borrow_newLoanTick_seasoned() public {
        _newTick("BORROW-01", State.Seasoned);
    }

    function test_gas_borrow_newLoanTick_moved() public {
        _newTick("BORROW-01", State.Moved);
    }

    function _existingTick(State state) internal {
        int24 tick = _liquidationTick(true, 20);
        vm.prank(seeder);
        pair.borrowTracked(_borrowParams(seeder, true, LOAN, tick));
        _enterState(state);
        uint256 root = vm.snapshotState();
        _measureBorrow("BORROW-02", "existing loan tick, other owner", borrower, true, tick);
        vm.revertToState(root);
        _measureBorrow("BORROW-02", "existing loan tick, same owner", seeder, true, tick);
    }

    function test_gas_borrow_existingLoanTick_empty() public {
        _existingTick(State.Empty);
    }

    function test_gas_borrow_existingLoanTick_loans() public {
        _existingTick(State.Loans);
    }

    function _borrowMultipleGas(bool isToken0, LoanParams[] memory loans) internal returns (uint256 gas_) {
        uint256 snap = vm.snapshotState();
        bytes memory data = abi.encodeWithSignature(
            "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
            BorrowMultipleParams({
                isToken0: isToken0, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
            })
        );
        uint256 before = OwnedLoans.ids(pair, borrower).length;
        vm.prank(borrower);
        bytes memory ret;
        (gas_, ret) = _measureCall(address(pair), data);
        (,, bytes memory batch) = abi.decode(ret, (LoanId[], uint128, bytes));
        _keep(batch);
        assertEq(OwnedLoans.ids(pair, borrower).length, before + loans.length, "every loan is open");
        _assertPoolNotShort("the pool is not short after the batch");
        vm.revertToState(snap);
    }

    function _multiple(State state, bool isToken0) internal {
        _enterState(state);
        int24 first = _liquidationTick(isToken0, 20);
        uint256[5] memory ns = [uint256(2), 3, 9, 16, 32];
        for (uint256 i; i < ns.length; ++i) {
            uint256 used = _borrowMultipleGas(isToken0, _loansUpTo(isToken0, ns[i], LOAN, first, 3));
            _record("BORROW-03", string.concat(isToken0 ? "token0, " : "token1, ", vm.toString(ns[i]), " loans"), used);
        }
    }

    function test_gas_borrowMultiple_loans_empty() public {
        _multiple(State.Empty, true);
    }

    function test_gas_borrowMultiple_loans_loans() public {
        _multiple(State.Loans, true);
    }

    function test_gas_borrowMultiple_token1Loans_loans() public {
        _multiple(State.Loans, false);
    }

    function test_gas_borrowMultiple_loans_due() public {
        _multiple(State.Due, true);
    }

    function test_gas_borrowMultiple_loans_seasoned() public {
        _multiple(State.Seasoned, true);
    }

    function test_gas_borrowMultiple_loans_moved() public {
        _multiple(State.Moved, true);
    }

    function _amountsDiffer(uint256 n, int24 first) internal pure returns (LoanParams[] memory loans_) {
        loans_ = _loansAt(n, LOAN, first, 3);
        for (uint256 i; i < n; ++i) {
            loans_[i].amountOut = LOAN + uint128(i) * 1e18;
        }
    }

    function test_gas_borrowMultiple_amountsDiffer_loans() public {
        _enterState(State.Loans);
        int24 first = _liquidationTick(true, 20);
        _record("BORROW-10", "token0, 5 loans, one amount", _borrowMultipleGas(true, _loansAt(5, LOAN, first, 3)));
        uint256[5] memory ns = [uint256(2), 5, 9, 16, 32];
        for (uint256 i; i < ns.length; ++i) {
            _record(
                "BORROW-10",
                string.concat("token0, ", vm.toString(ns[i]), " loans, amounts differ"),
                _borrowMultipleGas(true, _amountsDiffer(ns[i], first))
            );
        }
    }

    function _unhintedMultipleGas(uint256 n) internal returns (uint256 gas_) {
        gas_ = _borrowMultipleGas(true, _loansAt(n, LOAN, _capSearchFirst, 3));
    }

    function _hintedMultipleGas(uint256 n) internal returns (uint256 gas_) {
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(n, _capSearchFirst);
        uint256 snap = vm.snapshotState();
        gas_ = _callWithHints(hints, data);
        assertEq(OwnedLoans.ids(pair, address(hintActor)).length, n, "every hinted loan is open");
        vm.revertToState(snap);
    }

    function _mostLoansUnderTheCap(function(uint256) internal returns (uint256) gasOf)
        internal
        returns (uint256 n_, uint256 gas_, uint256 overGas_)
    {
        (uint256 lo, uint256 hi) = (9, 160);
        assertLe(gasOf(lo), TX_GAS_CAP, "9 loans fit under the cap");
        overGas_ = gasOf(hi);
        assertGt(overGas_, TX_GAS_CAP, "160 loans do not fit under the cap");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            uint256 used = gasOf(mid);
            if (used <= TX_GAS_CAP) {
                lo = mid;
            } else {
                (hi, overGas_) = (mid, used);
            }
        }
        (n_, gas_) = (lo, gasOf(lo));
        assertLe(gas_, TX_GAS_CAP, "the most loans fit under the cap");
    }

    function test_gas_borrowMultiple_mostLoansUnderTheTxCap_loans() public {
        _enterState(State.Loans);
        _capSearchFirst = _liquidationTick(true, 20);
        _recordMostLoansUnderTheCap("BORROW-08", _unhintedMultipleGas);
    }

    function _recordMostLoansUnderTheCap(string memory id, function(uint256) internal returns (uint256) gasOf)
        internal
    {
        (uint256 n, uint256 used, uint256 over) = _mostLoansUnderTheCap(gasOf);
        _record(id, "most loans under the cap", used);
        _recordFact(id, "most loans under the cap", "loans", n);
        _record(id, "one loan more, over the cap", over);
        _recordFact(id, "one loan more, over the cap", "loans", n + 1);
    }

    function test_gas_borrowMultipleHinted_mostLoansUnderTheTxCap_loans() public {
        _enterState(State.Loans);
        _capSearchFirst = _midRangeTick(20);
        _recordMostLoansUnderTheCap("BORROW-HINT-11", _hintedMultipleGas);
    }

    function _sameTick(uint256 n, int24 tick) internal pure returns (LoanParams[] memory loans_) {
        loans_ = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            loans_[i] = LoanParams({ amountOut: LOAN, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        }
    }

    function test_gas_borrowMultiple_loanLayout_loans() public {
        uint256 root = vm.snapshotState();
        _enterState(State.Loans);
        int24 first = _liquidationTick(true, 20);
        _record("BORROW-09", "9 loans, 3 per range", _borrowMultipleGas(true, _loansAt(9, LOAN, first, 3)));
        _record("BORROW-09", "9 loans, each in its own range", _borrowMultipleGas(true, _loansAt(9, LOAN, first, 1)));
        _record("BORROW-09", "9 loans on one new tick", _borrowMultipleGas(true, _sameTick(9, first)));
        vm.revertToState(root);
        vm.prank(borrower2);
        pair.borrowTracked(_borrowParams(borrower2, true, LOAN, first));
        _enterState(State.Loans);
        _record(
            "BORROW-09", "9 loans on one tick that already holds a loan", _borrowMultipleGas(true, _sameTick(9, first))
        );
    }

    function test_gas_borrow_throughTheBorrowCallback_empty() public {
        GasBenchBorrowPayer payer = new GasBenchBorrowPayer();
        token1.mint(address(payer), ACTOR_BALANCE);
        BorrowParams memory params = _borrowParams(address(payer), true, LOAN, _liquidationTick(true, 20));
        (uint256 used, bytes memory ret) =
            _measureCall(address(payer), abi.encodeCall(GasBenchBorrowPayer.borrow, (pair, params)));
        _keep(abi.decode(ret, (bytes)));
        assertEq(OwnedLoans.ids(pair, address(payer)).length, 1, "BORROW-04: the loan is open");
        _record("BORROW-04", "token0, collateral paid in the callback", used);
    }

    function _loanFeeZero(State state) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        tokens[1] = PairToken({ pair: pair, isToken0: false });
        factory.setProtocolLoanFeePips(0, tokens);
        _enterState(state);
        _measureBorrow("BORROW-06", "token0, loan fee 0", borrower, true, _liquidationTick(true, 20));
    }

    function test_gas_borrow_loanFeeZero_empty() public {
        _loanFeeZero(State.Empty);
    }

    function test_gas_borrow_loanFeeZero_loans() public {
        _loanFeeZero(State.Loans);
    }

    function test_gas_borrow_mixedDecimals_empty() public {
        _createPair(18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint256 root = vm.snapshotState();
        BorrowParams memory params = _borrowParams(borrower, true, uint128(r0 / 1000), _liquidationTick(true, 20));
        _recordCallAs("BORROW-07", "18/6, token0", borrower, address(pair), _borrowCall(params));
        vm.revertToState(root);
        params = _borrowParams(borrower, false, uint128(r1 / 1000), _liquidationTick(false, 40));
        _recordCallAs("BORROW-07", "18/6, token1", borrower, address(pair), _borrowCall(params));
    }

    function _midRangeTick(int16 offset) internal returns (int24 tick_) {
        tick_ = _liquidationTick(true, offset);
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(tick_, tickGrid);
        while (lower == tick_ || upper == tick_ + 1) {
            tick_ += 1;
            (lower, upper) = Ticks._calcTickRangeBounds(tick_, tickGrid);
        }
    }

    function _hinted(uint256 n, int24 first)
        internal
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_, bytes memory data_)
    {
        (hints_, data_) = _freshBorrow(true, _loansAt(n, LOAN, first, 3));
    }

    function _freshBorrow(bool isToken0, LoanParams[] memory loans)
        internal
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_, bytes memory data_)
    {
        data_ = _borrowData(address(hintActor), isToken0, loans);
        hints_ = _borrowHints(_captureBorrowCtxOf(data_, loans[0].liquidationTick), loans);
    }

    function _freshVsNone(string memory id, string memory variant, bool isToken0, LoanParams[] memory loans) internal {
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _freshBorrow(isToken0, loans);
        _hintedVsUnhinted(id, variant, hints, data);
    }

    function _newTickHinted(State state) internal {
        _enterState(state);
        int24 tick0 = _liquidationTick(true, 20);
        int24 tick1 = _liquidationTick(false, 40);
        uint256 root = vm.snapshotState();
        _freshVsNone("BORROW-HINT-12", "token0, new loan tick", true, _loansAt(1, LOAN, tick0, 1));
        vm.revertToState(root);
        _freshVsNone("BORROW-HINT-12", "token1, new loan tick", false, _loansAt(1, LOAN, tick1, 1));
    }

    function test_gas_borrowHinted_newLoanTick_empty() public {
        _newTickHinted(State.Empty);
    }

    function test_gas_borrowHinted_newLoanTick_loans() public {
        _newTickHinted(State.Loans);
    }

    function test_gas_borrowHinted_newLoanTick_due() public {
        _newTickHinted(State.Due);
    }

    function test_gas_borrowHinted_newLoanTick_seasoned() public {
        _newTickHinted(State.Seasoned);
    }

    function test_gas_borrowHinted_newLoanTick_moved() public {
        _newTickHinted(State.Moved);
    }

    function _existingTickHinted(State state) internal {
        int24 tick = _liquidationTick(true, 20);
        uint256 root = vm.snapshotState();
        vm.prank(seeder);
        pair.borrowTracked(_borrowParams(seeder, true, LOAN, tick));
        _enterState(state);
        _freshVsNone("BORROW-HINT-13", "existing loan tick, other owner", true, _loansAt(1, LOAN, tick, 1));
        vm.revertToState(root);
        vm.prank(address(hintActor));
        pair.borrowTracked(_borrowParams(address(hintActor), true, LOAN, tick));
        _enterState(state);
        _freshVsNone("BORROW-HINT-13", "existing loan tick, same owner", true, _loansAt(1, LOAN, tick, 1));
    }

    function test_gas_borrowHinted_existingLoanTick_empty() public {
        _existingTickHinted(State.Empty);
    }

    function test_gas_borrowHinted_existingLoanTick_loans() public {
        _existingTickHinted(State.Loans);
    }

    function _multipleHinted(State state, bool isToken0) internal {
        _enterState(state);
        int24 first = _liquidationTick(isToken0, 20);
        uint256[5] memory ns = [uint256(2), 3, 9, 16, 32];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            _freshVsNone(
                "BORROW-HINT-14",
                string.concat(isToken0 ? "token0, " : "token1, ", vm.toString(ns[i]), " loans"),
                isToken0,
                _loansUpTo(isToken0, ns[i], LOAN, first, 3)
            );
            vm.revertToState(root);
        }
    }

    function test_gas_borrowMultipleHinted_loans_empty() public {
        _multipleHinted(State.Empty, true);
    }

    function test_gas_borrowMultipleHinted_loans_loans() public {
        _multipleHinted(State.Loans, true);
    }

    function test_gas_borrowMultipleHinted_token1Loans_loans() public {
        _multipleHinted(State.Loans, false);
    }

    function test_gas_borrowMultipleHinted_loans_due() public {
        _multipleHinted(State.Due, true);
    }

    function test_gas_borrowMultipleHinted_loans_seasoned() public {
        _multipleHinted(State.Seasoned, true);
    }

    function test_gas_borrowMultipleHinted_loans_moved() public {
        _multipleHinted(State.Moved, true);
    }

    function test_gas_borrowHinted_throughTheBorrowCallback_empty() public {
        GasBenchHintedBorrowPayer payer = new GasBenchHintedBorrowPayer();
        token1.mint(address(payer), ACTOR_BALANCE);
        hintActor = payer;
        _freshVsNone(
            "BORROW-HINT-15",
            "token0, collateral paid in the callback",
            true,
            _loansAt(1, LOAN, _liquidationTick(true, 20), 1)
        );
        assertEq(OwnedLoans.ids(pair, address(payer)).length, 1, "BORROW-HINT-15: the loan is open");
    }

    function _loanFeeZeroHinted(State state) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        tokens[1] = PairToken({ pair: pair, isToken0: false });
        factory.setProtocolLoanFeePips(0, tokens);
        _enterState(state);
        _freshVsNone("BORROW-HINT-16", "token0, loan fee 0", true, _loansAt(1, LOAN, _liquidationTick(true, 20), 1));
    }

    function test_gas_borrowHinted_loanFeeZero_empty() public {
        _loanFeeZeroHinted(State.Empty);
    }

    function test_gas_borrowHinted_loanFeeZero_loans() public {
        _loanFeeZeroHinted(State.Loans);
    }

    function test_gas_borrowHinted_mixedDecimals_empty() public {
        _createPair(18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint256 root = vm.snapshotState();
        _freshVsNone(
            "BORROW-HINT-17", "18/6, token0", true, _loansAt(1, uint128(r0 / 1000), _liquidationTick(true, 20), 1)
        );
        vm.revertToState(root);
        _freshVsNone(
            "BORROW-HINT-17", "18/6, token1", false, _loansAt(1, uint128(r1 / 1000), _liquidationTick(false, 40), 1)
        );
    }

    function test_gas_borrowMultipleHinted_loanLayout_loans() public {
        uint256 root = vm.snapshotState();
        _enterState(State.Loans);
        int24 first = _liquidationTick(true, 20);
        uint256 entered = vm.snapshotState();
        _freshVsNone("BORROW-HINT-18", "9 loans, 3 per range", true, _loansAt(9, LOAN, first, 3));
        vm.revertToState(entered);
        _freshVsNone("BORROW-HINT-18", "9 loans, each in its own range", true, _loansAt(9, LOAN, first, 1));
        vm.revertToState(entered);
        _freshVsNone("BORROW-HINT-18", "9 loans on one new tick", true, _sameTick(9, first));
        vm.revertToState(root);
        vm.prank(borrower2);
        pair.borrowTracked(_borrowParams(borrower2, true, LOAN, first));
        _enterState(State.Loans);
        _freshVsNone("BORROW-HINT-18", "9 loans on one tick that already holds a loan", true, _sameTick(9, first));
    }

    function test_gas_borrowHinted_freshOrNone_loans() public {
        _enterState(State.Loans);
        int24 tick = _midRangeTick(20);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(1, tick);
        uint256 root = vm.snapshotState();
        _measureBorrow("BORROW-HINT-01", "direct, no actor", borrower, true, tick);
        vm.revertToState(root);
        _hintedVsUnhinted("BORROW-HINT-01", "fresh", hints, data);
    }

    function test_gas_borrowHinted_staleAfterABigMoveOrAMonth_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(1, _midRangeTick(20));
        uint256 root = vm.snapshotState();
        _swap(taker2, false, 400_000e18);
        _hintedVsUnhinted("BORROW-HINT-02", "after a 400k swap the other way", hints, data);
        vm.revertToState(root);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _hintedVsUnhinted("BORROW-HINT-10", "hint taken 30 days earlier", hints, data);
    }

    function test_gas_borrowHinted_staleAfterAFrontRunSwap_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(1, _midRangeTick(20));
        _swap(taker2, true, 50_000e18);
        _hintedVsUnhinted("BORROW-HINT-02", "after a 50k swap", hints, data);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_borrowHinted_staleAfterABorrowMintOrBurn_loans() public {
        _enterState(State.Loans);
        int24 tick = _midRangeTick(20);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(1, tick);
        uint256 root = vm.snapshotState();
        vm.prank(borrower2);
        pair.borrowTracked(_borrowParams(borrower2, true, LOAN, tick));
        _hintedVsUnhinted("BORROW-HINT-03", "after a borrow at the same tick", hints, data);
        vm.revertToState(root);
        (uint256 basis0, uint256 basis1) = pair.previewMintBasis();
        vm.prank(lp2);
        pair.mint(uint128(basis0 / 100), uint128(basis1 / 100), lp2, "");
        _hintedVsUnhinted("BORROW-HINT-03", "after a mint", hints, data);
        vm.revertToState(root);
        vm.prank(lp);
        pair.burn(1000e18, lp);
        _hintedVsUnhinted("BORROW-HINT-03", "after a burn", hints, data);
    }

    function test_gas_borrowHinted_garbageHint_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(1, _midRangeTick(20));
        hints[0].legs = uint256(keccak256("garbage"));
        _hintedVsUnhinted("BORROW-HINT-04", "garbage legs", hints, data);
    }

    function test_gas_borrowHinted_someLoansOnly_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(3, _midRangeTick(20));
        IUniPoolCapacityModelCurve.CapacityHint[] memory two = new IUniPoolCapacityModelCurve.CapacityHint[](2);
        (two[0], two[1]) = (hints[0], hints[1]);
        _hintedVsUnhinted("BORROW-HINT-05", "3 loans, 2 hinted", two, data);
    }

    function _wrongFourthLeg(uint256 legs) internal pure returns (uint256 legs_) {
        legs_ = (legs & ((uint256(1) << 192) - 1)) | (((legs >> 128) & type(uint64).max) << 192);
    }

    function test_gas_borrowHinted_fourthLegFails_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(1, _midRangeTick(20));
        uint256 legs = hints[0].legs;
        hints[0].legs = _wrongFourthLeg(legs);
        assertTrue(hints[0].legs != legs, "BORROW-HINT-06: the fourth leg is wrong");
        _hintedVsUnhinted("BORROW-HINT-06", "legs 1-3 right, 4 wrong", hints, data);
    }

    function test_gas_borrowMultipleHinted_fresh_loans() public {
        _enterState(State.Loans);
        int24 first = _midRangeTick(20);
        uint256[3] memory ns = [uint256(2), 3, 9];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(ns[i], first);
            _hintedVsUnhinted("BORROW-HINT-07", string.concat(vm.toString(ns[i]), " loans"), hints, data);
            vm.revertToState(root);
        }
    }

    function test_gas_borrowMultipleHinted_allStale_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(9, _midRangeTick(20));
        _swap(taker2, true, 50_000e18);
        _hintedVsUnhinted("BORROW-HINT-08", "9 loans, after a 50k swap", hints, data);
    }

    function test_gas_borrowMultipleHinted_worstCase_due() public {
        _enterState(State.Due);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(9, _midRangeTick(20));
        for (uint256 i; i < hints.length; ++i) {
            hints[i].legs = _wrongFourthLeg(hints[i].legs);
        }
        _hintedVsUnhinted("WORST-02", "9 loans, every fourth leg wrong, preamble settles", hints, data);
    }

    function test_gas_borrowMultipleHinted_oneStaleInTheMiddle_loans() public {
        _enterState(State.Loans);
        (IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data) = _hinted(9, _midRangeTick(20));
        hints[4].legs = _wrongFourthLeg(hints[4].legs);
        _hintedVsUnhinted("BORROW-HINT-09", "9 loans, the 5th wrong", hints, data);
    }

    function _borrowAt(
        string memory variant,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        int24 tick,
        uint256 amount
    ) internal returns (uint256 unhinted_, uint256 hinted_) {
        string memory row = _rowName("BORROW-HINT-19", variant);
        bytes memory data = _borrowData(address(hintActor), true, _loansAt(1, uint128(amount), tick, 1));
        (unhinted_, hinted_) = _unhintedThenHinted(row, hints, data);
        assertEq(OwnedLoans.ids(pair, address(hintActor)).length, 1, string.concat(row, ": the loan is open"));
    }

    function _borrowAtTheMax(uint24 tier, int16 span, string memory grid) internal {
        _onTier(tier);
        if (_capacityHintsRefused()) vm.skip(true);
        int24 tick = _midRangeTick(20 * span);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
            _borrowHints(_captureBorrowCtx(true, tick), _loansAt(1, LOAN, tick, 1));
        (uint256 exact, uint256 certified) = _borrowMaxes(tick, true, hints[0].legs);
        string memory variant = string.concat("token0, ", grid, " grid, at the ");
        _logCertifiedShare(string.concat("BORROW-HINT-19 ", variant, "Max"), exact, certified);
        uint256 root = vm.snapshotState();
        (uint256 unhinted, uint256 hinted) = _borrowAt(string.concat(variant, "exact Max"), hints, tick, exact);
        _record("BORROW-HINT-19", string.concat(variant, "exact Max/unhinted"), unhinted);
        _record("BORROW-HINT-19", string.concat(variant, "exact Max/hinted"), hinted);
        vm.revertToState(root);
        (, hinted) = _borrowAt(string.concat(variant, "certified Max"), hints, tick, certified);
        _record("BORROW-HINT-19", string.concat(variant, "certified Max/hinted"), hinted);
    }

    function test_gas_borrowHinted_atTheMaxOnePercentGrid_empty() public {
        _borrowAtTheMax(OnePercentGrid.TIER, 1, "1 %");
    }

    function test_gas_borrowHinted_atTheMaxBasisPointGrid_empty() public {
        _borrowAtTheMax(BASIS_POINT_TIER, 10, "1 bp");
    }

    function test_gas_borrowHinted_atTheMaxFinestGrid_empty() public {
        _borrowAtTheMax(FINEST_TIER, 50, "0.17 bp");
    }
}

contract BorrowGasBenchCurvesTest is GasBenchCurves {
    uint128 internal constant LOAN = 1000e18;

    function _curveLoanTwin(string memory id, string memory variant, bool isToken0, LoanParams[] memory loans)
        internal
    {
        uint256 root = vm.snapshotState();
        bytes memory data = _borrowData(address(hintActor), isToken0, loans);
        if (_unhintedGoesThrough(id, variant, data)) {
            _hintedVsUnhinted(
                id, variant, _borrowHints(_captureBorrowCtxOf(data, loans[0].liquidationTick), loans), data
            );
        }
        vm.revertToState(root);
    }

    function _curveLoans() internal {
        int24 tick0 = _liquidationTick(true, CURVE_LOAN_OFFSET);
        int24 tick1 = _liquidationTick(false, CURVE_LOAN_OFFSET);
        _curveLoanTwin(
            "BORROW-HINT-12", string.concat("token0, new loan tick, ", CURVE_LOAN_AT), true, _loansAt(1, LOAN, tick0, 1)
        );
        _curveLoanTwin(
            "BORROW-HINT-12",
            string.concat("token1, new loan tick, ", CURVE_LOAN_AT),
            false,
            _loansAt(1, LOAN, tick1, 1)
        );
        _curveLoanTwin(
            "BORROW-HINT-14", string.concat("token0, 9 loans from ", CURVE_LOAN_AT), true, _loansAt(9, LOAN, tick0, 3)
        );
    }

    function test_gas_borrowHinted_onEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _curveLoans);
    }
}

abstract contract BorrowGasBenchGridRows is GasBenchGrids {
    uint128 internal constant LOAN = 1000e18;

    function _gridLoanTwin(string memory id, string memory variant, uint256 n) internal {
        string memory at = _at(variant);
        (LoanParams[] memory loans, bool fits) = _sizedLoans(true, n, LOAN, CURVE_LOAN_OFFSET);
        if (!fits) {
            _recordSkip(id, string.concat(at, "/unhinted"), "no borrow room for loans of the minimum size");
            _recordSkip(id, string.concat(at, "/hinted"), "no borrow room for loans of the minimum size");
            return;
        }
        uint256 root = vm.snapshotState();
        bytes memory data = _borrowData(address(hintActor), true, loans);
        if (_unhintedGoesThrough(id, at, data)) {
            _hintedVsUnhinted(id, at, _borrowHints(_captureBorrowCtxOf(data, loans[0].liquidationTick), loans), data);
        }
        vm.revertToState(root);
    }

    function _gridLoans() internal {
        _gridLoanTwin("BORROW-HINT-12", string.concat("token0, new loan tick, ", CURVE_LOAN_AT), 1);
        _gridLoanTwin("BORROW-HINT-14", string.concat("token0, 9 loans from ", CURVE_LOAN_AT), 9);
    }
}

contract BorrowGasBenchGridsTest is BorrowGasBenchGridRows {
    function test_gas_borrowHinted_onEveryCurveOnTheFinestGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FINEST_TIER, _gridLoans);
    }

    function test_gas_borrowHinted_onEveryCurveOnTheOneBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), BASIS_POINT_TIER, _gridLoans);
    }

    function test_gas_borrowHinted_onEveryCurveOnTheFiveBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FIVE_BASIS_POINTS_TIER, _gridLoans);
    }

    function test_gas_borrowHinted_onEveryCurveOnTheTenBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), TEN_BASIS_POINTS_TIER, _gridLoans);
    }

    function test_gas_borrowHinted_onEveryCurveOnTheThirtyBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), THIRTY_BASIS_POINTS_TIER, _gridLoans);
    }
}

contract BorrowGasBenchFeesTest is BorrowGasBenchGridRows, GasBenchFees {
    function test_gas_borrowHinted_staticFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.staticFee()), CurvePresets.every(), OnePercentGrid.TIER, _gridLoans);
    }

    function test_gas_borrowHinted_dynamicFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicFee()), CurvePresets.every(), OnePercentGrid.TIER, _gridLoans);
    }

    function test_gas_borrowHinted_surchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.surcharged()), CurvePresets.every(), OnePercentGrid.TIER, _gridLoans);
    }

    function test_gas_borrowHinted_dynamicFeeAndSurchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicSurcharged()), CurvePresets.every(), OnePercentGrid.TIER, _gridLoans);
    }

    function test_gas_borrowHinted_feeTypesOnTheFinestGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), FINEST_TIER, _gridLoans);
    }

    function test_gas_borrowHinted_feeTypesOnTheConcentratedCurvesOnTheOneBpGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultAndTheConcentratedCurves(), BASIS_POINT_TIER, _gridLoans);
    }
}
