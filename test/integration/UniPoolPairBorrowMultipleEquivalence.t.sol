// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { BorrowMultipleParams, BorrowParams, LoanId, LoanInfo, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../../src/interfaces/IUniPoolPairLoanTransferCallback.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairBorrowMultipleFixture } from "./UniPoolPairBorrowMultipleFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairFlashBatchBorrower is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;
    LoanId[] internal booked;

    constructor(IUniPoolPair target, IERC20 tokenA, IERC20 tokenB) {
        PAIR = target;
        tokenA.approve(address(target), type(uint256).max);
        tokenB.approve(address(target), type(uint256).max);
    }

    function borrowDirect(BorrowMultipleParams calldata params) external {
        (LoanId[] memory ids,) = PAIR.borrowTracked(params);
        _book(ids);
    }

    function borrowInsideFlash(address flashToken, uint256 flashAmount, BorrowMultipleParams calldata params) external {
        PAIR.flashLoan(flashToken, flashAmount, abi.encode(params));
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata data) external {
        (LoanId[] memory ids,) = PAIR.borrowTracked(abi.decode(data, (BorrowMultipleParams)));
        _book(ids);
    }

    function bookedLoans() external view returns (LoanId[] memory ids_) {
        ids_ = booked;
    }

    function _book(LoanId[] memory ids) internal {
        for (uint256 i; i < ids.length; ++i) {
            booked.push(ids[i]);
        }
    }
}

contract UniPoolPairBatchCollateralPayer is IUniPoolPairBorrowCallback {
    IUniPoolPair internal immutable PAIR;
    uint256[] internal paidCollateral;
    uint256[] internal paidFees;
    uint256[2][] internal feePotsSeen;

    constructor(IUniPoolPair target) {
        PAIR = target;
    }

    function borrowOne(BorrowParams calldata params) external returns (LoanId loanId_) {
        (loanId_,) = PAIR.borrowTracked(params);
    }

    function borrowMany(BorrowMultipleParams calldata params) external returns (LoanId[] memory loanIds_) {
        (loanIds_,) = PAIR.borrowTracked(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        paidCollateral.push(amount);
        paidFees.push(loanFee);
        (uint256 pot0, uint256 pot1) = PAIR.getAccumulatedProtocolFees();
        feePotsSeen.push([pot0, pot1]);
        token.transfer(to, amount);
        token.transfer(feeTo, loanFee);
    }

    function payments() external view returns (uint256[] memory collateral_, uint256[] memory fees_) {
        (collateral_, fees_) = (paidCollateral, paidFees);
    }

    function feePots() external view returns (uint256[2][] memory seen_) {
        seen_ = feePotsSeen;
    }

    function supportsInterface(bytes4 id) external pure returns (bool supported_) {
        supported_ = id == type(IUniPoolPairBorrowCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairLoanOwnerRecorder is IUniPoolPairLoanTransferCallback, IERC165 {
    LoanId[] internal singleNotices;
    LoanId[] internal batchNotices;
    uint256 public batchCalls;
    bool public sawPreviousOwner;

    function uniPoolPairLoanTransferCallback(LoanId loanId, address from) external {
        if (from != address(0)) sawPreviousOwner = true;
        singleNotices.push(loanId);
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata loanIds, address from) external {
        if (from != address(0)) sawPreviousOwner = true;
        ++batchCalls;
        for (uint256 i; i < loanIds.length; ++i) {
            batchNotices.push(loanIds[i]);
        }
    }

    function notices() external view returns (LoanId[] memory single_, LoanId[] memory batch_) {
        (single_, batch_) = (singleNotices, batchNotices);
    }

    function supportsInterface(bytes4 id) external pure returns (bool supported_) {
        supported_ = id == type(IUniPoolPairLoanTransferCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairBorrowMultipleEquivalenceTest is UniPoolPairBorrowMultipleFixture {
    function test_borrowMultiple_admitsTheLadderSingleLoansReachAtRaisedCaps() public {
        _fundAlice();
        pair.updateState();
        (, uint256 r1) = _v().getReserves();
        uint256 total = _batchAdmitsLadder(false, 120);
        assertGt(total, r1 * 8 / 10, "arrangement: the ladder stops short of the reserve cap");
    }

    function test_borrowMultiple_admitsTheLadderSingleLoansReachWithLentEscrow() public {
        _fundAlice();
        _prepare(
            Knobs({
                isToken0: false,
                n: 1,
                feePips: 100,
                lend: 700_000e18,
                defaultCaps: false,
                warpDays: 0,
                sameTick: false,
                seed: 0
            })
        );
        (, uint256 r1) = _v().getReserves();
        uint256 total = _batchAdmitsLadder(false, 120);
        assertGt(total, r1, "arrangement: the ladder does not borrow past the pricing reserve");
    }

    function test_borrowMultiple_admitsTheLadderSingleLoansReachAtDefaultCaps() public {
        _fundAlice();
        _prepare(
            Knobs({
                isToken0: false, n: 1, feePips: 100, lend: 0, defaultCaps: true, warpDays: 0, sameTick: false, seed: 0
            })
        );
        (, uint256 r1) = _v().getReserves();
        uint256 total = _batchAdmitsLadder(false, 120);
        assertGt(total, r1 / 5, "arrangement: the default-cap ladder is too short to matter");
    }

    function test_borrowMultiple_bookComparisonDetectsAOneWeiDifference() public {
        Knobs memory k = Knobs({
            isToken0: false, n: 3, feePips: 100, lend: 0, defaultCaps: false, warpDays: 30, sameTick: false, seed: 7
        });
        _fundAlice();
        _prepare(k);
        LoanParams[] memory lps = _loans(k);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(k.isToken0, lps);
        vm.revertToState(snap);
        lps[1].amountOut += 1;
        Book memory m = _multi(k.isToken0, lps);
        assertTrue(s.ok && m.ok, "arrangement: both paths must accept");
        vm.expectRevert();
        this.assertSameBookExternal(s, m);
    }

    function test_borrowMultiple_chargesOneWeiLessPerExtraLoanOnAFeeRoundingBoundary() public {
        _fundAlice();
        pair.updateState();
        int24 tick = _entryTick(false) + 20;
        uint128 lo = 10_000e18;
        uint128 hi = lo + 100_000;
        uint256 base = _feeOf(false, tick, lo);
        assertGt(_feeOf(false, tick, hi), base, "arrangement: no fee step inside the search window");
        while (hi - lo > 1) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_feeOf(false, tick, mid) > base) hi = mid;
            else lo = mid;
        }
        LoanParams[] memory lps = new LoanParams[](5);
        for (uint256 i; i < 5; ++i) {
            lps[i] = LoanParams({ amountOut: hi, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        }
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(false, lps);
        vm.revertToState(snap);
        Book memory m = _multi(false, lps);
        assertTrue(s.ok && m.ok, "arrangement: the five loans must open on both paths");
        _assertSameLoans(s, m);
        assertEq(m.balColl - s.balColl, 4, "the batch fee is not one wei below the per-loan sum for each extra loan");
        assertLe(s.feeColl, m.feeColl, "the sequence booked the protocol more loan fee than the batch");
        assertLe(m.feeColl - s.feeColl, 4, "the batch booked the protocol past one wei per extra loan");
    }

    function test_revertWhen_borrowMultipleHasNoLoans() public {
        _fundAlice();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairEmptyLoanParams.selector);
        vm.prank(alice);
        pair.borrowTracked(
            BorrowMultipleParams({
                isToken0: false, loanParams: new LoanParams[](0), owner: alice, to: alice, callbackData: ""
            })
        );
    }

    function test_revertWhen_borrowMultipleHidesAnInvalidTickBehindAValidLoan() public {
        _fundAlice();
        pair.updateState();
        int24 base = _entryTick(false);
        LoanParams[] memory lps = new LoanParams[](2);
        lps[0] = LoanParams({ amountOut: 1000e18, liquidationTick: base + 10, maxCollateralIn: type(uint128).max });
        lps[1] = LoanParams({ amountOut: 1000e18, liquidationTick: base - 10, maxCollateralIn: type(uint128).max });
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(false, lps);
        vm.revertToState(snap);
        Book memory m = _multi(false, lps);
        assertEq(
            bytes4(s.err), IUniPoolPairCore.UniPoolPairInvalidTick.selector, "arrangement: the sequence is not refused"
        );
        assertFalse(m.ok, "the batch accepted an invalid tick behind a valid loan");
        assertEq(m.err, s.err, "the batch refuses the hidden invalid tick on another error");
        (, uint256 loans1) = LiveLoans.count(_v());
        assertEq(loans1, 0, "the refused batch left a loan behind");
    }

    function test_revertWhen_borrowMultipleHidesAnOverCapLoanBehindAValidLoan() public {
        _fundAlice();
        pair.updateState();
        int24 base = _entryTick(false);
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(base + 30, false);
        LoanParams[] memory lps = new LoanParams[](2);
        lps[0] = LoanParams({ amountOut: 1000e18, liquidationTick: base + 10, maxCollateralIn: type(uint128).max });
        lps[1] = LoanParams({
            amountOut: uint128(_min(onTick, inRange) + 1e18),
            liquidationTick: base + 30,
            maxCollateralIn: type(uint128).max
        });
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(false, lps);
        vm.revertToState(snap);
        Book memory m = _multi(false, lps);
        assertEq(
            bytes4(s.err),
            IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
            "arrangement: the sequence is not refused on the tick cap"
        );
        assertEq(m.err, s.err, "the batch refuses the hidden over-cap loan on another error or bound");
    }

    function test_revertWhen_borrowMultipleMeetsAParkedBacklog() public {
        _fundAlice();
        _seedDueToken0Ladder(80);
        LoanParams[] memory lps = _loansNear(false, 3, 11);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(false, lps);
        vm.revertToState(snap);
        Book memory m = _multi(false, lps);
        assertEq(
            bytes4(s.err),
            IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            "arrangement: the first single loan is not fenced"
        );
        assertEq(m.err, s.err, "the batch passes the parked fence the single loan meets");
    }

    function test_borrowMultiple_refusedLikeTheSequenceWhenAPreambleWouldLeaveADueRemainder() public {
        (Book memory s, Book memory m) = _runBacklog(693_147_180_559_945_309, 21, 33, true, 1197, false);
        assertFalse(s.ok, "the first single loan was admitted over a due remainder");
        assertFalse(m.ok, "the batch was admitted over a due remainder");
        assertEq(bytes4(s.err), IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        assertEq(m.err, s.err, "the batch and the sequence refuse on different errors");
    }

    function test_borrowMultiple_booksTheSameLoansInsideAFlashLoan() public {
        pair.updateState();
        UniPoolPairFlashBatchBorrower actor = _flashActor();
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: false,
            loanParams: _loansNear(false, 4, 5),
            owner: address(actor),
            to: address(actor),
            callbackData: ""
        });
        uint256 snap = vm.snapshotState();
        actor.borrowDirect(params);
        LoanInfo[] memory direct = _infosOf(actor.bookedLoans());
        uint256 directBorrowed = _v().getTotalBorrowed1();
        vm.revertToState(snap);
        actor.borrowInsideFlash(address(token0), 500_000e18, params);
        LoanInfo[] memory flashed = _infosOf(actor.bookedLoans());
        assertEq(flashed.length, 4, "the flash-funded batch did not open every loan");
        assertEq(direct.length, flashed.length, "the flash-funded batch opened another number of loans");
        for (uint256 i; i < flashed.length; ++i) {
            _assertLoanEq(flashed[i], direct[i]);
        }
        assertEq(_v().getTotalBorrowed1(), directBorrowed, "the flash-funded batch booked another debt total");
    }

    function test_revertWhen_borrowMultipleInsideAFlashLoanExceedsATickDirectlyRefused() public {
        pair.updateState();
        UniPoolPairFlashBatchBorrower actor = _flashActor();
        int24 tick = _entryTick(false) + 20;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, false);
        LoanParams[] memory lps = new LoanParams[](1);
        lps[0] = LoanParams({
            amountOut: uint128(_min(onTick, inRange) + 1e18), liquidationTick: tick, maxCollateralIn: type(uint128).max
        });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: false, loanParams: lps, owner: address(actor), to: address(actor), callbackData: ""
        });
        bytes memory directErr;
        try actor.borrowDirect(params) { }
        catch (bytes memory err) {
            directErr = err;
        }
        bytes memory flashErr;
        try actor.borrowInsideFlash(address(token0), 500_000e18, params) { }
        catch (bytes memory err) {
            flashErr = err;
        }
        assertEq(
            bytes4(directErr),
            IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
            "arrangement: the direct batch is not refused on the tick cap"
        );
        assertEq(flashErr, directErr, "a flash loan changed the refusal of a batch");
    }

    function test_borrowMultiple_paysTheCollateralCallbackOnceWithTheBatchTotal() public {
        pair.updateState();
        UniPoolPairBatchCollateralPayer payer = new UniPoolPairBatchCollateralPayer(_v());
        token0.mint(address(payer), 1e30);
        LoanParams[] memory lps = _loansNear(false, 4, 3);
        uint256 snap = vm.snapshotState();
        LoanId[] memory singleIds = new LoanId[](4);
        for (uint256 i; i < 4; ++i) {
            singleIds[i] = payer.borrowOne(
                BorrowParams({
                    isToken0: false, loanParams: lps[i], owner: address(payer), to: address(payer), callbackData: ""
                })
            );
        }
        (uint256[] memory singleCollateral, uint256[] memory singleFees) = payer.payments();
        LoanInfo[] memory singles = _infosOf(singleIds);
        vm.revertToState(snap);
        LoanId[] memory batchIds = payer.borrowMany(
            BorrowMultipleParams({
                isToken0: false, loanParams: lps, owner: address(payer), to: address(payer), callbackData: ""
            })
        );
        (uint256[] memory batchCollateral, uint256[] memory batchFees) = payer.payments();
        assertEq(singleCollateral.length, 4, "arrangement: one callback per single loan");
        assertEq(batchCollateral.length, 1, "the batch did not pay through exactly one callback");
        uint256 sumCollateral;
        uint256 sumFees;
        for (uint256 i; i < 4; ++i) {
            assertEq(singleCollateral[i], singles[i].collateral, "a single callback asked for another collateral");
            sumCollateral += singleCollateral[i];
            sumFees += singleFees[i];
        }
        assertEq(batchCollateral[0], sumCollateral, "the batch callback asked for another collateral total");
        assertLe(batchFees[0], sumFees, "the batch callback asked for more loan fee than the single loans");
        assertLe(sumFees - batchFees[0], 3, "the batch callback fee gap exceeds one wei per extra loan");
        LoanInfo[] memory batch = _infosOf(batchIds);
        for (uint256 i; i < 4; ++i) {
            _assertLoanEq(batch[i], singles[i]);
        }
    }

    function test_borrowMultiple_showsTheCollateralCallbackTheLoanFeeAlreadyBookedLikeASingleLoan() public {
        pair.updateState();
        UniPoolPairBatchCollateralPayer payer = new UniPoolPairBatchCollateralPayer(_v());
        token0.mint(address(payer), 1e30);
        LoanParams[] memory lps = _loansNear(false, 3, 7);
        (uint256 pot0Before,) = _v().getAccumulatedProtocolFees();
        uint256 snap = vm.snapshotState();
        payer.borrowOne(
            BorrowParams({
                isToken0: false, loanParams: lps[0], owner: address(payer), to: address(payer), callbackData: ""
            })
        );
        uint256[2][] memory singleSeen = payer.feePots();
        (uint256 singlePot0, uint256 singlePot1) = _v().getAccumulatedProtocolFees();
        vm.revertToState(snap);
        payer.borrowMany(
            BorrowMultipleParams({
                isToken0: false, loanParams: lps, owner: address(payer), to: address(payer), callbackData: ""
            })
        );
        uint256[2][] memory batchSeen = payer.feePots();
        (uint256 batchPot0, uint256 batchPot1) = _v().getAccumulatedProtocolFees();
        (, uint256[] memory batchFees) = payer.payments();
        assertEq(singleSeen.length, 1, "arrangement: the single loan did not pay through exactly one callback");
        assertEq(singleSeen[0][0], singlePot0, "arrangement: the single-loan callback saw another collateral fee pot");
        assertEq(singleSeen[0][1], singlePot1, "arrangement: the single-loan callback saw another borrowed fee pot");
        assertEq(batchSeen.length, 1, "the batch did not pay through exactly one callback");
        assertGt(batchFees[0], 0, "arrangement: the batch charged no loan fee");
        assertLe(batchPot0 - pot0Before, batchFees[0], "the batch booked more loan fee than it charged");
        assertLe(batchFees[0] - (batchPot0 - pot0Before), 1, "the batch booked the loan fee short of more than a wei");
        assertEq(batchSeen[0][0], batchPot0, "the batch callback saw the collateral fee pot without the loan fee");
        assertEq(batchSeen[0][1], batchPot1, "the batch callback saw another borrowed fee pot");
    }

    function test_borrowMultiple_notifiesTheOwnerOnceWithEveryLoan() public {
        _fundAlice();
        pair.updateState();
        UniPoolPairLoanOwnerRecorder recorder = new UniPoolPairLoanOwnerRecorder();
        LoanParams[] memory lps = _loansNear(false, 3, 9);
        uint256 snap = vm.snapshotState();
        LoanId[] memory singleIds = new LoanId[](3);
        for (uint256 i; i < 3; ++i) {
            vm.prank(alice);
            (singleIds[i],) = pair.borrowTracked(
                BorrowParams({
                    isToken0: false, loanParams: lps[i], owner: address(recorder), to: alice, callbackData: ""
                })
            );
        }
        (LoanId[] memory singleSingles, LoanId[] memory singleBatches) = recorder.notices();
        vm.revertToState(snap);
        vm.prank(alice);
        (LoanId[] memory batchIds,) = pair.borrowTracked(
            BorrowMultipleParams({
                isToken0: false, loanParams: lps, owner: address(recorder), to: alice, callbackData: ""
            })
        );
        (LoanId[] memory batchSingles, LoanId[] memory batchBatches) = recorder.notices();
        assertEq(singleSingles.length, 3, "arrangement: one notice per single loan");
        assertEq(singleBatches.length, 0, "arrangement: a single loan sent a batch notice");
        assertEq(batchSingles.length, 0, "the batch notified the owner loan by loan");
        assertEq(recorder.batchCalls(), 1, "the batch did not notify the owner exactly once");
        assertEq(batchBatches.length, 3, "the batch notice does not carry every loan");
        for (uint256 i; i < 3; ++i) {
            assertEq(LoanId.unwrap(batchIds[i]), LoanId.unwrap(singleIds[i]), "the batch opened another loan id");
            assertEq(
                LoanId.unwrap(batchBatches[i]), LoanId.unwrap(singleSingles[i]), "the batch notice lists another loan"
            );
        }
        assertFalse(recorder.sawPreviousOwner(), "a creation notice named a previous owner");
    }

    function _flashActor() internal returns (UniPoolPairFlashBatchBorrower actor_) {
        actor_ = new UniPoolPairFlashBatchBorrower(_v(), IERC20(address(token0)), IERC20(address(token1)));
        token0.mint(address(actor_), 1e30);
        token1.mint(address(actor_), 1e30);
    }

    function _feeOf(bool isToken0, int24 tick, uint128 amount) internal returns (uint256 fee_) {
        uint256 snap = vm.snapshotState();
        uint256 before = (isToken0 ? token1 : token0).balanceOf(alice);
        vm.prank(alice);
        (, uint128 collateral) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: alice,
                to: alice,
                callbackData: ""
            })
        );
        fee_ = before - (isToken0 ? token1 : token0).balanceOf(alice) - collateral;
        vm.revertToState(snap);
    }

    function _greedyLadder(bool isToken0, uint256 maxMargin) internal returns (LoanParams[] memory lps_) {
        LoanParams[] memory kept = new LoanParams[](maxMargin);
        uint256 n;
        int24 base = _entryTick(isToken0);
        uint256 snap = vm.snapshotState();
        for (uint256 m = 1; m <= maxMargin; ++m) {
            (bool ok, LoanParams memory candidate) = _tryLadderRung(isToken0, base + int16(int256(m)));
            if (!ok) continue;
            kept[n] = candidate;
            ++n;
        }
        vm.revertToState(snap);
        lps_ = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            lps_[i] = kept[i];
        }
    }

    function _tryLadderRung(bool isToken0, int24 tick) internal returns (bool ok_, LoanParams memory candidate_) {
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, isToken0);
        uint128 take = uint128(_min(onTick, inRange) * 9 / 10);
        if (take < 2) return (false, candidate_);
        candidate_ = LoanParams({ amountOut: take, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        vm.prank(alice);
        try pair.borrow(
            BorrowParams({ isToken0: isToken0, loanParams: candidate_, owner: alice, to: alice, callbackData: "" })
        ) returns (
            LoanId, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            ok_ = true;
        } catch { }
    }

    function _batchAdmitsLadder(bool isToken0, uint256 maxMargin) internal returns (uint256 total_) {
        LoanParams[] memory lps = _greedyLadder(isToken0, maxMargin);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(isToken0, lps);
        vm.revertToState(snap);
        Book memory m = _multi(isToken0, lps);
        assertTrue(s.ok, "arrangement: the single-loan ladder is refused");
        assertTrue(m.ok, "the batch refuses a ladder every single loan of which is accepted");
        _assertSameBook(s, m);
        total_ = m.totalBorrowed;
    }
}
