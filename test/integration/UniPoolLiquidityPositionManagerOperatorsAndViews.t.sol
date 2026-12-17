// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC721Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";

import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";

contract UniPoolLiquidityPositionManagerOperatorsAndViewsTest is UniPoolLiquidityPositionManagerFixture {
    uint256 internal constant UNKNOWN = 999;
    uint160 internal constant PERMITTED = 50_000e18;

    address internal stranger = address(0x5EED);

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _nonexistent(uint256 tokenId) internal pure returns (bytes memory error_) {
        error_ = abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, tokenId);
    }

    function _twice(int24 tick, uint256 fractionWad)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegClose[] memory closes_)
    {
        closes_ = new IUniPoolLiquidityPositionManager.LegClose[](2);
        closes_[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: fractionWad });
        closes_[1] = closes_[0];
    }

    function _twoSidedToken() internal returns (uint256 tokenId_, int24 tick_) {
        tick_ = _spotTick() - 2;
        tokenId_ = _mintNft(alice, _one(tick_, BID, 0));
        _fill(true, tick_, 2000e18);
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId_);
        assertGt(value0, 0, "the leg holds token0");
        assertGt(value1, 0, "the leg holds token1");
    }

    function _batch(address spender) internal view returns (IAllowanceTransfer.PermitBatch memory batch_) {
        IAllowanceTransfer.PermitDetails[] memory details = new IAllowanceTransfer.PermitDetails[](2);
        uint48 expiration = uint48(vm.getBlockTimestamp() + 1 days);
        details[0] = IAllowanceTransfer.PermitDetails({
            token: address(token0), amount: PERMITTED, expiration: expiration, nonce: 0
        });
        details[1] = IAllowanceTransfer.PermitDetails({
            token: address(token1), amount: PERMITTED / 2, expiration: expiration, nonce: 0
        });
        batch_ = IAllowanceTransfer.PermitBatch({
            details: details, spender: spender, sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
    }

    function _sign(uint256 key, IAllowanceTransfer.PermitBatch memory batch) internal view returns (bytes memory sig_) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), PermitHash.hash(batch)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        sig_ = abi.encodePacked(r, s, v);
    }

    function _assertIncreasedBy(address operator, uint256 tokenId, int24 tick) internal {
        uint128 first = _legOf(tokenId, tick).shares;
        _fund(operator, _one(tick, ASK, 0));
        uint256 operatorBefore = token0.balanceOf(operator);
        uint256 holderBefore = token0.balanceOf(alice);

        vm.prank(operator);
        (uint256 used0, uint256 used1) = manager.increase(tokenId, _one(tick, ASK, 0), vm.getBlockTimestamp());
        _okManager("operator increase");

        assertEq(used0, ASK, "the deposit took its whole maximum");
        assertEq(used1, 0, "a one-sided deposit");
        assertEq(operatorBefore - token0.balanceOf(operator), ASK, "the operator paid the deposit");
        assertEq(token0.balanceOf(alice), holderBefore, "the holder paid nothing");
        assertGt(_legOf(tokenId, tick).shares, first, "the holder's leg grew");
        assertEq(manager.ownerOf(tokenId), alice, "the token is still the holder's");
    }

    function test_increase_byAnOperatorApprovedForTheToken_pullsFromTheOperatorAndGrowsTheHoldersLeg() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.prank(alice);
        manager.approve(carol, tokenId);

        _assertIncreasedBy(carol, tokenId, tick);
    }

    function test_increase_byAnOperatorApprovedForAll_pullsFromTheOperatorAndGrowsTheHoldersLeg() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.prank(alice);
        manager.setApprovalForAll(bob, true);

        _assertIncreasedBy(bob, tokenId, tick);
    }

    function test_increase_byAnOperatorWhoseApprovalWasCleared_isRefused() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.startPrank(alice);
        manager.approve(carol, tokenId);
        manager.approve(address(0), tokenId);
        vm.stopPrank();
        _fund(carol, _one(tick, ASK, 0));

        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, carol, tokenId));
        manager.increase(tokenId, _one(tick, ASK, 0), vm.getBlockTimestamp());
    }

    function test_burn_byAnOperatorApprovedForTheToken_burnsAnEmptiedToken() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        _closeNft(alice, tokenId, tick, WAD);
        vm.prank(alice);
        manager.approve(carol, tokenId);

        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionBurned(tokenId, address(pair));
        vm.prank(carol);
        manager.burn(tokenId);

        assertEq(manager.balanceOf(alice), 0, "the holder's token is gone");
    }

    function test_burn_byAnOperatorApprovedForAll_burnsAnEmptiedToken() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        _closeNft(alice, tokenId, tick, WAD);
        vm.prank(alice);
        manager.setApprovalForAll(bob, true);

        vm.prank(bob);
        manager.burn(tokenId);

        assertEq(manager.balanceOf(alice), 0, "the holder's token is gone");
    }

    function test_burn_byAnOperator_stillRefusesALiveLeg() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.prank(alice);
        manager.approve(carol, tokenId);

        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerNotEmpty.selector, tick));
        manager.burn(tokenId);
    }

    function test_permitBatch_withAValidSignature_setsEveryAllowanceAndReturnsNoError() public {
        (address user, uint256 key) = makeAddrAndKey("batch permit user");
        IAllowanceTransfer.PermitBatch memory batch = _batch(address(manager));

        bytes memory err = manager.permitBatch(user, batch, _sign(key, batch));

        assertEq(err.length, 0, "a landed permit returns nothing");
        (uint160 allowed0, uint48 expiration0, uint48 nonce0) =
            permit2.allowance(user, address(token0), address(manager));
        (uint160 allowed1, uint48 expiration1, uint48 nonce1) =
            permit2.allowance(user, address(token1), address(manager));
        assertEq(allowed0, PERMITTED, "the token0 allowance");
        assertEq(allowed1, PERMITTED / 2, "the token1 allowance");
        assertEq(expiration0, batch.details[0].expiration, "the token0 expiration");
        assertEq(expiration1, batch.details[1].expiration, "the token1 expiration");
        assertEq(nonce0, 1, "the token0 nonce is spent");
        assertEq(nonce1, 1, "the token1 nonce is spent");
    }

    function test_permitBatch_replayedReturnsPermit2sOwnErrorAndLeavesTheAllowances() public {
        (address user, uint256 key) = makeAddrAndKey("batch permit user");
        IAllowanceTransfer.PermitBatch memory batch = _batch(address(manager));
        bytes memory signature = _sign(key, batch);
        manager.permitBatch(user, batch, signature);

        bytes memory err = manager.permitBatch(user, batch, signature);

        assertEq(err, abi.encodeWithSignature("InvalidNonce()"), "the replay fails quietly with Permit2's error");
        (uint160 allowed0,,) = permit2.allowance(user, address(token0), address(manager));
        assertEq(allowed0, PERMITTED, "the first permit stands");
    }

    function test_permitBatch_signedByAnotherKeyReturnsPermit2sOwnErrorAndSetsNothing() public {
        (address user,) = makeAddrAndKey("batch permit user");
        (, uint256 otherKey) = makeAddrAndKey("someone else");
        IAllowanceTransfer.PermitBatch memory batch = _batch(address(manager));

        bytes memory err = manager.permitBatch(user, batch, _sign(otherKey, batch));

        assertEq(err, abi.encodeWithSignature("InvalidSigner()"), "the forged permit fails with Permit2's error");
        (uint160 allowed0,,) = permit2.allowance(user, address(token0), address(manager));
        assertEq(allowed0, 0, "nothing was permitted");
    }

    function test_multicall_permitBatchThenMintOnBothSides_inOneTransaction() public {
        (address user, uint256 key) = makeAddrAndKey("batch permit user");
        int24 st = _spotTick();
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        deposits[0] = _leg(st - 2, BID, 0);
        deposits[1] = _leg(st + 3, 0, ASK);
        _fund(user, deposits);
        vm.startPrank(user);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        IAllowanceTransfer.PermitBatch memory batch = _batch(address(manager));
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(manager.permitBatch, (user, batch, _sign(key, batch)));
        calls[1] = abi.encodeCall(manager.mint, (address(pair), deposits, user, vm.getBlockTimestamp()));

        vm.prank(user);
        bytes[] memory results = manager.multicall(calls);
        _okManager("permitBatch then mint");

        assertEq(abi.decode(results[0], (bytes)).length, 0, "the batch permit landed");
        (uint256 tokenId, uint256 used0, uint256 used1) = abi.decode(results[1], (uint256, uint256, uint256));
        assertEq(manager.ownerOf(tokenId), user, "the token is the user's");
        assertEq(used0, BID, "token0 was pulled through the batch permit");
        assertEq(used1, ASK, "token1 was pulled through the batch permit");
        (uint160 left0,,) = permit2.allowance(user, address(token0), address(manager));
        (uint160 left1,,) = permit2.allowance(user, address(token1), address(manager));
        assertEq(left0, PERMITTED - BID, "the token0 allowance was debited");
        assertEq(left1, PERMITTED / 2 - ASK, "the token1 allowance was debited");
    }

    function test_views_ofATokenThatWasNeverMinted_revertNonexistentToken() public {
        vm.expectRevert(_nonexistent(UNKNOWN));
        manager.tokenURI(UNKNOWN);
        vm.expectRevert(_nonexistent(UNKNOWN));
        manager.getPosition(UNKNOWN);
        vm.expectRevert(_nonexistent(UNKNOWN));
        manager.positionAmounts(UNKNOWN);
        vm.expectRevert(_nonexistent(UNKNOWN));
        manager.previewClose(UNKNOWN, _closes(0, WAD));
        vm.expectRevert(_nonexistent(0));
        manager.getPosition(0);
    }

    function test_views_ofABurnedToken_revertNonexistentToken() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        _closeNft(alice, tokenId, tick, WAD);
        vm.prank(alice);
        manager.burn(tokenId);

        vm.expectRevert(_nonexistent(tokenId));
        manager.tokenURI(tokenId);
        vm.expectRevert(_nonexistent(tokenId));
        manager.getPosition(tokenId);
        vm.expectRevert(_nonexistent(tokenId));
        manager.previewClose(tokenId, _closes(tick, WAD));
    }

    function test_previewClose_ofALegTheTokenDoesNotHoldRevertsLegNotFound() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();

        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerLegNotFound.selector, tick + 1)
        );
        manager.previewClose(tokenId, _closes(tick + 1, WAD));
    }

    function test_previewClose_ofAZeroFractionOrOneAboveTheWholeRevertsInvalidAmount() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();

        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.previewClose(tokenId, _closes(tick, 0));
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.previewClose(tokenId, _closes(tick, WAD + 1));
    }

    function test_previewClose_ofAnEmptyListIsZero_whereTheCloseRefusesIt() public {
        (uint256 tokenId,) = _twoSidedToken();

        (uint256 owed0, uint256 owed1) =
            manager.previewClose(tokenId, new IUniPoolLiquidityPositionManager.LegClose[](0));

        assertEq(owed0 + owed1, 0, "an empty list previews nothing");
        vm.prank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.close(tokenId, new IUniPoolLiquidityPositionManager.LegClose[](0), alice, vm.getBlockTimestamp());
    }

    function test_previewClose_aTickNamedTwiceWholePreviewsTwiceTheLeg_whereTheCloseRevertsOnItsSecondEntry() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);

        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenId, _twice(tick, WAD));

        assertEq(owed0, 2 * value0, "each entry is valued on the same state");
        assertEq(owed1, 2 * value1, "each entry is valued on the same state");
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerLegNotFound.selector, tick)
        );
        manager.close(tokenId, _twice(tick, WAD), alice, vm.getBlockTimestamp());
        assertEq(_legOf(tokenId, tick).shares, _liveShares(address(manager), tick), "the leg stays whole");
    }

    function test_previewClose_aTickNamedTwiceAtHalfPreviewsMoreThanTheClosePays() public {
        (uint256 tokenId, int24 tick) = _twoSidedToken();
        (uint256 half0, uint256 half1) = manager.previewClose(tokenId, _closes(tick, 0.5e18));
        (uint256 owed0, uint256 owed1) = manager.previewClose(tokenId, _twice(tick, 0.5e18));
        assertEq(owed0, 2 * half0, "each entry is valued on the same state");
        assertEq(owed1, 2 * half1, "each entry is valued on the same state");

        uint256 snapshot = vm.snapshotState();
        _closeNft(alice, tokenId, tick, 0.5e18);
        (uint256 next0, uint256 next1) = manager.previewClose(tokenId, _closes(tick, 0.5e18));
        vm.revertToState(snapshot);

        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = manager.close(tokenId, _twice(tick, 0.5e18), alice, vm.getBlockTimestamp());
        _okManager("a close naming one tick twice");

        assertEq(paid0, half0 + next0, "the close applies its entries in order");
        assertEq(paid1, half1 + next1, "the close applies its entries in order");
        assertLt(paid0, owed0, "the list previewed more token0 than it paid");
        assertLt(paid1, owed1, "the list previewed more token1 than it paid");
        assertGt(_legOf(tokenId, tick).shares, 0, "a quarter of the leg is left");
    }
}
