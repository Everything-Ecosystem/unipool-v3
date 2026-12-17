// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { deployLiquidityPositionManager } from "../utils/LiquidityPositionManagerProxy.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolLiquidityPositionManagerFixture is UniPoolPairLiquidityPositionFixture {
    uint128 internal constant BID = 10_000e18 + 123_456_789_123;
    uint128 internal constant ASK = 4000e18 + 987_654_321_987;

    IAllowanceTransfer internal permit2;
    UniPoolLiquidityPositionManager internal manager;

    function setUp() public virtual override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        manager = deployLiquidityPositionManager(address(this), address(factory), address(permit2));
        holders.push(address(manager));
        _allowManager(alice);
        _allowManager(bob);
        _allowManager(carol);
    }

    function _allowManager(address who) internal {
        vm.startPrank(who);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), address(manager), type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), address(manager), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _leg(int24 tick, uint128 amount0Max, uint128 amount1Max)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegDeposit memory leg_)
    {
        leg_ = IUniPoolLiquidityPositionManager.LegDeposit({
            tick: tick, amount0Max: amount0Max, amount1Max: amount1Max, minShares: 0
        });
    }

    function _one(int24 tick, uint128 amount0Max, uint128 amount1Max)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits_)
    {
        deposits_ = new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        deposits_[0] = _leg(tick, amount0Max, amount1Max);
    }

    function _fund(address who, IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits) internal {
        for (uint256 i; i < deposits.length; i++) {
            _track(deposits[i].tick);
            token0.mint(who, deposits[i].amount0Max);
            token1.mint(who, deposits[i].amount1Max);
        }
    }

    function _mintNft(address who, IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits)
        internal
        returns (uint256 tokenId_)
    {
        _fund(who, deposits);
        vm.prank(who);
        (tokenId_,,) = manager.mint(address(pair), deposits, who, vm.getBlockTimestamp());
        _okManager("mint");
    }

    function _closes(int24 tick, uint256 fractionWad)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegClose[] memory closes_)
    {
        closes_ = new IUniPoolLiquidityPositionManager.LegClose[](1);
        closes_[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: fractionWad });
    }

    function _closeNft(address who, uint256 tokenId, int24 tick, uint256 fractionWad)
        internal
        returns (uint256 paid0_, uint256 paid1_)
    {
        vm.prank(who);
        (paid0_, paid1_) = manager.close(tokenId, _closes(tick, fractionWad), who, vm.getBlockTimestamp());
        _okManager("close");
    }

    function _moves(int24 tick, uint128 shares)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegShares[] memory moves_)
    {
        moves_ = new IUniPoolLiquidityPositionManager.LegShares[](1);
        moves_[0] = IUniPoolLiquidityPositionManager.LegShares({ tick: tick, shares: shares });
    }

    function _legOf(uint256 tokenId, int24 tick)
        internal
        view
        returns (IUniPoolLiquidityPositionManager.LegView memory leg_)
    {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        for (uint256 i; i < legs.length; i++) {
            if (legs[i].tick == tick) leg_ = legs[i];
        }
    }

    function _tracked(int24 tick) internal view returns (uint256 shares_) {
        (uint128 shares, uint64 generation) = manager.getTickShares(address(pair), tick);
        if (generation == _cell(tick).generation) shares_ = shares;
    }

    function _okManager(string memory where) internal {
        _ok(where);
        assertEq(token0.balanceOf(address(manager)), 0, string.concat("the manager keeps token0 @", where));
        assertEq(token1.balanceOf(address(manager)), 0, string.concat("the manager keeps token1 @", where));
        assertEq(token0.allowance(address(manager), address(pair)), 0, string.concat("token0 approval left @", where));
        assertEq(token1.allowance(address(manager), address(pair)), 0, string.concat("token1 approval left @", where));
        for (uint256 t; t < cellTicks.length; t++) {
            assertLe(
                _tracked(cellTicks[t]),
                _liveShares(address(manager), cellTicks[t]),
                string.concat("the legs hold more than the manager @", where)
            );
        }
    }

    function _sharedTwoSided(int24 tick) internal {
        _deposit(alice, tick, BID, 0);
        _deposit(carol, tick, ASK, 0);
        _fill(true, tick, 3000e18 + 7_777_777);
        (uint256 x0, uint256 x1) = _legs(tick);
        assertGt(x0, 0, "token0 leg resting");
        assertGt(x1, 0, "token1 leg booked by the flip");
    }

    function _sharedTwoSidedPastTheSpot() internal returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = st - 3;
        _sharedTwoSided(tick_);
        factory.setFillTicks(1, 1, _pairs());
        token0.mint(maker, BID);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, st, BID, false, address(0));
        vm.stopPrank();
        _swapDir(true, 200_000e18);
        assertLt(pair.spotWad(), TickMath._calcPriceAtTick(tick_ - 1, tickGrid), "the spot ran a tick past the cell");
    }
}
