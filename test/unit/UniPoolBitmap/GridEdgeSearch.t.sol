// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";

contract GridEdgeSearchHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    UniPoolBitmap.Bitmap internal bitmap;

    function set(int24 tick) external {
        bitmap.set(Utils._calcBitmapIndex(tick));
    }

    function unset(int24 tick) external {
        bitmap.unset(Utils._calcBitmapIndex(tick));
    }

    function searchFromMinTick(TickGrid grid, bool fromSummary) external view returns (uint256) {
        uint256 upTo = Utils._calcBitmapIndex(TickMath._minTick(grid));
        uint256 floorIndex = Utils._calcBitmapIndex(TickMath._maxTick(grid));
        if (fromSummary) upTo = bitmap.searchStart(upTo, floorIndex, true);
        return upTo == UniPoolBitmap.NOT_FOUND ? upTo : bitmap.findLastSet(upTo, floorIndex);
    }

    function searchFromMaxTick(TickGrid grid, bool fromSummary) external view returns (uint256) {
        uint256 from = Utils._calcBitmapIndex(TickMath._maxTick(grid));
        uint256 ceilIndex = Utils._calcBitmapIndex(TickMath._minTick(grid));
        if (fromSummary) from = bitmap.searchStart(from, ceilIndex, false);
        return from == UniPoolBitmap.NOT_FOUND ? from : bitmap.findFirstSet(from, ceilIndex);
    }
}

contract GridEdgeSearchTest is Test {
    uint256 internal constant BOOK_OPS = 24;

    GridEdgeSearchHarness internal h;

    function setUp() public {
        h = new GridEdgeSearchHarness();
    }

    function _grid(uint24 tier) internal pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(tier), 1);
    }

    function _tierGrid(uint256 seed) internal pure returns (TickGrid grid_) {
        uint24[5] memory tiers = [uint24(100_000), 10_000, 3000, 1000, 100];
        grid_ = _grid(tiers[seed % tiers.length]);
    }

    function _book(TickGrid grid, uint256[BOOK_OPS] memory ops) internal {
        int256 minTick = TickMath._minTick(grid);
        int256 maxTick = TickMath._maxTick(grid) - 1;
        int256 center = bound(int256(ops[0] >> 16), minTick, maxTick);
        int24[BOOK_OPS] memory placed;
        uint256 count;
        for (uint256 i = 1; i < BOOK_OPS; i++) {
            uint256 op = ops[i];
            uint256 kind = op % 8;
            if (kind == 7 && count != 0) {
                h.unset(placed[(op >> 8) % count]);
                continue;
            }
            int256 offset = int256(uint256(uint16(op >> 16)));
            int256 tick;
            if (kind == 6) tick = minTick + offset % 512;
            else if (kind == 5) tick = maxTick - offset % 512;
            else if (kind < 2) tick = bound(int256(op >> 32), minTick, maxTick);
            else tick = center + offset - 0x8000;
            tick = bound(tick, minTick, maxTick);
            h.set(int24(tick));
            placed[count++] = int24(tick);
        }
    }

    function _reads(TickGrid grid, bool fromMinTick, bool fromSummary) internal returns (uint256 count_) {
        vm.record();
        if (fromMinTick) h.searchFromMinTick(grid, fromSummary);
        else h.searchFromMaxTick(grid, fromSummary);
        (bytes32[] memory reads,) = vm.accesses(address(h));
        count_ = reads.length;
    }

    function _assertReads(
        TickGrid grid,
        uint256 plainFromMin,
        uint256 plainFromMax,
        uint256 summaryFromMin,
        uint256 summaryFromMax
    ) internal {
        assertEq(_reads(grid, true, false), plainFromMin, "plain search from minTick");
        assertEq(_reads(grid, false, false), plainFromMax, "plain search from maxTick");
        assertEq(_reads(grid, true, true), summaryFromMin, "summary search from minTick");
        assertEq(_reads(grid, false, true), summaryFromMax, "summary search from maxTick");
    }

    function testFuzz_searchStart_matchesThePlainSearchFromEitherGridEdge(
        uint256 tierSeed,
        uint256[BOOK_OPS] memory ops
    ) public {
        TickGrid grid = _tierGrid(tierSeed);
        _book(grid, ops);
        assertEq(h.searchFromMinTick(grid, true), h.searchFromMinTick(grid, false), "search from minTick");
        assertEq(h.searchFromMaxTick(grid, true), h.searchFromMaxTick(grid, false), "search from maxTick");
    }

    function test_searchStart_findsNothingOnAnEmptyBook() public view {
        for (uint256 i = 0; i < 5; i++) {
            TickGrid grid = _tierGrid(i);
            assertEq(h.searchFromMinTick(grid, true), UniPoolBitmap.NOT_FOUND);
            assertEq(h.searchFromMaxTick(grid, true), UniPoolBitmap.NOT_FOUND);
        }
    }

    function test_searchStart_findsTheEdgeTicksThemselves() public {
        for (uint256 i = 0; i < 5; i++) {
            TickGrid grid = _tierGrid(i);
            int24 minTick = TickMath._minTick(grid);
            int24 maxTick = TickMath._maxTick(grid) - 1;
            h.set(minTick);
            h.set(maxTick);
            assertEq(h.searchFromMinTick(grid, true), Utils._calcBitmapIndex(minTick));
            assertEq(h.searchFromMaxTick(grid, true), Utils._calcBitmapIndex(maxTick));
            h.unset(minTick);
            h.unset(maxTick);
        }
    }

    function test_searchStart_skipsTheEdgeWordOnAOnePercentGrid() public {
        h.set(-7);
        h.set(7);
        _assertReads(_grid(10_000), 3, 3, 2, 2);
    }

    function test_searchStart_skipsTheEdgeWordInHomeAndTheEdgeRegionOutsideOnAThirtyBasisPointGrid() public {
        h.set(-7);
        h.set(7);
        _assertReads(_grid(3000), 3, 5, 2, 3);
    }

    function test_searchStart_skipsTheEdgeWordAndRegionOnABasisPointGrid() public {
        h.set(-7);
        h.set(7);
        _assertReads(_grid(100), 5, 5, 3, 3);
    }
}
