// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Vm } from "forge-std/Vm.sol";

import { Action, BorrowMultipleParams, BorrowParams, Delegation, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../../src/interfaces/IUniPoolPairLoanTransferCallback.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract LoanTransferWitness is IUniPoolPairLoanTransferCallback, IERC165 {
    event Witnessed(LoanId loanId, address from);

    uint256 public calls;
    LoanId public seenLoanId;
    address public seenFrom;
    address public seenCaller;
    bytes32 public seenRecord;
    uint256 public recordKey;

    function watch(uint256 key) external {
        recordKey = key;
    }

    function uniPoolPairLoanTransferCallback(LoanId loanId, address from) external {
        ++calls;
        (seenLoanId, seenFrom, seenCaller) = (loanId, from, msg.sender);
        seenRecord = IUniPoolPairViews(msg.sender).getLoanBatch(recordKey);
        emit Witnessed(loanId, from);
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata, address) external pure {
        revert();
    }

    function supportsInterface(bytes4 id) external pure returns (bool supported_) {
        supported_ = id == type(IUniPoolPairLoanTransferCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract LoanTransferRefuser is IUniPoolPairLoanTransferCallback, IERC165 {
    error LoanRefused(LoanId loanId, address from);

    function uniPoolPairLoanTransferCallback(LoanId loanId, address from) external pure {
        revert LoanRefused(loanId, from);
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata, address) external pure {
        revert();
    }

    function supportsInterface(bytes4 id) external pure returns (bool supported_) {
        supported_ = id == type(IUniPoolPairLoanTransferCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairLoanTransferCallbackArgsTest is UniPoolPairFillFixture {
    uint256 internal constant SIGNER_PK = 0x5161E7;

    address internal signer;
    address internal keeper = address(0x6EE9E7);
    LoanTransferWitness internal witness;

    function setUp() public override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);
        witness = new LoanTransferWitness();
    }

    function test_transferLoan_callbackGetsTheLoanAndThePreviousOwnerAfterTheRecordIsWritten() public {
        (LoanId id,) = _openToken1Loan(signer, 1000e18, 10);
        uint256 key = LoanBook.keyOf(LoanBook.BOOK, address(pair), id);
        bytes32 recordBefore = _v().getLoanBatch(key);
        witness.watch(key);

        vm.recordLogs();
        vm.prank(signer);
        pair.transferLoan(id, address(witness));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(witness.calls(), 1, "the receiver is called once");
        assertEq(LoanId.unwrap(witness.seenLoanId()), LoanId.unwrap(id), "with the transferred loan");
        assertEq(witness.seenFrom(), signer, "and its previous owner");
        assertEq(witness.seenCaller(), address(pair), "by the pair");
        assertEq(_v().getLoan(id).owner, address(witness), "the receiver owns the loan");
        assertTrue(witness.seenRecord() != recordBefore, "the callback saw a rewritten record");
        assertEq(witness.seenRecord(), _v().getLoanBatch(key), "the record it saw is the final one");
        assertLt(
            _logIndex(logs, address(pair), IUniPoolPairCore.LoanOwnershipTransferred.selector),
            _logIndex(logs, address(witness), LoanTransferWitness.Witnessed.selector),
            "the transfer event precedes the callback"
        );
    }

    function test_transferLoan_delegated_callbackNamesTheSignerNotTheExecutor() public {
        (LoanId id,) = _openToken1Loan(signer, 1000e18, 10);
        uint256 key = LoanBook.keyOf(LoanBook.BOOK, address(pair), id);
        witness.watch(key);
        Action[] memory actions = new Action[](1);
        actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(id, address(witness)) });
        Delegation memory d = Delegation({
            actions: actions,
            executor: keeper,
            nonce: 1,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _v().hashDelegation(signer, d));

        vm.prank(keeper);
        pair.executeFor(signer, d, abi.encodePacked(r, s, v));

        assertEq(witness.calls(), 1, "the receiver is called once");
        assertEq(LoanId.unwrap(witness.seenLoanId()), LoanId.unwrap(id), "with the transferred loan");
        assertEq(witness.seenFrom(), signer, "the previous owner is the signer, not the executor");
        assertEq(witness.seenRecord(), _v().getLoanBatch(key), "the record it saw is the final one");
        assertEq(_v().getLoan(id).owner, address(witness), "the receiver owns the loan");
    }

    function test_transferLoan_outOfABatchOfSeveral_callbackSeesTheLoansOwnRecord() public {
        LoanId[] memory ids = _openTwoToken1Loans(signer);
        uint256 ownKey = LoanId.unwrap(ids[1]) | LoanBook.SPLIT;
        assertEq(_v().getLoanBatch(ownKey), bytes32(0), "the loan has no record of its own yet");
        witness.watch(ownKey);

        vm.prank(signer);
        pair.transferLoan(ids[1], address(witness));

        assertEq(LoanId.unwrap(witness.seenLoanId()), LoanId.unwrap(ids[1]), "with the transferred loan");
        assertEq(witness.seenFrom(), signer, "and its previous owner");
        assertTrue(witness.seenRecord() != bytes32(0), "the callback saw the loan's own record");
        assertEq(witness.seenRecord(), _v().getLoanBatch(ownKey), "the record it saw is the final one");
        assertEq(_v().getLoan(ids[1]).owner, address(witness), "the receiver owns the moved loan");
        assertEq(_v().getLoan(ids[0]).owner, signer, "its batch sibling stays");
    }

    function test_transferLoan_receiverRefusing_revertsAndKeepsTheOwner() public {
        (LoanId id,) = _openToken1Loan(signer, 1000e18, 10);
        LoanTransferRefuser refuser = new LoanTransferRefuser();

        vm.prank(signer);
        vm.expectRevert(abi.encodeWithSelector(LoanTransferRefuser.LoanRefused.selector, id, signer));
        pair.transferLoan(id, address(refuser));
    }

    function _openTwoToken1Loans(address who) internal returns (LoanId[] memory ids_) {
        BorrowParams memory one = _token1BorrowParams(who, 1000e18, 10);
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = one.loanParams;
        loans[1] = one.loanParams;
        loans[1].liquidationTick += 2;
        token0.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (ids_,) = pair.borrowTracked(
            BorrowMultipleParams({ isToken0: false, loanParams: loans, owner: who, to: who, callbackData: "" })
        );
        vm.stopPrank();
    }

    function _logIndex(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 index_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) return i;
        }
        revert("log not found");
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }
}
