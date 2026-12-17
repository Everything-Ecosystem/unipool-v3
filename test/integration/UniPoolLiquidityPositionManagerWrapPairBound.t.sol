// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolLiquidityPositionManagerWrapPairBoundTest is UniPoolLiquidityPositionManagerFixture {
    UniPoolPairFillHarness internal other;
    MockERC20 internal otherToken0;
    int24 internal otherTick;

    function setUp() public override {
        super.setUp();
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        a.mint(address(this), 1_000_000e18);
        b.mint(address(this), 1_000_000e18);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        (IUniPoolPair created,) =
            createOpenPair(factory, address(t0), address(t1), _tier(), 1_000_000e18, 1_000_000e18, lp);
        other = UniPoolPairFillHarness(address(created));
        (IERC20 first,) = created.getTokens();
        otherToken0 = address(first) == address(t0) ? t0 : t1;
        otherTick = TickMath._calcTickAtPrice(other.spotWad(), TickMath.Rounding.Down, tickGrid) - 2;
    }

    function _placeOnTheOtherPair(address who) internal returns (uint128 shares_) {
        otherToken0.mint(who, BID);
        vm.startPrank(who);
        otherToken0.approve(address(other), BID);
        (shares_,,) = other.placeLiquidity(otherTick, BID, 0, 0, who);
        vm.stopPrank();
    }

    function _legCount(uint256 tokenId) internal view returns (uint256 count_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        count_ = legs.length;
    }

    function test_wrap_byAnOperatorIntoATokenOfAnotherPair_isRefusedPairMismatchAndMovesNothing() public {
        int24 tick = _spotTick() - 2;
        uint256 alices = _mintNft(alice, _one(tick, BID, 0));
        vm.prank(alice);
        manager.setApprovalForAll(carol, true);
        uint128 shares = _placeOnTheOtherPair(carol);

        vm.prank(carol);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerPairMismatch.selector);
        other.transferLiquidity(otherTick, shares, address(manager), abi.encode(alices));
    }

    function _createdTokenId(Vm.Log[] memory logs) internal view returns (uint256 tokenId_) {
        uint256 created;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(manager)
                    && logs[i].topics[0] == IUniPoolLiquidityPositionManager.PositionCreated.selector
            ) {
                tokenId_ = uint256(logs[i].topics[1]);
                ++created;
            }
        }
        assertEq(created, 1, "the data-less wrap created exactly one token");
    }

    function test_wrap_intoATokenBoundToTheOtherPair_admitsThatPairAndRefusesTheFirst() public {
        uint128 shares = _placeOnTheOtherPair(carol);
        uint128 half = shares / 2;
        vm.startPrank(carol);
        vm.recordLogs();
        other.transferLiquidity(otherTick, half, address(manager), "");
        uint256 carols = _createdTokenId(vm.getRecordedLogs());
        assertEq(manager.ownerOf(carols), carol, "the data-less wrap opened carol's token");
        (address boundPair,) = manager.getPosition(carols);
        assertEq(boundPair, address(other), "the data-less wrap bound the token to the other pair");

        other.transferLiquidity(otherTick, shares - half, address(manager), abi.encode(carols));
        vm.stopPrank();
        assertEq(_legOf(carols, otherTick).shares, shares, "the same pair's shares joined the leg");
        assertEq(_legCount(carols), 1, "into the one leg");

        int24 tick = _spotTick() - 2;
        (uint128 firstShares,,) = _deposit(carol, tick, BID, 0);
        vm.prank(carol);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerPairMismatch.selector);
        pair.transferLiquidity(tick, firstShares, address(manager), abi.encode(carols));
    }

    function test_wrap_byAnOperatorIntoATokenOfTheSamePair_isAdmittedAndCreditsTheHoldersToken() public {
        int24 tick = _spotTick() - 2;
        uint256 alices = _mintNft(alice, _one(tick, BID, 0));
        uint128 legBefore = _legOf(alices, tick).shares;
        vm.prank(alice);
        manager.approve(carol, alices);
        (uint128 shares,,) = _deposit(carol, tick, ASK, 0);

        vm.prank(carol);
        pair.transferLiquidity(tick, shares, address(manager), abi.encode(alices));
        _okManager("operator wrap");

        assertEq(manager.ownerOf(alices), alice, "the token stays alice's");
        assertEq(_legOf(alices, tick).shares, legBefore + shares, "carol's shares joined alice's leg");
        assertEq(_liveShares(carol, tick), 0, "carol holds none of them directly");
        assertEq(manager.balanceOf(carol), 0, "no token was opened for carol");
    }
}
