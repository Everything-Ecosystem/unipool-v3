// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    RepayParams,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLoanBatchMoneyFixture } from "./UniPoolPairLoanBatchMoneyFixture.sol";

contract LoanBatchHandler is CommonBase {
    IUniPoolPair internal immutable PAIR;
    address[3] internal _who;
    address internal immutable TAKER;

    LoanId[] public ids;
    uint256[] public keys;
    int24[] public ticks;

    constructor(IUniPoolPair pair, address a, address b, address c, address taker) {
        PAIR = pair;
        _who = [a, b, c];
        TAKER = taker;
    }

    function idCount() external view returns (uint256 count_) {
        count_ = ids.length;
    }

    function keyCount() external view returns (uint256 count_) {
        count_ = keys.length;
    }

    function tickCount() external view returns (uint256 count_) {
        count_ = ticks.length;
    }

    function _call(address who, bytes memory data) internal returns (bool ok_, bytes memory ret_) {
        vm.recordLogs();
        vm.prank(who);
        (ok_, ret_) = address(PAIR).call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (ok_) LoanBook.ingest(LoanBook.EVENTS, address(PAIR), logs);
    }

    function _keep(bytes memory batch) internal {
        if (batch.length == 0) return;
        if (LoanBook.batchAt(LoanBook.BOOK, address(PAIR), _key(batch)).length == 0) keys.push(_key(batch));
        LoanBook.keep(LoanBook.BOOK, address(PAIR), batch);
    }

    function _key(bytes memory batch) internal pure returns (uint256 key_) {
        assembly ("memory-safe") {
            key_ := mload(add(batch, 0x20))
        }
    }

    function _loan(uint256 seed) internal view returns (LoanId id_, bytes memory batch_, LoanInfo memory loan_) {
        id_ = ids[seed % ids.length];
        batch_ = LoanBook.batchOf(address(PAIR), id_);
        loan_ = PAIR.getLoan(batch_, id_);
    }

    function _tick(bool isToken0, int256 offset) internal view returns (bool ok_, int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = PAIR.getPriceBand();
        if (priceBuy == 0 || priceSell == 0) return (false, 0);
        uint256 price = isToken0 ? 1e36 / priceSell : priceBuy;
        uint256 multiplier = isToken0 ? PAIR.getInterestMultiplier0() : PAIR.getInterestMultiplier1();
        try PAIR.calcTickAtPrice(price, multiplier, PAIR.previewYieldAccumulator(isToken0), true) returns (int24 t) {
            (ok_, tick_) = (true, t + PAIR.getTickBuffer() + int24(offset));
        } catch { }
    }

    function borrow(uint256 actorSeed, uint256 countSeed, uint256 offsetSeed, bool isToken0) external {
        address owner = _who[actorSeed % 3];
        (bool priced, LoanParams[] memory loans) = _loans(countSeed, offsetSeed, isToken0);
        if (!priced) return;
        (bool ok, bytes memory ret) = _call(
            owner,
            abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                BorrowMultipleParams({
                    isToken0: isToken0, loanParams: loans, owner: owner, to: owner, callbackData: ""
                })
            )
        );
        if (!ok) return;
        (LoanId[] memory opened,, bytes memory batch) = abi.decode(ret, (LoanId[], uint128, bytes));
        for (uint256 i; i < opened.length; ++i) {
            ids.push(opened[i]);
        }
        _keep(batch);
    }

    function _loans(uint256 countSeed, uint256 offsetSeed, bool isToken0)
        internal
        returns (bool priced_, LoanParams[] memory loans_)
    {
        int24 first;
        (priced_, first) = _tick(isToken0, int256(5 + offsetSeed % 60));
        if (!priced_) return (false, loans_);
        (uint256 r0, uint256 r1) = PAIR.getReserves();
        uint256 unit = (isToken0 ? r0 : r1) / 40_000;
        loans_ = new LoanParams[](1 + countSeed % 9);
        for (uint256 i; i < loans_.length; ++i) {
            loans_[i] = LoanParams({
                amountOut: uint128(unit * (1 + (countSeed >> (8 + i)) % 7)),
                liquidationTick: first + int24(int256((offsetSeed >> (8 + i)) % 5)),
                maxCollateralIn: type(uint128).max
            });
            ticks.push(loans_[i].liquidationTick);
        }
    }

    function repay(uint256 seed, uint256 fraction) external {
        if (ids.length == 0) return;
        (LoanId id, bytes memory batch, LoanInfo memory loan) = _loan(seed);
        if (loan.owner == address(0)) return;
        uint128 amount = fraction % 3 == 0 ? loan.amount : uint128(uint256(loan.amount) * (1 + fraction % 95) / 100);
        RepayParams memory params = RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        (bool ok, bytes memory ret) = _call(loan.owner, abi.encodeCall(IUniPoolPairCore.repay, (params, batch)));
        if (ok) (,, batch) = abi.decode(ret, (bool, uint256, bytes));
        if (ok) _keep(batch);
    }

    function toggle(uint256 seed) external {
        if (ids.length == 0) return;
        (LoanId id, bytes memory batch, LoanInfo memory loan) = _loan(seed);
        if (loan.owner == address(0)) return;
        (bool ok, bytes memory ret) = _call(
            loan.owner,
            loan.isLent
                ? abi.encodeCall(IUniPoolPairCore.unlendCollateral, (id, batch))
                : abi.encodeCall(IUniPoolPairCore.lendCollateral, (id, batch))
        );
        if (ok) _keep(abi.decode(ret, (bytes)));
    }

    function move(uint256 seed, uint256 delta) external {
        if (ids.length == 0) return;
        (LoanId id, bytes memory batch, LoanInfo memory loan) = _loan(seed);
        if (loan.owner == address(0)) return;
        int24 tick = loan.tick + int24(int256(delta % 13)) - 6;
        ticks.push(tick);
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: id, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        (bool ok, bytes memory ret) = _call(loan.owner, abi.encodeCall(IUniPoolPairCore.moveLoanTick, (params, batch)));
        if (ok) (, batch) = abi.decode(ret, (uint128, bytes));
        if (ok) _keep(batch);
    }

    function transfer(uint256 seed, uint256 toSeed) external {
        if (ids.length == 0) return;
        (LoanId id, bytes memory batch, LoanInfo memory loan) = _loan(seed);
        if (loan.owner == address(0)) return;
        (bool ok, bytes memory ret) =
            _call(loan.owner, abi.encodeCall(IUniPoolPairCore.transferLoan, (id, _who[toSeed % 3], batch)));
        if (!ok) return;
        (bytes memory source, bytes memory moved) = abi.decode(ret, (bytes, bytes));
        _keep(source);
        _keep(moved);
    }

    function selfBatch(uint256 seed, uint256 otherSeed) external {
        if (ids.length == 0) return;
        (LoanId id, bytes memory batch, LoanInfo memory loan) = _loan(seed);
        if (loan.owner == address(0)) return;
        (LoanId other, bytes memory otherBatch,) = _loan(otherSeed);
        bool both = otherSeed % 2 == 0 && _key(otherBatch) != _key(batch);
        bytes[] memory batches = new bytes[](both ? 2 : 1);
        batches[0] = batch;
        if (batches.length == 2) batches[1] = otherBatch;
        (bool ok, bytes memory ret) = _call(
            loan.owner,
            abi.encodeCall(IUniPoolPairCore.executeFor, (loan.owner, _selfActions(id, loan, other), "", batches))
        );
        if (!ok) return;
        bytes[] memory out = abi.decode(ret, (bytes[]));
        for (uint256 i; i < out.length; ++i) {
            _keep(out[i]);
        }
    }

    function _selfActions(LoanId id, LoanInfo memory loan, LoanId other) internal view returns (Delegation memory d_) {
        d_.actions = new Action[](3);
        d_.actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(id, loan.owner) });
        d_.actions[1] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(other) });
        d_.actions[2] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: id,
                    amount: loan.amount / 2,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: ""
                })
            )
        });
        d_.deadline = uint40(vm.getBlockTimestamp() + 1 hours);
    }

    function swap(bool isToken0Out, uint256 size) external {
        (uint256 r0, uint256 r1) = PAIR.getReserves();
        uint128 amountIn = uint128((isToken0Out ? r1 : r0) / (10 + size % 500));
        _call(
            TAKER,
            abi.encodeWithSignature(
                "swap((uint128,uint128,bool,address,bytes))",
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: TAKER, callBackData: "" })
            )
        );
    }

    function warpAndLiquidate(uint256 dt) external {
        vm.warp(vm.getBlockTimestamp() + 1 + dt % 3 days);
        _call(TAKER, abi.encodeWithSignature("liquidate()"));
    }
}

contract UniPoolPairLoanBatchInvariantTest is UniPoolPairLoanBatchMoneyFixture {
    LoanBatchHandler internal handler;

    function setUp() public override {
        super.setUp();
        uint256 seed = vm.envOr("UNIPOOL_V3_LOAN_BATCH_CELL", vm.randomUint());
        Cell memory cell = _cell(seed);
        console.log("cell seed", seed);
        console.log("tier", cell.tier);
        console.log("ann", cell.ann);
        console.log("gamma", cell.gamma);
        console.log("fee kind", cell.fees);
        console.log("decimals", cell.decimals0, cell.decimals1);
        console.log("seasoned index", (seed >> 36) & 1 == 1);
        _open(cell);
        if ((seed >> 36) & 1 == 1) console.log("seasoned", _trySeason());
        handler = new LoanBatchHandler(pair, alice, bob, carol, taker);
        targetContract(address(handler));
    }

    function invariant_everyRecordIsTheDetailItsDoorsReturnedAndItsEventsRebuild() public view {
        for (uint256 i; i < handler.keyCount(); ++i) {
            uint256 key = handler.keys(i);
            bytes memory kept = LoanBook.batchAt(LoanBook.BOOK, address(pair), key);
            bytes memory rebuilt = LoanBook.batchAt(LoanBook.EVENTS, address(pair), key);
            assertEq(keccak256(rebuilt), keccak256(kept), "the events rebuild what the doors returned");
            bytes32 stored = pair.getLoanBatch(key);
            if (stored != 0) {
                assertEq(stored, keccak256(kept), "the record hashes the returned detail");
            } else {
                for (uint256 k; k < _count(kept); ++k) {
                    assertEq(uint128(_word(kept, 3 + 3 * k)), 0, "a deleted record held no open loan");
                }
            }
        }
    }

    function invariant_thePairIsNeverShortOfBacking() public {
        _check("invariant");
    }

    function invariant_sideTotalsAndTicksAreTheirLiveLoans() public {
        for (uint256 k; k < handler.keyCount(); ++k) {
            uint256 key = handler.keys(k);
            if (!_keySeen[key]) {
                _keySeen[key] = true;
                _keys.push(key);
            }
        }
        for (uint256 t; t < handler.tickCount(); ++t) {
            int24 tick = handler.ticks(t);
            if (!_tickSeen[tick]) {
                _tickSeen[tick] = true;
                _ticks.push(tick);
            }
        }
        _checkMoney("invariant");
    }

    function invariant_aLoanIsOpenInOneRecordAtMost() public view {
        uint256 top;
        for (uint256 i; i < handler.idCount(); ++i) {
            uint256 raw = LoanId.unwrap(handler.ids(i));
            if (raw > top) top = raw;
        }
        uint256[] memory holders = new uint256[](top + 1);
        for (uint256 k; k < handler.keyCount(); ++k) {
            bytes memory detail = LoanBook.batchAt(LoanBook.BOOK, address(pair), handler.keys(k));
            if (detail.length < HEAD) continue;
            uint256 base = _key(detail) & ~SPLIT;
            for (uint256 e; e < _count(detail); ++e) {
                if (uint128(_word(detail, 3 + 3 * e)) != 0 && base + e <= top) ++holders[base + e];
            }
        }
        for (uint256 i; i <= top; ++i) {
            assertLe(holders[i], 1, "one record holds a loan open");
        }
    }

    function invariant_aTickHoldsExactlyItsLiveLoans() public view {
        LoanInfo[] memory loans = new LoanInfo[](handler.idCount());
        for (uint256 i; i < loans.length; ++i) {
            LoanId id = handler.ids(i);
            loans[i] = pair.getLoan(LoanBook.batchOf(address(pair), id), id);
        }
        int24[] memory ticks = new int24[](handler.tickCount());
        for (uint256 t; t < ticks.length; ++t) {
            ticks[t] = handler.ticks(t);
        }
        for (uint256 t; t < ticks.length; ++t) {
            bool seen;
            for (uint256 u; u < t && !seen; ++u) {
                seen = ticks[u] == ticks[t];
            }
            if (seen) continue;
            _assertTickHoldsItsLoans(ticks[t], true, loans);
            _assertTickHoldsItsLoans(ticks[t], false, loans);
        }
    }

    function _assertTickHoldsItsLoans(int24 tick, bool isToken0, LoanInfo[] memory loans) internal view {
        uint232 version = pair.getTickVersion(tick, isToken0);
        uint256[5] memory sum;
        for (uint256 i; i < loans.length; ++i) {
            LoanInfo memory loan = loans[i];
            if (loan.owner == address(0) || loan.isToken0 != isToken0 || loan.tick != tick) continue;
            if (loan.tickVersion != version) continue;
            sum[0] += 1;
            sum[1] += loan.amount;
            sum[2] += loan.collateral;
            sum[3] += loan.scaledDebt;
            sum[4] += loan.collateralShares;
        }
        TickData memory data = isToken0 ? pair.getTickData0(tick, version) : pair.getTickData1(tick, version);
        assertEq(data.loans, sum[0], "a tick counts its live loans");
        assertEq(data.amount, sum[1], "a tick's principal is its live loans'");
        assertEq(data.collateral, sum[2], "a tick's collateral is its live loans'");
        assertEq(data.scaledDebt, sum[3], "a tick's scaled debt is its live loans'");
        assertEq(data.collateralShares, sum[4], "a tick's collateral shares are its live loans'");
    }
}
