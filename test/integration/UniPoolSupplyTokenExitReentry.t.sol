// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { HookToken, ITokenHook } from "./UniPoolPairExternalCallState.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract SupplyExitReenterer is ITokenHook {
    uint256 internal constant ATTEMPTS = 5;
    uint128 internal constant PROBE = 1e18;

    IUniPoolPair internal immutable PAIR;
    UniPoolSupplyToken internal immutable SUPPLY;
    bool internal immutable IS_TOKEN0;
    address internal immutable OWNER;

    bool internal _inHook;
    uint256 public hookCalls;
    uint256 public observedPositionShares;
    uint256 public observedBalance;
    uint256 public observedAllowance;
    bool[ATTEMPTS] internal _succeeded;
    bytes[ATTEMPTS] internal _reverts;

    constructor(IUniPoolPair pair, UniPoolSupplyToken supply, bool isToken0, address owner) {
        PAIR = pair;
        SUPPLY = supply;
        IS_TOKEN0 = isToken0;
        OWNER = owner;
    }

    function withdrawFor(uint256 assets) external returns (uint256 shares_) {
        shares_ = SUPPLY.withdraw(assets, address(this), OWNER);
    }

    function redeemFor(uint256 shares) external returns (uint256 assets_) {
        assets_ = SUPPLY.redeem(shares, address(this), OWNER);
    }

    function tokensToSend(address, address, uint256) external { }

    function tokensReceived(address from, address, uint256) external {
        if (from != address(PAIR) || _inHook) return;
        _inHook = true;
        ++hookCalls;
        (, uint128 shares,) = PAIR.getSupplyPosition(OWNER, IS_TOKEN0);
        observedPositionShares = shares;
        observedBalance = SUPPLY.balanceOf(OWNER);
        observedAllowance = SUPPLY.allowance(OWNER, address(this));

        try SUPPLY.redeem(PROBE, address(this), OWNER) returns (uint256) {
            _succeeded[0] = true;
        } catch (bytes memory err) {
            _reverts[0] = err;
        }
        try SUPPLY.withdraw(PROBE, address(this), OWNER) returns (uint256) {
            _succeeded[1] = true;
        } catch (bytes memory err) {
            _reverts[1] = err;
        }
        try SUPPLY.transferFrom(OWNER, address(this), PROBE) returns (bool) {
            _succeeded[2] = true;
        } catch (bytes memory err) {
            _reverts[2] = err;
        }
        try PAIR.unlendShares(IS_TOKEN0, PROBE, address(this)) returns (uint256, uint128) {
            _succeeded[3] = true;
        } catch (bytes memory err) {
            _reverts[3] = err;
        }
        try PAIR.unlendAssets(IS_TOKEN0, PROBE, address(this)) returns (uint128, uint128) {
            _succeeded[4] = true;
        } catch (bytes memory err) {
            _reverts[4] = err;
        }
        _inHook = false;
    }

    function attempt(uint256 i) external view returns (bool succeeded_, bytes memory revertData_) {
        (succeeded_, revertData_) = (_succeeded[i], _reverts[i]);
    }
}

contract UniPoolSupplyTokenExitReentryTest is UniPoolPairFillFixture {
    uint256 internal constant ASSETS = 30_000e18;

    address internal alice = address(0xA71CE);

    HookToken internal hook;
    MockERC20 internal plain;
    IUniPoolPair internal hookPair;
    UniPoolSupplyToken internal supply;
    SupplyExitReenterer internal reenterer;
    uint256 internal held;

    function setUp() public override {
        super.setUp();
        hook = new HookToken();
        plain = new MockERC20("Mock P", "MCKP");
        hook.mint(owner, 1_000_000e18);
        plain.mint(owner, 1_000_000e18);
        hook.approve(address(factory), type(uint256).max);
        plain.approve(address(factory), type(uint256).max);
        (hookPair,) = createOpenPair(factory, address(hook), address(plain), 10_000, 1_000_000e18, 1_000_000e18, lp);
        (IERC20 pairToken0,) = hookPair.getTokens();
        assertEq(address(pairToken0), address(hook), "the hook token is token0");
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = hookPair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        (address s0,) = hookPair.getSupplyTokens();
        supply = UniPoolSupplyToken(s0);

        hook.mint(alice, ASSETS);
        vm.startPrank(alice);
        hook.approve(address(supply), type(uint256).max);
        held = supply.deposit(ASSETS, alice);
        vm.stopPrank();
        _accrueUnsettledOnTheHookSide();

        reenterer = new SupplyExitReenterer(hookPair, supply, true, alice);
        hook.setHooked(address(reenterer), true);
    }

    function test_withdraw_bySpender_receiverHookCannotSpendTheUnchargedAllowance() public {
        vm.prank(alice);
        supply.approve(address(reenterer), held);
        uint256 assets = ASSETS / 3;
        uint256 preview = supply.previewWithdraw(assets);
        assertLt(preview, assets, "the index grew, so the burn is below the assets");

        uint256 burned = reenterer.withdrawFor(assets);

        assertEq(burned, preview, "burned the preview");
        assertEq(reenterer.hookCalls(), 1, "the payout fired the receiver hook once");
        _assertEveryReentryHitTheLock(0, 5);
        assertEq(reenterer.observedAllowance(), held, "the allowance was still uncharged during the payout");
        assertEq(reenterer.observedPositionShares(), held - burned, "the position was debited before the payout");
        assertEq(reenterer.observedBalance(), held - burned, "and the satellite balance agreed with it");
        assertEq(supply.allowance(alice, address(reenterer)), held - burned, "charged exactly the burned shares");
        assertEq(supply.balanceOf(alice), held - burned, "only the one exit left the owner's position");
        assertEq(hook.balanceOf(address(reenterer)), assets, "only the one payout reached the receiver");
    }

    function test_redeem_bySpender_receiverHookCannotSpendTheRestOfTheAllowance() public {
        vm.prank(alice);
        supply.approve(address(reenterer), held);
        uint256 shares = held / 3;
        uint256 preview = supply.previewRedeem(shares);

        uint256 paid = reenterer.redeemFor(shares);

        assertEq(paid, preview, "paid the preview");
        assertEq(reenterer.hookCalls(), 1, "the payout fired the receiver hook once");
        _assertEveryReentryHitTheLock(0, 5);
        assertEq(reenterer.observedAllowance(), held - shares, "the redeem charged the allowance before the exit");
        assertEq(reenterer.observedPositionShares(), held - shares, "the position was debited before the payout");
        assertEq(reenterer.observedBalance(), held - shares, "and the satellite balance agreed with it");
        assertEq(supply.allowance(alice, address(reenterer)), held - shares, "charged exactly the shares");
        assertEq(supply.balanceOf(alice), held - shares, "only the one exit left the owner's position");
        assertEq(hook.balanceOf(address(reenterer)), preview, "only the one payout reached the receiver");
    }

    function test_unlendSharesFrom_receiverHookCannotExitAsTheOwnerWhileItIsTheActor() public {
        uint256 shares = held / 3;
        uint256 preview = supply.previewRedeem(shares);

        vm.prank(alice);
        supply.redeem(shares, address(reenterer), alice);

        assertEq(reenterer.hookCalls(), 1, "the payout fired the receiver hook once");
        _assertEveryReentryHitTheLock(1, 2);
        _assertEveryReentryHitTheLock(3, 5);
        assertEq(reenterer.observedPositionShares(), held - shares, "the position was debited before the payout");
        assertEq(reenterer.observedBalance(), held - shares, "and the satellite balance agreed with it");
        assertEq(supply.balanceOf(alice), held - shares, "only the one exit left the owner's position");
        assertEq(hook.balanceOf(address(reenterer)), preview, "only the one payout reached the receiver");
    }

    function test_unlendAssetsFrom_receiverHookCannotExitAsTheOwnerWhileItIsTheActor() public {
        uint256 assets = ASSETS / 3;
        uint256 preview = supply.previewWithdraw(assets);

        vm.prank(alice);
        supply.withdraw(assets, address(reenterer), alice);

        assertEq(reenterer.hookCalls(), 1, "the payout fired the receiver hook once");
        _assertEveryReentryHitTheLock(1, 2);
        _assertEveryReentryHitTheLock(3, 5);
        assertEq(reenterer.observedPositionShares(), held - preview, "the position was debited before the payout");
        assertEq(reenterer.observedBalance(), held - preview, "and the satellite balance agreed with it");
        assertEq(supply.balanceOf(alice), held - preview, "only the one exit left the owner's position");
        assertEq(hook.balanceOf(address(reenterer)), assets, "only the one payout reached the receiver");
    }

    function _assertEveryReentryHitTheLock(uint256 from, uint256 to) internal view {
        bytes memory lock =
            abi.encodeWithSelector(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        for (uint256 i = from; i < to; ++i) {
            (bool succeeded, bytes memory revertData) = reenterer.attempt(i);
            assertFalse(succeeded, string.concat("re-entry ", vm.toString(i), " went through"));
            assertEq(revertData, lock, string.concat("re-entry ", vm.toString(i), " was refused by the pair's lock"));
        }
    }

    function _accrueUnsettledOnTheHookSide() internal {
        hookPair.updateState();
        (uint256 r0, uint256 r1) = hookPair.getReserves();
        int24 currentTick = hookPair.calcTickAtPrice(
            (r1 * WAD) / r0, hookPair.getInterestMultiplier0(), hookPair.previewYieldAccumulator(true), true
        );
        plain.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        plain.approve(address(hookPair), type(uint256).max);
        hookPair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 50_000e18,
                    liquidationTick: currentTick + hookPair.getTickBuffer() + 4,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        hookPair.updateState();
        vm.warp(vm.getBlockTimestamp() + 7 days);
    }
}
