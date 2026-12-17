// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairNeverPausedDoorsTest is UniPoolPairFillFixture {
    uint64 internal constant EVERY_ASSIGNED_BIT = (uint64(1) << 31) - 1;
    uint256 internal constant WINDOW = 30 days;

    address internal stranger = address(0x57A6);

    IUniPoolPair internal views;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _pauseAll() internal {
        factory.pause(Constants.PAUSE_ALL, _pairs());
    }

    function _accrued() internal view returns (bytes memory encoded_) {
        (uint256 yield0, uint256 yield1) = views.getLastYieldAccumulator();
        (uint256 gross0, uint256 gross1) = views.getAccumulatedProtocolFees();
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        encoded_ = abi.encode(
            views.getInterestMultiplier0(),
            views.getInterestMultiplier1(),
            views.getTotalBorrowed1(),
            yield0,
            yield1,
            gross0,
            gross1,
            priceBuy,
            priceSell,
            views.getLastUpdateTimestamp()
        );
    }

    function _expectInvalidMask() internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
    }

    function test_pauseAll_invalidateNoncesWritesTheWordAndAnnouncesIt() public {
        _pauseAll();

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.NoncesInvalidated(borrower, 3, 0xff);
        vm.prank(borrower);
        pair.invalidateNonces(3, 0xff);
        assertEq(views.getNonceBitmap(borrower, 3), 0xff, "the word is written");

        vm.prank(borrower);
        pair.invalidateNonces(3, 0xf00);
        assertEq(views.getNonceBitmap(borrower, 3), 0xfff, "a second call adds its bits");
        assertEq(views.getNonceBitmap(borrower, 2), 0, "the neighbouring word");
        assertEq(views.getNonceBitmap(stranger, 3), 0, "another owner's word");
    }

    function test_pauseAll_updateStateAccruesExactlyAsOnAnOpenPair() public {
        _openToken1Loan(borrower, 90_000e18, 4);
        uint256 settleAt = vm.getBlockTimestamp() + WINDOW;
        uint256 start = vm.snapshotState();

        vm.warp(settleAt);
        pair.updateState();
        bytes memory open = _accrued();
        assertGt(views.getInterestMultiplier1(), RAY, "the window accrues on the open pair");

        vm.revertToState(start);
        _pauseAll();
        vm.warp(settleAt);
        pair.updateState();

        assertEq(views.getLastUpdateTimestamp(), settleAt, "the accrual clock");
        assertEq(_accrued(), open, "the multipliers, the accumulators, the protocol's cut and the band");
    }

    function test_setPaused_everyAssignedBitWithoutTheUnassignedOnesIsRefused() public {
        _expectInvalidMask();
        factory.pause(EVERY_ASSIGNED_BIT, _pairs());
        _expectInvalidMask();
        factory.pause(Constants.PAUSE_ALL & ~(uint64(1) << 63), _pairs());
        _expectInvalidMask();
        factory.pause(Constants.PAUSE_ALL & ~(uint64(1) << 31), _pairs());
        assertEq(views.getPausedMask(), 0, "a refused mask writes nothing");

        factory.pause(EVERY_ASSIGNED_BIT & ~Constants.PAUSE_LIQUIDATION_GROUP, _pairs());
        assertEq(
            views.getPausedMask(),
            Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT | Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES,
            "every assigned bit but the liquidation pair is a mask the pair takes"
        );
    }

    function test_setPaused_fromPauseAllClearingOnlyAnUnassignedBitIsRefused() public {
        _pauseAll();

        _expectInvalidMask();
        factory.unpause(uint64(1) << 31, _pairs());
        _expectInvalidMask();
        factory.unpause(uint64(1) << 63, _pairs());
        _expectInvalidMask();
        factory.unpause(~EVERY_ASSIGNED_BIT, _pairs());
        assertEq(views.getPausedMask(), Constants.PAUSE_ALL, "a refused mask writes nothing");
    }

    function test_setPaused_aCallWithNoFlagLeavesTheMaskAndStillAnnouncesIt() public {
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.PausedMaskUpdated(0);
        factory.pause(0, _pairs());
        assertEq(views.getPausedMask(), 0, "an open pair stays open");

        factory.pause(Constants.PAUSE_SWAP, _pairs());
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.PausedMaskUpdated(Constants.PAUSE_SWAP);
        factory.pause(0, _pairs());
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.PausedMaskUpdated(Constants.PAUSE_SWAP);
        factory.unpause(0, _pairs());
        assertEq(views.getPausedMask(), Constants.PAUSE_SWAP, "the set bit stays");

        _pauseAll();
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.PausedMaskUpdated(Constants.PAUSE_ALL);
        factory.unpause(0, _pairs());
        assertEq(views.getPausedMask(), Constants.PAUSE_ALL, "a fully paused pair stays fully paused");
    }
}
