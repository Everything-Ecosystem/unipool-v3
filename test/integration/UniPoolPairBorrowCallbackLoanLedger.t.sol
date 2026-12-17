// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { BorrowMultipleParams, BorrowParams, LoanId, LoanInfo, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { UniPoolPairBorrowMultipleFixture } from "./UniPoolPairBorrowMultipleFixture.t.sol";

struct LoanLedgerReading {
    bool read;
    bytes32 batchHash;
    LoanInfo[] loans;
    uint256 nextLoanId;
    uint256 debt0;
    uint256 debt1;
    bytes collateralSide;
    bytes borrowedSide;
    uint256 pot0;
    uint256 pot1;
    uint256 balance0;
    uint256 balance1;
}

contract BorrowCallbackLoanLedgerReader is IUniPoolPairBorrowCallback {
    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;

    LoanLedgerReading internal _seen;
    uint256 public callbacks;

    constructor(IUniPoolPair pair, IERC20 token0, IERC20 token1) {
        PAIR = pair;
        TOKEN0 = token0;
        TOKEN1 = token1;
    }

    function borrowOne(BorrowParams calldata params) external returns (LoanId loanId_, bytes memory batch_) {
        (loanId_,, batch_) = PAIR.borrow(params);
    }

    function borrowMany(BorrowMultipleParams calldata params)
        external
        returns (LoanId[] memory loanIds_, bytes memory batch_)
    {
        (loanIds_,, batch_) = PAIR.borrow(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata data
    ) external {
        ++callbacks;
        if (data.length != 0) _read(data);
        token.transfer(to, amount);
        if (loanFee != 0) token.transfer(feeTo, loanFee);
    }

    function seen() external view returns (LoanLedgerReading memory reading_) {
        reading_ = _seen;
    }

    function supportsInterface(bytes4 id) external pure returns (bool supported_) {
        supported_ = id == type(IUniPoolPairBorrowCallback).interfaceId || id == type(IERC165).interfaceId;
    }

    function _read(bytes calldata data) internal {
        (bytes memory batch, LoanId[] memory ids) = abi.decode(data, (bytes, LoanId[]));
        delete _seen;
        _seen.read = true;
        _seen.batchHash = PAIR.getLoanBatch(LoanId.unwrap(ids[0]));
        for (uint256 i; i < ids.length; ++i) {
            _seen.loans.push(PAIR.getLoan(batch, ids[i]));
        }
        _seen.nextLoanId = LoanId.unwrap(PAIR.getNextLoanId());
        (_seen.debt0, _seen.debt1) = (PAIR.getTotalBorrowed0(), PAIR.getTotalBorrowed1());
        _seen.collateralSide = _sideLedger(true);
        _seen.borrowedSide = _sideLedger(false);
        (_seen.pot0, _seen.pot1) = PAIR.getAccumulatedProtocolFees();
        (_seen.balance0, _seen.balance1) = (TOKEN0.balanceOf(address(PAIR)), TOKEN1.balanceOf(address(PAIR)));
    }

    function _sideLedger(bool isToken0) internal view returns (bytes memory ledger_) {
        (uint128 a, uint128 b, uint128 c, uint128 d, uint128 e, uint256 f) = PAIR.getSideLedger(isToken0);
        ledger_ = abi.encode(a, b, c, d, e, f);
    }
}

contract UniPoolPairBorrowCallbackLoanLedgerTest is UniPoolPairBorrowMultipleFixture {
    BorrowCallbackLoanLedgerReader internal reader;

    struct Run {
        LoanId[] ids;
        bytes batch;
    }

    function setUp() public override {
        super.setUp();
        reader = new BorrowCallbackLoanLedgerReader(_v(), IERC20(address(token0)), IERC20(address(token1)));
        token0.mint(address(reader), 1e30);
        pair.updateState();
    }

    function _many(LoanParams[] memory lps, bytes memory callbackData) internal returns (Run memory r_) {
        (r_.ids, r_.batch) = reader.borrowMany(
            BorrowMultipleParams({
                isToken0: false,
                loanParams: lps,
                owner: address(reader),
                to: address(reader),
                callbackData: callbackData
            })
        );
    }

    function _one(LoanParams memory lp, bytes memory callbackData) internal returns (Run memory r_) {
        r_.ids = new LoanId[](1);
        (r_.ids[0], r_.batch) = reader.borrowOne(
            BorrowParams({
                isToken0: false, loanParams: lp, owner: address(reader), to: address(reader), callbackData: callbackData
            })
        );
    }

    function _sideLedger(bool isToken0) internal view returns (bytes memory ledger_) {
        (uint128 a, uint128 b, uint128 c, uint128 d, uint128 e, uint256 f) = _v().getSideLedger(isToken0);
        ledger_ = abi.encode(a, b, c, d, e, f);
    }

    function _assertCallbackSawTheBookedLedger(Run memory run, uint256 balance0Before, uint256 balance1Before)
        internal
        view
    {
        LoanLedgerReading memory s = reader.seen();
        assertTrue(s.read, "the callback read the pair");
        assertEq(s.batchHash, keccak256(run.batch), "the callback sees the loans' batch record stored");
        assertEq(s.loans.length, run.ids.length, "one loan read per id");
        for (uint256 i; i < run.ids.length; ++i) {
            LoanInfo memory booked = _v().getLoan(run.batch, run.ids[i]);
            assertEq(s.loans[i].owner, address(reader), "the callback reads the loan's owner");
            assertGt(s.loans[i].amount, 0, "the callback reads the loan's principal");
            assertGt(s.loans[i].collateral, 0, "the callback reads the loan's collateral");
            assertEq(abi.encode(s.loans[i]), abi.encode(booked), "getLoan in the callback is the booked loan");
        }
        assertEq(s.nextLoanId, LoanId.unwrap(_v().getNextLoanId()), "the loan ids are taken");
        assertEq(s.debt1, _v().getTotalBorrowed1(), "the callback sees the side debt booked");
        assertEq(s.debt0, _v().getTotalBorrowed0(), "the other side's debt");
        assertEq(s.collateralSide, _sideLedger(true), "the callback sees the collateral escrow booked");
        assertEq(s.borrowedSide, _sideLedger(false), "the borrowed side's ledger");
        (uint256 pot0, uint256 pot1) = _v().getAccumulatedProtocolFees();
        assertEq(s.pot0, pot0, "the callback sees the loan fee booked");
        assertEq(s.pot1, pot1, "the borrowed side's fee pot");
        assertEq(s.balance0, balance0Before, "the collateral has not arrived");
        assertEq(s.balance1, balance1Before, "the borrowed tokens have not left");
    }

    function test_borrowMultiple_callbackSeesEveryLoanRecordTheDebtAndTheEscrowBooked() public {
        LoanParams[] memory lps = _loansNear(false, 3, 11);
        (uint256 debtBefore, bytes memory escrowBefore) = (_v().getTotalBorrowed1(), _sideLedger(true));
        uint256 snap = vm.snapshotState();
        Run memory dry = _many(lps, "");
        vm.revertToState(snap);

        uint256 balance0Before = token0.balanceOf(address(pair));
        uint256 balance1Before = token1.balanceOf(address(pair));
        Run memory run = _many(lps, abi.encode(dry.batch, dry.ids));
        assertEq(reader.callbacks(), 1, "the batch paid through one callback");
        assertEq(keccak256(run.batch), keccak256(dry.batch), "the replay books the same batch");
        assertGt(_v().getTotalBorrowed1(), debtBefore, "arrangement: the batch books debt");
        assertTrue(keccak256(_sideLedger(true)) != keccak256(escrowBefore), "arrangement: the batch books escrow");
        _assertCallbackSawTheBookedLedger(run, balance0Before, balance1Before);
    }

    function test_borrow_callbackSeesTheLoanRecordTheDebtAndTheEscrowBooked() public {
        LoanParams memory lp = _loansNear(false, 1, 13)[0];
        uint256 snap = vm.snapshotState();
        Run memory dry = _one(lp, "");
        vm.revertToState(snap);

        uint256 balance0Before = token0.balanceOf(address(pair));
        uint256 balance1Before = token1.balanceOf(address(pair));
        Run memory run = _one(lp, abi.encode(dry.batch, dry.ids));
        assertEq(reader.callbacks(), 1, "the borrow paid through one callback");
        assertEq(keccak256(run.batch), keccak256(dry.batch), "the replay books the same batch");
        _assertCallbackSawTheBookedLedger(run, balance0Before, balance1Before);
    }
}
