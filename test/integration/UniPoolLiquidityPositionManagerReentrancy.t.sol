// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairLiquidityTransferCallback } from "../../src/interfaces/IUniPoolPairLiquidityTransferCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract ReenteringRecipient is IUniPoolPairLiquidityTransferCallback {
    address internal target;
    bytes internal payload;

    bool public attempted;
    bool public succeeded;
    bytes public returned;

    function arm(address callee, bytes calldata data) external {
        (target, payload) = (callee, data);
        (attempted, succeeded, returned) = (false, false, "");
    }

    function run(address callee, bytes calldata data) external returns (bytes memory returned_) {
        bool ok;
        (ok, returned_) = callee.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(returned_, 32), mload(returned_))
            }
        }
    }

    function uniPoolPairLiquidityTransferCallback(address, int24, uint128, bytes calldata) external {
        if (target == address(0) || attempted) return;
        attempted = true;
        (succeeded, returned) = target.call(payload);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supports_) {
        supports_ = interfaceId == type(IUniPoolPairLiquidityTransferCallback).interfaceId
            || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolLiquidityPositionManagerReentrancyTest is UniPoolLiquidityPositionManagerFixture {
    ReenteringRecipient internal recipient;
    UniPoolPairFillHarness internal other;
    MockERC20 internal otherToken0;

    uint256 internal outer;
    int24 internal outerTick;
    uint128 internal outerShares;

    uint256 internal onOther;
    int24 internal otherTick;
    uint128 internal otherLegShares;
    uint128 internal rawShares;

    function setUp() public override {
        super.setUp();
        recipient = new ReenteringRecipient();
        holders.push(address(recipient));

        outerTick = _spotTick() - 2;
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits = _one(outerTick, BID, 0);
        _fund(alice, deposits);
        vm.prank(alice);
        (outer,,) = manager.mint(address(pair), deposits, address(recipient), vm.getBlockTimestamp());
        outerShares = _legOf(outer, outerTick).shares;

        _createTheOtherPair();
        otherTick = TickMath._calcTickAtPrice(other.spotWad(), TickMath.Rounding.Down, tickGrid) - 2;
        _allowOnTheOtherPair();
        otherToken0.mint(alice, uint256(BID) + ASK);
        vm.startPrank(alice);
        (onOther,,) = manager.mint(address(other), _one(otherTick, BID, 0), address(recipient), vm.getBlockTimestamp());
        (rawShares,,) = other.placeLiquidity(otherTick, ASK, 0, 0, address(recipient));
        vm.stopPrank();
        otherLegShares = _legOn(onOther);
        otherToken0.mint(address(recipient), ASK);
    }

    function _createTheOtherPair() internal {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        a.mint(address(this), 1_000_000e18);
        b.mint(address(this), 1_000_000e18);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);
        (IUniPoolPair created,) =
            createOpenPair(factory, address(a), address(b), _tier(), 1_000_000e18, 1_000_000e18, lp);
        other = UniPoolPairFillHarness(address(created));
        (IERC20 first,) = created.getTokens();
        otherToken0 = address(first) == address(a) ? a : b;
    }

    function _allowOnTheOtherPair() internal {
        vm.startPrank(alice);
        otherToken0.approve(address(permit2), type(uint256).max);
        otherToken0.approve(address(other), type(uint256).max);
        permit2.approve(address(otherToken0), address(manager), type(uint160).max, type(uint48).max);
        vm.stopPrank();
        recipient.run(address(otherToken0), abi.encodeCall(otherToken0.approve, (address(permit2), type(uint256).max)));
        recipient.run(
            address(permit2),
            abi.encodeCall(
                IAllowanceTransfer.approve,
                (address(otherToken0), address(manager), type(uint160).max, type(uint48).max)
            )
        );
    }

    function _legOn(uint256 tokenId) internal view returns (uint128 shares_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        if (legs.length != 0) shares_ = legs[0].shares;
    }

    function _rawOnOther() internal view returns (uint128 shares_) {
        shares_ = IUniPoolPair(address(other)).getLiquidityPosition(address(recipient), otherTick).shares;
    }

    function _unwrapTheOuterLegWhole() internal {
        recipient.run(
            address(manager),
            abi.encodeCall(manager.unwrap, (outer, _moves(outerTick, outerShares), address(recipient)))
        );
    }

    function _assertRefusedInsideTheUnwrap(address target, bytes memory payload) internal {
        recipient.arm(target, payload);
        _unwrapTheOuterLegWhole();
        _okManager("an unwrap whose recipient re-enters");

        assertTrue(recipient.attempted(), "the recipient's callback ran the re-entry");
        assertFalse(recipient.succeeded(), "the re-entry landed inside the manager's door");
        assertEq(
            recipient.returned(),
            abi.encodeWithSelector(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector),
            "the refusal is not the reentrancy guard's"
        );
        assertEq(_liveShares(address(recipient), outerTick), outerShares, "the unwrap still moved its shares");
        assertEq(_legOf(outer, outerTick).shares, 0, "the unwrapped leg is gone");
    }

    function test_unwrap_aBurnOfTheEmptiedTokenInsideTheRecipientsCallback_isRefusedThenLandsOutside() public {
        bytes memory burn = abi.encodeCall(manager.burn, (outer));

        _assertRefusedInsideTheUnwrap(address(manager), burn);
        assertEq(manager.ownerOf(outer), address(recipient), "the token outlived its own unwrap");

        recipient.run(address(manager), burn);
        assertEq(manager.balanceOf(address(recipient)), 1, "the same burn lands once the door has returned");
    }

    function test_unwrap_aCloseOnAnotherPairInsideTheRecipientsCallback_isRefusedThenLandsOutside() public {
        bytes memory close =
            abi.encodeCall(manager.close, (onOther, _closes(otherTick, WAD), address(recipient), type(uint256).max));

        _assertRefusedInsideTheUnwrap(address(manager), close);
        assertEq(_legOn(onOther), otherLegShares, "the other pair's leg stays whole");
        assertEq(otherToken0.balanceOf(address(recipient)), ASK, "nothing was paid out");

        recipient.run(address(manager), close);
        assertEq(_legOn(onOther), 0, "the same close lands once the door has returned");
        assertGt(otherToken0.balanceOf(address(recipient)), ASK, "and pays");
    }

    function test_unwrap_anUnwrapOnAnotherPairInsideTheRecipientsCallback_isRefusedThenLandsOutside() public {
        bytes memory unwrap =
            abi.encodeCall(manager.unwrap, (onOther, _moves(otherTick, otherLegShares), address(recipient)));

        _assertRefusedInsideTheUnwrap(address(manager), unwrap);
        assertEq(_legOn(onOther), otherLegShares, "the other pair's leg stays whole");
        assertEq(_rawOnOther(), rawShares, "no share reached the recipient");

        recipient.run(address(manager), unwrap);
        assertEq(_rawOnOther(), rawShares + otherLegShares, "the same unwrap lands once the door has returned");
    }

    function test_unwrap_anIncreaseOnAnotherPairInsideTheRecipientsCallback_isRefusedThenLandsOutside() public {
        bytes memory increase = abi.encodeCall(manager.increase, (onOther, _one(otherTick, ASK, 0), type(uint256).max));

        _assertRefusedInsideTheUnwrap(address(manager), increase);
        assertEq(_legOn(onOther), otherLegShares, "the other pair's leg did not grow");
        assertEq(otherToken0.balanceOf(address(recipient)), ASK, "nothing was pulled");

        recipient.run(address(manager), increase);
        assertGt(_legOn(onOther), otherLegShares, "the same increase lands once the door has returned");
    }

    function test_unwrap_aMintOnAnotherPairInsideTheRecipientsCallback_isRefusedThenLandsOutside() public {
        bytes memory mint = abi.encodeCall(
            manager.mint, (address(other), _one(otherTick, ASK, 0), address(recipient), type(uint256).max)
        );

        _assertRefusedInsideTheUnwrap(address(manager), mint);
        assertEq(manager.balanceOf(address(recipient)), 2, "no token was minted");
        assertEq(otherToken0.balanceOf(address(recipient)), ASK, "nothing was pulled");

        recipient.run(address(manager), mint);
        assertEq(manager.balanceOf(address(recipient)), 3, "the same mint lands once the door has returned");
    }

    function test_unwrap_aWrapFromAnotherPairIntoANewTokenInsideTheRecipientsCallback_isRefusedThenLandsOutside()
        public
    {
        bytes memory wrap = abi.encodeCall(other.transferLiquidity, (otherTick, rawShares, address(manager), ""));

        _assertRefusedInsideTheUnwrap(address(other), wrap);
        assertEq(_rawOnOther(), rawShares, "the recipient keeps its shares on the other pair");
        assertEq(manager.balanceOf(address(recipient)), 2, "no token was minted");

        recipient.run(address(other), wrap);
        assertEq(manager.balanceOf(address(recipient)), 3, "the same wrap lands once the door has returned");
        assertEq(_rawOnOther(), 0, "and takes the shares");
    }

    function test_unwrap_aWrapFromAnotherPairIntoAnExistingTokenInsideTheRecipientsCallback_isRefusedThenLandsOutside()
        public
    {
        bytes memory wrap =
            abi.encodeCall(other.transferLiquidity, (otherTick, rawShares, address(manager), abi.encode(onOther)));

        _assertRefusedInsideTheUnwrap(address(other), wrap);
        assertEq(_legOn(onOther), otherLegShares, "the token's leg did not grow");
        assertEq(_rawOnOther(), rawShares, "the recipient keeps its shares on the other pair");

        recipient.run(address(other), wrap);
        assertEq(_legOn(onOther), otherLegShares + rawShares, "the same wrap lands once the door has returned");
    }

    function test_unwrap_aRecipientThatDoesNotReenter_isNotRefused() public {
        _unwrapTheOuterLegWhole();
        _okManager("a plain unwrap to a contract");

        assertFalse(recipient.attempted(), "an unarmed recipient attempts nothing");
        assertEq(_liveShares(address(recipient), outerTick), outerShares, "the unwrap moved its shares");
    }
}
