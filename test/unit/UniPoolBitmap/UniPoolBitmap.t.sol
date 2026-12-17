// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";

contract UniPoolBitmapHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    UniPoolBitmap.Bitmap internal bitmap;

    function set(uint256 index) external {
        bitmap.set(index);
    }

    function unset(uint256 index) external {
        bitmap.unset(index);
    }

    function get(uint256 index) external view returns (bool) {
        return bitmap.get(index);
    }

    function findLastSet(uint256 upTo, uint256 floorIndex) external view returns (uint256) {
        return bitmap.findLastSet(upTo, floorIndex);
    }

    function findFirstSet(uint256 from, uint256 ceilIndex) external view returns (uint256) {
        return bitmap.findFirstSet(from, ceilIndex);
    }

    function searchStart(uint256 from, uint256 to, bool down) external view returns (uint256) {
        return bitmap.searchStart(from, to, down);
    }

    function findLastSetFromSearchStart(uint256 upTo, uint256 floorIndex) external view returns (uint256) {
        uint256 start = bitmap.searchStart(upTo, floorIndex, true);
        return start == UniPoolBitmap.NOT_FOUND ? start : bitmap.findLastSet(start, floorIndex);
    }

    function findFirstSetFromSearchStart(uint256 from, uint256 ceilIndex) external view returns (uint256) {
        uint256 start = bitmap.searchStart(from, ceilIndex, false);
        return start == UniPoolBitmap.NOT_FOUND ? start : bitmap.findFirstSet(start, ceilIndex);
    }

    function top() external view returns (uint256) {
        return bitmap.top;
    }

    function mid(uint256 region) external view returns (uint256) {
        return bitmap.mid[region];
    }

    function word(uint256 wordIndex) external view returns (uint256) {
        return bitmap.map.map[wordIndex];
    }

    function wordOf(uint256 index) external view returns (uint256) {
        return bitmap.wordOf(index);
    }
}

contract UniPoolBitmapFullWriteHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    UniPoolBitmap.Bitmap internal bitmap;

    function set(uint256 index) external {
        uint256 home = UniPoolBitmap.HOME_REGION;
        assembly ("memory-safe") {
            mstore(0x00, shr(8, index))
            mstore(0x20, bitmap.slot)
            let slot := keccak256(0x00, 0x40)
            sstore(slot, or(sload(slot), shl(and(index, 0xff), 1)))
            let region := shr(16, index)
            slot := add(add(bitmap.slot, 2), region)
            let midWord := sload(slot)
            let bit := shl(and(shr(8, index), 0xff), 1)
            if iszero(and(midWord, bit)) {
                sstore(slot, or(midWord, bit))
                if iszero(or(midWord, eq(region, home))) {
                    let topSlot := add(bitmap.slot, 1)
                    sstore(topSlot, or(sload(topSlot), shl(region, 1)))
                }
            }
        }
    }

    function unset(uint256 index) external {
        bitmap.unset(index);
    }

    function top() external view returns (uint256) {
        return bitmap.top;
    }

    function mid(uint256 region) external view returns (uint256) {
        return bitmap.mid[region];
    }

    function word(uint256 wordIndex) external view returns (uint256) {
        return bitmap.map.map[wordIndex];
    }
}

contract TestUniPoolBitmap is Test {
    uint256 internal constant MAX_INDEX = (1 << 24) - 1;
    uint256 internal constant HOME = UniPoolBitmap.HOME_REGION;
    uint256 internal constant NOT_FOUND = UniPoolBitmap.NOT_FOUND;
    uint256 internal constant OPS = 24;
    uint256 internal constant MAP_SLOT = 0;
    uint256 internal constant TOP_SLOT = 1;
    uint256 internal constant MID_SLOT = 2;

    struct Model {
        uint256[] keys;
        bool[] isSet;
        uint256 count;
    }

    UniPoolBitmapHarness internal h;

    function setUp() public {
        h = new UniPoolBitmapHarness();
    }

    function _regions() internal pure returns (uint256[7] memory regions_) {
        regions_ = [uint256(0x00), 0x01, 0x7f, HOME, 0x81, 0xfe, 0xff];
    }

    function _words() internal pure returns (uint256[4] memory words_) {
        words_ = [uint256(0x00), 0x01, 0x80, 0xff];
    }

    function _spread(uint256 seed) internal pure returns (uint256 index_) {
        uint256 region = _regions()[seed % 7];
        uint256 wordInRegion = _words()[(seed >> 8) % 4];
        uint256 bit = (seed >> 16) % 2 == 0 ? [uint256(0x00), 0x01, 0x80, 0xff][(seed >> 24) % 4] : (seed >> 32) & 0xff;
        index_ = (region << 16) | (wordInRegion << 8) | bit;
    }

    function _nudge(uint256 index, uint256 seed) internal pure returns (uint256 index_) {
        uint256 delta = (seed >> 40) % 3;
        if ((seed >> 48) % 2 == 0) index_ = index + delta > MAX_INDEX ? MAX_INDEX : index + delta;
        else index_ = index < delta ? 0 : index - delta;
    }

    function _apply(Model memory m, uint256 seed) internal {
        uint256 index = _spread(seed);
        bool doSet = seed >> 255 == 0;
        if (doSet) h.set(index);
        else h.unset(index);
        for (uint256 i = 0; i < m.count; i++) {
            if (m.keys[i] == index) {
                m.isSet[i] = doSet;
                return;
            }
        }
        m.keys[m.count] = index;
        m.isSet[m.count] = doSet;
        m.count++;
    }

    function _run(uint256[OPS] memory ops) internal returns (Model memory m_) {
        m_ = Model({ keys: new uint256[](OPS), isSet: new bool[](OPS), count: 0 });
        for (uint256 i = 0; i < OPS; i++) {
            _apply(m_, ops[i]);
        }
    }

    function _refFindLastSet(Model memory m, uint256 upTo, uint256 floorIndex) internal pure returns (uint256 index_) {
        index_ = NOT_FOUND;
        for (uint256 i = 0; i < m.count; i++) {
            uint256 k = m.keys[i];
            if (m.isSet[i] && k >= floorIndex && k <= upTo && (index_ == NOT_FOUND || k > index_)) index_ = k;
        }
    }

    function _refFindFirstSet(Model memory m, uint256 from, uint256 ceilIndex) internal pure returns (uint256 index_) {
        index_ = NOT_FOUND;
        for (uint256 i = 0; i < m.count; i++) {
            uint256 k = m.keys[i];
            if (m.isSet[i] && k >= from && k <= ceilIndex && k < index_) index_ = k;
        }
    }

    function _assertSearches(Model memory m, uint256 a, uint256 b) internal view {
        assertEq(h.findLastSet(a, b), _refFindLastSet(m, a, b), "findLastSet diverges from the reference");
        assertEq(h.findFirstSet(b, a), _refFindFirstSet(m, b, a), "findFirstSet diverges from the reference");
        assertEq(h.findLastSet(b, a), _refFindLastSet(m, b, a), "findLastSet diverges on the swapped bounds");
        assertEq(h.findFirstSet(a, b), _refFindFirstSet(m, a, b), "findFirstSet diverges on the swapped bounds");
        _assertSearchStarts(m, a, b);
        _assertSearchStarts(m, b, a);
    }

    function _assertSearchStarts(Model memory m, uint256 a, uint256 b) internal view {
        uint256 downStart = h.searchStart(a, b, true);
        if (downStart != NOT_FOUND) assertLe(downStart, a, "searchStart down passes its near bound");
        uint256 upStart = h.searchStart(b, a, false);
        if (upStart != NOT_FOUND) assertGe(upStart, b, "searchStart up passes its near bound");
        assertEq(h.findLastSetFromSearchStart(a, b), _refFindLastSet(m, a, b), "searchStart down skips a set bit");
        assertEq(h.findFirstSetFromSearchStart(b, a), _refFindFirstSet(m, b, a), "searchStart up skips a set bit");
    }

    function _mapSlot(uint256 wordIndex) internal pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(wordIndex, MAP_SLOT));
    }

    function _midSlot(uint256 region) internal pure returns (bytes32 slot_) {
        slot_ = bytes32(MID_SLOT + region);
    }

    function _assertNeverTouchesTop(bytes32[] memory reads, bytes32[] memory writes) internal pure {
        for (uint256 i = 0; i < reads.length; i++) {
            assertNotEq(reads[i], bytes32(TOP_SLOT), "top read");
        }
        for (uint256 i = 0; i < writes.length; i++) {
            assertNotEq(writes[i], bytes32(TOP_SLOT), "top written");
        }
    }

    function testFuzz_setUnsetSearch_matchesTheReferenceAcrossRegions(
        uint256[OPS] memory ops,
        uint256[4] memory queries
    ) public {
        Model memory m = _run(ops);
        _assertSearches(m, _nudge(_spread(queries[0]), queries[0]), _nudge(_spread(queries[1]), queries[1]));
        _assertSearches(m, queries[2] & MAX_INDEX, queries[3] & MAX_INDEX);
        for (uint256 i = 0; i < m.count; i++) {
            assertEq(h.get(m.keys[i]), m.isSet[i], "get diverges from the reference");
            _assertSearches(m, m.keys[i], 0);
            _assertSearches(m, m.keys[i], MAX_INDEX);
        }
    }

    function testFuzz_summaries_trackTheMapAcrossRegions(uint256[OPS] memory ops) public {
        _run(ops);
        uint256[7] memory regions = _regions();
        uint256[4] memory words = _words();
        uint256 top = h.top();
        uint256 regionMask;
        assertEq(top & (uint256(1) << HOME), 0, "HOME recorded in top");
        for (uint256 i = 0; i < regions.length; i++) {
            uint256 r = regions[i];
            regionMask |= uint256(1) << r;
            uint256 midWord = h.mid(r);
            uint256 wordMask;
            for (uint256 j = 0; j < words.length; j++) {
                uint256 w = words[j];
                wordMask |= uint256(1) << w;
                assertEq(midWord & (uint256(1) << w) != 0, h.word((r << 8) | w) != 0, "mid bit desynced from its word");
            }
            assertEq(midWord & ~wordMask, 0, "mid bit for an untouched word");
            if (r != HOME) assertEq(top & (uint256(1) << r) != 0, midWord != 0, "top bit desynced from its mid word");
        }
        assertEq(top & ~regionMask, 0, "top bit for an untouched region");
    }

    function testFuzz_set_leavesTheSummariesOfTheFullWrite(uint256[OPS] memory ops) public {
        UniPoolBitmapFullWriteHarness full = new UniPoolBitmapFullWriteHarness();
        for (uint256 i = 0; i < OPS; i++) {
            uint256 index = _spread(ops[i]);
            if (ops[i] >> 255 == 0) {
                h.set(index);
                full.set(index);
            } else {
                h.unset(index);
                full.unset(index);
            }
            assertEq(h.word(index >> 8), full.word(index >> 8), "map word diverges from the full write");
            assertEq(h.mid(index >> 16), full.mid(index >> 16), "mid word diverges from the full write");
            assertEq(h.top(), full.top(), "top diverges from the full write");
        }
    }

    function testFuzz_wordOf_agreesWithGetOnEveryIndexOfTheWord(uint256[OPS] memory ops, uint256 q) public {
        _run(ops);
        uint256 wordIndex = _spread(q) >> 8;
        uint256 word = h.wordOf(wordIndex << 8);
        assertEq(word, h.word(wordIndex), "wordOf diverges from the raw word");
        for (uint256 bit = 0; bit < 256; bit++) {
            uint256 index = (wordIndex << 8) | bit;
            assertEq(word & (1 << bit) != 0, h.get(index), "wordOf bit diverges from get");
            assertEq(h.wordOf(index), word, "every index in the word resolves to the same word");
        }
    }

    function test_wordOf_unwrittenWordReadsZero() public view {
        assertEq(h.wordOf(0), 0);
        assertEq(h.wordOf(MAX_INDEX), 0);
    }

    function test_setUnset_homeRegionNeverTouchesTop() public {
        uint256 index = (HOME << 16) | 0x1234;
        vm.record();
        h.set(index);
        h.set(index + 1);
        h.unset(index);
        h.unset(index + 1);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        _assertNeverTouchesTop(reads, writes);
        assertEq(h.mid(HOME), 0);
        assertEq(h.top(), 0);
    }

    function test_set_homeRegionWritesTheMapWordThenTheMidWord() public {
        uint256 index = (HOME << 16) | 0x1234;
        vm.record();
        h.set(index);
        (, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 2);
        assertEq(writes[0], _mapSlot(index >> 8));
        assertEq(writes[1], _midSlot(HOME));
    }

    function test_set_outsideHomeAlsoWritesTop() public {
        uint256 index = 0x7f1234;
        vm.record();
        h.set(index);
        (, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 3);
        assertEq(writes[0], _mapSlot(index >> 8));
        assertEq(writes[1], _midSlot(0x7f));
        assertEq(writes[2], bytes32(TOP_SLOT));
        assertEq(h.top(), uint256(1) << 0x7f);
    }

    function test_set_populatedWordTouchesOnlyItsMapWord() public {
        uint256 index = 0x7f1234;
        h.set(index);
        vm.record();
        h.set(index + 1);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 1);
        assertEq(writes[0], _mapSlot(index >> 8));
        for (uint256 i = 0; i < reads.length; i++) {
            assertEq(reads[i], _mapSlot(index >> 8));
        }
    }

    function test_findLastSet_boundInTheCurrentRegionReadsWordMidWord() public {
        uint256 low = (HOME << 16) | 0x0105;
        uint256 high = (HOME << 16) | 0x3a07;
        h.set(low);
        vm.record();
        assertEq(h.findLastSet(high, HOME << 16), low);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 0);
        assertEq(reads.length, 3);
        assertEq(reads[0], _mapSlot(high >> 8));
        assertEq(reads[1], _midSlot(HOME));
        assertEq(reads[2], _mapSlot(low >> 8));
    }

    function test_findFirstSet_boundInTheCurrentRegionReadsWordMidWord() public {
        uint256 low = (HOME << 16) | 0x0105;
        uint256 high = (HOME << 16) | 0x3a07;
        h.set(high);
        vm.record();
        assertEq(h.findFirstSet(low, (HOME << 16) | 0xffff), high);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 0);
        assertEq(reads.length, 3);
        assertEq(reads[0], _mapSlot(low >> 8));
        assertEq(reads[1], _midSlot(HOME));
        assertEq(reads[2], _mapSlot(high >> 8));
    }

    function test_searchStart_downFromHomeReadsTheMidWordThenThePopulatedWord() public {
        uint256 low = (HOME << 16) | 0x0105;
        uint256 high = (HOME << 16) | 0x3a07;
        h.set(low);
        vm.record();
        assertEq(h.findLastSetFromSearchStart(high, HOME << 16), low);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 0);
        assertEq(reads.length, 2);
        assertEq(reads[0], _midSlot(HOME));
        assertEq(reads[1], _mapSlot(low >> 8));
    }

    function test_searchStart_upFromHomeReadsTheMidWordThenThePopulatedWord() public {
        uint256 low = (HOME << 16) | 0x0105;
        uint256 high = (HOME << 16) | 0x3a07;
        h.set(high);
        vm.record();
        assertEq(h.findFirstSetFromSearchStart(low, (HOME << 16) | 0xffff), high);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 0);
        assertEq(reads.length, 2);
        assertEq(reads[0], _midSlot(HOME));
        assertEq(reads[1], _mapSlot(high >> 8));
    }

    function test_searchStart_downFromOutsideHomeReadsTopThenTheNearestRegion() public {
        uint256 found = (HOME << 16) | 0x4242;
        h.set(found);
        h.set(0x6b0000);
        vm.record();
        assertEq(h.findLastSetFromSearchStart(0x86d3ff, 0x6b0000), found);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 0);
        assertEq(reads.length, 3);
        assertEq(reads[0], bytes32(TOP_SLOT));
        assertEq(reads[1], _midSlot(HOME));
        assertEq(reads[2], _mapSlot(found >> 8));
    }

    function test_searchStart_upFromOutsideHomeReadsTopThenTheNearestRegion() public {
        uint256 found = (HOME << 16) | 0x4242;
        h.set(found);
        h.set(0x86ffff);
        vm.record();
        assertEq(h.findFirstSetFromSearchStart(0x6bda00, 0x86ffff), found);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        assertEq(writes.length, 0);
        assertEq(reads.length, 3);
        assertEq(reads[0], bytes32(TOP_SLOT));
        assertEq(reads[1], _midSlot(HOME));
        assertEq(reads[2], _mapSlot(found >> 8));
    }

    function test_searchStart_downStartsAtTheNearestWordWithinItsNearBound() public {
        h.set(0x80a010);
        h.set(0x801005);
        assertEq(h.searchStart(0x8090ff, 0x800000, true), 0x8010ff);
        h.set(0x86f010);
        h.set(0x861005);
        assertEq(h.searchStart(0x86d3ff, 0x6b0000, true), 0x8610ff);
    }

    function test_searchStart_upStartsAtTheNearestWordWithinItsNearBound() public {
        h.set(0x801010);
        h.set(0x80f005);
        assertEq(h.searchStart(0x804a00, 0x80ffff, false), 0x80f000);
        h.set(0x6b1010);
        h.set(0x6bf005);
        assertEq(h.searchStart(0x6bda00, 0x86ffff, false), 0x6bf000);
    }

    function test_searchStart_downFromAnEmptyHomeRegionNeverReadsTop() public {
        h.set(0x7f0000);
        vm.record();
        assertEq(h.findLastSetFromSearchStart((HOME << 16) | 0xffff, HOME << 16), NOT_FOUND);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        _assertNeverTouchesTop(reads, writes);
    }

    function test_searchStart_upFromAnEmptyHomeRegionNeverReadsTop() public {
        h.set(0x810000);
        vm.record();
        assertEq(h.findFirstSetFromSearchStart(HOME << 16, (HOME << 16) | 0xffff), NOT_FOUND);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        _assertNeverTouchesTop(reads, writes);
    }

    function test_searchStart_downFromAWordWhoseBitsAllLieBeyondTheBound() public {
        h.set(0x800164);
        h.set(0x7f0010);
        assertEq(h.findLastSetFromSearchStart(0x800163, 0), 0x7f0010);
        assertEq(h.findLastSetFromSearchStart(0x800163, 0x7f0011), NOT_FOUND);
        h.set(0x800100);
        assertEq(h.findLastSetFromSearchStart(0x800163, 0), 0x800100);
        h.set(0x860105);
        h.set(0x8601ff);
        assertEq(h.findLastSetFromSearchStart(0x8601fe, 0), 0x860105);
    }

    function test_searchStart_upFromAWordWhoseBitsAllLieBeyondTheBound() public {
        h.set(0x800164);
        h.set(0x810010);
        assertEq(h.findFirstSetFromSearchStart(0x800165, MAX_INDEX), 0x810010);
        assertEq(h.findFirstSetFromSearchStart(0x800165, 0x81000f), NOT_FOUND);
        h.set(0x8001ff);
        assertEq(h.findFirstSetFromSearchStart(0x800165, MAX_INDEX), 0x8001ff);
        h.set(0x6b0100);
        h.set(0x6b01f0);
        assertEq(h.findFirstSetFromSearchStart(0x6b0101, MAX_INDEX), 0x6b01f0);
    }

    function test_findLastSet_emptyHomeRegionNeverReadsTop() public {
        h.set(0x7f0000);
        vm.record();
        assertEq(h.findLastSet((HOME << 16) | 0xffff, HOME << 16), NOT_FOUND);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(h));
        _assertNeverTouchesTop(reads, writes);
    }

    function test_findLastSet_climbsPastAnEmptyHomeRegion() public {
        h.set(0x7f00ff);
        h.set(0x810001);
        assertEq(h.findLastSet(0x810000, 0), 0x7f00ff);
        assertEq(h.findLastSet(0x810000, 0x7f00ff), 0x7f00ff);
        assertEq(h.findLastSet(0x810000, 0x7f0100), NOT_FOUND);
    }

    function test_findFirstSet_climbsPastAnEmptyHomeRegion() public {
        h.set(0x7f00ff);
        h.set(0x810001);
        assertEq(h.findFirstSet(0x7f0100, MAX_INDEX), 0x810001);
        assertEq(h.findFirstSet(0x7f0100, 0x810001), 0x810001);
        assertEq(h.findFirstSet(0x7f0100, 0x810000), NOT_FOUND);
    }

    function test_findLastSet_climbsIntoAPopulatedHomeRegion() public {
        h.set(0x800042);
        h.set(0x7e0000);
        assertEq(h.findLastSet(0x81ffff, 0), 0x800042);
        h.unset(0x800042);
        assertEq(h.findLastSet(0x81ffff, 0), 0x7e0000);
    }

    function test_findFirstSet_climbsIntoAPopulatedHomeRegion() public {
        h.set(0x800042);
        h.set(0x820000);
        assertEq(h.findFirstSet(0x7e0000, MAX_INDEX), 0x800042);
        h.unset(0x800042);
        assertEq(h.findFirstSet(0x7e0000, MAX_INDEX), 0x820000);
    }

    function test_findLastSet_respectsTheFloorInsideAWord() public {
        h.set(0x800064);
        assertEq(h.findLastSet(0x8000c8, 0x800064), 0x800064);
        assertEq(h.findLastSet(0x8000c8, 0x800065), NOT_FOUND);
    }

    function test_findFirstSet_respectsTheCeilInsideAWord() public {
        h.set(0x800064);
        assertEq(h.findFirstSet(0x800001, 0x800064), 0x800064);
        assertEq(h.findFirstSet(0x800001, 0x800063), NOT_FOUND);
    }

    function test_findLastSet_floorAboveUpToFindsNothing() public {
        h.set(0x800005);
        assertEq(h.findLastSet(0x80000a, 0x800014), NOT_FOUND);
        assertEq(h.findLastSet(0x008000, 0x800000), NOT_FOUND);
    }

    function test_findFirstSet_ceilBelowFromFindsNothing() public {
        h.set(0x800014);
        assertEq(h.findFirstSet(0x80000a, 0x800005), NOT_FOUND);
        assertEq(h.findFirstSet(0xff0000, 0x80ffff), NOT_FOUND);
    }

    function test_boundaryIndices() public {
        h.set(0);
        h.set(MAX_INDEX);
        assertEq(h.findFirstSet(0, MAX_INDEX), 0);
        assertEq(h.findLastSet(MAX_INDEX, 0), MAX_INDEX);
        assertEq(h.findFirstSet(1, MAX_INDEX), MAX_INDEX);
        assertEq(h.findLastSet(MAX_INDEX - 1, 0), 0);
        assertEq(h.top(), (uint256(1) << 0xff) | 1);
        h.unset(0);
        h.unset(MAX_INDEX);
        assertEq(h.findFirstSet(0, MAX_INDEX), NOT_FOUND);
        assertEq(h.findLastSet(MAX_INDEX, 0), NOT_FOUND);
        assertEq(h.top(), 0);
        assertEq(h.mid(0), 0);
        assertEq(h.mid(0xff), 0);
    }
}
