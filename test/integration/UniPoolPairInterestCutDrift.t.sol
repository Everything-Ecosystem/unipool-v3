// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { InterestParams, LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolPairBatchSettledPreambleActions } from "./UniPoolPairBatchSettledPreamble.t.sol";
import { BatchCell } from "./UniPoolPairBatchSettledPreambleFixture.t.sol";
import { SEEDED_CELLS, randomBatchCell } from "./UniPoolPairBatchSettledPreambleFuzz.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairInterestCutDriftTest is UniPoolPairBatchSettledPreambleActions {
    uint24 internal constant RAISED_INTEREST_FEE_PIPS = 300_000;
    uint256 internal constant ACCRUAL_STEPS = 48;
    uint256 internal constant DUE_TICKS = 12;
    uint256 internal constant PARTIAL_REPAYS = 24;

    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: OnePercentGrid.TIER, curve: 4, decimals: 0, fees: 0 });
    }

    function _hosted(LoanId[] memory ids) internal pure override returns (bool hosted_) {
        hosted_ = ids.length != 0;
    }

    function test_cut_staysWithinItsDriftBudgetAcrossManyAccrualsOnSeededCells() public {
        _onSeededCells("accruals", _accrualsOnCell);
    }

    function testFuzz_cut_staysWithinItsDriftBudgetAcrossManyAccrualsOnAnyCell(uint256 cellSeed, uint256 seed) public {
        _accrualsOnCell(randomBatchCell(cellSeed), seed);
    }

    function test_cut_staysWithinItsDriftBudgetAcrossTickByTickPassesOnSeededCells() public {
        _onSeededCells("passes", _passesOnCell);
    }

    function testFuzz_cut_staysWithinItsDriftBudgetAcrossTickByTickPassesOnAnyCell(uint256 cellSeed, uint256 seed)
        public
    {
        _passesOnCell(randomBatchCell(cellSeed), seed);
    }

    function test_cut_staysWithinItsDriftBudgetAcrossManyPartialRepaysOnSeededCells() public {
        _onSeededCells("partial repays", _partialRepaysOnCell);
    }

    function testFuzz_cut_staysWithinItsDriftBudgetAcrossManyPartialRepaysOnAnyCell(uint256 cellSeed, uint256 seed)
        public
    {
        _partialRepaysOnCell(randomBatchCell(cellSeed), seed);
    }

    function test_cut_isExactlyZeroOnceTheLastLoanIsRepaidOnSeededCells() public {
        _onSeededCells("closes", _closesOnCell);
    }

    function testFuzz_cut_isExactlyZeroOnceTheLastLoanIsRepaidOnAnyCell(uint256 cellSeed, uint256 seed) public {
        _closesOnCell(randomBatchCell(cellSeed), seed);
    }

    function test_cut_isExactlyZeroOnceTheLastTickIsLiquidatedOnSeededCells() public {
        _onSeededCells("write-offs", _writeOffsOnCell);
    }

    function testFuzz_cut_isExactlyZeroOnceTheLastTickIsLiquidatedOnAnyCell(uint256 cellSeed, uint256 seed) public {
        _writeOffsOnCell(randomBatchCell(cellSeed), seed);
    }

    function test_cut_keepsTheFeeEachInterestWasBookedAtOnSeededCells() public {
        _onSeededCells("fee epochs", _feeEpochsOnCell);
    }

    function testFuzz_cut_keepsTheFeeEachInterestWasBookedAtOnAnyCell(uint256 cellSeed, uint256 seed) public {
        _feeEpochsOnCell(randomBatchCell(cellSeed), seed);
    }

    function _onSeededCells(string memory name, function(BatchCell memory, uint256) internal returns (bool) run)
        internal
    {
        uint256 hosted;
        for (uint256 i; i < SEEDED_CELLS; ++i) {
            uint256 root = vm.snapshotState();
            BatchCell memory c = randomBatchCell(uint256(keccak256(abi.encode("cut drift cell", name, i))));
            if (run(c, uint256(keccak256(abi.encode("cut drift", name, i))))) ++hosted;
            vm.revertToState(root);
        }
        assertGt(hosted, 0, string.concat("cut drift ", name, ": no seeded cell hosted the scenario"));
    }

    function _accrualsOnCell(BatchCell memory c, uint256 seed) internal returns (bool hosted_) {
        _startOnCell(c, "accruals", seed);
        LoanId[] memory ids0 = _ladder(borrower, true, 3, _farOffset(), 1);
        LoanId[] memory ids1 = _ladder(borrower2, false, 3, _farOffset(), 1);
        hosted_ = ids0.length + ids1.length != 0;
        if (!hosted_) return false;
        _cutDriftCheck(_label("loans open"));
        for (uint256 i; i < ACCRUAL_STEPS; ++i) {
            _warp(1 + _rand(6 hours));
            _exec(address(this), address(pair), abi.encodeCall(IUniPoolPairCore.updateState, ()));
            _cutDriftCheck(_label(string.concat("accrual ", vm.toString(i))));
        }
        _closeAndAssertZero();
    }

    function _passesOnCell(BatchCell memory c, uint256 seed) internal returns (bool hosted_) {
        _startOnCell(c, "passes", seed);
        bool isToken0 = _rand(2) == 0;
        LoanId[] memory healthy = _ladder(borrower, isToken0, 4, _farOffset(), 1);
        uint256 due = _dueLadder(isToken0);
        hosted_ = healthy.length != 0 && due != 0;
        if (!hosted_) return false;
        _setRates(isToken0, _params(80_000));
        _warp(7 days);
        for (uint256 i; i < DUE_TICKS + 4; ++i) {
            _exec(address(this), address(pair), abi.encodeWithSignature("liquidate(uint256)", 1));
            _cutDriftCheck(_label(string.concat("pass ", vm.toString(i))));
        }
        _closeAndAssertZero();
    }

    function _partialRepaysOnCell(BatchCell memory c, uint256 seed) internal returns (bool hosted_) {
        _startOnCell(c, "partial repays", seed);
        bool isToken0 = _rand(2) == 0;
        LoanId[] memory ids = _ladder(borrower, isToken0, 2, _farOffset(), 1);
        hosted_ = ids.length == 2;
        if (!hosted_) return false;
        for (uint256 i; i < PARTIAL_REPAYS; ++i) {
            _warp(1 hours + _rand(1 days));
            uint128 amount = pair.getLoan(ids[0]).amount;
            _door(borrower, _repay(ids[0], uint128(1 + _rand(amount / 64)), false));
            _cutDriftCheck(_label(string.concat("partial repay ", vm.toString(i))));
        }
        _closeAndAssertZero();
    }

    function _closesOnCell(BatchCell memory c, uint256 seed) internal returns (bool hosted_) {
        _startOnCell(c, "closes", seed);
        LoanId[] memory ids0 = _ladder(borrower, true, 3, _farOffset(), 1);
        LoanId[] memory ids1 = _ladder(borrower2, false, 3, _farOffset(), 1);
        hosted_ = ids0.length != 0 && ids1.length != 0;
        if (!hosted_) return false;
        _warp(1 days + _rand(5 days));
        _compare("half", borrower, _repays(ids0, 1, false));
        _compare("third", borrower2, _repays(ids1, 2, _rand(2) == 0));
        _cutDriftCheck(_label("partials"));
        _warp(1 hours + _rand(2 days));
        _closeAndAssertZero();
    }

    function _writeOffsOnCell(BatchCell memory c, uint256 seed) internal returns (bool hosted_) {
        _startOnCell(c, "write-offs", seed);
        bool isToken0 = _rand(2) == 0;
        hosted_ = _dueLadder(isToken0) != 0;
        if (!hosted_) return false;
        _setRates(isToken0, _params(80_000));
        _warp(60 days);
        for (uint256 i; i < 4 && _debtOf(isToken0) != 0; ++i) {
            _exec(address(this), address(pair), abi.encodeWithSignature("liquidate()"));
            _cutDriftCheck(_label(string.concat("write-off ", vm.toString(i))));
        }
        Ledger memory l = _cutDriftLedger(isToken0);
        hosted_ = l.totalBorrowed == 0;
        if (!hosted_) return false;
        assertEq(l.unrealizedInterestCut, 0, _label("the pass that liquidates the last loan writes the whole cut off"));
        assertEq(
            IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0),
            l.protocolFeesAccumulated,
            _label("a side unwound by liquidation realizes its whole pot")
        );
        _cutDriftCheck(_label("unwound"));
    }

    function _feeEpochsOnCell(BatchCell memory c, uint256 seed) internal returns (bool hosted_) {
        _startOnCell(c, "fee epochs", seed);
        bool isToken0 = _rand(2) == 0;
        hosted_ = _ladder(borrower, isToken0, 3, _farOffset(), 1).length != 0;
        if (!hosted_) return false;
        _warp(1 days + _rand(5 days));
        _exec(address(this), address(pair), abi.encodeCall(IUniPoolPairCore.updateState, ()));
        _cutDriftCheck(_label("first epoch"));
        uint256 firstEpoch = _unpaidRay(_cutDriftLedger(isToken0));
        uint24 firstFee = _cutDriftLedger(isToken0).protocolInterestFeePips;
        InterestParams memory raised = _params(20_000);
        raised.protocolInterestFeePips = RAISED_INTEREST_FEE_PIPS;
        _setRates(isToken0, raised);
        _warp(1 days + _rand(5 days));
        _exec(address(this), address(pair), abi.encodeCall(IUniPoolPairCore.updateState, ()));
        _assertTwoEpochCut(isToken0, firstEpoch, firstFee);
        _closeAll();
        if (_debtOf(isToken0) != 0) return true;
        _assertClosedSidesAreZero();
        _cutDriftCheck(_label("closed"));
    }

    function _assertTwoEpochCut(bool isToken0, uint256 firstEpoch, uint24 firstFee) internal view {
        Ledger memory l = _cutDriftLedger(isToken0);
        uint256 unpaid = _unpaidRay(l);
        int256 booked = int256(uint256(l.unrealizedInterestCut) * CUT_DRIFT_WEI)
            + int256(uint256(l.interestCutFraction) * CUT_DRIFT_CARRY_UNIT);
        int256 epochs =
            int256(uint256(firstFee) * firstEpoch + uint256(RAISED_INTEREST_FEE_PIPS) * (unpaid - firstEpoch));
        uint256 below = cutDrift[isToken0 ? 0 : 1].below;
        uint256 above = cutDrift[isToken0 ? 0 : 1].above;
        assertLe(booked - epochs, int256(above), _label("two-epoch cut: tracked over the cut each epoch booked"));
        assertGe(booked - epochs, -int256(below), _label("two-epoch cut: tracked under the cut each epoch booked"));
        assertGt(
            FixedPointMathLib.dist(booked, int256(uint256(RAISED_INTEREST_FEE_PIPS) * unpaid)),
            below + above,
            _label("the booked cut is not re-priced at the new fee")
        );
    }

    function _startOnCell(BatchCell memory c, string memory name, uint256 seed) internal {
        _openCell(c);
        _scenario(string.concat("cut drift ", name));
        rng = seed;
        _cutDriftStart();
    }

    function _closeAndAssertZero() internal {
        _closeAll();
        _assertClosedSidesAreZero();
        _cutDriftCheck(_label("closed"));
    }

    function _assertClosedSidesAreZero() internal view {
        for (uint256 side; side < 2; ++side) {
            Ledger memory l = _cutDriftLedger(side == 0);
            if (l.totalBorrowed != 0) continue;
            assertEq(l.unrealizedInterestCut, 0, _label("the repay that closes the last loan cashes the whole cut"));
            assertEq(
                IUniPoolPair(address(pair)).getRealizedFeeReserve(side == 0),
                l.protocolFeesAccumulated,
                _label("a side closed by repays realizes its whole pot")
            );
        }
    }

    function _setRates(bool isToken0, InterestParams memory params) internal {
        _exec(
            address(this), address(factory), abi.encodeCall(IUniPoolFactory.setInterestRates, (params, _side(isToken0)))
        );
    }

    function _dueLadder(bool isToken0) internal returns (uint256 opened_) {
        uint128 amount = uint128(FixedPointMathLib.max(_usualAmount(isToken0) / 50, 4 * _minAmount(isToken0)));
        for (uint256 i; i < DUE_TICKS; ++i) {
            if (_borrowOne(borrower2, isToken0, amount, _liquidationTick(isToken0, int16(int256(2 + i))))) ++opened_;
        }
    }

    function _farOffset() internal view returns (int16 offset_) {
        uint256 room = uint256(int256(type(int16).max) - pair.getTickBuffer()) / 4;
        offset_ = int16(int256(FixedPointMathLib.min(uint256(int256(_ticksPerPercent())) * 60, room)));
    }

    function _debtOf(bool isToken0) internal view returns (uint256 debt_) {
        debt_ = _cutDriftLedger(isToken0).totalBorrowed;
    }

    function _unpaidRay(Ledger memory l) internal pure returns (uint256 unpaid_) {
        uint256 whole = FixedPointMathLib.fullMulDiv(l.scaledBorrow, l.interestMultiplier, RAY);
        unpaid_ = (whole - l.totalBorrowed) * RAY + mulmod(l.scaledBorrow, l.interestMultiplier, RAY);
    }
}
