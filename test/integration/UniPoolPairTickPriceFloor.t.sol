// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";

contract UniPoolPairTickPriceFloorTest is UniPoolPairAvailabilityFixture {
    int24 internal minTick;
    uint256 internal minPrice;
    uint256 internal lastMultiplierRoundingUpToTheFloor;

    function setUp() public override {
        super.setUp();
        uint64 lnBase;
        (lnBase, minTick,,) = _views().getTickGrid();
        minPrice = WAD / lnBase;
        lastMultiplierRoundingUpToTheFloor = (minPrice * RAY - 1) / (minPrice - 1);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function test_calcPriceAtTick_lowestTickAtParIsTheGridFloorInBothRoundings() public view {
        assertEq(_views().calcPriceAtTick(minTick, RAY, RAY, false), minPrice);
        assertEq(_views().calcPriceAtTick(minTick, RAY, RAY, true), minPrice);
    }

    function test_calcPriceAtTick_lowestTickRoundedDownRevertsPriceTooSmallOnOneWeiOfInterest() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        _views().calcPriceAtTick(minTick, RAY + 1, RAY, false);
    }

    function test_calcPriceAtTick_lowestTickRoundedUpRevertsPriceTooSmallOnceTheQuotientLosesAWholeWei() public {
        assertEq(_views().calcPriceAtTick(minTick, lastMultiplierRoundingUpToTheFloor, RAY, true), minPrice);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        _views().calcPriceAtTick(minTick, lastMultiplierRoundingUpToTheFloor + 1, RAY, true);
    }
}
