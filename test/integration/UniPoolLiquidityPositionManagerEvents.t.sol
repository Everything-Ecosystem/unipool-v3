// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC721 } from "@openzeppelin-contracts-5/token/ERC721/IERC721.sol";
import { Vm } from "forge-std/Vm.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { deployLiquidityPositionManager } from "../utils/LiquidityPositionManagerProxy.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";

contract UniPoolLiquidityPositionManagerEventsTest is UniPoolLiquidityPositionManagerFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant PART = 0.37e18 + 11;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _twoSidedToken() internal returns (uint256 tokenId_, int24 tick_) {
        tick_ = _spotTick() - 2;
        tokenId_ = _mintNft(alice, _one(tick_, BID, 0));
        _fill(true, tick_, 2000e18);
    }

    function _count(Vm.Log[] memory logs, bytes32 topic0) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == topic0) ++count_;
        }
    }

    function test_close_ofAWholeTwoSidedLegEmitsTheSharesItDebitsAndBothAmountsItPays() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        uint128 shares = _legOf(tokenId, tick).shares;
        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenId, _closes(tick, WAD));
        assertGt(owed0, 0, "the close pays token0");
        assertGt(owed1, 0, "the close pays token1");

        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityClosed(tokenId, address(pair), tick, shares, 0, owed0, owed1);
        (uint256 paid0, uint256 paid1) = _closeNft(alice, tokenId, tick, WAD);

        assertEq(paid0, owed0, "the event's token0 is what the close returned");
        assertEq(paid1, owed1, "the event's token1 is what the close returned");
        assertEq(token0.balanceOf(alice), owed0, "and what the holder received");
        assertEq(token1.balanceOf(alice), owed1, "and what the holder received");
    }

    function test_close_ofAPartOfATwoSidedLegEmitsTheDebitTheLegLeftAndBothAmountsItPays() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        uint128 shares = _legOf(tokenId, tick).shares;
        uint128 debited = uint128(uint256(shares).fullMulDiv(PART, WAD));
        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenId, _closes(tick, PART));
        assertGt(owed0, 0, "the close pays token0");
        assertGt(owed1, 0, "the close pays token1");

        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityClosed(
            tokenId, address(pair), tick, debited, shares - debited, owed0, owed1
        );
        _closeNft(alice, tokenId, tick, PART);

        assertEq(_legOf(tokenId, tick).shares, shares - debited, "the event's leg is the leg");
    }

    function test_close_ofTwoLegsEmitsOneEventPerLegWithItsOwnAmounts() public {
        int24 st = _spotTick();
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        deposits[0] = _leg(st - 2, BID, 0);
        deposits[1] = _leg(st + 3, 0, ASK);
        uint256 tokenId = _mintNft(alice, deposits);
        _fill(true, st - 2, 2000e18);
        IUniPoolLiquidityPositionManager.LegClose[] memory closes = new IUniPoolLiquidityPositionManager.LegClose[](2);
        closes[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 2, fractionWad: WAD });
        closes[1] = IUniPoolLiquidityPositionManager.LegClose({ tick: st + 3, fractionWad: WAD });
        uint256[4] memory owed;
        (owed[0], owed[1]) = manager.previewClose(tokenId, _closes(st - 2, WAD));
        (owed[2], owed[3]) = manager.previewClose(tokenId, _closes(st + 3, WAD));
        assertEq(owed[2], 0, "the upper leg holds no token0");
        assertGt(owed[3], 0, "the upper leg holds token1");

        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityClosed(
            tokenId, address(pair), st - 2, _legOf(tokenId, st - 2).shares, 0, owed[0], owed[1]
        );
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityClosed(
            tokenId, address(pair), st + 3, _legOf(tokenId, st + 3).shares, 0, owed[2], owed[3]
        );
        vm.prank(alice);
        manager.close(tokenId, closes, alice, vm.getBlockTimestamp());

        assertEq(
            _count(vm.getRecordedLogs(), IUniPoolLiquidityPositionManager.LiquidityClosed.selector),
            2,
            "one close event per leg"
        );
    }

    function test_increase_intoALiveLegEmitsTheSharesAddedAndTheLegAfterThem() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        uint128 first = _legOf(tokenId, tick).shares;
        (uint256 added,,) = _views().previewLiquidityDeposit(tick, ASK, 0);
        _fund(alice, _one(tick, ASK, 0));

        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityAdded(
            tokenId, address(pair), tick, uint128(added), first + uint128(added), _cell(tick).generation
        );
        vm.prank(alice);
        manager.increase(tokenId, _one(tick, ASK, 0), vm.getBlockTimestamp());

        assertEq(_legOf(tokenId, tick).shares, first + uint128(added), "the event's leg is the leg");
    }

    function test_increase_intoALegOtherHoldersShareEmitsThisTokensLegNotTheTicksTotal() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        _mintNft(bob, _one(tick, 3 * BID, 0));
        uint128 first = _legOf(tokenId, tick).shares;
        (uint256 added,,) = _views().previewLiquidityDeposit(tick, ASK, 0);
        _fund(alice, _one(tick, ASK, 0));

        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityAdded(
            tokenId, address(pair), tick, uint128(added), first + uint128(added), _cell(tick).generation
        );
        vm.prank(alice);
        manager.increase(tokenId, _one(tick, ASK, 0), vm.getBlockTimestamp());

        assertLt(first + added, _tracked(tick), "the tick's total is larger than the token's leg");
    }

    function test_increase_ofALiveLegAndANewOneEmitsOneEventPerDepositInOrder() public {
        int24 st = _spotTick();
        uint256 tokenId = _mintNft(alice, _one(st - 2, BID, 0));
        uint128 first = _legOf(tokenId, st - 2).shares;
        IUniPoolLiquidityPositionManager.LegDeposit[] memory more = new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        more[0] = _leg(st - 2, ASK, 0);
        more[1] = _leg(st + 3, 0, ASK);
        (uint256 addedLow,,) = _views().previewLiquidityDeposit(st - 2, ASK, 0);
        (uint256 addedHigh,,) = _views().previewLiquidityDeposit(st + 3, 0, ASK);
        _fund(alice, more);

        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityAdded(
            tokenId, address(pair), st - 2, uint128(addedLow), first + uint128(addedLow), _cell(st - 2).generation
        );
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityAdded(
            tokenId, address(pair), st + 3, uint128(addedHigh), uint128(addedHigh), _cell(st + 3).generation
        );
        vm.prank(alice);
        manager.increase(tokenId, more, vm.getBlockTimestamp());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, IUniPoolLiquidityPositionManager.LiquidityAdded.selector), 2, "one event per deposit");
        assertEq(_count(logs, IUniPoolLiquidityPositionManager.PositionCreated.selector), 0, "no token is created");
    }
}

contract UniPoolLiquidityPositionManagerStaleLegEventsTest is RegisteredWeightFixture {
    using FixedPointMathLib for uint256;

    IAllowanceTransfer internal permit2;
    UniPoolLiquidityPositionManager internal manager;

    function setUp() public {
        _deploy(18, 8, 1e30, 1e9);
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        manager = deployLiquidityPositionManager(address(this), address(factory), address(permit2));
        vm.startPrank(makerA);
        token0.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), address(manager), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _deposit(int24 tick, uint128 amount0)
        internal
        returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits_)
    {
        deposits_ = new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        deposits_[0] = IUniPoolLiquidityPositionManager.LegDeposit({
            tick: tick, amount0Max: amount0, amount1Max: 0, minShares: 0
        });
        token0.mint(makerA, amount0);
    }

    function _satoshiOfToken0(int24 tick) internal pure returns (uint256 amount0_) {
        amount0_ = uint256(1e10).fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18);
    }

    function _makeStale(int24 tick) internal {
        uint256 sat = _satoshiOfToken0(tick);
        _place(makerB, uint128(sat * 1000), tick, false);
        _fillDeadFraction(tick, 4000);
        _fill(tick, uint128(2000));
        uint64 generation = _cell(tick).generation;
        _placeLiquidity(makerC, uint128(sat * 2), 0, tick);
        assertEq(_cell(tick).generation, generation + 1, "a deposit started a new generation");
    }

    function _legs(uint256 tokenId) internal view returns (IUniPoolLiquidityPositionManager.LegView[] memory legs_) {
        (, legs_) = manager.getPosition(tokenId);
    }

    function _count(Vm.Log[] memory logs, bytes32 topic0) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == topic0) ++count_;
        }
    }

    function test_burn_ofATokenHoldingAStaleLegEmitsLegPrunedThenTheTransferThenPositionBurned() public {
        int24 tick = _spotTick();
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            _deposit(tick, uint128(_satoshiOfToken0(tick) * 3 / 2));
        vm.prank(makerA);
        (uint256 tokenId,,) = manager.mint(address(pair), deposits, makerA, vm.getBlockTimestamp());
        _makeStale(tick);
        IUniPoolLiquidityPositionManager.LegView[] memory legs = _legs(tokenId);
        assertEq(legs.length, 1, "the stale leg is still listed");
        assertGt(legs[0].shares, 0, "with the shares it was credited");

        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LegPruned(
            tokenId, address(pair), tick, legs[0].shares, legs[0].generation
        );
        vm.expectEmit(true, true, true, true, address(manager));
        emit IERC721.Transfer(makerA, address(0), tokenId);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionBurned(tokenId, address(pair));
        vm.prank(makerA);
        manager.burn(tokenId);

        assertEq(
            _count(vm.getRecordedLogs(), IUniPoolLiquidityPositionManager.LegPruned.selector), 1, "one prune per leg"
        );
    }

    function test_burn_ofATokenHoldingTwoStaleLegsEmitsLegPrunedForEachInListOrder() public {
        int24 upper = _spotTick();
        int24 lower = upper - 1;
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            _deposit(upper, uint128(_satoshiOfToken0(upper) * 3 / 2));
        vm.prank(makerA);
        (uint256 tokenId,,) = manager.mint(address(pair), deposits, makerA, vm.getBlockTimestamp());
        _makeStale(upper);
        deposits = _deposit(lower, uint128(_satoshiOfToken0(lower) * 3 / 2));
        vm.prank(makerA);
        manager.increase(tokenId, deposits, vm.getBlockTimestamp());
        _makeStale(lower);
        IUniPoolLiquidityPositionManager.LegView[] memory legs = _legs(tokenId);
        assertEq(legs.length, 2, "both stale legs are still listed");

        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LegPruned(
            tokenId, address(pair), upper, legs[0].shares, legs[0].generation
        );
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LegPruned(
            tokenId, address(pair), lower, legs[1].shares, legs[1].generation
        );
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionBurned(tokenId, address(pair));
        vm.prank(makerA);
        manager.burn(tokenId);

        assertEq(
            _count(vm.getRecordedLogs(), IUniPoolLiquidityPositionManager.LegPruned.selector), 2, "one prune per leg"
        );
    }

    function test_burn_ofATokenWhoseOnlyLegWasClosedEmitsNoLegPruned() public {
        int24 tick = _spotTick();
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            _deposit(tick, uint128(_satoshiOfToken0(tick) * 1000));
        vm.startPrank(makerA);
        (uint256 tokenId,,) = manager.mint(address(pair), deposits, makerA, vm.getBlockTimestamp());
        IUniPoolLiquidityPositionManager.LegClose[] memory closes = new IUniPoolLiquidityPositionManager.LegClose[](1);
        closes[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: 1e18 });
        manager.close(tokenId, closes, makerA, vm.getBlockTimestamp());

        vm.recordLogs();
        manager.burn(tokenId);
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, IUniPoolLiquidityPositionManager.LegPruned.selector), 0, "nothing to prune");
        assertEq(_count(logs, IUniPoolLiquidityPositionManager.PositionBurned.selector), 1, "the burn is logged");
    }
}
