// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairOrderBatchFixture } from "./UniPoolPairOrderBatchFixture.sol";

contract UniPoolPairOrderBatchMatrixTest is UniPoolPairOrderBatchFixture {
    function _cellOf(uint256 tierIndex, uint256 preset) internal pure returns (Cell memory cell_) {
        uint256 h = uint256(keccak256(abi.encode(tierIndex, preset, false)));
        cell_ = _cell((h & ~uint256(0xff00ffff)) | tierIndex | (preset << 8));
    }

    function _lifecycle(uint256 seed) internal {
        Grid memory g = _place(alice, 12 + seed % 9, 0x155 & (seed >> 8));
        _assertGrid(g, "placed");
        _fillLevel(g, 0, 4000);
        _fillLevel(g, 1, 4000);
        _fillLevel(g, 2, 20_000);
        _assertGrid(g, "filled");
        _collect(alice, g.firstId);
        _collect(alice, g.firstId + 2);
        Order memory sliced = OrderBook.getOrder(pair, g.firstId + 4);
        (uint128 min0,) = pair.getMinTokenAmounts();
        if (!sliced.isLent && sliced.inputAmount > 4 * min0) _cancel(alice, g.firstId + 4, sliced.inputAmount / 3);
        _transfer(alice, g.firstId + 3, bob);
        _transfer(bob, g.firstId + 3, carol);
        _transfer(alice, g.firstId + 11, bob);
        _assertGrid(g, "mid life");
        _exitAll(alice, g);
        _exitAll(bob, g);
        _exitAll(carol, g);
        _assertGrid(g, "exited");
        for (uint256 k; k < g.batches.length; ++k) {
            assertEq(_record(_key(g.batches[k])), bytes32(0), "every record is deleted once its orders left");
        }
    }

    function _tierRows(uint256 tierIndex) internal {
        uint256 root = vm.snapshotState();
        for (uint256 preset; preset < 10; ++preset) {
            _open(_cellOf(tierIndex, preset));
            _lifecycle(uint256(keccak256(abi.encode(tierIndex, preset, uint256(0)))));
            vm.revertToState(root);
        }
    }

    function test_records_holdAcrossTheCurves_tier17() public {
        _tierRows(0);
    }

    function test_records_holdAcrossTheCurves_tier100() public {
        _tierRows(1);
    }

    function test_records_holdAcrossTheCurves_tier500() public {
        _tierRows(2);
    }

    function test_records_holdAcrossTheCurves_tier1000() public {
        _tierRows(3);
    }

    function test_records_holdAcrossTheCurves_tier3000() public {
        _tierRows(4);
    }

    function test_records_holdAcrossTheCurves_tier10000() public {
        _tierRows(5);
    }

    function testFuzz_doors_refuseAnyTamperedWord_recordUntouched(uint256 seed, uint256 wordSeed, uint256 mask) public {
        _open(_cell(seed));
        Grid memory g = _place(alice, 2 + seed % 12, seed >> 40);
        uint256 k = (seed >> 20) % g.batches.length;
        bytes memory batch = g.batches[k];
        uint256 word = wordSeed % (batch.length / 32);
        vm.assume(mask != 0);
        bytes memory tampered = _withWord(batch, word, _word(batch, word) ^ mask);
        uint256 id = (_key(batch) & ~ORDER) + (wordSeed >> 128) % _count(batch);
        bytes32 record = _record(_key(batch));
        vm.prank(alice);
        try pair.cancelOrder(id, 0, false, address(0), tampered) {
            assertTrue(false, "a tampered detail is accepted");
        } catch (bytes memory reason) {
            assertTrue(
                bytes4(reason) == IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector
                    || bytes4(reason) == IUniPoolPairCore.UniPoolPairOrderNotFound.selector,
                "a tampered detail is refused"
            );
        }
        assertEq(_record(_key(batch)), record, "the record is untouched");
        _check("tampered");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lifecycle_recordsMatchTheirEventsOnARandomCell(uint256 seed) public {
        _open(_cell(seed));
        if ((seed >> 36) & 1 == 1) _trySeason();
        _lifecycle(seed);
    }
}
