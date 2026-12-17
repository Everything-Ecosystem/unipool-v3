// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { Action, BorrowMultipleParams, BorrowParams, Delegation, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "../../src/libraries/UniPoolPairLoanBatch.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLendCollateralsTest is UniPoolPairFillFixture, BackingSurplusOracle {
    uint256 internal constant SIGNER_PK = 0x1E7D5;
    uint128 internal constant LOAN0 = 4000e18;
    uint128 internal constant LOAN1 = 2000e18;
    uint256 internal constant BOOK = 28;

    uint8 internal constant LEND = uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL);
    uint8 internal constant UNLEND = uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL);
    uint8 internal constant LEND_ALL = uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS);
    uint8 internal constant UNLEND_ALL = uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERALS);

    address internal signer;
    address internal executor = address(0x5EED);

    struct Run {
        bool ok;
        bytes ret;
        bytes32 state;
        uint256 writes;
        bytes32 events;
        uint256 logs;
    }

    struct Book {
        LoanId[] ids;
        address[] owners;
    }

    function setUp() public override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);
        vm.startPrank(address(factory));
        pair.setLendFactor(true, 10_000);
        pair.setLendFactor(false, 10_000);
        vm.stopPrank();
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _views() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _openToken0Loan(address who, uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 m0 = _views().getInterestMultiplier0();
        uint256 yieldAcc = _views().previewYieldAccumulator(true);
        int24 currentTick = _views().calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + _views().getTickBuffer() + tickOffset;
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _openLoan(address who, bool borrowsToken0, int16 tickOffset) internal returns (LoanId loanId_) {
        if (borrowsToken0) loanId_ = _openToken0Loan(who, LOAN0, tickOffset);
        else (loanId_,) = _openToken1Loan(who, LOAN1, tickOffset, false);
    }

    function _openBook(uint256 seed, uint256 count, uint256 foreignOneIn, uint256 lentOneIn)
        internal
        returns (Book memory b_)
    {
        b_.ids = new LoanId[](count);
        b_.owners = new address[](count);
        for (uint256 i; i < count; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, "loan", i)));
            address who = r % foreignOneIn == 0 ? borrower : signer;
            b_.ids[i] = _openLoan(who, (r >> 8) % 2 == 0, int16(int256(2 + (r >> 16) % 10)));
            b_.owners[i] = who;
            if ((r >> 32) % lentOneIn == 0) {
                vm.prank(who);
                pair.lendCollateral(b_.ids[i]);
            }
        }
    }

    function _signersLoans(Book memory b, bool lent, uint256 max) internal view returns (LoanId[] memory ids_) {
        ids_ = new LoanId[](b.ids.length);
        uint256 n;
        for (uint256 i; i < b.ids.length && n < max; ++i) {
            if (b.owners[i] != signer || !_views().getIsLoanActive(b.ids[i])) continue;
            if (_views().getLoan(b.ids[i]).isLent != lent) continue;
            ids_[n++] = b.ids[i];
        }
        assembly ("memory-safe") {
            mstore(ids_, n)
        }
    }

    function _first(LoanId[] memory ids, uint256 n) internal pure returns (LoanId[] memory kept_) {
        kept_ = new LoanId[](n);
        for (uint256 i; i < n; ++i) {
            kept_[i] = ids[i];
        }
    }

    function _withAt(LoanId[] memory ids, uint256 at, LoanId extra) internal pure returns (LoanId[] memory out_) {
        out_ = new LoanId[](ids.length + 1);
        uint256 k;
        for (uint256 i; i < out_.length; ++i) {
            out_[i] = i == at ? extra : ids[k++];
        }
    }

    function _singles(LoanId[] memory ids, bool lend) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            actions_[i] = Action({ kind: lend ? LEND : UNLEND, data: abi.encode(ids[i]) });
        }
    }

    function _batch(LoanId[] memory ids, bool lend) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = Action({ kind: lend ? LEND_ALL : UNLEND_ALL, data: abi.encode(ids) });
    }

    function _delegation(Action[] memory actions, address exec, uint256 nonce)
        internal
        view
        returns (Delegation memory d_)
    {
        d_ = Delegation({
            actions: actions,
            executor: exec,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
    }

    function _sign(Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _views().hashDelegation(signer, d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _netWrites(Vm.AccountAccess[] memory accesses) internal pure returns (bytes32 h_, uint256 n_) {
        uint256 cap;
        for (uint256 i; i < accesses.length; ++i) {
            cap += accesses[i].storageAccesses.length;
        }
        address[] memory accounts = new address[](cap);
        bytes32[] memory slots = new bytes32[](cap);
        bytes32[] memory initial = new bytes32[](cap);
        bytes32[] memory last = new bytes32[](cap);
        uint256 n;
        for (uint256 i; i < accesses.length; ++i) {
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                Vm.StorageAccess memory a = accesses[i].storageAccesses[j];
                if (!a.isWrite || a.reverted) continue;
                uint256 k;
                while (k < n && (accounts[k] != a.account || slots[k] != a.slot)) {
                    ++k;
                }
                if (k == n) {
                    accounts[n] = a.account;
                    slots[n] = a.slot;
                    initial[n] = a.previousValue;
                    ++n;
                }
                last[k] = a.newValue;
            }
        }
        uint256 sum;
        for (uint256 k; k < n; ++k) {
            if (initial[k] == last[k]) continue;
            unchecked {
                sum += uint256(keccak256(abi.encode(accounts[k], slots[k], initial[k], last[k])));
            }
            ++n_;
        }
        h_ = bytes32(sum);
    }

    function _logs(Vm.Log[] memory logs) internal pure returns (bytes32 h_) {
        for (uint256 i; i < logs.length; ++i) {
            h_ = keccak256(abi.encode(h_, logs[i].emitter, logs[i].topics, logs[i].data));
        }
    }

    function _run(Action[] memory actions, bool signed) internal returns (Run memory r_) {
        Delegation memory d = _delegation(actions, signed ? executor : address(0), 7);
        bytes memory sig = signed ? _sign(d) : bytes("");
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(signed ? executor : signer);
        (r_.ok, r_.ret) = address(pair)
            .call(abi.encodeCall(IUniPoolPairCore.executeFor, (signer, d, sig, LoanBook.batchesFor(address(pair), d))));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (r_.ok) LoanBook.keepAll(address(pair), abi.decode(r_.ret, (bytes[])));
        (r_.state, r_.writes) = _netWrites(accesses);
        r_.events = _logs(logs);
        r_.logs = logs.length;
    }

    function _assertBatchEqualsActions(LoanId[] memory ids, bool lend, bool signed) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        Run memory batch = _run(_batch(ids, lend), signed);
        if (batch.ok) {
            assertGe(batch.writes, ids.length, "every loan record moved");
            assertGe(batch.logs, 3 * ids.length, "every loan logged its toggle, its tick and its sync");
            _check("after the collateral batch");
        }
        vm.revertToState(snapshot);
        Run memory singles = _run(_singles(ids, lend), signed);
        assertEq(batch.ok, singles.ok, "the batch lands exactly when its actions do");
        assertEq(batch.ret, singles.ret, "the same revert, from the same loan");
        assertEq(batch.writes, singles.writes, "the same number of storage slots changed");
        assertEq(batch.state, singles.state, "the same storage, every account and slot");
        assertEq(batch.logs, singles.logs, "the same number of logs");
        assertEq(batch.events, singles.events, "the same logs, Sync included, in the same order");
        vm.revertToState(snapshot);
        if (batch.ok) _run(_batch(ids, lend), signed);
        ok_ = batch.ok;
    }

    function _nextBlock(uint256 elapsed) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + elapsed);
    }

    function test_lendCollaterals_nineLoansOnBothSidesEqualTheirActionsAfterADay() public {
        Book memory b = _openBook(1, BOOK, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _first(_signersLoans(b, false, BOOK), 9);
        _nextBlock(1 days);
        assertTrue(_assertBatchEqualsActions(ids, true, false));
        for (uint256 i; i < ids.length; ++i) {
            assertTrue(_views().getLoan(ids[i]).isLent, "every loan is lent");
        }
        _check("after nine lends");
    }

    function test_lendCollaterals_twentyLoansThroughASignedDelegationEqualTheirActions() public {
        Book memory b = _openBook(2, BOOK, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _first(_signersLoans(b, false, BOOK), 20);
        _nextBlock(3 days);
        assertTrue(_assertBatchEqualsActions(ids, true, true));
    }

    function test_lendCollaterals_oneLoanEqualsItsAction() public {
        Book memory b = _openBook(3, 4, type(uint256).max, type(uint256).max);
        _nextBlock(1 hours);
        assertTrue(_assertBatchEqualsActions(_first(_signersLoans(b, false, 4), 1), true, false));
    }

    function test_lendCollaterals_inTheBlockOfTheLastAccrualEqualsTheActions() public {
        Book memory b = _openBook(4, 12, type(uint256).max, type(uint256).max);
        _nextBlock(2 days);
        pair.updateState();
        assertTrue(_assertBatchEqualsActions(_signersLoans(b, false, 12), true, false));
    }

    function test_lendCollaterals_whenTheFirstPreambleLiquidatesEqualsTheActions() public {
        (LoanId doomed,) = _openToken1Loan(borrower, 5000e18, 6, false);
        LoanId[] memory ids = new LoanId[](4);
        for (uint256 i; i < ids.length; ++i) {
            ids[i] = _openToken0Loan(signer, LOAN0, int16(int256(3 + i)));
        }
        _nextBlock(30 days);
        _crashToken0In(2_800_000e18);
        _nextBlock(1 days);
        assertTrue(_views().getIsLoanActive(doomed), "the token1 loan is still open before the batch");
        assertTrue(_assertBatchEqualsActions(ids, true, false));
        assertFalse(_views().getIsLoanActive(doomed), "the batch's preamble liquidated it");
        assertEq(_views().getInterestMultiplier1(), RAY, "the reset the later toggles forced has landed");
    }

    function test_lendCollaterals_sharedTicksAndForeignLoansAroundEqualTheActions() public {
        Book memory b = _openBook(5, BOOK, 3, 5);
        _nextBlock(12 hours);
        assertTrue(_assertBatchEqualsActions(_signersLoans(b, false, 20), true, false));
    }

    function test_lendCollaterals_someoneElsesLoanRevertsAsItsAction() public {
        Book memory b = _openBook(6, 10, type(uint256).max, type(uint256).max);
        (LoanId foreign,) = _openToken1Loan(borrower, LOAN1, 5, false);
        LoanId[] memory ids = _withAt(_first(_signersLoans(b, false, 10), 6), 3, foreign);
        _nextBlock(1 days);
        assertFalse(_assertBatchEqualsActions(ids, true, false));
        assertFalse(_views().getLoan(ids[0]).isLent, "the loans before it rolled back");
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNotLoanOwner.selector);
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
    }

    function test_lendCollaterals_aDuplicatedLoanRevertsAsItsSecondAction() public {
        Book memory b = _openBook(7, 8, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _first(_signersLoans(b, false, 8), 5);
        ids = _withAt(ids, 4, ids[1]);
        _nextBlock(1 days);
        assertFalse(_assertBatchEqualsActions(ids, true, true));
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector);
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
    }

    function test_lendCollaterals_anAlreadyLentLoanRevertsAsItsAction() public {
        Book memory b = _openBook(8, 8, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _first(_signersLoans(b, false, 8), 5);
        vm.prank(signer);
        pair.lendCollateral(ids[2]);
        _nextBlock(1 days);
        assertFalse(_assertBatchEqualsActions(ids, true, false));
    }

    function test_lendCollaterals_aNeverOpenedLoanRevertsAsItsAction() public {
        Book memory b = _openBook(9, 6, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _withAt(_first(_signersLoans(b, false, 6), 4), 2, LoanId.wrap(type(uint64).max));
        assertFalse(_assertBatchEqualsActions(ids, true, false));
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
    }

    function test_lendCollaterals_aLoanItsPreambleLiquidatesRevertsAsItsAction() public {
        LoanId[] memory ids = new LoanId[](3);
        ids[0] = _openToken0Loan(signer, LOAN0, 4);
        (ids[1],) = _openToken1Loan(signer, 5000e18, 6, false);
        ids[2] = _openToken0Loan(signer, LOAN0, 5);
        _nextBlock(30 days);
        _crashToken0In(2_800_000e18);
        _nextBlock(1 days);
        assertTrue(_views().getIsLoanActive(ids[1]), "live until the batch's preamble");
        assertFalse(_assertBatchEqualsActions(ids, true, false));
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
    }

    function test_lendCollaterals_aFullBudgetMidBatchRevertsAsItsAction() public {
        LoanId[] memory ids = new LoanId[](6);
        for (uint256 i; i < ids.length; ++i) {
            (ids[i],) = _openToken1Loan(signer, LOAN1, int16(int256(3 + i)), false);
        }
        uint256 room = _views().getLoan(ids[3]).collateral / 2;
        for (uint256 i; i < 3; ++i) {
            room += _views().getLoan(ids[i]).collateral;
        }
        uint256 factor = room * 10_000 / pair.ledger0().pricingReserve + 1;
        vm.prank(address(factory));
        pair.setLendFactor(true, uint32(factor));
        _nextBlock(1 days);
        assertFalse(_assertBatchEqualsActions(ids, true, false));
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
        assertTrue(_assertBatchEqualsActions(_first(ids, 3), true, false));
    }

    function test_lendCollaterals_pausedLendingRevertsAsTheActions() public {
        Book memory b = _openBook(10, 6, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _signersLoans(b, false, 6);
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_LEND_COLLATERAL, true);
        assertFalse(_assertBatchEqualsActions(ids, true, false));
        vm.prank(signer);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_LEND_COLLATERAL)
        );
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
        vm.startPrank(address(factory));
        pair.setPaused(Constants.PAUSE_LEND_COLLATERAL, false);
        pair.setPaused(Constants.PAUSE_EXECUTE_FOR, true);
        vm.stopPrank();
        vm.prank(signer);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_EXECUTE_FOR)
        );
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
    }

    function test_lendCollaterals_theUnlendBitLeavesTheLendBatchOpen() public {
        Book memory b = _openBook(11, 6, type(uint256).max, type(uint256).max);
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_UNLEND_COLLATERAL, true);
        assertTrue(_assertBatchEqualsActions(_signersLoans(b, false, 6), true, false));
    }

    function test_lendCollaterals_revertsOnAnEmptyBatch() public {
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.executeFor(signer, _delegation(_batch(new LoanId[](0), true), address(0), 0), "");
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.executeFor(signer, _delegation(_batch(new LoanId[](0), false), address(0), 0), "");
    }

    function test_lendCollaterals_aStrangerCannotRunItWithoutTheSignature() public {
        Book memory b = _openBook(12, 4, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _signersLoans(b, false, 4);
        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(signer, _delegation(_batch(ids, true), address(0), 0), "");
        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNotLoanOwner.selector);
        pair.executeFor(executor, _delegation(_batch(ids, true), address(0), 0), "");
    }

    function test_lendCollaterals_anUnpinnedSignedBatchRunsForItsSigner() public {
        Book memory b = _openBook(13, 4, type(uint256).max, type(uint256).max);
        LoanId[] memory ids = _signersLoans(b, false, 4);
        Delegation memory d = _delegation(_batch(ids, true), address(0), 9);
        bytes memory sig = _sign(d);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        for (uint256 i; i < ids.length; ++i) {
            assertTrue(_views().getLoan(ids[i]).isLent, "lent for the signer");
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollaterals_nineGrownLoansEqualTheirActions() public {
        Book memory b = _openBook(14, BOOK, type(uint256).max, 1);
        LoanId[] memory ids = _first(_signersLoans(b, true, BOOK), 9);
        _nextBlock(20 days);
        assertTrue(_assertBatchEqualsActions(ids, false, false));
        for (uint256 i; i < ids.length; ++i) {
            assertFalse(_views().getLoan(ids[i]).isLent, "every loan is back in custody");
        }
        _check("after nine unlends");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollaterals_twentyLoansThroughASignedDelegationEqualTheirActions() public {
        Book memory b = _openBook(15, BOOK, type(uint256).max, 1);
        LoanId[] memory ids = _first(_signersLoans(b, true, BOOK), 20);
        _nextBlock(7 days);
        assertTrue(_assertBatchEqualsActions(ids, false, true));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollaterals_whenTheFirstPreambleLiquidatesEqualsTheActions() public {
        (LoanId doomed,) = _openToken1Loan(borrower, 5000e18, 6, true);
        LoanId[] memory ids = new LoanId[](4);
        for (uint256 i; i < ids.length; ++i) {
            ids[i] = _openToken0Loan(signer, LOAN0, int16(int256(3 + i)));
            vm.prank(signer);
            pair.lendCollateral(ids[i]);
        }
        _nextBlock(30 days);
        _crashToken0In(2_800_000e18);
        _nextBlock(1 days);
        assertTrue(_assertBatchEqualsActions(ids, false, false));
        assertFalse(_views().getIsLoanActive(doomed), "the batch's preamble liquidated it");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollaterals_aNonLentLoanRevertsAsItsAction() public {
        Book memory b = _openBook(16, 8, type(uint256).max, 1);
        LoanId[] memory ids = _first(_signersLoans(b, true, 8), 5);
        vm.prank(signer);
        pair.unlendCollateral(ids[3]);
        _nextBlock(1 days);
        assertFalse(_assertBatchEqualsActions(ids, false, false));
    }

    function test_unlendCollaterals_pausedUnlendingRevertsAsTheActions() public {
        Book memory b = _openBook(17, 6, type(uint256).max, 1);
        LoanId[] memory ids = _signersLoans(b, true, 6);
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_UNLEND_COLLATERAL, true);
        assertFalse(_assertBatchEqualsActions(ids, false, false));
        vm.prank(signer);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_UNLEND_COLLATERAL)
        );
        pair.executeFor(signer, _delegation(_batch(ids, false), address(0), 0), "");
    }

    function _openNineRecords(address who) internal returns (LoanId[] memory ids_) {
        ids_ = new LoanId[](9);
        for (uint256 i; i < ids_.length; ++i) {
            ids_[i] = _openToken0Loan(who, LOAN0, int16(int256(2 + i)));
        }
    }

    function _openRecordOfNine(address who) internal returns (LoanId[] memory ids_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 m0 = _views().getInterestMultiplier0();
        uint256 yieldAcc = _views().previewYieldAccumulator(true);
        int24 liqTick = _views().calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true) + _views().getTickBuffer() + 2;
        LoanParams[] memory loans = new LoanParams[](9);
        for (uint256 i; i < loans.length; ++i) {
            loans[i] = LoanParams({
                amountOut: LOAN0, liquidationTick: liqTick + int24(int256(i)), maxCollateralIn: type(uint128).max
            });
        }
        token1.mint(who, 50_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (ids_,) = pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: who, to: who, callbackData: "" })
        );
        vm.stopPrank();
    }

    function _lendAll(LoanId[] memory ids) internal {
        for (uint256 i; i < ids.length; ++i) {
            vm.prank(signer);
            pair.lendCollateral(ids[i]);
        }
    }

    function _runDoors(LoanId[] memory ids, bool lend) internal returns (Run memory r_) {
        bytes[] memory held = LoanBook.batchesFor(address(pair), _delegation(_singles(ids, lend), address(0), 0));
        vm.recordLogs();
        vm.startStateDiffRecording();
        r_.ok = true;
        for (uint256 i; i < ids.length && r_.ok; ++i) {
            uint256 found = LoanBatch._find(held, ids[i]);
            bytes memory detail = found < held.length ? held[found] : bytes("");
            bytes memory data = lend
                ? abi.encodeCall(IUniPoolPairCore.lendCollateral, (ids[i], detail))
                : abi.encodeCall(IUniPoolPairCore.unlendCollateral, (ids[i], detail));
            vm.prank(signer);
            (r_.ok, r_.ret) = address(pair).call(data);
            if (r_.ok && found < held.length) held[found] = abi.decode(r_.ret, (bytes));
        }
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (r_.ok) LoanBook.keepAll(address(pair), held);
        (r_.state, r_.writes) = _netWrites(accesses);
        r_.events = _logs(logs);
        r_.logs = logs.length;
    }

    function _assertActionsEqualDoors(LoanId[] memory ids, bool lend) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        Run memory doors = _runDoors(ids, lend);
        vm.revertToState(snapshot);
        Run memory actions = _run(_singles(ids, lend), false);
        assertEq(actions.ok, doors.ok, "the actions land exactly when their doors do");
        if (!actions.ok) assertEq(actions.ret, doors.ret, "the same revert, from the same loan");
        assertEq(actions.writes, doors.writes, "the same number of storage slots changed");
        assertEq(actions.state, doors.state, "the same storage, every account and slot");
        assertEq(actions.logs, doors.logs, "the same number of logs");
        assertEq(actions.events, doors.events, "the same logs, Sync included, in the same order");
        ok_ = actions.ok;
    }

    function _assertLent(LoanId[] memory ids, bool lent) internal view {
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_views().getLoan(ids[i]).isLent, lent, "every loan toggled");
        }
    }

    function test_lendActions_nineOwnRecordsEqualTheirDoors() public {
        LoanId[] memory ids = _openNineRecords(signer);
        _nextBlock(1 days);
        assertTrue(_assertActionsEqualDoors(ids, true));
        _assertLent(ids, true);
        _check("after nine lends of nine records");
    }

    function test_lendActions_nineLoansOfOneRecordEqualTheirDoors() public {
        LoanId[] memory ids = _openRecordOfNine(signer);
        _nextBlock(1 days);
        assertTrue(_assertActionsEqualDoors(ids, true));
        _assertLent(ids, true);
        _check("after nine lends of one record");
    }

    function test_unlendActions_nineOwnRecordsEqualTheirDoors() public {
        LoanId[] memory ids = _openNineRecords(signer);
        _lendAll(ids);
        _nextBlock(20 days);
        assertTrue(_assertActionsEqualDoors(ids, false));
        _assertLent(ids, false);
        _check("after nine unlends of nine records");
    }

    function test_unlendActions_nineLoansOfOneRecordEqualTheirDoors() public {
        LoanId[] memory ids = _openRecordOfNine(signer);
        _lendAll(ids);
        _nextBlock(20 days);
        assertTrue(_assertActionsEqualDoors(ids, false));
        _assertLent(ids, false);
        _check("after nine unlends of one record");
    }

    function test_lendActions_nineLoansOfOneRecordEqualTheirBatchAction() public {
        LoanId[] memory ids = _openRecordOfNine(signer);
        _nextBlock(1 days);
        assertTrue(_assertBatchEqualsActions(ids, true, false));
    }

    function test_unlendActions_nineLoansOfOneRecordEqualTheirBatchAction() public {
        LoanId[] memory ids = _openRecordOfNine(signer);
        _lendAll(ids);
        _nextBlock(20 days);
        assertTrue(_assertBatchEqualsActions(ids, false, true));
    }

    function test_lendAction_withoutItsDetailRevertsAsAnAbsentLoan() public {
        LoanId[] memory ids = _openNineRecords(signer);
        _nextBlock(1 days);
        Delegation memory d = _delegation(_singles(ids, true), address(0), 0);
        bytes[] memory batches = LoanBook.batchesFor(address(pair), d);
        uint256 dropped = LoanBatch._find(batches, ids[5]);
        bytes[] memory missing = new bytes[](batches.length - 1);
        uint256 k;
        for (uint256 i; i < batches.length; ++i) {
            if (i != dropped) missing[k++] = batches[i];
        }
        vm.prank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.executeFor(signer, d, "", missing);
    }

    function testFuzz_lendCollaterals_equalsTheSameActionsInOneExecuteFor(uint256 seed) public {
        Book memory b = _openBook(seed, BOOK, 2 + seed % 5, 3 + (seed >> 8) % 6);
        uint256 r = uint256(keccak256(abi.encode(seed, "batch")));
        if (r % 4 == 0) _crashToken0In(uint128(500_000e18 + (r >> 8) % 2_300_000e18));
        _nextBlock((r >> 40) % 30 days);
        if ((r >> 72) % 5 == 0) pair.updateState();
        LoanId[] memory ids = _signersLoans(b, false, 1 + (r >> 80) % 20);
        if (ids.length == 0) return;
        uint256 fault = (r >> 96) % 10;
        if (fault == 1) ids = _withAt(ids, (r >> 104) % (ids.length + 1), b.ids[(r >> 112) % b.ids.length]);
        if (fault == 2) ids = _withAt(ids, (r >> 104) % (ids.length + 1), ids[(r >> 112) % ids.length]);
        _assertBatchEqualsActions(ids, true, (r >> 120) % 2 == 0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_unlendCollaterals_equalsTheSameActionsInOneExecuteFor(uint256 seed) public {
        Book memory b = _openBook(seed, BOOK, 2 + seed % 5, 1 + (seed >> 8) % 2);
        uint256 r = uint256(keccak256(abi.encode(seed, "batch")));
        if (r % 4 == 0) _crashToken0In(uint128(500_000e18 + (r >> 8) % 2_300_000e18));
        _nextBlock((r >> 40) % 30 days);
        if ((r >> 72) % 5 == 0) pair.updateState();
        LoanId[] memory ids = _signersLoans(b, true, 1 + (r >> 80) % 20);
        if (ids.length == 0) return;
        uint256 fault = (r >> 96) % 10;
        if (fault == 1) ids = _withAt(ids, (r >> 104) % (ids.length + 1), b.ids[(r >> 112) % b.ids.length]);
        if (fault == 2) ids = _withAt(ids, (r >> 104) % (ids.length + 1), ids[(r >> 112) % ids.length]);
        _assertBatchEqualsActions(ids, false, (r >> 120) % 2 == 0);
    }
}
