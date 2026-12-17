// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairPreviewInterestMultiplierTimestampTest is UniPoolPairFillFixture {
    IUniPoolPair internal views;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
    }

    function test_previewInterestMultiplier_beforeTheLastUpdateRevertsTimestampTooOld() public {
        uint256 lastUpdate = _accrue();
        assertEq(views.getTotalBorrowed0(), 0, "arrangement: token0 carries debt");
        assertEq(views.getTotalBorrowed1(), 0, "arrangement: token1 carries debt");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairTimestampTooOld.selector);
        views.previewInterestMultiplier0(lastUpdate - 1);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairTimestampTooOld.selector);
        views.previewInterestMultiplier1(lastUpdate - 1);
    }

    function test_previewInterestMultiplier_beforeTheLastUpdateRevertsOnASideWithDebt() public {
        _openToken1Loan(borrower, 90_000e18, 4);
        uint256 lastUpdate = _accrue();
        assertGt(views.getTotalBorrowed1(), 0, "arrangement: token1 carries no debt");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairTimestampTooOld.selector);
        views.previewInterestMultiplier1(lastUpdate - 1);
    }

    function test_previewInterestMultiplier_atTheLastUpdateReturnsTheStoredMultiplier() public {
        _openToken1Loan(borrower, 90_000e18, 4);
        uint256 lastUpdate = _accrue();
        uint256 stored1 = views.getInterestMultiplier1();
        assertGt(stored1, RAY, "arrangement: the token1 multiplier never moved");

        assertEq(
            views.previewInterestMultiplier1(lastUpdate), stored1, "the side with debt reads its stored multiplier"
        );
        assertEq(views.previewInterestMultiplier0(lastUpdate), RAY, "the side without debt reads the unit multiplier");
        assertEq(views.getInterestMultiplier0(), RAY, "arrangement: the token0 multiplier moved");
    }

    function _accrue() internal returns (uint256 lastUpdate_) {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        lastUpdate_ = views.getLastUpdateTimestamp();
        assertEq(lastUpdate_, vm.getBlockTimestamp(), "arrangement: the state was not updated in this block");
    }
}
