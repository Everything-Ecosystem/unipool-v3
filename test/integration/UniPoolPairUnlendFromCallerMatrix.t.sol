// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairUnlendFromCallerMatrixTest is UniPoolPairFillFixture {
    uint256 internal constant ASSETS = 10_000e18;
    uint128 internal constant PROBE = 1e18;

    address internal alice = address(0xA71CE);
    address internal spender = address(0x5E4D);
    address internal stranger = address(0x57A2);

    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public override {
        super.setUp();
        (address s0, address s1) = IUniPoolPair(address(pair)).getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        supply1 = UniPoolSupplyToken(s1);
        _fund(alice);
        _fund(spender);
        _fund(stranger);
        _deposit(alice, true);
        _deposit(alice, false);
    }

    function test_unlendFrom_everyNonOwnSideCaller_revertsOnBothSides() public {
        for (uint256 side; side < 2; ++side) {
            bool isToken0 = side == 0;
            address otherSatellite = isToken0 ? address(supply1) : address(supply0);
            address[3] memory callers = [alice, stranger, otherSatellite];
            for (uint256 c; c < callers.length; ++c) {
                vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
                vm.prank(callers[c]);
                pair.unlendSharesFrom(isToken0, alice, PROBE, alice);

                vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
                vm.prank(callers[c]);
                pair.unlendAssetsFrom(isToken0, alice, PROBE, alice);
            }
        }
    }

    function test_unlendFrom_theSidesOwnSatellite_withTheSameArgumentsPasses() public {
        for (uint256 side; side < 2; ++side) {
            bool isToken0 = side == 0;
            address ownSatellite = isToken0 ? address(supply0) : address(supply1);
            (, uint128 sharesBefore,) = IUniPoolPair(address(pair)).getSupplyPosition(alice, isToken0);

            vm.prank(ownSatellite);
            (, uint128 principalByShares) = pair.unlendSharesFrom(isToken0, alice, PROBE, alice);
            vm.prank(ownSatellite);
            (uint128 sharesByAssets,) = pair.unlendAssetsFrom(isToken0, alice, PROBE, alice);

            (, uint128 sharesAfter,) = IUniPoolPair(address(pair)).getSupplyPosition(alice, isToken0);
            assertGt(principalByShares, 0, "the redeem door drew principal");
            assertEq(sharesBefore - sharesAfter, PROBE + sharesByAssets, "both doors drew the owner's position");
        }
    }

    function test_withdraw_ownerAsActorDoesNotLeakIntoTheSpendersLaterDirectExit() public {
        uint256 aliceHeld = supply0.balanceOf(alice);
        uint256 spenderHeld = _deposit(spender, true);
        vm.prank(alice);
        supply0.approve(spender, aliceHeld);

        vm.prank(spender);
        uint256 burnedForAlice = supply0.withdraw(ASSETS / 2, spender, alice);
        uint256 spenderCash = token0.balanceOf(spender);
        vm.prank(spender);
        (uint128 burnedForSpender,) = pair.unlendAssets(true, uint128(ASSETS / 4), spender);

        assertEq(supply0.balanceOf(alice), aliceHeld - burnedForAlice, "the owner lost only what was withdrawn");
        assertEq(supply0.balanceOf(spender), spenderHeld - burnedForSpender, "the direct exit drew the spender");
        assertEq(token0.balanceOf(spender) - spenderCash, ASSETS / 4, "and paid the spender exactly");
        (uint128 aliceRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(alice, true);
        assertGt(aliceRaw, 0, "the owner still holds principal");
    }

    function test_withdraw_ownerAsActorDoesNotLeakIntoAThirdPartysLaterDirectExit() public {
        uint256 aliceHeld = supply0.balanceOf(alice);
        uint256 strangerHeld = _deposit(stranger, true);
        vm.prank(alice);
        supply0.approve(spender, aliceHeld);

        vm.prank(spender);
        uint256 burnedForAlice = supply0.withdraw(ASSETS / 2, spender, alice);
        vm.prank(stranger);
        pair.unlendShares(true, uint128(strangerHeld), stranger);

        assertEq(supply0.balanceOf(alice), aliceHeld - burnedForAlice, "the owner lost only what was withdrawn");
        assertEq(supply0.balanceOf(stranger), 0, "the later direct exit drew its own caller");
    }

    function _fund(address who) internal {
        token0.mint(who, 10_000_000e18);
        token1.mint(who, 10_000_000e18);
        vm.startPrank(who);
        token0.approve(address(supply0), type(uint256).max);
        token1.approve(address(supply1), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(address who, bool isToken0) internal returns (uint256 shares_) {
        vm.prank(who);
        shares_ = (isToken0 ? supply0 : supply1).deposit(ASSETS, who);
    }
}
