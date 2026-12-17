// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairLockReentryScenarios } from "./UniPoolPairLock.t.sol";

contract UniPoolPairLockReentryScenariosTest is UniPoolPairLockReentryScenarios {
    uint256 internal constant QUICK_CELLS = 6;

    function test_lockScenario_S0_plain_onSixCells() public {
        Row memory t = _runCells(0);
        _assertEveryQuickCellRan(t);
        assertGe(t.rMin, K, "the genesis composition keeps K raw units per side");
        assertLe(t.maxBasisPpm, 1e6 * 2 / K + 1, "ratio error within 2 / K");
    }

    function test_lockScenario_S1_roundTripFees_onSixCells() public {
        Row memory t = _runCells(1);
        _assertEveryQuickCellRan(t);
        assertGe(t.rMin, K, "fees only grow the reserve per LP");
    }

    function test_lockScenario_S2_drift_onThreeCells() public {
        Row memory t = _runCells(2, _driftCells());
        assertGe(t.runs, 3 * 3, "every drift level re-enters");
    }

    function test_lockScenario_S3_imbalanceOneToTen_onSixCells() public {
        Row memory t = _runCells(30);
        assertEq(t.runs, 2 * QUICK_CELLS, "every 1:10 row re-enters, both directions");
        assertGe(t.rMinRealistic, 100, "a 1:10 exit keeps at least 100 raw units per side");
    }

    function test_lockScenario_S3_imbalanceOneToFifty_onSixCells() public {
        Row memory t = _runCells(31);
        assertEq(t.runs, 2 * QUICK_CELLS, "every 1:50 row re-enters, both directions");
        assertGe(t.rMinRealistic, 100, "a 1:50 exit keeps at least 100 raw units per side");
    }

    function test_lockScenario_S3_imbalanceAtTheBandEdge_onSixCells() public {
        Row memory t = _runCells(32);
        assertEq(t.runs + t.outOfRatio, 2 * QUICK_CELLS, "every band-edge row exits and is classified");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockScenario_S4_loanRepaidAfterThirtyDays_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(4));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockScenario_S5_writeOff_onTwoCells() public {
        Row memory t = _runCells(5, _writeOffCells());
        assertEq(t.runs + t.outOfRatio + t.refused, 10 * 2, "every write-off row is classified");
    }

    function test_lockScenario_S6_lentOrdersResting_onSixCells() public {
        Row memory t = _runCells(6);
        assertGt(t.runs, 0, "lent orders rest on some cells");
    }

    function test_lockScenario_S7_wallsHarvestedAfterExit_onSixCells() public {
        Row memory t = _runCells(7);
        assertGt(t.runs, 0, "walls rest on some cells");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockScenario_S8_singleAssetLenders_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(8));
    }

    function test_lockScenario_S9_dustHolders_onSixCells() public {
        Row memory t = _runCells(9);
        assertEq(t.runs, 3 * QUICK_CELLS, "every dust sink re-enters");
    }

    function test_lockScenario_S10_burnFees_onSixCells() public {
        Row memory t = _runCells(10);
        assertEq(t.runs, 3 * QUICK_CELLS, "every burn fee re-enters");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockScenario_S11_loansOpenAtExit_onSixCells() public {
        Row memory t = _runCells(11);
        assertGt(t.runs, 0, "loans price on some cells");
    }

    function test_lockScenario_S12_rampInProgress_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(12));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockScenario_S13_highAccrual_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(13));
    }

    function test_lockScenario_S14_twoCycles_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(14));
    }

    function test_lockScenario_S15_stalePrice_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(15));
    }

    function test_lockScenario_S16_routerReentry_onSixCells() public {
        _deployRouter();
        _assertEveryQuickCellRan(_runCells(16));
    }

    function test_lockScenario_S17_nearEmptyOps_onSixCells() public {
        _assertEveryQuickCellRan(_runCells(17));
    }

    function test_lockScenario_S18_roundTripsFasterThanTheBandDecays_onSixCells() public {
        Row memory t = _runCells(18);
        _assertEveryQuickCellRan(t);
        assertEq(t.flagged, QUICK_CELLS, "on every cell the walked priceSell refuses a buy within 50 round trips");
    }

    function test_quickCells_spanFiveDecimalPairsThreePegsAndBothSizes() public pure {
        uint256[QUICK_CELLS] memory cells = _quickCells();
        uint256 decimalPairs;
        uint256 pegs;
        uint256 sizes;
        for (uint256 i; i < QUICK_CELLS; ++i) {
            Cell memory c = _cell(cells[i]);
            assertFalse(c.duplicate, "a quick cell is one the matrix runs");
            decimalPairs |= 1 << (cells[i] / 14);
            pegs |= 1 << ((cells[i] / 2) % 7);
            sizes |= 1 << (cells[i] % 2);
        }
        assertEq(_bitsSet(decimalPairs), 5, "five decimal pairs");
        assertEq(_bitsSet(pegs), 3, "three pegs");
        assertEq(_bitsSet(sizes), 2, "both genesis sizes");
    }

    function _runCells(uint256 scenario) internal returns (Row memory t_) {
        uint256[QUICK_CELLS] memory quick = _quickCells();
        uint256[] memory cells = new uint256[](QUICK_CELLS);
        for (uint256 i; i < QUICK_CELLS; ++i) {
            cells[i] = quick[i];
        }
        t_ = _runCells(scenario, cells);
    }

    function _runCells(uint256 scenario, uint256[] memory cells) internal returns (Row memory t_) {
        vm.pauseGasMetering();
        t_.rMin = type(uint256).max;
        t_.rMinRealistic = type(uint256).max;
        for (uint256 i; i < cells.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            this.openCell(scenario, cells[i]);
            Row memory row = scenario == 5 ? _writeOffCell(cells[i]) : this.runCell(scenario, cells[i]);
            vm.revertToStateAndDelete(snapshot);
            t_ = _merge(t_, row);
        }
    }

    function _quickCells() internal pure returns (uint256[QUICK_CELLS] memory cells_) {
        cells_ = [uint256(34), 48, 104, 70, 94, 35];
    }

    function _driftCells() internal pure returns (uint256[] memory cells_) {
        cells_ = new uint256[](3);
        (cells_[0], cells_[1], cells_[2]) = (35, 70, 94);
    }

    function _writeOffCells() internal pure returns (uint256[] memory cells_) {
        cells_ = new uint256[](2);
        (cells_[0], cells_[1]) = (34, 48);
    }

    function _assertEveryQuickCellRan(Row memory t) internal pure {
        assertEq(t.runs, QUICK_CELLS, "every quick cell re-enters");
    }

    function _bitsSet(uint256 word) internal pure returns (uint256 count_) {
        for (; word != 0; word >>= 1) {
            count_ += word & 1;
        }
    }
}
