// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";

contract UniPoolPairSetPriceDecaySettleTest is UniPoolPairPriceSurfaceFixture {
    uint64 internal constant SHORTEST = 1;
    uint64 internal constant LONGEST = FactoryConstants.MAX_PRICE_DECAY;

    int16 internal constant TICK_BUFFER_FOR_THE_SHORTEST_WINDOW = 21;

    struct Band {
        uint256 priceBuy;
        uint256 priceSell;
    }

    function setUp() public override {
        super.setUp();
        factory.setTickBuffer(TICK_BUFFER_FOR_THE_SHORTEST_WINDOW, _pairs());
    }

    function _band() internal view returns (Band memory band_) {
        (band_.priceBuy, band_.priceSell) = views.getPriceBand();
    }

    function _displaceBelowTheBand() internal returns (uint256 anchor_, uint256 spot_) {
        Band memory closed = _band();
        assertEq(closed.priceBuy, closed.priceSell, "the band starts closed");
        _swap(false, 200_000e18);
        Band memory held = _band();
        assertEq(held.priceBuy, closed.priceBuy, "a swap of the block moved the upper anchor");
        (anchor_, spot_) = (held.priceBuy, pair.spotWad());
        assertLt(spot_, anchor_ * 99 / 100, "the swap left the spot under the band");
    }

    function _assertSettlesAtTheOldWindowFirst(uint64 oldDecay, uint64 newDecay, uint256 elapsed)
        internal
        returns (Band memory settled_)
    {
        if (oldDecay != DefaultPairConfig.PRICE_DECAY) factory.setPriceDecay(oldDecay, _pairs());
        (uint256 anchor, uint256 spot) = _displaceBelowTheBand();
        vm.warp(vm.getBlockTimestamp() + elapsed);
        uint256 expectedBuy = anchor - (anchor - spot) * elapsed / oldDecay;

        uint256 snapshot = vm.snapshotState();
        views.updateState();
        Band memory keeper = _band();
        factory.setPriceDecay(newDecay, _pairs());
        Band memory keeperThenSet = _band();
        vm.revertToState(snapshot);

        vm.recordLogs();
        factory.setPriceDecay(newDecay, _pairs());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        settled_ = _band();

        assertEq(keeper.priceBuy, expectedBuy, "a keeper's update decays the window at the old decay");
        assertEq(keeper.priceSell, spot, "a keeper's update captures the spot under the band");
        assertEq(keeperThenSet.priceBuy, keeper.priceBuy, "the setter after a keeper moved the band");
        assertEq(settled_.priceBuy, expectedBuy, "the setter alone decays the pending window at the old decay");
        assertEq(settled_.priceSell, spot, "the setter alone captures the spot under the band");
        assertGt(settled_.priceBuy, spot, "the band is still open");
        assertEq(views.getPriceDecay(), newDecay);
        assertEq(views.getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the pending window is settled");
        _assertTheHeartbeatCarriesTheSettledBand(logs, settled_, spot);
    }

    function _assertTheHeartbeatCarriesTheSettledBand(Vm.Log[] memory logs, Band memory settled, uint256 spot)
        internal
        view
    {
        (bool updated, uint256 updatedAt) = _first(logs, IUniPoolPairCore.PriceDecayUpdated.selector);
        (bool synced, uint256 syncedAt) = _first(logs, IUniPoolPairCore.AccrualSync.selector);
        assertTrue(updated && synced, "the setter announces the decay and the settled band");
        assertGt(syncedAt, updatedAt, "the sync heartbeat comes last");
        (,,,, uint256 priceBuy, uint256 priceSell, uint256 bandSpot) =
            abi.decode(logs[syncedAt].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        assertEq(priceBuy, settled.priceBuy, "AccrualSync: priceBuy");
        assertEq(priceSell, settled.priceSell, "AccrualSync: priceSell");
        assertEq(bandSpot, spot, "AccrualSync: the spot the band decayed toward");
    }

    function test_setPriceDecay_toTheShortestWindow_settlesThePendingWindowAtTheOldDecay() public {
        Band memory settled = _assertSettlesAtTheOldWindowFirst(DefaultPairConfig.PRICE_DECAY, SHORTEST, 60);
        uint256 spot = settled.priceSell;

        vm.warp(vm.getBlockTimestamp() + 1);
        views.updateState();

        Band memory closed = _band();
        assertEq(closed.priceBuy, spot, "one second on, a one second window closed the band");
        assertEq(closed.priceSell, spot);
    }

    function test_setPriceDecay_toTheLongestWindow_settlesThePendingWindowAtTheOldDecay() public {
        Band memory settled = _assertSettlesAtTheOldWindowFirst(DefaultPairConfig.PRICE_DECAY, LONGEST, 60);
        uint256 spot = settled.priceSell;

        vm.warp(vm.getBlockTimestamp() + 1);
        views.updateState();
        Band memory next = _band();
        assertEq(
            next.priceBuy, settled.priceBuy - (settled.priceBuy - spot) / LONGEST, "one second of the longest window"
        );
        assertEq(next.priceSell, spot);

        vm.warp(vm.getBlockTimestamp() + LONGEST - 1);
        views.updateState();
        next = _band();
        assertGt(next.priceBuy, spot, "the band closed one second short of the longest window");

        vm.warp(vm.getBlockTimestamp() + LONGEST);
        views.updateState();
        next = _band();
        assertEq(next.priceBuy, spot, "a whole longest window closes the band");
    }

    function test_setPriceDecay_fromTheLongestWindow_settlesThePendingWindowAtTheOldDecay() public {
        Band memory settled = _assertSettlesAtTheOldWindowFirst(LONGEST, SHORTEST, 1800);

        vm.warp(vm.getBlockTimestamp() + 1);
        views.updateState();

        assertEq(_band().priceBuy, settled.priceSell, "one second on, a one second window closed the band");
    }

    function test_setPriceDecay_toTheSameWindow_settlesThePendingWindow() public {
        Band memory settled =
            _assertSettlesAtTheOldWindowFirst(DefaultPairConfig.PRICE_DECAY, DefaultPairConfig.PRICE_DECAY, 30);

        vm.warp(vm.getBlockTimestamp() + 30);
        views.updateState();

        uint256 spot = settled.priceSell;
        assertEq(
            _band().priceBuy,
            settled.priceBuy - (settled.priceBuy - spot) * 30 / DefaultPairConfig.PRICE_DECAY,
            "the next window decays from where the settle left the band"
        );
    }

    function test_setPriceDecay_afterAWholeOldWindow_closesTheBandWhateverTheNewDecay() public {
        (, uint256 spot) = _displaceBelowTheBand();
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);

        factory.setPriceDecay(LONGEST, _pairs());

        Band memory closed = _band();
        assertEq(closed.priceBuy, spot, "a whole old window had passed");
        assertEq(closed.priceSell, spot);
    }
}
