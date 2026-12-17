// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { LoanId, MoveLoanTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { logsHash, netStorageWrites } from "../utils/StateDiff.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairForwardedCalldataTest is UniPoolPairFillFixture {
    struct Outcome {
        bool ok;
        bytes ret;
        bytes32 logs;
        uint256 logCount;
        bytes32 writes;
        uint256 slots;
    }

    uint128 internal constant LOAN = 50_000e18;
    uint256 internal constant HEAD_OF_TRANSFER = 0x60;
    uint256 internal constant HEAD_OF_MOVE = 0x40;

    IUniPoolPair internal views;
    LoanId internal loanId;
    int24 internal loanTick;
    bytes internal batch;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        (loanId,) = _openToken1Loan(borrower, LOAN, 4);
        loanTick = views.getLoan(loanId).tick;
        batch = LoanBook.batchOf(address(pair), loanId);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function _run(bytes memory data) internal returns (Outcome memory outcome_) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(borrower);
        (outcome_.ok, outcome_.ret) = address(pair).call(data);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (outcome_.writes, outcome_.slots) = netStorageWrites(accesses);
        outcome_.logs = logsHash(logs);
        outcome_.logCount = logs.length;
        vm.revertToState(snapshot);
    }

    function _assertSameOutcome(Outcome memory canonical, Outcome memory crafted, string memory what) internal pure {
        assertTrue(canonical.ok, string.concat(what, ": the canonical call goes through"));
        assertGt(canonical.slots, 0, string.concat(what, ": the canonical call writes the pair"));
        assertTrue(crafted.ok, string.concat(what, ": the crafted call goes through"));
        assertEq(crafted.ret, canonical.ret, string.concat(what, ": the same return data"));
        assertEq(crafted.logs, canonical.logs, string.concat(what, ": the same logs, the preamble's included"));
        assertEq(crafted.logCount, canonical.logCount, string.concat(what, ": no log more, no log less"));
        assertEq(crafted.writes, canonical.writes, string.concat(what, ": the same storage slots at the same values"));
        assertEq(crafted.slots, canonical.slots, string.concat(what, ": no slot more, no slot less"));
    }

    function _tailOf(bytes memory value) internal pure returns (bytes memory tail_) {
        tail_ = bytes.concat(abi.encode(value.length), value, new bytes((32 - value.length % 32) % 32));
    }

    function _junk(uint256 words, uint256 seed) internal pure returns (bytes memory junk_) {
        for (uint256 i; i < words; ++i) {
            junk_ = bytes.concat(junk_, abi.encode(i == 0 ? uint256(1) : uint256(keccak256(abi.encode(seed, i)))));
        }
    }

    function _moveParams() internal view returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId,
            tick: loanTick + 3,
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: hex"c0de"
        });
    }

    function _transferCanonical() internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.transferLoan, (loanId, maker, batch));
    }

    function _transferCrafted(uint256 pad, uint256 seed, bytes memory trailing)
        internal
        view
        returns (bytes memory data_)
    {
        data_ = bytes.concat(
            IUniPoolPairCore.transferLoan.selector,
            abi.encode(loanId, maker, HEAD_OF_TRANSFER + 32 * pad),
            _junk(pad, seed),
            _tailOf(batch),
            trailing
        );
    }

    function _moveCanonical() internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.moveLoanTick, (_moveParams(), batch));
    }

    function _structTail(MoveLoanTickParams memory params) internal pure returns (bytes memory tail_) {
        bytes memory encoded = abi.encode(params);
        tail_ = new bytes(encoded.length - 32);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = encoded[i + 32];
        }
    }

    function _moveCrafted(uint256 pad, uint256 gap, uint256 seed, bytes memory trailing)
        internal
        view
        returns (bytes memory data_)
    {
        bytes memory batchTail = _tailOf(batch);
        uint256 batchAt = HEAD_OF_MOVE + 32 * pad;
        uint256 paramsAt = batchAt + batchTail.length + 32 * gap;
        data_ = bytes.concat(
            IUniPoolPairCore.moveLoanTick.selector,
            abi.encode(paramsAt, batchAt),
            _junk(pad, seed),
            batchTail,
            _junk(gap, seed + 1),
            _structTail(_moveParams()),
            trailing
        );
    }

    function test_transferLoan_paddedCalldataWithATrueWordAfterTheHeadDecodesAsTheCanonicalCall() public {
        Outcome memory canonical = _run(_transferCanonical());

        _assertSameOutcome(canonical, _run(_transferCrafted(1, 1, "")), "one word of padding");
        _assertSameOutcome(canonical, _run(_transferCrafted(5, 2, "")), "five words of padding");
        _assertSameOutcome(canonical, _run(_transferCrafted(0, 3, hex"ff")), "one trailing byte");
        _assertSameOutcome(canonical, _run(_transferCrafted(3, 4, _junk(7, 5))), "padding and trailing words");
    }

    function test_moveLoanTick_tailsInTheOtherOrderWithPaddingDecodeAsTheCanonicalCall() public {
        Outcome memory canonical = _run(_moveCanonical());

        _assertSameOutcome(canonical, _run(_moveCrafted(0, 0, 1, "")), "the batch before the parameters");
        _assertSameOutcome(canonical, _run(_moveCrafted(1, 0, 2, "")), "one word of padding after the head");
        _assertSameOutcome(canonical, _run(_moveCrafted(2, 3, 3, "")), "padding after the head and between the tails");
        _assertSameOutcome(canonical, _run(_moveCrafted(4, 1, 4, _junk(3, 5))), "padding and trailing words");
    }

    function test_transferLoan_anOffsetPointingIntoTheHeadIsRefusedAndWritesNothing() public {
        bytes memory inHead = bytes.concat(
            IUniPoolPairCore.transferLoan.selector, abi.encode(loanId, maker, uint256(0x40)), _tailOf(batch)
        );

        Outcome memory outcome = _run(inHead);

        assertFalse(outcome.ok, "an offset into the head moved the loan");
        assertEq(outcome.slots, 0, "a refused call wrote storage");
        assertEq(views.getLoan(loanId).owner, borrower, "the loan keeps its owner");
    }

    function test_forwardedDoors_truncatedCalldataIsRefusedAndWritesNothing() public {
        bytes memory whole = _transferCanonical();
        bytes memory cut = new bytes(whole.length - 32);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = whole[i];
        }
        Outcome memory transfer = _run(cut);
        assertFalse(transfer.ok, "a transfer with a cut batch went through");
        assertEq(transfer.slots, 0, "the cut transfer wrote storage");

        Outcome memory headOnly = _run(abi.encodePacked(IUniPoolPairCore.moveLoanTick.selector, uint256(HEAD_OF_MOVE)));
        assertFalse(headOnly.ok, "a move with half a head went through");
        assertEq(headOnly.slots, 0, "the cut move wrote storage");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_transferLoan_paddedAndTrailedCalldataDecodesAsTheCanonicalCall(
        uint8 pad,
        uint256 seed,
        bytes calldata trailing
    ) public {
        Outcome memory canonical = _run(_transferCanonical());
        bytes memory crafted = _transferCrafted(bound(pad, 0, 16), seed, trailing[:bound(trailing.length, 0, 96)]);

        _assertSameOutcome(canonical, _run(crafted), "a padded and trailed transfer");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_moveLoanTick_paddedAndTrailedCalldataDecodesAsTheCanonicalCall(
        uint8 pad,
        uint8 gap,
        uint256 seed,
        bytes calldata trailing
    ) public {
        Outcome memory canonical = _run(_moveCanonical());
        bytes memory crafted = _moveCrafted(
            bound(pad, 0, 16),
            bound(gap, 0, 16),
            seed % (type(uint256).max - 1),
            trailing[:bound(trailing.length, 0, 96)]
        );

        _assertSameOutcome(canonical, _run(crafted), "a padded and trailed move");
    }
}
