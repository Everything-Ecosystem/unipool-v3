// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";

contract UniPoolLiquidityPositionManagerPausedPairTest is UniPoolLiquidityPositionManagerFixture {
    uint160 internal constant ALLOWANCE = 1_000_000e18;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _paused(uint64 flag) internal pure returns (bytes memory error_) {
        error_ = abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag);
    }

    function _twoSidedToken() internal returns (uint256 tokenId_, int24 tick_) {
        tick_ = _spotTick() - 2;
        tokenId_ = _mintNft(alice, _one(tick_, BID, 0));
        _fill(true, tick_, 2000e18);
    }

    function _finiteAllowance(address who) internal {
        vm.prank(who);
        permit2.approve(address(token0), address(manager), ALLOWANCE, type(uint48).max);
    }

    function _allowanceOf(address who) internal view returns (uint160 amount_) {
        (amount_,,) = permit2.allowance(who, address(token0), address(manager));
    }

    function test_mint_whilePlacementIsPaused_revertsAndThePermit2PullUnwinds() public {
        int24 tick = _spotTick() - 2;
        _fund(alice, _one(tick, BID, 0));
        _finiteAllowance(alice);
        factory.pause(Constants.PAUSE_PLACE_LIQUIDITY, _pairs());

        vm.prank(alice);
        vm.expectRevert(_paused(Constants.PAUSE_PLACE_LIQUIDITY));
        manager.mint(address(pair), _one(tick, BID, 0), alice, vm.getBlockTimestamp());

        assertEq(token0.balanceOf(alice), BID, "the pull was unwound");
        assertEq(_allowanceOf(alice), ALLOWANCE, "the Permit2 allowance was not spent");
        assertEq(manager.balanceOf(alice), 0, "no token was minted");
        assertEq(token0.balanceOf(address(manager)), 0, "the manager holds nothing");

        factory.unpause(Constants.PAUSE_PLACE_LIQUIDITY, _pairs());
        vm.prank(alice);
        (uint256 tokenId,,) = manager.mint(address(pair), _one(tick, BID, 0), alice, vm.getBlockTimestamp());
        _okManager("mint after the unpause");
        assertEq(tokenId, 1, "the refused mint consumed no token id");
    }

    function test_increase_whilePlacementIsPaused_revertsAndTheLegAndThePullAreUnchanged() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        uint128 shares = _legOf(tokenId, tick).shares;
        _fund(alice, _one(tick, ASK, 0));
        _finiteAllowance(alice);
        factory.pause(Constants.PAUSE_PLACE_LIQUIDITY, _pairs());

        vm.prank(alice);
        vm.expectRevert(_paused(Constants.PAUSE_PLACE_LIQUIDITY));
        manager.increase(tokenId, _one(tick, ASK, 0), vm.getBlockTimestamp());

        assertEq(_legOf(tokenId, tick).shares, shares, "the leg did not grow");
        assertEq(token0.balanceOf(alice), ASK, "the pull was unwound");
        assertEq(_allowanceOf(alice), ALLOWANCE, "the Permit2 allowance was not spent");
        _okManager("a refused increase");
    }

    function test_close_whileClosesArePaused_revertsAndTheLegTheTickSumAndTheValuationAreUnchanged() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        uint128 shares = _legOf(tokenId, tick).shares;
        uint256 tracked = _tracked(tick);
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        assertGt(value0 * value1, 0, "the leg is two-sided");
        factory.pause(Constants.PAUSE_CLOSE_LIQUIDITY, _pairs());

        vm.prank(alice);
        vm.expectRevert(_paused(Constants.PAUSE_CLOSE_LIQUIDITY));
        manager.close(tokenId, _closes(tick, WAD), alice, vm.getBlockTimestamp());

        assertEq(_legOf(tokenId, tick).shares, shares, "the leg was not debited");
        assertEq(_tracked(tick), tracked, "the tick sum was not debited");
        (uint256 after0, uint256 after1) = manager.positionAmounts(tokenId);
        assertEq(after0, value0, "the token still values its token0");
        assertEq(after1, value1, "the token still values its token1");
        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenId, _closes(tick, WAD));
        assertEq(owed0, value0, "the preview ignores the pause");
        assertEq(owed1, value1, "the preview ignores the pause");
        _okManager("a refused close");

        factory.unpause(Constants.PAUSE_CLOSE_LIQUIDITY, _pairs());
        (uint256 paid0, uint256 paid1) = _closeNft(alice, tokenId, tick, WAD);
        assertEq(paid0, value0, "the close pays the valuation once unpaused");
        assertEq(paid1, value1, "the close pays the valuation once unpaused");
    }

    function test_unwrap_whileLiquidityTransfersArePaused_revertsAndTheLegStaysInTheToken() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        uint128 shares = _legOf(tokenId, tick).shares;
        factory.pause(Constants.PAUSE_TRANSFER_LIQUIDITY, _pairs());

        vm.prank(alice);
        vm.expectRevert(_paused(Constants.PAUSE_TRANSFER_LIQUIDITY));
        manager.unwrap(tokenId, _moves(tick, shares), bob);

        assertEq(_legOf(tokenId, tick).shares, shares, "the leg was not debited");
        assertEq(_liveShares(bob, tick), 0, "no share moved");
        _okManager("a refused unwrap");

        factory.unpause(Constants.PAUSE_TRANSFER_LIQUIDITY, _pairs());
        vm.prank(alice);
        manager.unwrap(tokenId, _moves(tick, shares), bob);
        _okManager("unwrap after the unpause");
        assertEq(_liveShares(bob, tick), shares, "the unwrap lands once unpaused");
    }

    function test_wrap_whileLiquidityTransfersArePaused_revertsAndNoTokenIsMinted() public {
        int24 tick = _spotTick() - 2;
        (uint128 shares,,) = _deposit(alice, tick, BID, 0);
        factory.pause(Constants.PAUSE_TRANSFER_LIQUIDITY, _pairs());

        vm.prank(alice);
        vm.expectRevert(_paused(Constants.PAUSE_TRANSFER_LIQUIDITY));
        pair.transferLiquidity(tick, shares, address(manager), "");

        assertEq(manager.balanceOf(alice), 0, "no token was minted");
        assertEq(_liveShares(alice, tick), shares, "alice keeps her shares");
    }

    function test_close_whileOnlyPlacementAndTransfersArePaused_stillPays() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        factory.pause(Constants.PAUSE_PLACE_LIQUIDITY | Constants.PAUSE_TRANSFER_LIQUIDITY, _pairs());

        (uint256 paid0, uint256 paid1) = _closeNft(alice, tokenId, tick, WAD);

        assertEq(paid0, value0, "the exit is open while entries are paused");
        assertEq(paid1, value1, "the exit is open while entries are paused");
    }

    function test_mint_whileOnlyClosesAndTransfersArePaused_stillMints() public {
        int24 tick = _spotTick() - 2;
        factory.pause(Constants.PAUSE_CLOSE_LIQUIDITY | Constants.PAUSE_TRANSFER_LIQUIDITY, _pairs());

        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));

        assertEq(manager.ownerOf(tokenId), alice, "placement is its own bit");
    }

    function test_burnAndTheViews_whileEveryDoorOfThePairIsPaused_stillWork() public {
        (uint256 live, int24 tick) = _twoSidedToken();
        uint256 emptied = _mintNft(bob, _one(tick - 2, ASK, 0));
        _closeNft(bob, emptied, tick - 2, WAD);
        (uint256 value0, uint256 value1) = manager.positionAmounts(live);
        factory.pause(Constants.PAUSE_ALL, _pairs());

        (uint256 after0, uint256 after1) = manager.positionAmounts(live);
        assertEq(after0, value0, "the valuation reads through the pause");
        assertEq(after1, value1, "the valuation reads through the pause");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(live);
        assertEq(legs.length, 1, "the position reads through the pause");
        vm.prank(bob);
        manager.burn(emptied);
        assertEq(manager.balanceOf(bob), 0, "an emptied token burns without a pair door");

        vm.prank(alice);
        vm.expectRevert(_paused(Constants.PAUSE_CLOSE_LIQUIDITY));
        manager.close(live, _closes(tick, WAD), alice, vm.getBlockTimestamp());
    }

    function test_close_whenThePairCannotPayOneSideInFull_revertsAndTheLegIsNotDebited() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        uint128 shares = _legOf(tokenId, tick).shares;
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        uint256 held1 = token1.balanceOf(address(pair));
        deal(address(token1), address(pair), 1);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        manager.close(tokenId, _closes(tick, WAD), alice, vm.getBlockTimestamp());

        assertEq(_legOf(tokenId, tick).shares, shares, "the leg was not debited");
        assertEq(token0.balanceOf(alice), 0, "the side that could pay paid nothing either");
        deal(address(token1), address(pair), held1);
        (uint256 paid0, uint256 paid1) = _closeNft(alice, tokenId, tick, WAD);
        assertEq(paid0, value0, "the close pays in full once the pair can");
        assertEq(paid1, value1, "the close pays in full once the pair can");
    }
}
