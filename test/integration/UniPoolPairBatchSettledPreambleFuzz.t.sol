// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";

import { Action, LiquidationResult, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolPairBatchSettledPreambleActions } from "./UniPoolPairBatchSettledPreamble.t.sol";
import { BatchCell, BatchOutcome } from "./UniPoolPairBatchSettledPreambleFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

function randomBatchCell(uint256 seed) pure returns (BatchCell memory cell_) {
    uint24[6] memory tiers = [uint24(17), 100, 500, 1000, 3000, OnePercentGrid.TIER];
    cell_ = BatchCell({
        tier: tiers[seed % 6],
        curve: uint8((seed >> 8) % 10),
        decimals: uint8((seed >> 24) % 5),
        fees: uint8((seed >> 32) % 6)
    });
}

uint256 constant SEEDED_CELLS = 12;

contract UniPoolPairBatchSettledPreambleFuzzTest is UniPoolPairBatchSettledPreambleActions {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: OnePercentGrid.TIER, curve: 4, decimals: 0, fees: 0 });
    }

    function _hosted(LoanId[] memory ids) internal pure override returns (bool hosted_) {
        hosted_ = ids.length != 0;
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_batch_randomWalkOnAnyCellMatchesItsSplit(uint256 cellSeed, uint256 walkSeed) public {
        _walkOnCell(cellSeed, walkSeed);
    }

    function testFuzz_moveLoanTick_destinationIsNeverDue(uint256 cellSeed, uint256 seed) public {
        _movesOnCell(cellSeed, seed);
    }

    /// @dev The fuzz walk on drawn cells and walks, kept in the fast suite, which runs no fuzz test.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_batch_seededWalksOnDrawnCellsMatchTheirSplit() public {
        for (uint256 i; i < SEEDED_CELLS; ++i) {
            uint256 root = vm.snapshotState();
            _walkOnCell(uint256(keccak256(abi.encode("walk cell", i))), uint256(keccak256(abi.encode("walk", i))));
            vm.revertToState(root);
        }
    }

    /// @dev The fuzz move on drawn cells and moves, kept in the fast suite, which runs no fuzz test.
    function test_moveLoanTick_seededDestinationsAreNeverDue() public {
        for (uint256 i; i < SEEDED_CELLS; ++i) {
            uint256 root = vm.snapshotState();
            _movesOnCell(uint256(keccak256(abi.encode("move cell", i))), uint256(keccak256(abi.encode("move", i))));
            vm.revertToState(root);
        }
    }

    function _walkOnCell(uint256 cellSeed, uint256 walkSeed) internal {
        _openCell(randomBatchCell(cellSeed));
        _scenario(string.concat("fuzz walk ", vm.toString(walkSeed)));
        rng = walkSeed;
        _walk(walkSeed, 40);
    }

    function _movesOnCell(uint256 cellSeed, uint256 seed) internal {
        _openCell(randomBatchCell(cellSeed));
        _scenario(string.concat("fuzz move ", vm.toString(seed)));
        rng = seed;
        for (uint256 i; i < 4; ++i) {
            _ladder(address(this), _rand(2) == 0, 1 + _rand(3), int16(int256(_rand(30))), 1);
        }
        for (uint256 i; i < 3; ++i) {
            if (_rand(2) == 0) _randomSwap();
            if (_rand(2) == 0) _warp(_rand(3 days));
        }
        if (_rand(3) == 0) {
            bytes memory rates = abi.encodeCall(
                IUniPoolFactory.setInterestRates, (_params(uint32(_rand(90_000))), _side(_rand(2) == 0))
            );
            _exec(address(this), address(factory), rates);
        }
        _warp(1 + _rand(1 hours));
        _exec(address(this), address(pair), abi.encodeCall(IUniPoolPairCore.stabilize, ()));
        if (!_nothingDue()) return;
        LoanId[] memory live = _liveOf(address(this));
        for (uint256 i; i < live.length && i < 4; ++i) {
            LoanInfo memory loan = pair.getLoan(live[i]);
            int24 target = _target(live[i], loan);
            if (target == type(int24).min || target == loan.tick) continue;
            Action[] memory actions = new Action[](2);
            actions[0] = _move(live[i], target);
            actions[1] = _toggle(live[(i + 1) % live.length]);
            (, BatchOutcome memory batch) =
                _compare(string.concat("move to ", vm.toString(int256(target))), address(this), actions);
            if (!batch.ok) continue;
            assertTrue(_nothingDue(), _label("a moved-to tick is never due"));
        }
    }

    function _target(LoanId loanId, LoanInfo memory loan) internal returns (int24 target_) {
        uint256 r = _rand(3);
        if (r == 0) return _lowestAdmittedTick(loanId);
        if (r == 1) return loan.tick + int24(int256(_rand(9))) - 4;
        int16 buffer = pair.getTickBuffer();
        int24 strict = _liquidationTick(loan.isToken0, -buffer);
        target_ = strict - 3 + int24(int256(_rand(uint256(int256(buffer)) + 8)));
    }

    function _nothingDue() internal returns (bool nothing_) {
        uint256 snap = vm.snapshotState();
        LiquidationResult memory r = pair.liquidate(type(uint256).max);
        vm.revertToState(snap);
        nothing_ = r.liquidatedTicks0 + r.liquidatedTicks1 == 0 && !r.parked0 && !r.parked1;
    }
}

contract UniPoolPairBatchSettledPreambleInvariantTest is UniPoolPairBatchSettledPreambleActions {
    uint256 public batches;
    uint256 public matchedBatches;

    function _cell() internal view override returns (BatchCell memory cell_) {
        cell_ = randomBatchCell(vm.envOr("BATCH_SETTLED_PREAMBLE_CELL_SEED", uint256(0)));
    }

    function _hosted(LoanId[] memory ids) internal pure override returns (bool hosted_) {
        hosted_ = ids.length != 0;
    }

    function setUp() public override {
        super.setUp();
        console2.log("cell", cellName);
        _scenario("invariant");
        _cutDriftStart();
        for (uint256 j; j < 6; ++j) {
            _randomBorrow();
        }
        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = this.handleBorrow.selector;
        selectors[1] = this.handleSwap.selector;
        selectors[2] = this.handleWarp.selector;
        selectors[3] = this.handleBatch.selector;
        selectors[4] = this.handleAdmin.selector;
        selectors[5] = this.handleSupply.selector;
        targetSelector(FuzzSelector({ addr: address(this), selectors: selectors }));
        targetContract(address(this));
    }

    function handleBorrow(uint256 seed) external {
        try this.step(0, seed) { } catch { }
    }

    function handleSwap(uint256 seed) external {
        try this.step(1, seed) { } catch { }
    }

    function handleWarp(uint256 seed) external {
        try this.step(2, seed) { } catch { }
    }

    function handleSupply(uint256 seed) external {
        try this.step(3, seed) { } catch { }
    }

    function handleAdmin(uint256 seed) external {
        try this.step(4, seed) { } catch { }
    }

    function step(uint256 kind, uint256 seed) external {
        require(msg.sender == address(this), "the handlers' own step");
        rng = seed;
        if (kind == 0) _randomBorrow();
        else if (kind == 1) _randomSwap();
        else if (kind == 2) _randomWarp();
        else if (kind == 3) _randomSupply();
        else _randomAdmin();
    }

    /// @dev The invariant's handler sequences on drawn cells, kept in the fast suite, which runs no invariant test.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_batch_seededHandlerSequencesMatchTheirSplit() public {
        for (uint256 i; i < SEEDED_CELLS; ++i) {
            uint256 root = vm.snapshotState();
            _openCell(randomBatchCell(uint256(keccak256(abi.encode("handler cell", i)))));
            _scenario("seeded handlers");
            _cutDriftStart();
            for (uint256 j; j < 6; ++j) {
                _randomBorrow();
            }
            for (uint256 depth; depth < 30; ++depth) {
                uint256 seed = uint256(keccak256(abi.encode("handler", i, depth)));
                uint256 kind = seed % 6;
                if (kind == 0) this.handleBorrow(seed);
                else if (kind == 1) this.handleSwap(seed);
                else if (kind == 2) this.handleWarp(seed);
                else if (kind == 3) this.handleSupply(seed);
                else if (kind == 4) this.handleAdmin(seed);
                else this.handleBatch(seed);
            }
            invariant_everyBatchMatchesItsSplitAndThePoolIsNotShort();
            invariant_interestCutStaysWithinItsDriftBudget();
            vm.revertToState(root);
        }
    }

    function handleBatch(uint256 seed) external {
        rng = seed;
        ++batches;
        _randomBatch(batches);
        matchedBatches = batches;
    }

    function invariant_everyBatchMatchesItsSplitAndThePoolIsNotShort() public view {
        assertEq(matchedBatches, batches, "every handled batch matched its split");
        _assertPoolNotShort("invariant");
        _backed("invariant", 0);
    }

    function invariant_interestCutStaysWithinItsDriftBudget() public {
        _cutDriftCheck(_label("invariant"));
    }
}
