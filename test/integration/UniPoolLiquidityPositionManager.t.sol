// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC721Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC721 } from "@openzeppelin-contracts-5/token/ERC721/IERC721.sol";
import { IERC721Receiver } from "@openzeppelin-contracts-5/token/ERC721/IERC721Receiver.sol";
import { IERC721Metadata } from "@openzeppelin-contracts-5/token/ERC721/extensions/IERC721Metadata.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { OwnableUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/OwnableUpgradeable.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { Vm } from "forge-std/Vm.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { Action, Delegation } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLiquidityTransferCallback } from "../../src/interfaces/IUniPoolPairLiquidityTransferCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { deployERC1967Proxy } from "../utils/DeployArtifact.sol";
import {
    deployLiquidityPositionManager,
    deployUniPoolLiquidityPositionManager
} from "../utils/LiquidityPositionManagerProxy.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract ValuingVault is IERC721Receiver {
    UniPoolLiquidityPositionManager internal immutable MANAGER;

    uint256 public credited0;
    uint256 public credited1;

    constructor(UniPoolLiquidityPositionManager manager) {
        MANAGER = manager;
    }

    function onERC721Received(address, address, uint256 tokenId, bytes calldata) external returns (bytes4) {
        (credited0, credited1) = MANAGER.positionAmounts(tokenId);
        return IERC721Receiver.onERC721Received.selector;
    }
}

contract MidUnwrapSeller is IUniPoolPairLiquidityTransferCallback {
    UniPoolLiquidityPositionManager internal immutable MANAGER;
    address internal immutable BUYER;

    uint256 internal tokenId;
    uint256 public callbacks;

    constructor(UniPoolLiquidityPositionManager manager, address buyer) {
        MANAGER = manager;
        BUYER = buyer;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolPairLiquidityTransferCallback).interfaceId
            || interfaceId == type(IERC165).interfaceId;
    }

    function unwrapAll(uint256 id, IUniPoolLiquidityPositionManager.LegShares[] calldata moves) external {
        tokenId = id;
        MANAGER.unwrap(id, moves, address(this));
    }

    function uniPoolPairLiquidityTransferCallback(address, int24, uint128, bytes calldata) external {
        callbacks++;
        if (callbacks == 1) MANAGER.safeTransferFrom(address(this), BUYER, tokenId);
    }
}

contract ValuingCloser {
    UniPoolLiquidityPositionManager internal immutable MANAGER;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;

    uint256[2] public valued;
    uint256[2] public received;

    constructor(UniPoolLiquidityPositionManager manager, IERC20 token0, IERC20 token1) {
        MANAGER = manager;
        TOKEN0 = token0;
        TOKEN1 = token1;
    }

    function valueThenCloseEveryLeg(uint256 tokenId, address to) external {
        (valued[0], valued[1]) = MANAGER.positionAmounts(tokenId);
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = MANAGER.getPosition(tokenId);
        IUniPoolLiquidityPositionManager.LegClose[] memory closes =
            new IUniPoolLiquidityPositionManager.LegClose[](legs.length);
        for (uint256 i; i < legs.length; i++) {
            closes[i] = IUniPoolLiquidityPositionManager.LegClose({ tick: legs[i].tick, fractionWad: 1e18 });
        }
        _close(tokenId, closes, to);
    }

    function previewThenClose(uint256 tokenId, IUniPoolLiquidityPositionManager.LegClose[] memory closes, address to)
        external
    {
        (valued[0], valued[1]) = MANAGER.previewClose(tokenId, closes);
        _close(tokenId, closes, to);
    }

    function _close(uint256 tokenId, IUniPoolLiquidityPositionManager.LegClose[] memory closes, address to) internal {
        uint256[2] memory before = [TOKEN0.balanceOf(to), TOKEN1.balanceOf(to)];
        MANAGER.close(tokenId, closes, to, block.timestamp);
        received = [TOKEN0.balanceOf(to) - before[0], TOKEN1.balanceOf(to) - before[1]];
    }
}

contract BareRevertingSigner {
    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        revert();
    }
}

contract WalletWithoutERC1271 { }

contract UniPoolLiquidityPositionManagerTest is UniPoolLiquidityPositionManagerFixture {
    uint256 internal constant SIGNER_PK = 0x7A11;
    address internal stranger = address(0x5EED);

    function setUp() public override {
        super.setUp();
        holders.push(vm.addr(SIGNER_PK));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _deposits3(int24 st) internal pure returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory d_) {
        d_ = new IUniPoolLiquidityPositionManager.LegDeposit[](3);
        d_[0] = _leg(st - 2, BID, 0);
        d_[1] = _leg(st - 4, ASK, 0);
        d_[2] = _leg(st + 3, 0, ASK);
    }

    function _pushLeg(
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits,
        IUniPoolLiquidityPositionManager.LegDeposit memory leg
    ) internal pure returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory out_) {
        out_ = new IUniPoolLiquidityPositionManager.LegDeposit[](deposits.length + 1);
        for (uint256 i; i < deposits.length; i++) {
            out_[i] = deposits[i];
        }
        out_[deposits.length] = leg;
    }

    function _wrap(address who, int24 tick, uint128 shares, bytes memory data) internal {
        vm.prank(who);
        pair.transferLiquidity(tick, shares, address(manager), data);
        _okManager("wrap");
    }

    function test_mint_multiTick_creditsALegPerTickAndTheManagerHoldsTheirShares() public {
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _deposits3(_spotTick());
        _fund(alice, deposits);
        vm.prank(alice);
        (uint256 tokenId, uint256 used0, uint256 used1) =
            manager.mint(address(pair), deposits, alice, vm.getBlockTimestamp());
        _okManager("multi-tick mint");
        assertEq(manager.ownerOf(tokenId), alice, "alice holds the token");
        assertEq(used0, uint256(BID) + ASK, "both token0 deposits took their whole maximum");
        assertEq(used1, ASK, "the token1 deposit took its whole maximum");
        assertEq(token0.balanceOf(alice) + token1.balanceOf(alice), 0, "alice paid what the deposits took");
        (address boundPair, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(boundPair, address(pair), "the token is bound to the pair");
        assertEq(legs.length, 3, "one leg per tick");
        for (uint256 i; i < 3; i++) {
            int24 tick = deposits[i].tick;
            assertEq(legs[i].tick, tick, "legs listed in deposit order");
            assertGt(legs[i].shares, 0, "each leg holds shares");
            assertEq(legs[i].shares, _liveShares(address(manager), tick), "the leg holds the manager's shares");
            assertEq(legs[i].generation, _cell(tick).generation, "the leg is live");
            assertEq(_tracked(tick), legs[i].shares, "the tick sum is the leg");
        }
    }

    function test_mint_pullsTheMaximaThroughPermit2_andRefundsWhatTheJoinLeft() public {
        int24 tick = _spotTick();
        _sharedTwoSided(tick);
        uint160 allowance = 1_000_000e18;
        vm.startPrank(bob);
        permit2.approve(address(token0), address(manager), allowance, type(uint48).max);
        permit2.approve(address(token1), address(manager), allowance, type(uint48).max);
        vm.stopPrank();
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _one(tick, 50_000e18, 50_000e18);
        _fund(bob, deposits);
        (uint256 shares, uint256 need0, uint256 need1) = _views().previewLiquidityDeposit(tick, 50_000e18, 50_000e18);
        vm.prank(bob);
        (uint256 tokenId, uint256 used0, uint256 used1) =
            manager.mint(address(pair), deposits, bob, vm.getBlockTimestamp());
        _okManager("join");
        assertEq(used0, need0, "token0 taken as previewed");
        assertEq(used1, need1, "token1 taken as previewed");
        assertTrue(used0 < 50_000e18 || used1 < 50_000e18, "the join left part of a maximum");
        assertEq(token0.balanceOf(bob), 50_000e18 - used0, "bob is refunded the unused token0");
        assertEq(token1.balanceOf(bob), 50_000e18 - used1, "bob is refunded the unused token1");
        (uint160 left0,,) = permit2.allowance(bob, address(token0), address(manager));
        (uint160 left1,,) = permit2.allowance(bob, address(token1), address(manager));
        assertEq(left0, allowance - 50_000e18, "Permit2 pulled the token0 maximum");
        assertEq(left1, allowance - 50_000e18, "Permit2 pulled the token1 maximum");
        assertEq(_legOf(tokenId, tick).shares, shares, "the leg holds the shares the deposit minted");
    }

    function test_mint_refusesANonPair_aZeroRecipient_andNoDeposit() public {
        int24 tick = _spotTick() - 2;
        _fund(alice, _one(tick, BID, 0));
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidPair.selector);
        manager.mint(address(token0), _one(tick, BID, 0), alice, vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerZeroAddress.selector);
        manager.mint(address(pair), _one(tick, BID, 0), address(0), vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.mint(address(pair), new IUniPoolLiquidityPositionManager.LegDeposit[](0), alice, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    function test_mint_emitsTheTokenAndItsLegs() public {
        int24 tick = _spotTick() - 2;
        _fund(alice, _one(tick, BID, 0));
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, BID, 0);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionCreated(1, address(pair));
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityAdded(
            1, address(pair), tick, uint128(shares), uint128(shares), _cell(tick).generation
        );
        vm.expectEmit(true, true, true, true, address(manager));
        emit IERC721.Transfer(address(0), alice, 1);
        vm.prank(alice);
        manager.mint(address(pair), _one(tick, BID, 0), alice, vm.getBlockTimestamp());
    }

    function test_increase_addsToALiveLegAndOpensNewOnes_holderOrApprovedOnly() public {
        int24 st = _spotTick();
        uint256 tokenId = _mintNft(alice, _one(st - 2, BID, 0));
        uint128 first = _legOf(tokenId, st - 2).shares;
        IUniPoolLiquidityPositionManager.LegDeposit[] memory more = _one(st - 2, ASK, 0);
        more = _pushLeg(more, _leg(st + 2, 0, ASK));
        _fund(stranger, more);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, stranger, tokenId));
        manager.increase(tokenId, more, vm.getBlockTimestamp());
        _fund(alice, more);
        vm.prank(alice);
        manager.increase(tokenId, more, vm.getBlockTimestamp());
        _okManager("increase");
        assertGt(_legOf(tokenId, st - 2).shares, first, "the live leg grew");
        assertEq(_legOf(tokenId, st - 2).shares, _liveShares(address(manager), st - 2), "the leg is the manager's");
        assertEq(_legOf(tokenId, st + 2).shares, _liveShares(address(manager), st + 2), "a new leg opened");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 2, "two legs");
    }

    function test_close_afterTheNftChangesHands_onlyTheNewHolderCloses() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        _fill(true, tick, 2000e18);
        vm.prank(alice);
        manager.transferFrom(alice, bob, tokenId);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, alice, tokenId));
        manager.close(tokenId, _closes(tick, WAD), alice, vm.getBlockTimestamp());

        (uint256 owed0, uint256 owed1) = manager.positionAmounts(tokenId);
        (uint256 paid0, uint256 paid1) = _closeNft(bob, tokenId, tick, WAD);
        assertGt(paid0, 0, "bob is paid token0");
        assertGt(paid1, 0, "bob is paid the flipped token1");
        assertEq(paid0, owed0, "token0 paid as valued");
        assertEq(paid1, owed1, "token1 paid as valued");
        assertEq(token0.balanceOf(bob), paid0, "bob received the token0");
        assertEq(token1.balanceOf(bob), paid1, "bob received the token1");
        assertEq(_liveShares(address(manager), tick), 0, "the sole leg's close leaves the manager nothing");
        assertEq(_tracked(tick), 0, "the tick sum is zero");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 0, "the emptied leg is removed");
    }

    function test_close_partial_debitsAtMostTheFraction_andPaysItsPreview() public {
        int24 tick = _spotTick() - 2;
        uint256 a = _mintNft(alice, _one(tick, BID, 0));
        uint256 b = _mintNft(bob, _one(tick, ASK, 0));
        _fill(true, tick, 2500e18);
        uint256 fraction = 0.37e18 + 11;
        uint128 bobLeg = _legOf(b, tick).shares;
        uint256[3] memory before = [
            uint256(_legOf(a, tick).shares),
            _liveShares(address(manager), tick),
            _liveShares(address(manager), tick) - _tracked(tick)
        ];
        (uint256 owed0, uint256 owed1) = manager.previewClose(a, _closes(tick, fraction));

        (uint256 paid0, uint256 paid1) = _closeNft(alice, a, tick, fraction);
        assertEq(paid0, owed0, "token0 paid as previewed");
        assertEq(paid1, owed1, "token1 paid as previewed");
        uint256 debited = before[0] - _legOf(a, tick).shares;
        assertLe(debited * WAD, before[0] * fraction, "the leg never closes more than its fraction");
        assertGt((debited + 1) * WAD, before[0] * fraction, "the leg closes its fraction to the share");
        assertLe(before[1] - _liveShares(address(manager), tick), debited, "the core never burns more than the debit");
        assertLe(
            _liveShares(address(manager), tick) - _tracked(tick),
            before[2] + before[1] / WAD + 1,
            "the shares left over stay within the fraction's step"
        );
        assertEq(_legOf(b, tick).shares, bobLeg, "bob's leg is untouched");
    }

    function test_twoNftsOnOneTick_eachClosePaysItsValuation_andTheLeftoverStaysInTheManager() public {
        int24 tick = _spotTick() - 2;
        uint256 a = _mintNft(alice, _one(tick, BID, 0));
        uint256 b = _mintNft(bob, _one(tick, ASK + 13, 0));
        _fill(true, tick, 2500e18 + 5);
        uint256[2] memory whole;
        (whole[0], whole[1]) = _views().previewLiquidityClose(address(manager), tick, WAD);
        uint256 step = _liveShares(address(manager), tick) / WAD + 1;
        uint256[2] memory bobBefore;
        (bobBefore[0], bobBefore[1]) = manager.positionAmounts(b);

        uint256[2] memory paid;
        (paid[0], paid[1]) = _closeNft(alice, a, tick, WAD);
        assertEq(_tracked(tick), _legOf(b, tick).shares, "only bob's leg is left at the tick");
        uint256 leftover = _liveShares(address(manager), tick) - _tracked(tick);
        assertLe(leftover, step, "alice's close leaves at most the fraction's step behind");
        uint256[2] memory bobOwed;
        (bobOwed[0], bobOwed[1]) = manager.positionAmounts(b);
        assertApproxEqAbs(bobOwed[0], bobBefore[0], step, "alice's close does not move bob's token0 valuation");
        assertApproxEqAbs(bobOwed[1], bobBefore[1], step, "alice's close does not move bob's token1 valuation");

        (uint256 bob0, uint256 bob1) = _closeNft(bob, b, tick, WAD);
        assertEq(bob0, bobOwed[0], "bob is paid his token0 valuation");
        assertEq(bob1, bobOwed[1], "bob is paid his token1 valuation");
        assertEq(_tracked(tick), 0, "no leg is left at the tick");
        assertGe(_liveShares(address(manager), tick), leftover, "bob's close takes nothing of what alice's left");
        assertLe(_liveShares(address(manager), tick), 2 * step, "each close leaves at most one step");
        (uint256 left0, uint256 left1) = _views().previewLiquidityClose(address(manager), tick, WAD);
        (paid[0], paid[1]) = (paid[0] + bob0 + left0, paid[1] + bob1 + left1);
        assertLe(paid[0], whole[0], "the legs and the leftover never exceed the manager's token0");
        assertLe(paid[1], whole[1], "the legs and the leftover never exceed the manager's token1");
        assertApproxEqAbs(paid[0], whole[0], 3, "the legs and the leftover are the manager's token0");
        assertApproxEqAbs(paid[1], whole[1], 3, "the legs and the leftover are the manager's token1");
    }

    function _donate(address who, int24 tick, uint128 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), amount);
        pair.placeLiquidity(tick, amount, 0, 0, address(manager));
        vm.stopPrank();
        _okManager("donation");
    }

    function _soleHolderWithADonation(int24 tick)
        internal
        returns (uint256 aliceId_, uint256 donated_, uint256 step_, uint256[2] memory owed_)
    {
        aliceId_ = _mintNft(alice, _one(tick, BID, 0));
        uint256 own = _legOf(aliceId_, tick).shares;
        (uint256 alone0,) = manager.positionAmounts(aliceId_);
        assertEq(alone0, BID, "alone at the tick, alice's token is worth her deposit");
        _donate(carol, tick, ASK);
        donated_ = _liveShares(address(manager), tick) - own;
        assertEq(_tracked(tick), own, "the donation is in no leg");
        step_ = _liveShares(address(manager), tick) / WAD + 2;
        (owed_[0], owed_[1]) = manager.positionAmounts(aliceId_);
        assertLe(owed_[0], BID, "the donation is in no token's valuation");
        assertGe(owed_[0] + step_, BID, "alice's token is still worth her own shares");
    }

    function _assertTheDonationStays(int24 tick, uint256 donated) internal view {
        assertEq(_tracked(tick), 0, "no leg is left at the tick");
        assertGe(_liveShares(address(manager), tick), donated, "the donation's shares stay in the manager's position");
        (uint256 stuck0,) = _views().previewLiquidityClose(address(manager), tick, WAD);
        assertGe(stuck0 + 2, ASK, "the donation's value stays in the manager's position");
    }

    function test_close_soleLeg_isPaidItsOwnSharesOnly_andADonationStaysInTheManager() public {
        int24 tick = _spotTick() - 2;
        (uint256 aliceId, uint256 donated,, uint256[2] memory owed) = _soleHolderWithADonation(tick);
        (uint256 paid0, uint256 paid1) = _closeNft(alice, aliceId, tick, WAD);
        assertEq(paid0, owed[0], "alice is paid her valuation in token0");
        assertEq(paid1, owed[1], "alice is paid her valuation in token1");
        _assertTheDonationStays(tick, donated);
    }

    function test_close_aOneShareWrapAtASoleHoldersTick_takesNothingOfTheDonation() public {
        int24 tick = _spotTick() - 2;
        (uint256 aliceId, uint256 donated, uint256 step, uint256[2] memory owed) = _soleHolderWithADonation(tick);
        holders.push(stranger);
        _deposit(stranger, tick, 1000e18, 0);
        _wrap(stranger, tick, 1, "");
        uint256[2] memory moved;
        (moved[0], moved[1]) = manager.positionAmounts(aliceId);
        assertApproxEqAbs(moved[0], owed[0], step, "the stranger's wrap does not move alice's valuation");
        assertEq(moved[1], owed[1], "nor its token1 side");
        (uint256 dust0, uint256 dust1) = manager.positionAmounts(aliceId + 1);
        assertEq(dust0 + dust1, 0, "the one-share token is worth nothing");

        (uint256 paid0, uint256 paid1) = _closeNft(alice, aliceId, tick, WAD);
        assertEq(paid0, moved[0], "alice is paid her valuation in token0");
        assertEq(paid1, moved[1], "alice is paid her valuation in token1");
        (paid0, paid1) = _closeNft(stranger, aliceId + 1, tick, WAD);
        assertEq(paid0 + paid1, 0, "the one-share token closes last and is paid nothing");
        _assertTheDonationStays(tick, donated);
    }

    function test_close_aSoleLegUnderOneWadOfShares_closesTheManagersWholePosition() public {
        int24 tick = _spotTick() - 2;
        (uint128 min0,) = _views().getMinTokenAmounts();
        assertLt(min0, WAD, "the minimum deposit mints under one WAD of shares");
        uint256 tokenId = _mintNft(alice, _one(tick, min0, 0));
        assertEq(_legOf(tokenId, tick).shares, _liveShares(address(manager), tick), "the leg is the manager's");
        assertLt(_liveShares(address(manager), tick), WAD, "the manager holds under one WAD of shares");
        (uint256 owed0,) = manager.positionAmounts(tokenId);
        (uint256 paid0,) = _closeNft(alice, tokenId, tick, WAD);
        assertEq(paid0, min0, "the sole leg is paid its whole deposit");
        assertEq(paid0, owed0, "paid as valued");
        assertEq(_liveShares(address(manager), tick), 0, "the manager's position is emptied");
    }

    function test_approvedOperator_closesAndUnwraps_aStrangerCannot() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        uint128 shares = _legOf(tokenId, tick).shares;
        bytes memory denied =
            abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, stranger, tokenId);
        vm.startPrank(stranger);
        vm.expectRevert(denied);
        manager.close(tokenId, _closes(tick, WAD), stranger, vm.getBlockTimestamp());
        vm.expectRevert(denied);
        manager.unwrap(tokenId, _moves(tick, 1), stranger);
        vm.expectRevert(denied);
        manager.burn(tokenId);
        vm.stopPrank();

        vm.prank(alice);
        manager.approve(carol, tokenId);
        vm.prank(carol);
        manager.unwrap(tokenId, _moves(tick, shares / 4), carol);
        _okManager("operator unwrap");
        assertEq(_liveShares(carol, tick), shares / 4, "the operator moved the shares to itself");
        vm.prank(carol);
        (uint256 paid0,) = manager.close(tokenId, _closes(tick, 0.5e18), carol, vm.getBlockTimestamp());
        _okManager("operator close");
        assertGt(paid0, 0, "the operator closed");
        assertEq(token0.balanceOf(carol), paid0, "to the operator's recipient");

        vm.prank(alice);
        manager.setApprovalForAll(bob, true);
        vm.prank(bob);
        manager.close(tokenId, _closes(tick, WAD), bob, vm.getBlockTimestamp());
        _okManager("operator for all");
        assertEq(_legOf(tokenId, tick).shares, 0, "the approved-for-all operator closed the rest");
    }

    function test_wrap_theIssuesExample_intoANewNft_thenCloses() public {
        int24 tick = _sharedTwoSidedPastTheSpot();
        (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(alice, tick, WAD);
        uint128 shares = uint128(_liveShares(alice, tick));
        uint64 generation = _cell(tick).generation;
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityWrapped(
            1, address(pair), tick, alice, shares, shares, generation
        );
        _wrap(alice, tick, shares, "");
        assertEq(manager.ownerOf(1), alice, "the new token is alice's");
        assertEq(_legOf(1, tick).shares, shares, "the leg holds alice's shares");
        assertEq(_legOf(1, tick).generation, generation, "of the live generation");
        (uint256 value0, uint256 value1) = manager.positionAmounts(1);
        assertEq(value0, owed0, "the token values alice's token0 claim");
        assertEq(value1, owed1, "the token values alice's token1 claim");
        assertGt(value0 * value1, 0, "the position is two-sided");

        (uint256 paid0, uint256 paid1) = _closeNft(alice, 1, tick, WAD);
        assertEq(paid0, owed0, "alice is paid her token0 claim");
        assertEq(paid1, owed1, "alice is paid her token1 claim");
    }

    function test_wrap_theIssuesExample_intoAnExistingNft() public {
        int24 high = _spotTick() + 3;
        uint256 tokenId = _mintNft(alice, _one(high, 0, ASK));
        int24 tick = _sharedTwoSidedPastTheSpot();
        (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(alice, tick, WAD);
        (uint256 before0, uint256 before1) = manager.positionAmounts(tokenId);
        uint128 shares = uint128(_liveShares(alice, tick));
        _wrap(alice, tick, shares, abi.encode(tokenId));
        assertEq(manager.balanceOf(alice), 1, "no new token");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 2, "the existing token gained a leg");
        assertEq(legs[1].tick, tick, "at the wrapped tick");
        assertEq(legs[1].shares, shares, "with alice's shares");
        (uint256 after0, uint256 after1) = manager.positionAmounts(tokenId);
        assertEq(after0, before0 + owed0, "the token adds alice's token0 claim");
        assertEq(after1, before1 + owed1, "the token adds alice's token1 claim");
    }

    function test_wrap_intoSomeoneElsesNft_isRefused_untilApproved() public {
        int24 tick = _spotTick() - 2;
        uint256 bobs = _mintNft(bob, _one(tick, ASK, 0));
        (uint128 shares,,) = _deposit(alice, tick, BID, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, alice, bobs));
        pair.transferLiquidity(tick, shares, address(manager), abi.encode(bobs));
        assertEq(_liveShares(alice, tick), shares, "alice keeps her shares");

        vm.prank(bob);
        manager.approve(alice, bobs);
        _wrap(alice, tick, shares, abi.encode(bobs));
        assertEq(_legOf(bobs, tick).shares, _liveShares(address(manager), tick), "bob's leg took alice's shares");
    }

    function _otherPair() internal returns (UniPoolPairFillHarness other_, MockERC20 otherToken0_) {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(address(this), 1_000_000e18);
        t1.mint(address(this), 1_000_000e18);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (IUniPoolPair created,) =
            createOpenPair(factory, address(t0), address(t1), _tier(), 1_000_000e18, 1_000_000e18, lp);
        other_ = UniPoolPairFillHarness(address(created));
        (IERC20 first,) = created.getTokens();
        otherToken0_ = address(first) == address(t0) ? t0 : t1;
    }

    function test_wrap_intoAnNftOfAnotherPair_isRefused() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        (UniPoolPairFillHarness other, MockERC20 otherToken0) = _otherPair();
        int24 otherTick = TickMath._calcTickAtPrice(other.spotWad(), TickMath.Rounding.Down, tickGrid) - 2;
        otherToken0.mint(alice, BID);
        vm.startPrank(alice);
        otherToken0.approve(address(other), BID);
        (uint128 shares,,) = other.placeLiquidity(otherTick, BID, 0, 0, alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerPairMismatch.selector);
        other.transferLiquidity(otherTick, shares, address(manager), abi.encode(tokenId));
        other.transferLiquidity(otherTick, shares, address(manager), "");
        vm.stopPrank();
        assertEq(manager.ownerOf(tokenId + 1), alice, "a wrap without data opens a token on the other pair");
        (address bound,) = manager.getPosition(tokenId + 1);
        assertEq(bound, address(other), "bound to the other pair");
    }

    function test_callback_fromANonPair_isRefused() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.prank(stranger);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidPair.selector);
        manager.uniPoolPairLiquidityTransferCallback(alice, tick, 1e18, "");
        vm.prank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidPair.selector);
        manager.uniPoolPairLiquidityTransferCallback(alice, tick, 1e18, abi.encode(tokenId));
        assertEq(manager.balanceOf(alice), 1, "no token was minted");
        assertEq(_tracked(tick), _legOf(tokenId, tick).shares, "no leg was credited");
    }

    function _signedWrap(int24 tick, uint128 shares) internal view returns (Delegation memory d_, bytes memory sig_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LIQUIDITY),
            data: abi.encode(tick, shares, address(manager), bytes(""))
        });
        d_ = Delegation({
            actions: actions,
            executor: address(this),
            nonce: 11,
            deadline: uint40(vm.getBlockTimestamp()),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, pair.hashDelegation(vm.addr(SIGNER_PK), d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function test_wrap_byExecuteFor_mintsTheNftToTheSigner() public {
        address signer = vm.addr(SIGNER_PK);
        int24 tick = _spotTick();
        _deposit(signer, tick, BID, 0);
        _fill(true, tick, 3000e18);
        uint128 shares = uint128(_liveShares(signer, tick) / 2);
        (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(signer, tick, 0.5e18);
        (Delegation memory d, bytes memory sig) = _signedWrap(tick, shares);
        uint64 generation = _cell(tick).generation;
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityWrapped(
            1, address(pair), tick, signer, shares, shares, generation
        );
        pair.executeFor(signer, d, sig);
        _okManager("executeFor wrap");
        assertEq(manager.ownerOf(1), signer, "the token is the signer's, not the executor's");
        (uint256 value0, uint256 value1) = manager.positionAmounts(1);
        assertEq(value0, owed0, "the token values the signer's token0 half");
        assertEq(value1, owed1, "the token values the signer's token1 half");
    }

    function test_unwrap_movesExactShares_andDebitsTheLegAndTheTick() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        _fill(true, tick, 1500e18);
        uint128 shares = _legOf(tokenId, tick).shares;
        uint128 moved = shares / 3 + 7;
        uint256 heldBefore = _liveShares(address(manager), tick);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityUnwrapped(
            tokenId, address(pair), tick, bob, moved, shares - moved
        );
        vm.prank(alice);
        manager.unwrap(tokenId, _moves(tick, moved), bob);
        _okManager("unwrap");
        assertEq(_liveShares(bob, tick), moved, "bob holds exactly the moved shares");
        assertEq(heldBefore - _liveShares(address(manager), tick), moved, "the manager lost exactly them");
        assertEq(_legOf(tokenId, tick).shares, shares - moved, "the leg is debited");
        assertEq(_tracked(tick), shares - moved, "the tick sum is debited");

        vm.startPrank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.unwrap(tokenId, _moves(tick, shares - moved + 1), bob);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.unwrap(tokenId, _moves(tick, 0), bob);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerLegNotFound.selector, tick - 1)
        );
        manager.unwrap(tokenId, _moves(tick - 1, 1), bob);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerZeroAddress.selector);
        manager.unwrap(tokenId, _moves(tick, 1), address(0));
        manager.unwrap(tokenId, _moves(tick, shares - moved), alice);
        vm.stopPrank();
        _okManager("unwrap the rest");
        assertEq(_liveShares(alice, tick), shares - moved, "alice holds the rest in her own name");
        assertEq(_liveShares(address(manager), tick), 0, "the manager holds nothing");
    }

    function _sellerOfTwoLegs(address buyer)
        internal
        returns (MidUnwrapSeller seller_, uint256 tokenId_, IUniPoolLiquidityPositionManager.LegShares[] memory moves_)
    {
        seller_ = new MidUnwrapSeller(manager, buyer);
        holders.push(address(seller_));
        int24 st = _spotTick();
        IUniPoolLiquidityPositionManager.LegDeposit[] memory d = new IUniPoolLiquidityPositionManager.LegDeposit[](2);
        d[0] = _leg(st - 2, BID, 0);
        d[1] = _leg(st - 4, ASK, 0);
        _fund(alice, d);
        vm.prank(alice);
        (tokenId_,,) = manager.mint(address(pair), d, address(seller_), vm.getBlockTimestamp());
        moves_ = new IUniPoolLiquidityPositionManager.LegShares[](2);
        moves_[0] =
            IUniPoolLiquidityPositionManager.LegShares({ tick: st - 2, shares: _legOf(tokenId_, st - 2).shares });
        moves_[1] =
            IUniPoolLiquidityPositionManager.LegShares({ tick: st - 4, shares: _legOf(tokenId_, st - 4).shares });
    }

    function _assertLegsStay(
        MidUnwrapSeller seller,
        uint256 tokenId,
        IUniPoolLiquidityPositionManager.LegShares[] memory moves
    ) internal view {
        assertEq(manager.ownerOf(tokenId), address(seller), "the seller still holds the token");
        for (uint256 i; i < moves.length; i++) {
            assertEq(_legOf(tokenId, moves[i].tick).shares, moves[i].shares, "every leg stays in the token");
            assertEq(_liveShares(address(seller), moves[i].tick), 0, "no leg left the token");
        }
    }

    function test_unwrap_aSaleInsideTheRecipientsCallback_isRefused_andTheTokenKeepsItsValue() public {
        ValuingVault vault = new ValuingVault(manager);
        (MidUnwrapSeller seller, uint256 tokenId, IUniPoolLiquidityPositionManager.LegShares[] memory moves) =
            _sellerOfTwoLegs(address(vault));
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerTransferLocked.selector);
        seller.unwrapAll(tokenId, moves);
        _okManager("a sale inside an unwrap");
        _assertLegsStay(seller, tokenId, moves);
        assertEq(vault.credited0() + vault.credited1(), 0, "the vault never received the token");
        (uint256 after0, uint256 after1) = manager.positionAmounts(tokenId);
        assertEq(after0, value0, "the token keeps its token0 value");
        assertEq(after1, value1, "the token keeps its token1 value");
    }

    function test_unwrap_aTransferInsideTheRecipientsCallback_neverLeavesALegForTheFormerHolder() public {
        (MidUnwrapSeller seller, uint256 tokenId, IUniPoolLiquidityPositionManager.LegShares[] memory moves) =
            _sellerOfTwoLegs(bob);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerTransferLocked.selector);
        seller.unwrapAll(tokenId, moves);
        _okManager("a transfer inside an unwrap");
        _assertLegsStay(seller, tokenId, moves);
        assertEq(manager.balanceOf(bob), 0, "bob received no token");
    }

    function test_transfer_outsideAnOperation_movesTheToken_evenRightAfterOneInTheSameMulticall() public {
        int24 st = _spotTick();
        uint256 tokenId = _mintNft(alice, _deposits3(st));
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(manager.unwrap, (tokenId, _moves(st + 3, _legOf(tokenId, st + 3).shares), alice));
        calls[1] = abi.encodeCall(manager.transferFrom, (alice, bob, tokenId));
        vm.prank(alice);
        manager.multicall(calls);
        _okManager("unwrap then transfer");
        assertEq(manager.ownerOf(tokenId), bob, "the transfer after the unwrap landed");

        ValuingVault vault = new ValuingVault(manager);
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        vm.prank(bob);
        manager.safeTransferFrom(bob, address(vault), tokenId);
        assertEq(manager.ownerOf(tokenId), address(vault), "a safe transfer lands");
        assertEq(vault.credited0(), value0, "the receiver values the whole token0 side on receipt");
        assertEq(vault.credited1(), value1, "the receiver values the whole token1 side on receipt");
        assertGt(value0, 0, "the token still holds value");
    }

    function test_wrap_aNewTokenMintsInsideTheCallback_andABurnLandsInItsDoor() public {
        int24 tick = _spotTick() - 2;
        (uint128 shares,,) = _deposit(alice, tick, BID, 0);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IERC721.Transfer(address(0), alice, 1);
        _wrap(alice, tick, shares, "");
        assertEq(manager.ownerOf(1), alice, "the wrap minted the token inside the callback");
        assertEq(_legOf(1, tick).shares, shares, "and credited its leg");
        vm.startPrank(alice);
        manager.unwrap(1, _moves(tick, shares), alice);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IERC721.Transfer(alice, address(0), 1);
        manager.burn(1);
        vm.stopPrank();
        _okManager("wrap, unwrap, burn");
        assertEq(manager.balanceOf(alice), 0, "the burn landed inside its guarded door");
    }

    function test_closeAndUnwrap_refuseTheManagerItselfAsRecipient() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        uint128 shares = _legOf(tokenId, tick).shares;
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerSelfRecipient.selector);
        manager.close(tokenId, _closes(tick, WAD), address(manager), vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerSelfRecipient.selector);
        manager.unwrap(tokenId, _moves(tick, shares), address(manager));
        vm.stopPrank();
        _okManager("the manager as recipient");
        assertEq(_legOf(tokenId, tick).shares, shares, "the leg stays whole");
    }

    function _assertLegsAreTheManagers(uint256 tokenId, int24[3] memory gone) internal view {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        for (uint256 i; i < legs.length; i++) {
            for (uint256 k; k < 3; k++) {
                assertTrue(legs[i].tick != gone[k], "a closed leg is still listed");
            }
            for (uint256 k; k < i; k++) {
                assertTrue(legs[i].tick != legs[k].tick, "a tick is listed twice");
            }
            assertEq(legs[i].shares, _liveShares(address(manager), legs[i].tick), "the leg is the manager's");
        }
    }

    function test_legs_noCapPerToken_andRemovalsKeepTheListConsistent() public {
        int24 st = _spotTick();
        uint256 n = 40;
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](n);
        for (uint256 i; i < n; i++) {
            deposits[i] = _leg(st - 1 - int24(uint24(i)), 1000e18, 0);
        }
        uint256 tokenId = _mintNft(alice, deposits);
        int24 next = st - 1 - int24(uint24(n));
        (uint128 shares,,) = _deposit(alice, next, 1000e18, 0);
        _wrap(alice, next, shares, abi.encode(tokenId));
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, n + 1, "no cap on the legs of a token");

        int24[3] memory gone = [st - 1, st - 20, next];
        IUniPoolLiquidityPositionManager.LegClose[] memory closes = new IUniPoolLiquidityPositionManager.LegClose[](3);
        for (uint256 k; k < 3; k++) {
            closes[k] = IUniPoolLiquidityPositionManager.LegClose({ tick: gone[k], fractionWad: WAD });
        }
        vm.prank(alice);
        manager.close(tokenId, closes, alice, vm.getBlockTimestamp());
        _okManager("first, middle and last legs closed");
        (, legs) = manager.getPosition(tokenId);
        assertEq(legs.length, n - 2, "three legs removed");
        _assertLegsAreTheManagers(tokenId, gone);

        closes = new IUniPoolLiquidityPositionManager.LegClose[](legs.length);
        for (uint256 k; k < legs.length; k++) {
            closes[k] = IUniPoolLiquidityPositionManager.LegClose({ tick: legs[k].tick, fractionWad: WAD });
        }
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = manager.close(tokenId, closes, alice, vm.getBlockTimestamp());
        _okManager("every leg closed");
        assertEq(paid0, value0, "token0 paid as valued");
        assertEq(paid1, value1, "token1 paid as valued");
        vm.prank(alice);
        manager.burn(tokenId);
    }

    function test_close_aDustLegIsDebitedAndPaidZero_andAFractionThatTakesNoShareReverts() public {
        int24 tick = _spotTick() - 2;
        uint256 bobs = _mintNft(bob, _one(tick, BID, 0));
        _mintNft(carol, _one(tick, 10 * BID, 0));
        _deposit(alice, tick, ASK, 0);
        _wrap(alice, tick, 5, "");
        uint256 dust = bobs + 2;
        assertEq(_legOf(dust, tick).shares, 5, "a five-share leg");
        (uint256 owed0, uint256 owed1) = manager.positionAmounts(dust);
        assertEq(owed0 + owed1, 0, "the leg values to zero");

        vm.prank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.close(dust, _closes(tick, 0.19e18), alice, vm.getBlockTimestamp());

        uint256[3] memory before =
            [_liveShares(address(manager), tick), _tracked(tick), token0.balanceOf(alice) + token1.balanceOf(alice)];
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityClosed(dust, address(pair), tick, 2, 3, 0, 0);
        (uint256 paid0, uint256 paid1) = _closeNft(alice, dust, tick, 0.4e18);
        assertEq(paid0 + paid1, 0, "a partial close that burns no core share pays nothing");
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LiquidityClosed(dust, address(pair), tick, 3, 0, 0, 0);
        (paid0, paid1) = _closeNft(alice, dust, tick, WAD);
        assertEq(paid0 + paid1, 0, "a whole close that burns no core share pays nothing");
        assertEq(token0.balanceOf(alice) + token1.balanceOf(alice), before[2], "alice received nothing");
        assertEq(_liveShares(address(manager), tick), before[0], "the core position is untouched");
        assertEq(_tracked(tick), before[1] - 5, "the five shares left the tick sum");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(dust);
        assertEq(legs.length, 0, "the emptied leg is removed");
        vm.prank(alice);
        manager.burn(dust);

        uint128 bobLeg = _legOf(bobs, tick).shares;
        (owed0, owed1) = manager.previewClose(bobs, _closes(tick, 1));
        assertEq(owed0 + owed1, 0, "a dust fraction of a live leg previews zero");
        (paid0, paid1) = _closeNft(bob, bobs, tick, 1);
        assertEq(paid0 + paid1, 0, "and pays zero");
        assertEq(_legOf(bobs, tick).shares, bobLeg - bobLeg / WAD, "the leg is debited its fraction");
        assertEq(_liveShares(address(manager), tick), before[0], "the core position is still untouched");
    }

    function test_close_everyLegWhole_landsWithADustLeg_andTheOtherLegsPayInFull() public {
        int24 st = _spotTick();
        _mintNft(bob, _one(st - 2, BID, 0));
        uint256 aliceId = _mintNft(alice, _one(st - 4, ASK, 0));
        _deposit(alice, st - 2, 1000e18, 0);
        _wrap(alice, st - 2, 1, abi.encode(aliceId));
        (uint256 value0, uint256 value1) = manager.positionAmounts(aliceId);
        assertEq(value0, ASK, "the token is worth its full leg, its one-share leg nothing");
        vm.prank(alice);
        manager.approve(carol, aliceId);
        IUniPoolLiquidityPositionManager.LegClose[] memory all = new IUniPoolLiquidityPositionManager.LegClose[](2);
        all[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 4, fractionWad: WAD });
        all[1] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 2, fractionWad: WAD });
        vm.prank(carol);
        (uint256 paid0, uint256 paid1) = manager.close(aliceId, all, carol, vm.getBlockTimestamp());
        _okManager("every leg closed with a dust leg");
        assertEq(paid0, value0, "token0 paid as valued");
        assertEq(paid1, value1, "token1 paid as valued");
        assertEq(token0.balanceOf(carol), ASK, "the full leg paid in full");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(aliceId);
        assertEq(legs.length, 0, "every leg is gone");
        vm.prank(alice);
        manager.burn(aliceId);
    }

    function test_deadline_refusesALateMintIncreaseOrClose() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 late = vm.getBlockTimestamp() - 1;
        _fund(alice, _one(tick, BID, 0));
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerDeadlinePassed.selector);
        manager.mint(address(pair), _one(tick, BID, 0), alice, late);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerDeadlinePassed.selector);
        manager.increase(tokenId, _one(tick, BID, 0), late);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerDeadlinePassed.selector);
        manager.close(tokenId, _closes(tick, WAD), alice, late);
        manager.close(tokenId, _closes(tick, WAD), alice, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    function _signPermit(uint256 key, IAllowanceTransfer.PermitSingle memory permitSingle)
        internal
        view
        returns (bytes memory sig_)
    {
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), PermitHash.hash(permitSingle)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        sig_ = abi.encodePacked(r, s, v);
    }

    function _permitSingle() internal view returns (IAllowanceTransfer.PermitSingle memory permitSingle_) {
        permitSingle_ = IAllowanceTransfer.PermitSingle({
            details: IAllowanceTransfer.PermitDetails({
                token: address(token0), amount: BID, expiration: uint48(vm.getBlockTimestamp() + 1 days), nonce: 0
            }),
            spender: address(manager),
            sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
    }

    function _permitAndMint(address user, uint256 key, int24 tick) internal returns (bytes[] memory calls_) {
        IAllowanceTransfer.PermitSingle memory permitSingle = _permitSingle();
        calls_ = new bytes[](2);
        calls_[0] = abi.encodeCall(manager.permit, (user, permitSingle, _signPermit(key, permitSingle)));
        calls_[1] = abi.encodeCall(manager.mint, (address(pair), _one(tick, BID, 0), user, vm.getBlockTimestamp()));
    }

    function test_multicall_permitThenMint_inOneTransaction() public {
        (address user, uint256 key) = makeAddrAndKey("permit user");
        int24 tick = _spotTick() - 2;
        _track(tick);
        token0.mint(user, BID);
        vm.prank(user);
        token0.approve(address(permit2), type(uint256).max);
        bytes[] memory calls = _permitAndMint(user, key, tick);
        vm.prank(user);
        bytes[] memory results = manager.multicall(calls);
        _okManager("multicall");
        assertEq(abi.decode(results[0], (bytes)).length, 0, "the permit landed");
        (uint256 tokenId,,) = abi.decode(results[1], (uint256, uint256, uint256));
        assertEq(manager.ownerOf(tokenId), user, "the token is the user's");
        assertEq(token0.balanceOf(user), 0, "the deposit was pulled through the permit");
        (uint160 left,,) = permit2.allowance(user, address(token0), address(manager));
        assertEq(left, 0, "the permit was spent");
    }

    function test_multicall_aFrontRunPermitDoesNotSinkTheMint() public {
        (address user, uint256 key) = makeAddrAndKey("permit user");
        int24 tick = _spotTick() - 2;
        _track(tick);
        token0.mint(user, BID);
        vm.prank(user);
        token0.approve(address(permit2), type(uint256).max);
        bytes[] memory calls = _permitAndMint(user, key, tick);
        (bool ok,) = address(manager).call(calls[0]);
        assertTrue(ok, "a front-runner submits the permit first");
        vm.prank(user);
        bytes[] memory results = manager.multicall(calls);
        _okManager("front-run multicall");
        assertEq(
            abi.decode(results[0], (bytes)),
            abi.encodeWithSignature("InvalidNonce()"),
            "the replayed permit failed quietly with Permit2's own error"
        );
        (uint256 tokenId,,) = abi.decode(results[1], (uint256, uint256, uint256));
        assertEq(manager.ownerOf(tokenId), user, "the mint still landed");
    }

    function test_permit_aFailureWithoutRevertDataReturnsPermitFailed() public {
        address wallet = address(new BareRevertingSigner());
        bytes memory err = manager.permit(wallet, _permitSingle(), "");
        assertEq(
            err,
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerPermitFailed.selector),
            "a bare revert is not reported as success"
        );
        (uint160 allowed,,) = permit2.allowance(wallet, address(token0), address(manager));
        assertEq(allowed, 0, "nothing was permitted");
    }

    function test_permitBatch_aFailureWithoutRevertDataReturnsPermitFailed() public {
        address wallet = address(new WalletWithoutERC1271());
        IAllowanceTransfer.PermitDetails[] memory details = new IAllowanceTransfer.PermitDetails[](1);
        details[0] = _permitSingle().details;
        IAllowanceTransfer.PermitBatch memory batch = IAllowanceTransfer.PermitBatch({
            details: details, spender: address(manager), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes memory err = manager.permitBatch(wallet, batch, "");
        assertEq(
            err,
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerPermitFailed.selector),
            "an owner without ERC-1271 is not reported as success"
        );
        (uint160 allowed,,) = permit2.allowance(wallet, address(token0), address(manager));
        assertEq(allowed, 0, "nothing was permitted");
    }

    function test_upgrade_ownerOnly_keepsThePositions_andTheInitializerIsLocked() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        address next = address(deployUniPoolLiquidityPositionManager());
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        UUPSUpgradeable(address(manager)).upgradeToAndCall(next, "");
        UUPSUpgradeable(address(manager)).upgradeToAndCall(next, "");
        assertEq(
            address(uint160(uint256(vm.load(address(manager), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "the proxy points at the new implementation"
        );
        assertEq(address(manager.getFactory()), address(factory), "the wiring survives the switch");
        assertEq(address(manager.getPermit2()), address(permit2), "the wiring survives the switch");
        assertEq(manager.ownerOf(tokenId), alice, "the token survives the switch");
        assertEq(_legOf(tokenId, tick).shares, _liveShares(address(manager), tick), "the leg survives the switch");

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        manager.initialize(address(this), IUniPoolFactory(address(factory)), permit2);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        UniPoolLiquidityPositionManager(next).initialize(address(this), IUniPoolFactory(address(factory)), permit2);
    }

    function test_initialize_refusesAZeroFactoryOrPermit2() public {
        address implementation = address(deployUniPoolLiquidityPositionManager());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerZeroAddress.selector);
        deployERC1967Proxy(
            implementation,
            abi.encodeCall(
                IUniPoolLiquidityPositionManager.initialize, (address(this), IUniPoolFactory(address(0)), permit2)
            )
        );
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerZeroAddress.selector);
        deployERC1967Proxy(
            implementation,
            abi.encodeCall(
                IUniPoolLiquidityPositionManager.initialize,
                (address(this), IUniPoolFactory(address(factory)), IAllowanceTransfer(address(0)))
            )
        );
    }

    function test_positionAmounts_equalsWhatClosingEveryLegPays() public {
        int24 st = _spotTick();
        uint256 tokenId = _mintNft(alice, _deposits3(st));
        _mintNft(bob, _one(st - 2, ASK + 1, 0));
        _fill(true, st - 2, 2200e18 + 3);
        _fill(true, st - 4, 900e18 + 1);
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        IUniPoolLiquidityPositionManager.LegClose[] memory closes = new IUniPoolLiquidityPositionManager.LegClose[](3);
        closes[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 2, fractionWad: WAD });
        closes[1] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 4, fractionWad: WAD });
        closes[2] = IUniPoolLiquidityPositionManager.LegClose({ tick: st + 3, fractionWad: WAD });
        (uint256 preview0, uint256 preview1) = manager.previewClose(tokenId, closes);
        assertEq(preview0, value0, "the close preview is the valuation");
        assertEq(preview1, value1, "the close preview is the valuation");
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = manager.close(tokenId, closes, alice, vm.getBlockTimestamp());
        _okManager("close every leg");
        assertEq(paid0, value0, "token0 paid as valued");
        assertEq(paid1, value1, "token1 paid as valued");
        assertGt(paid1, ASK, "the flipped legs paid token1 too");
    }

    function _collateralToken() internal returns (ValuingCloser market_, uint256 tokenId_, int24 st_) {
        st_ = _spotTick();
        market_ = new ValuingCloser(manager, IERC20(address(token0)), IERC20(address(token1)));
        tokenId_ = _mintNft(alice, _deposits3(st_));
        _mintNft(bob, _one(st_ - 2, ASK + 1, 0));
        _mintNft(carol, _one(st_ - 4, 2 * BID, 0));
        _mintNft(bob, _one(st_ - 6, BID, 0));
        _deposit(alice, st_ - 6, 1000e18, 0);
        _wrap(alice, st_ - 6, 5, abi.encode(tokenId_));
        _donate(carol, st_ - 4, ASK);
        _fill(true, st_ - 2, 2200e18 + 3);
        (uint256 x0, uint256 x1) = _legs(st_ - 2);
        assertGt(x0 * x1, 0, "the shared leg is two-sided");
        vm.prank(alice);
        manager.transferFrom(alice, address(market_), tokenId_);
    }

    function _assertReceivedIsValued(ValuingCloser market, string memory where) internal view {
        assertEq(market.received(0), market.valued(0), string.concat("token0 received is not the valuation @", where));
        assertEq(market.received(1), market.valued(1), string.concat("token1 received is not the valuation @", where));
    }

    function test_valuation_aHolderContractReceivesExactlyWhatItReadInTheSameCall() public {
        (ValuingCloser market, uint256 tokenId, int24 st) = _collateralToken();
        uint256 unassigned = _liveShares(address(manager), st - 4) - _tracked(st - 4);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        market.valueThenCloseEveryLeg(tokenId, stranger);
        _okManager("valued then closed whole");
        _assertReceivedIsValued(market, "whole");
        assertGt(market.valued(0), ASK, "the token0 legs are valued");
        assertGt(market.valued(1), ASK, "the token1 leg and the flipped token1 are valued");
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 0, "every leg is closed, the dust leg included");
        assertGe(
            _liveShares(address(manager), st - 4) - _tracked(st - 4), unassigned, "the donation stays in the manager"
        );
    }

    function test_valuation_aPartialCloseListPaysExactlyItsPreview_thenTheRestItsValuation() public {
        (ValuingCloser market, uint256 tokenId, int24 st) = _collateralToken();
        IUniPoolLiquidityPositionManager.LegClose[] memory part = new IUniPoolLiquidityPositionManager.LegClose[](4);
        part[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 2, fractionWad: 0.37e18 + 11 });
        part[1] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 4, fractionWad: 0.5e18 });
        part[2] = IUniPoolLiquidityPositionManager.LegClose({ tick: st + 3, fractionWad: 0.123e18 + 7 });
        part[3] = IUniPoolLiquidityPositionManager.LegClose({ tick: st - 6, fractionWad: 0.4e18 });
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        market.previewThenClose(tokenId, part, stranger);
        _okManager("previewed then closed in part");
        _assertReceivedIsValued(market, "first part");
        assertGt(market.valued(0) * market.valued(1), 0, "the partial close is two-sided");
        assertEq(_legOf(tokenId, st - 6).shares, 3, "the dust leg lost its fraction");

        _fill(true, st - 2, 700e18 + 1);
        market.previewThenClose(tokenId, part, stranger);
        _okManager("previewed then closed in part again");
        _assertReceivedIsValued(market, "second part");

        vm.warp(vm.getBlockTimestamp() + 3 days);
        market.valueThenCloseEveryLeg(tokenId, stranger);
        _okManager("valued then closed the rest");
        _assertReceivedIsValued(market, "rest");
        assertGt(market.valued(0) * market.valued(1), 0, "the rest is two-sided");
    }

    function _loanDueAfterThePriceMoves() internal {
        _openToken1Loan(borrower, 3000e18, 2);
        _crashToken0In(400_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function _liquidationsIn(Vm.Log[] memory logs) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.LiquidationCommitted.selector)
            {
                count_++;
            }
        }
    }

    function test_valuation_holdsWhenTheCloseItselfSettlesADueLiquidation() public {
        (ValuingCloser market, uint256 tokenId,) = _collateralToken();
        _loanDueAfterThePriceMoves();
        vm.recordLogs();
        market.valueThenCloseEveryLeg(tokenId, stranger);
        assertGt(_liquidationsIn(vm.getRecordedLogs()), 0, "the close's own preamble settled a liquidation");
        _okManager("valued then closed across a liquidation");
        _assertReceivedIsValued(market, "across a liquidation");
        assertGt(market.valued(0) + market.valued(1), 2 * uint256(ASK), "the token held value");
    }

    function test_supportsInterface_reportsErc165Erc721MetadataAndTheCallback() public view {
        assertTrue(manager.supportsInterface(type(IERC165).interfaceId), "ERC-165");
        assertTrue(manager.supportsInterface(type(IERC721).interfaceId), "ERC-721");
        assertTrue(manager.supportsInterface(type(IERC721Metadata).interfaceId), "ERC-721 metadata");
        assertTrue(
            manager.supportsInterface(type(IUniPoolPairLiquidityTransferCallback).interfaceId), "the transfer callback"
        );
        assertFalse(manager.supportsInterface(0xffffffff), "not the invalid id");
        assertFalse(manager.supportsInterface(0x12345678), "not an unknown id");
    }

    function test_burn_refusesALiveLeg_thenBurnsAnEmptiedToken() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        assertEq(manager.name(), "Everything Liquidity Positions", "name");
        assertEq(manager.symbol(), "evPOS", "symbol");
        assertEq(
            manager.tokenURI(tokenId),
            'data:application/json;utf8,{"name":"Everything Liquidity Position 1"}',
            "a minimal data URI"
        );
        vm.prank(alice);
        bytes memory live =
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerNotEmpty.selector, tick);
        vm.expectRevert(live);
        manager.burn(tokenId);
        _closeNft(alice, tokenId, tick, WAD);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionBurned(tokenId, address(pair));
        vm.prank(alice);
        manager.burn(tokenId);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, tokenId));
        manager.ownerOf(tokenId);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, tokenId));
        manager.positionAmounts(tokenId);
    }

    function test_close_refusesAZeroRecipient_aBadFraction_aMissingLeg_andNoLeg() public {
        int24 tick = _spotTick() - 2;
        uint256 tokenId = _mintNft(alice, _one(tick, BID, 0));
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerZeroAddress.selector);
        manager.close(tokenId, _closes(tick, WAD), address(0), vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.close(tokenId, _closes(tick, 0), alice, vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.close(tokenId, _closes(tick, WAD + 1), alice, vm.getBlockTimestamp());
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolLiquidityPositionManager.PositionManagerLegNotFound.selector, tick + 1)
        );
        manager.close(tokenId, _closes(tick + 1, WAD), alice, vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector);
        manager.close(tokenId, new IUniPoolLiquidityPositionManager.LegClose[](0), alice, vm.getBlockTimestamp());
        vm.stopPrank();
    }
}

contract UniPoolLiquidityPositionManagerGenerationTest is RegisteredWeightFixture {
    using FixedPointMathLib for uint256;

    IAllowanceTransfer internal permit2;
    UniPoolLiquidityPositionManager internal manager;

    function setUp() public {
        _deploy(18, 8, 1e30, 1e9);
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        manager = deployLiquidityPositionManager(address(this), address(factory), address(permit2));
        vm.startPrank(makerA);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), address(manager), type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), address(manager), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _deposit(int24 tick, uint128 amount0)
        internal
        returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory d_)
    {
        d_ = new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        d_[0] = IUniPoolLiquidityPositionManager.LegDeposit({
            tick: tick, amount0Max: amount0, amount1Max: 0, minShares: 0
        });
        token0.mint(makerA, amount0);
    }

    function _closes(int24 tick) internal pure returns (IUniPoolLiquidityPositionManager.LegClose[] memory c_) {
        c_ = new IUniPoolLiquidityPositionManager.LegClose[](1);
        c_[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: 1e18 });
    }

    function _staleNft(int24 tick) internal returns (uint256 tokenId_, uint256 sat_) {
        sat_ = uint256(1e10).fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory d = _deposit(tick, uint128(sat_ * 3 / 2));
        vm.prank(makerA);
        (tokenId_,,) = manager.mint(address(pair), d, makerA, vm.getBlockTimestamp());
        _place(makerB, uint128(sat_ * 1000), tick, false);
        _fillDeadFraction(tick, 4000);
        _fill(tick, uint128(2000));
        assertEq(_cell(tick).idle1 + _view().getExecBucketDead(tick, false).potNorm, 0, "nothing reached token1");
        uint64 generation = _cell(tick).generation;
        assertGt(_view().getLiquidityPosition(address(manager), tick).shares, 0, "the manager's shares are stored");
        _placeLiquidity(makerC, uint128(sat_ * 2), 0, tick);
        assertEq(_cell(tick).generation, generation + 1, "a deposit started a new generation");
        _assertPoolNotShort();
    }

    function test_staleLeg_holdsNothing_andACloseprunesIt() public {
        int24 tick = _spotTick();
        (uint256 tokenId,) = _staleNft(tick);
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 1, "the stale leg is still listed");
        assertLt(legs[0].generation, _cell(tick).generation, "of an older generation");
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        assertEq(value0 + value1, 0, "a stale leg is worth nothing");
        uint256 before0 = token0.balanceOf(makerA);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.LegPruned(
            tokenId, address(pair), tick, legs[0].shares, legs[0].generation
        );
        vm.prank(makerA);
        (uint256 paid0, uint256 paid1) = manager.close(tokenId, _closes(tick), makerA, vm.getBlockTimestamp());
        _assertPoolNotShort();
        assertEq(paid0 + paid1, 0, "nothing is paid");
        assertEq(token0.balanceOf(makerA), before0, "no token moved");
        (, legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 0, "the stale leg is pruned");
        vm.prank(makerA);
        manager.burn(tokenId);
    }

    function test_staleLeg_anUnwrapPrunesIt_andABurnNeedsNoClose() public {
        int24 tick = _spotTick();
        (uint256 tokenId,) = _staleNft(tick);
        uint256 snapshot = vm.snapshotState();
        IUniPoolLiquidityPositionManager.LegShares[] memory moves = new IUniPoolLiquidityPositionManager.LegShares[](1);
        moves[0] = IUniPoolLiquidityPositionManager.LegShares({ tick: tick, shares: 1 });
        vm.prank(makerA);
        manager.unwrap(tokenId, moves, makerB);
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 0, "the unwrap pruned the stale leg");
        vm.revertToState(snapshot);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IUniPoolLiquidityPositionManager.PositionBurned(tokenId, address(pair));
        vm.prank(makerA);
        manager.burn(tokenId);
        assertEq(manager.balanceOf(makerA), 0, "the token is gone");
    }

    function _assertRestarted(uint256 tokenId, int24 tick) internal view {
        uint64 generation = _cell(tick).generation;
        uint256 held = _view().getLiquidityPosition(address(manager), tick).shares;
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        assertEq(legs.length, 1, "the same tick, one leg");
        assertEq(legs[0].generation, generation, "the leg joined the live generation");
        assertEq(legs[0].shares, held, "the stale shares were overwritten, not added to");
        (uint128 tracked, uint64 trackedGeneration) = manager.getTickShares(address(pair), tick);
        assertEq(trackedGeneration, generation, "the tick sum moved to the live generation");
        assertEq(tracked, held, "the tick sum restarted from the new shares");
    }

    function test_staleLeg_aNewDepositOverwritesIt_andTheTickSumRestarts() public {
        int24 tick = _spotTick();
        (uint256 tokenId, uint256 sat) = _staleNft(tick);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory d = _deposit(tick, uint128(sat * 2));
        vm.prank(makerA);
        manager.increase(tokenId, d, vm.getBlockTimestamp());
        _assertPoolNotShort();
        _assertRestarted(tokenId, tick);
        (uint256 value0, uint256 value1) = manager.positionAmounts(tokenId);
        vm.prank(makerA);
        (uint256 paid0, uint256 paid1) = manager.close(tokenId, _closes(tick), makerA, vm.getBlockTimestamp());
        _assertPoolNotShort();
        assertEq(paid0, value0, "token0 paid as valued");
        assertEq(paid1, value1, "token1 paid as valued");
        assertEq(_view().getLiquidityPosition(address(manager), tick).shares, 0, "the manager holds nothing");
    }
}
