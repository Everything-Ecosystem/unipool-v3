// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { Order, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { ExecVersionsHarness } from "../unit/UniPoolPairExecVersions/ExecVersionsSlot.t.sol";
import { UniPoolPairOrderBatchFixture } from "./UniPoolPairOrderBatchFixture.sol";

contract UniPoolPairExecVersionWidthTest is UniPoolPairOrderBatchFixture {
    uint256 internal constant FIRST_UNRECORDABLE = 1 << 56;

    ExecVersionsHarness internal versions;

    function setUp() public override {
        super.setUp();
        _open(_defaultCell(100));
        versions = new ExecVersionsHarness();
    }

    function _setVersion(bool isToken0, int24 tick, bool isLent, uint256 version) internal {
        vm.record();
        versions.setTag(isToken0, tick, isLent, 0);
        (, bytes32[] memory writes) = vm.accesses(address(versions));
        assertEq(writes.length, 1, "setup: one version slot");
        bytes32 slot = writes[0];
        vm.store(address(versions), slot, vm.load(address(pair), slot));
        versions.bumpFrom(isToken0, tick, isLent, version - 1);
        vm.store(address(pair), slot, vm.load(address(versions), slot));
        uint232 read = isLent ? pair.getExecTickVersion(tick, isToken0) : pair.getExecTickVersionDead(tick, isToken0);
        assertEq(read, version, "setup: the pair reads the version written");
    }

    function _target(bool isToken0, bool isLent) internal view returns (int24 tick_, uint128 amount_) {
        tick_ = _levelTick(isToken0 ? 0 : 1, _spotTickNow());
        amount_ = isLent ? _lentSize(isToken0, tick_) : _unit(isToken0);
        assertGt(amount_, 0, "setup: the tick admits the order");
    }

    function test_placeOrder_atABucketVersionPastFiftySixBits_revertsTheVersionCast() public {
        for (uint256 i; i < 4; ++i) {
            (bool isToken0, bool isLent) = (i % 2 == 0, i >= 2);
            (int24 tick, uint128 amount) = _target(isToken0, isLent);
            _setVersion(isToken0, tick, isLent, FIRST_UNRECORDABLE);
            vm.prank(alice);
            vm.expectRevert(SafeCastLib.Overflow.selector);
            pair.placeOrder(isToken0, tick, amount, isLent, address(0));
            OrderPlacement[] memory entries = new OrderPlacement[](1);
            entries[0] = OrderPlacement({
                isLiquidity: false,
                inputIsToken0: isToken0,
                isLent: isLent,
                tick: tick,
                inputAmount: amount,
                amount0Max: 0,
                amount1Max: 0,
                minShares: 0
            });
            vm.prank(alice);
            vm.expectRevert(SafeCastLib.Overflow.selector);
            pair.placeOrders(entries, address(0));
        }
    }

    function test_placeOrder_atTheLastFiftySixBitVersion_recordsItWhole() public {
        for (uint256 i; i < 4; ++i) {
            (bool isToken0, bool isLent) = (i % 2 == 0, i >= 2);
            (int24 tick, uint128 amount) = _target(isToken0, isLent);
            _setVersion(isToken0, tick, isLent, FIRST_UNRECORDABLE - 1);
            vm.recordLogs();
            vm.prank(alice);
            (uint256 id,, bytes memory batch) = pair.placeOrder(isToken0, tick, amount, isLent, address(0));
            _ingest();
            Order memory order = pair.getOrder(batch, id);
            assertEq(order.bucketVersion, FIRST_UNRECORDABLE - 1, "the record holds the widest version whole");
            assertEq(order.isLent, isLent, "the order joined the leg the version was written on");
            assertEq(order.owner, alice, "the order is placed");
        }
        _check("orders at the last recordable version");
    }
}
