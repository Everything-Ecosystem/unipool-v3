// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { TickGrid, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract ExecVersionsHarness {
    function bump(bool isToken0, int24 tick, bool isLent) external {
        TokenStorage storage side = _side(isToken0);
        (uint232 version,) = ExecVersions._read(side, tick, isLent);
        ExecVersions._bump(side, tick, isLent, version);
    }

    function bumpFrom(bool isToken0, int24 tick, bool isLent, uint256 version) external {
        ExecVersions._bump(_side(isToken0), tick, isLent, version);
    }

    function setTag(bool isToken0, int24 tick, bool isLent, uint8 tag) external {
        ExecVersions._setTag(_side(isToken0), tick, isLent, tag);
    }

    function read(bool isToken0, int24 tick, bool isLent) external view returns (uint232 version_, uint8 tag_) {
        (version_, tag_) = ExecVersions._read(_side(isToken0), tick, isLent);
    }

    function _side(bool isToken0) private view returns (TokenStorage storage side_) {
        side_ = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
    }
}

contract ExecVersionsSlotTest is Test {
    uint24 internal constant FINEST_TIER = 17;

    ExecVersionsHarness internal harness;

    function setUp() public {
        harness = new ExecVersionsHarness();
    }

    function testFuzz_setTag_writesTheSlotItsPairTickShares(int24 tick, bool isLent) public {
        int24 even = _even(int24(bound(tick, -TickMath.TICK_CAP, TickMath.TICK_CAP)));
        bytes32 slot = _slotWritten(even, isLent);
        assertEq(_slotWritten(even + 1, !isLent), slot, "2k and 2k + 1 share a slot");
        assertEq(_slotWritten(even, !isLent), slot, "both legs of a tick share its slot");
        assertNotEq(_slotWritten(even - 1, isLent), slot, "2k - 1 belongs to the slot below");
        assertNotEq(_slotWritten(even + 2, isLent), slot, "2k + 2 belongs to the slot above");
    }

    function testFuzz_read_keepsTheFourLegsOfASlotApart(int24 tick, uint8 tagSeed) public {
        int24 even = _even(int24(bound(tick, -TickMath.TICK_CAP, TickMath.TICK_CAP)));
        int24[4] memory ticks = [even, even, even + 1, even + 1];
        bool[4] memory lent = [true, false, true, false];
        uint8[4] memory tags;
        for (uint256 i; i < 4; ++i) {
            tags[i] = uint8(1 + (uint256(tagSeed) + 5 * i) % 15);
            harness.setTag(true, ticks[i], lent[i], tags[i]);
        }
        for (uint256 i; i < 4; ++i) {
            for (uint256 k; k <= i; ++k) {
                harness.bump(true, ticks[i], lent[i]);
            }
        }
        harness.setTag(true, ticks[0], lent[0], tags[0]);
        harness.setTag(true, ticks[3], lent[3], tags[3]);
        for (uint256 i; i < 4; ++i) {
            (uint232 version, uint8 tag) = harness.read(true, ticks[i], lent[i]);
            assertEq(version, i + 1, "each leg keeps its own version");
            assertEq(tag, i == 0 || i == 3 ? tags[i] : 0, "each leg keeps its own tag, a bump clears it");
            (version, tag) = harness.read(false, ticks[i], lent[i]);
            assertEq(version, 0, "the other side is untouched");
            assertEq(tag, 0, "the other side is untouched");
        }
        _assertUntouched(even - 1);
        _assertUntouched(even + 2);
    }

    function test_bump_revertsPastTheLastVersion() public {
        int24[2] memory ticks = [int24(7), int24(-7)];
        for (uint256 i; i < 2; ++i) {
            int24 tick = ticks[i];
            harness.bumpFrom(true, tick, false, ExecVersions.MAX_VERSION - 1);
            harness.setTag(true, tick, false, ExecMath.SLOT_OPEN | ExecMath.SLOT_POT | ExecMath.SLOT_FRESH);
            (uint232 version, uint8 tag) = harness.read(true, tick, false);
            assertEq(version, ExecVersions.MAX_VERSION, "the last version");
            assertEq(tag, ExecMath.SLOT_OPEN | ExecMath.SLOT_POT | ExecMath.SLOT_FRESH, "the widest tag");
            (version, tag) = harness.read(true, tick, true);
            assertEq(version | tag, 0, "the lent leg is untouched");
            (version, tag) = harness.read(true, tick - 1, false);
            assertEq(version | tag, 0, "the pair tick is untouched");
            vm.expectRevert(SafeCastLib.Overflow.selector);
            harness.bumpFrom(true, tick, false, ExecVersions.MAX_VERSION);
        }
    }

    function test_read_gridBoundTicksKeepTheirOwnLegs() public {
        TickGrid[2] memory grids = [OnePercentGrid.GRID, TickMath._buildGrid(TickMath._calcLnBase(FINEST_TIER), 1)];
        for (uint256 g; g < 2; ++g) {
            uint256 snap = vm.snapshotState();
            int24[4] memory ticks = [
                TickMath._minTick(grids[g]),
                TickMath._minTick(grids[g]) + 1,
                TickMath._maxTick(grids[g]) - 1,
                TickMath._maxTick(grids[g])
            ];
            for (uint256 i; i < 4; ++i) {
                for (uint256 k; k <= i; ++k) {
                    harness.bump(true, ticks[i], i < 2);
                }
                harness.setTag(true, ticks[i], i >= 2, ExecMath.SLOT_DRAINED);
            }
            for (uint256 i; i < 4; ++i) {
                (uint232 version, uint8 tag) = harness.read(true, ticks[i], i < 2);
                assertEq(version, i + 1, "a bound tick keeps its own version");
                assertEq(tag, 0, "its bumped leg is untagged");
                (version, tag) = harness.read(true, ticks[i], i >= 2);
                assertEq(version, 0, "its other leg keeps its version");
                assertEq(tag, ExecMath.SLOT_DRAINED, "its other leg keeps its tag");
            }
            vm.revertToState(snap);
        }
    }

    function _slotWritten(int24 tick, bool isLent) internal returns (bytes32 slot_) {
        vm.record();
        harness.setTag(true, tick, isLent, ExecMath.SLOT_OPEN);
        (, bytes32[] memory writes) = vm.accesses(address(harness));
        assertEq(writes.length, 1, "one slot written");
        slot_ = writes[0];
    }

    function _assertUntouched(int24 tick) internal view {
        for (uint256 i; i < 4; ++i) {
            (uint232 version, uint8 tag) = harness.read(i < 2, tick, i % 2 == 0);
            assertEq(version | tag, 0, "a neighbouring slot is untouched");
        }
    }

    function _even(int24 tick) internal pure returns (int24 even_) {
        even_ = tick % 2 == 0 ? tick : tick - 1;
    }
}
