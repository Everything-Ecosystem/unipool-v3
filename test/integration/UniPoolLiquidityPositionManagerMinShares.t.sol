// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";

contract UniPoolLiquidityPositionManagerMinSharesTest is UniPoolLiquidityPositionManagerFixture {
    uint160 internal constant ALLOWANCE = 1_000_000e18;
    uint128 internal constant JOIN_MAX = 50_000e18;

    struct Holdings {
        uint256 balance0;
        uint256 balance1;
        uint256 allowance0;
        uint256 allowance1;
        uint256 tokens;
        uint256 cellShares;
        uint256 legShares;
    }

    function setUp() public override {
        super.setUp();
        _capAllowance(alice);
        _capAllowance(bob);
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function test_mint_minSharesEqualToThePreviewedShares_mintsExactlyThoseShares() public {
        int24 tick = _spotTick() - 2;
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, BID, 0);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(tick, BID, 0, shares);
        _fund(alice, deposits);

        vm.prank(alice);
        (uint256 tokenId, uint256 used0, uint256 used1) =
            manager.mint(address(pair), deposits, alice, vm.getBlockTimestamp());

        _okManager("mint at the floor");
        assertEq(shares, BID, "a one-sided genesis mints one share per unit");
        assertEq(_legOf(tokenId, tick).shares, shares, "the leg holds exactly the floor");
        assertEq(used0, BID, "the whole token0 maximum was taken");
        assertEq(used1, 0, "no token1 was taken");
        assertEq(token0.balanceOf(alice), 0, "alice paid the deposit");
        assertEq(_allowanceLeft(alice, true), ALLOWANCE - BID, "Permit2 debited the token0 pull");
        assertEq(_allowanceLeft(alice, false), ALLOWANCE, "no token1 was pulled through Permit2");
    }

    function test_mint_minSharesOneAboveThePreviewedShares_revertsWithThePairsSlippageError() public {
        int24 tick = _spotTick() - 2;
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, BID, 0);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(tick, BID, 0, shares + 1);
        _fund(alice, deposits);
        Holdings memory before = _holdings(alice, 0, tick);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        manager.mint(address(pair), deposits, alice, vm.getBlockTimestamp());

        _assertUnchanged(alice, 0, tick, before);
        assertEq(before.balance0, BID, "alice still holds the whole deposit");
        assertEq(before.allowance0, ALLOWANCE, "alice still holds the whole Permit2 allowance");
    }

    function test_mint_joiningATwoSidedCell_minSharesEqualToThePreviewedShares_mintsExactlyThoseShares() public {
        int24 tick = _spotTick();
        _sharedTwoSided(tick);
        (uint256 shares, uint256 need0, uint256 need1) = _views().previewLiquidityDeposit(tick, JOIN_MAX, JOIN_MAX);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(tick, JOIN_MAX, JOIN_MAX, shares);
        _fund(bob, deposits);

        vm.prank(bob);
        (uint256 tokenId, uint256 used0, uint256 used1) =
            manager.mint(address(pair), deposits, bob, vm.getBlockTimestamp());

        _okManager("join at the floor");
        assertGt(shares, 0, "the join mints shares");
        assertTrue(need0 < JOIN_MAX || need1 < JOIN_MAX, "the join leaves part of a maximum");
        assertEq(_legOf(tokenId, tick).shares, shares, "the leg holds exactly the floor");
        assertEq(used0, need0, "token0 taken as previewed");
        assertEq(used1, need1, "token1 taken as previewed");
        assertEq(token0.balanceOf(bob), JOIN_MAX - need0, "bob is refunded the unused token0");
        assertEq(token1.balanceOf(bob), JOIN_MAX - need1, "bob is refunded the unused token1");
        assertEq(_allowanceLeft(bob, true), ALLOWANCE - JOIN_MAX, "Permit2 debited the token0 maximum");
        assertEq(_allowanceLeft(bob, false), ALLOWANCE - JOIN_MAX, "Permit2 debited the token1 maximum");
    }

    function test_mint_joiningATwoSidedCell_minSharesOneAboveThePreviewedShares_revertsWithThePairsSlippageError()
        public
    {
        int24 tick = _spotTick();
        _sharedTwoSided(tick);
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, JOIN_MAX, JOIN_MAX);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(tick, JOIN_MAX, JOIN_MAX, shares + 1);
        _fund(bob, deposits);
        Holdings memory before = _holdings(bob, 0, tick);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        manager.mint(address(pair), deposits, bob, vm.getBlockTimestamp());

        _assertUnchanged(bob, 0, tick, before);
        assertEq(before.balance0, JOIN_MAX, "bob still holds the whole token0 maximum");
        assertEq(before.balance1, JOIN_MAX, "bob still holds the whole token1 maximum");
        assertEq(before.allowance0, ALLOWANCE, "bob still holds the whole token0 allowance");
        assertEq(before.allowance1, ALLOWANCE, "bob still holds the whole token1 allowance");
    }

    function test_mint_theFloorOfALaterDeposit_isForwardedToItsOwnPlacement() public {
        int24 st = _spotTick();
        (uint256 bidShares,,) = _views().previewLiquidityDeposit(st - 2, BID, 0);
        (uint256 askShares,,) = _views().previewLiquidityDeposit(st + 3, 0, ASK);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        deposits[0] = _flooredLeg(st - 2, BID, 0, bidShares);
        deposits[1] = _flooredLeg(st + 3, 0, ASK, askShares + 1);
        _fund(alice, deposits);
        Holdings memory before = _holdings(alice, 0, st + 3);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        manager.mint(address(pair), deposits, alice, vm.getBlockTimestamp());

        _assertUnchanged(alice, 0, st + 3, before);
        assertEq(_cell(st - 2).totalShares, 0, "the first deposit was rolled back with the second");

        deposits[1].minShares = uint128(askShares);
        vm.prank(alice);
        (uint256 tokenId,,) = manager.mint(address(pair), deposits, alice, vm.getBlockTimestamp());

        _okManager("two floored deposits");
        assertEq(_legOf(tokenId, st - 2).shares, bidShares, "the first leg holds exactly its floor");
        assertEq(_legOf(tokenId, st + 3).shares, askShares, "the second leg holds exactly its floor");
    }

    function test_increase_minSharesEqualToThePreviewedShares_addsExactlyThoseShares() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        uint128 first = _legOf(tokenId, tick).shares;
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, ASK, 0);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(tick, ASK, 0, shares);
        _fund(alice, deposits);
        uint256 allowanceBefore = _allowanceLeft(alice, true);

        vm.prank(alice);
        (uint256 used0, uint256 used1) = manager.increase(tokenId, deposits, vm.getBlockTimestamp());

        _okManager("increase at the floor");
        assertGt(shares, 0, "the increase mints shares");
        assertEq(_legOf(tokenId, tick).shares, uint256(first) + shares, "the leg grew by exactly the floor");
        assertEq(used0, ASK, "the whole token0 maximum was taken");
        assertEq(used1, 0, "no token1 was taken");
        assertEq(token0.balanceOf(alice), 0, "alice paid the deposit");
        assertEq(_allowanceLeft(alice, true), allowanceBefore - ASK, "Permit2 debited the token0 pull");
    }

    function test_increase_minSharesOneAboveThePreviewedShares_revertsWithThePairsSlippageError() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, ASK, 0);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(tick, ASK, 0, shares + 1);
        _fund(alice, deposits);
        Holdings memory before = _holdings(alice, tokenId, tick);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        manager.increase(tokenId, deposits, vm.getBlockTimestamp());

        _assertUnchanged(alice, tokenId, tick, before);
        assertEq(before.balance0, ASK, "alice still holds the whole deposit");
        assertEq(before.allowance0, ALLOWANCE - BID, "alice still holds the allowance her mint left");
        assertEq(before.legShares, BID, "the leg still holds the shares of her mint");
    }

    function test_increase_openingANewLeg_minSharesOneAboveThePreviewedShares_revertsWithThePairsSlippageError()
        public
    {
        int24 st = _spotTick();
        uint256 tokenId = _mintNft(alice, _one(st - 2, BID, 0));
        (uint256 shares,,) = _views().previewLiquidityDeposit(st + 2, 0, ASK);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _floored(st + 2, 0, ASK, shares + 1);
        _fund(alice, deposits);
        Holdings memory before = _holdings(alice, tokenId, st + 2);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        manager.increase(tokenId, deposits, vm.getBlockTimestamp());

        _assertUnchanged(alice, tokenId, st + 2, before);
        assertEq(before.balance1, ASK, "alice still holds the whole deposit");
        assertEq(before.allowance1, ALLOWANCE, "alice still holds the whole token1 allowance");

        deposits[0].minShares = uint128(shares);
        vm.prank(alice);
        manager.increase(tokenId, deposits, vm.getBlockTimestamp());

        _okManager("new leg at the floor");
        assertEq(_legOf(tokenId, st + 2).shares, shares, "the new leg holds exactly the floor");
    }

    function _capAllowance(address who) internal {
        vm.startPrank(who);
        permit2.approve(address(token0), address(manager), ALLOWANCE, type(uint48).max);
        permit2.approve(address(token1), address(manager), ALLOWANCE, type(uint48).max);
        vm.stopPrank();
    }

    function _allowanceLeft(address who, bool isToken0) internal view returns (uint256 left_) {
        (left_,,) = permit2.allowance(who, address(isToken0 ? token0 : token1), address(manager));
    }

    function _flooredLeg(int24 tick, uint128 amount0Max, uint128 amount1Max, uint256 minShares)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegDeposit memory leg_)
    {
        leg_ = IUniPoolLiquidityPositionManager.LegDeposit({
            tick: tick, amount0Max: amount0Max, amount1Max: amount1Max, minShares: uint128(minShares)
        });
    }

    function _floored(int24 tick, uint128 amount0Max, uint128 amount1Max, uint256 minShares)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits_)
    {
        deposits_ = new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        deposits_[0] = _flooredLeg(tick, amount0Max, amount1Max, minShares);
    }

    function _holdings(address who, uint256 tokenId, int24 tick) internal view returns (Holdings memory holdings_) {
        holdings_ = Holdings({
            balance0: token0.balanceOf(who),
            balance1: token1.balanceOf(who),
            allowance0: _allowanceLeft(who, true),
            allowance1: _allowanceLeft(who, false),
            tokens: manager.balanceOf(who),
            cellShares: _cell(tick).totalShares,
            legShares: tokenId == 0 ? 0 : _legOf(tokenId, tick).shares
        });
    }

    function _assertUnchanged(address who, uint256 tokenId, int24 tick, Holdings memory before) internal {
        Holdings memory current = _holdings(who, tokenId, tick);
        assertEq(current.balance0, before.balance0, "the caller keeps its token0");
        assertEq(current.balance1, before.balance1, "the caller keeps its token1");
        assertEq(current.allowance0, before.allowance0, "the caller keeps its token0 Permit2 allowance");
        assertEq(current.allowance1, before.allowance1, "the caller keeps its token1 Permit2 allowance");
        assertEq(current.tokens, before.tokens, "no position token was minted");
        assertEq(current.cellShares, before.cellShares, "the cell minted no share");
        assertEq(current.legShares, before.legShares, "the leg was credited no share");
        _okManager("refused deposit");
    }
}
