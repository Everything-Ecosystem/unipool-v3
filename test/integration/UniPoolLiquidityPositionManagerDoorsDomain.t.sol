// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC721Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";

import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";

contract UniPoolLiquidityPositionManagerDoorsDomainTest is UniPoolLiquidityPositionManagerFixture {
    uint128 internal constant MIN_AMOUNT = 1e18;
    uint128 internal constant MAX_AMOUNT = 40_000e18;

    function _legDeposits(uint256 tickSeed, uint256 amountSeed, uint256 count)
        internal
        view
        returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits_)
    {
        int24 st = _spotTick();
        deposits_ = new IUniPoolLiquidityPositionManager.LegDeposit[](count);
        for (uint256 i; i < count; ++i) {
            int24 offset = int24(uint24(2 + (tickSeed >> (8 * i)) % 5));
            uint128 amount = uint128(bound(uint256(uint32(amountSeed >> (32 * i))) * 1e14, MIN_AMOUNT, MAX_AMOUNT));
            bool isToken0 = (tickSeed >> (64 + i)) & 1 == 0;
            deposits_[i] = isToken0 ? _leg(st - offset, amount, 0) : _leg(st + offset + 1, 0, amount);
        }
    }

    function _distinctTicks(IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits)
        internal
        pure
        returns (uint256 count_)
    {
        for (uint256 i; i < deposits.length; ++i) {
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (deposits[j].tick == deposits[i].tick) seen = true;
            }
            if (!seen) ++count_;
        }
    }

    function _twoLegToken(address who) internal returns (uint256 tokenId_, int24 bidTick_, int24 askTick_) {
        int24 st = _spotTick();
        (bidTick_, askTick_) = (st - 2, st + 3);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        deposits[0] = _leg(bidTick_, BID, 0);
        deposits[1] = _leg(askTick_, 0, ASK);
        tokenId_ = _mintNft(who, deposits);
    }

    function _legCount(uint256 tokenId) internal view returns (uint256 count_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        count_ = legs.length;
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_mint_ofUpToFourLegsCreditsEachDistinctTickWithTheManagersSharesAndPullsWhatThePairTook(
        uint256 tickSeed,
        uint256 amountSeed,
        uint256 count
    ) public {
        count = bound(count, 1, 4);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _legDeposits(tickSeed, amountSeed, count);
        _fund(alice, deposits);
        uint256 funded0 = token0.balanceOf(alice);
        uint256 funded1 = token1.balanceOf(alice);

        vm.prank(alice);
        (uint256 tokenId, uint256 used0, uint256 used1) =
            manager.mint(address(pair), deposits, alice, vm.getBlockTimestamp());
        _okManager("fuzzed multi-leg mint");

        assertEq(funded0 - token0.balanceOf(alice), used0, "alice paid other than the token0 the pair took");
        assertEq(funded1 - token1.balanceOf(alice), used1, "alice paid other than the token1 the pair took");
        _assertLegsHoldTheManagersShares(tokenId, _distinctTicks(deposits));
    }

    function _assertLegsHoldTheManagersShares(uint256 tokenId, uint256 distinct) internal view {
        (address boundPair, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(boundPair, address(pair), "the token is bound to another pair");
        assertEq(legs.length, distinct, "one leg per distinct tick");
        uint256 value0;
        uint256 value1;
        for (uint256 i; i < legs.length; ++i) {
            assertGt(legs[i].shares, 0, "a leg holds no share");
            assertEq(legs[i].shares, _liveShares(address(manager), legs[i].tick), "a leg is not the manager's shares");
            assertEq(_tracked(legs[i].tick), legs[i].shares, "the tick sum is not the leg");
            assertEq(legs[i].generation, _cell(legs[i].tick).generation, "a leg is stale at mint");
            (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(address(manager), legs[i].tick, WAD);
            value0 += owed0;
            value1 += owed1;
        }
        (uint256 amount0, uint256 amount1) = manager.positionAmounts(tokenId);
        assertEq(amount0, value0, "the token0 valuation is not its legs' close");
        assertEq(amount1, value1, "the token1 valuation is not its legs' close");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_unwrap_ofBothLegsMovesExactlyTheNamedSharesAndRemovesEveryLegItEmpties(
        uint256 bidSeed,
        uint256 askSeed,
        bool fillTheBid,
        bool toCarol
    ) public {
        (uint256 tokenId, int24 bidTick, int24 askTick) = _twoLegToken(alice);
        if (fillTheBid) _fill(true, bidTick, 2000e18);
        address to = toCarol ? carol : bob;
        uint256[2] memory legBefore = [uint256(_legOf(tokenId, bidTick).shares), _legOf(tokenId, askTick).shares];
        uint256[2] memory heldBefore = [_liveShares(address(manager), bidTick), _liveShares(address(manager), askTick)];
        IUniPoolLiquidityPositionManager.LegShares[] memory moves = new IUniPoolLiquidityPositionManager.LegShares[](2);
        moves[0] = IUniPoolLiquidityPositionManager.LegShares({
            tick: bidTick, shares: uint128(bound(bidSeed, 1, legBefore[0]))
        });
        moves[1] = IUniPoolLiquidityPositionManager.LegShares({
            tick: askTick, shares: uint128(bound(askSeed, 1, legBefore[1]))
        });

        vm.prank(alice);
        manager.unwrap(tokenId, moves, to);
        _okManager("fuzzed two-leg unwrap");

        uint256 emptied;
        for (uint256 i; i < 2; ++i) {
            if (_assertMoved(tokenId, moves[i], to, legBefore[i], heldBefore[i])) ++emptied;
        }
        assertEq(_legCount(tokenId), 2 - emptied, "an emptied leg stayed or a held leg left");
        assertEq(manager.ownerOf(tokenId), alice, "the token changed hands");
    }

    function _assertMoved(
        uint256 tokenId,
        IUniPoolLiquidityPositionManager.LegShares memory move,
        address to,
        uint256 legBefore,
        uint256 heldBefore
    ) internal view returns (bool emptied_) {
        assertEq(heldBefore - _liveShares(address(manager), move.tick), move.shares, "the manager gave other shares");
        assertEq(_liveShares(to, move.tick), move.shares, "the recipient got other than the named shares");
        assertEq(_legOf(tokenId, move.tick).shares, legBefore - move.shares, "the leg is off its debit");
        assertEq(_tracked(move.tick), legBefore - move.shares, "the tick sum is off its debit");
        emptied_ = move.shares == legBefore;
    }

    function _namesALiveLeg(bytes memory reason, IUniPoolLiquidityPositionManager.LegView[] memory left)
        internal
        pure
        returns (bool named_)
    {
        for (uint256 i; i < left.length && !named_; ++i) {
            named_ = keccak256(reason)
                == keccak256(
                    abi.encodeWithSelector(
                        IUniPoolLiquidityPositionManager.PositionManagerNotEmpty.selector, left[i].tick
                    )
                );
        }
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_burn_refusesWhileAnyLegIsLiveAndBurnsOnceEveryLegIsClosed(
        uint256 tickSeed,
        uint256 amountSeed,
        uint256 count,
        uint256 closeMask
    ) public {
        count = bound(count, 1, 4);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _legDeposits(tickSeed, amountSeed, count);
        uint256 tokenId = _mintNft(alice, deposits);
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        for (uint256 i; i < legs.length; ++i) {
            if ((closeMask >> i) & 1 == 1) _closeNft(alice, tokenId, legs[i].tick, WAD);
        }

        (, IUniPoolLiquidityPositionManager.LegView[] memory left) = manager.getPosition(tokenId);
        if (left.length != 0) {
            vm.prank(alice);
            try manager.burn(tokenId) {
                fail("a burn with a live leg went through");
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), IUniPoolLiquidityPositionManager.PositionManagerNotEmpty.selector);
                assertTrue(_namesALiveLeg(reason, left), "the refusal names a tick that is not a live leg");
            }
            for (uint256 i; i < left.length; ++i) {
                _closeNft(alice, tokenId, left[i].tick, WAD);
            }
        }

        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionBurned(tokenId, address(pair));
        vm.prank(alice);
        manager.burn(tokenId);
        assertEq(manager.balanceOf(alice), 0, "the burned token is still counted");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, tokenId));
        manager.ownerOf(tokenId);
        for (uint256 i; i < legs.length; ++i) {
            assertEq(_tracked(legs[i].tick), 0, "a burned token left shares tracked at its tick");
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_doors_refuseEveryCallerThatIsNeitherTheHolderNorApproved(address caller) public {
        assumeNotForgeAddress(caller);
        vm.assume(caller != alice && caller != carol && caller != bob);
        (uint256 tokenId, int24 bidTick,) = _twoLegToken(alice);
        vm.startPrank(alice);
        manager.approve(carol, tokenId);
        manager.setApprovalForAll(bob, true);
        vm.stopPrank();
        bytes memory refusal =
            abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, caller, tokenId);

        vm.startPrank(caller);
        vm.expectRevert(refusal);
        manager.increase(tokenId, _one(bidTick, BID, 0), vm.getBlockTimestamp());
        vm.expectRevert(refusal);
        manager.close(tokenId, _closes(bidTick, WAD), bob, vm.getBlockTimestamp());
        vm.expectRevert(refusal);
        manager.unwrap(tokenId, _moves(bidTick, 1), bob);
        vm.expectRevert(refusal);
        manager.burn(tokenId);
        vm.stopPrank();
        assertEq(manager.ownerOf(tokenId), alice, "a refused caller moved the token");
        assertEq(_legCount(tokenId), 2, "a refused caller moved a leg");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_close_byTheHolderTheApprovedOrAnOperatorPaysTheNamedRecipientItsPreview(
        uint256 fraction,
        uint256 who,
        address to
    ) public {
        assumeNotForgeAddress(to);
        vm.assume(to != address(0) && to != address(manager) && to != address(pair));
        (uint256 tokenId, int24 bidTick,) = _twoLegToken(alice);
        _fill(true, bidTick, 2000e18);
        vm.startPrank(alice);
        manager.approve(carol, tokenId);
        manager.setApprovalForAll(bob, true);
        vm.stopPrank();
        fraction = bound(fraction, 1, WAD);
        vm.assume(uint256(_legOf(tokenId, bidTick).shares) * fraction / WAD > 0);

        _assertClosePaysItsPreviewTo([alice, carol, bob][bound(who, 0, 2)], tokenId, _closes(bidTick, fraction), to);
        assertEq(manager.ownerOf(tokenId), alice, "the close moved the token");
    }

    function _assertClosePaysItsPreviewTo(
        address caller,
        uint256 tokenId,
        IUniPoolLiquidityPositionManager.LegClose[] memory closes,
        address to
    ) internal {
        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenId, closes);
        uint256 to0 = token0.balanceOf(to);
        uint256 to1 = token1.balanceOf(to);
        uint256 caller0 = token0.balanceOf(caller);

        vm.prank(caller);
        (uint256 paid0, uint256 paid1) = manager.close(tokenId, closes, to, vm.getBlockTimestamp());
        _okManager("fuzzed operator close");

        assertEq(paid0, owed0, "the close paid other token0 than its preview");
        assertEq(paid1, owed1, "the close paid other token1 than its preview");
        assertEq(token0.balanceOf(to) - to0, paid0, "the recipient got other token0 than the close paid");
        assertEq(token1.balanceOf(to) - to1, paid1, "the recipient got other token1 than the close paid");
        if (caller != to) assertEq(token0.balanceOf(caller), caller0, "the caller was paid instead");
    }

    function test_unwrap_ofTheWholeLegIsAdmittedWhereOneShareMoreAndZeroAreRefused() public {
        (uint256 tokenId, int24 bidTick,) = _twoLegToken(alice);
        uint128 leg = _legOf(tokenId, bidTick).shares;

        vm.startPrank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.unwrap(tokenId, _moves(bidTick, leg + 1), bob);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.unwrap(tokenId, _moves(bidTick, 0), bob);
        manager.unwrap(tokenId, _moves(bidTick, leg), bob);
        vm.stopPrank();

        assertEq(_liveShares(bob, bidTick), leg, "the whole leg moved");
        assertEq(_legCount(tokenId), 1, "the emptied leg left the token");
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerLegNotFound.selector, bidTick)
        );
        manager.unwrap(tokenId, _moves(bidTick, 1), bob);
    }

    function test_mint_ofTwoDepositsOnOneTickCreditsOneLegWithBoth() public {
        int24 tick = _spotTick() - 3;
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        deposits[0] = _leg(tick, BID, 0);
        deposits[1] = _leg(tick, ASK, 0);

        uint256 tokenId = _mintNft(alice, deposits);

        assertEq(_legCount(tokenId), 1, "one tick, one leg");
        assertEq(_legOf(tokenId, tick).shares, _liveShares(address(manager), tick), "the leg holds both deposits");
        assertEq(_tracked(tick), _legOf(tokenId, tick).shares, "the tick sum is the leg");
    }

    function test_operators_loseEveryDoorWithTheTransferOfTheToken() public {
        (uint256 tokenId, int24 bidTick,) = _twoLegToken(alice);
        vm.startPrank(alice);
        manager.approve(carol, tokenId);
        manager.setApprovalForAll(bob, true);
        manager.transferFrom(alice, maker, tokenId);
        vm.stopPrank();

        address[2] memory former = [carol, bob];
        for (uint256 i; i < former.length; ++i) {
            vm.prank(former[i]);
            vm.expectRevert(
                abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, former[i], tokenId)
            );
            manager.close(tokenId, _closes(bidTick, WAD), former[i], vm.getBlockTimestamp());
        }
        vm.prank(maker);
        manager.close(tokenId, _closes(bidTick, WAD), maker, vm.getBlockTimestamp());
        assertEq(_legCount(tokenId), 1, "the new holder closed the leg");
    }
}
