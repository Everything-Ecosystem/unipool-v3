// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairSupplyAmountGuardsTest is UniPoolPairFillFixture {
    uint128 internal constant WHALE = 10_000e18;
    uint128 internal constant SMALL = 1000e18 + 7;
    uint128 internal constant LOAN = 90_000e18;

    address internal alice = address(0xA71CE);
    address internal bob = address(0xB0BB);
    address internal stranger = address(0x57A6);

    IUniPoolPair internal views;
    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        (address s0, address s1) = views.getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        supply1 = UniPoolSupplyToken(s1);
        _fund(alice);
        _fund(bob);
        _lend(alice, true, WHALE);
        _lend(alice, false, WHALE);
        _lend(bob, true, SMALL);
        _lend(bob, false, SMALL);
        _openToken0Loan();
        _openToken1Loan(borrower, LOAN, 4);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    function test_lendShares_zeroSharesRevertsInvalidAmount() public {
        _assertLendSharesRefusesZero(true);
        _assertLendSharesRefusesZero(false);
    }

    function test_supplyTokenMint_zeroSharesRevertsInvalidAmount() public {
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply0.mint(0, bob);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply1.mint(0, bob);
    }

    function test_unlendShares_zeroSharesRevertsInvalidAmount() public {
        _assertUnlendSharesRefusesZero(true);
        _assertUnlendSharesRefusesZero(false);
    }

    function test_supplyTokenRedeem_zeroSharesRevertsInvalidAmount() public {
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply0.redeem(0, bob, bob);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply1.redeem(0, bob, bob);
    }

    function test_unlendShares_onePastThePositionRevertsInvalidAmount() public {
        _assertUnlendSharesStopsAtThePosition(true);
        _assertUnlendSharesStopsAtThePosition(false);
    }

    function test_unlendShares_withoutAPositionRevertsInvalidAmount() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendShares(true, 1, address(0));

        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendShares(false, 1, address(0));
    }

    function test_supplyTokenRedeem_onePastThePositionRevertsInvalidAmount() public {
        _assertRedeemStopsAtThePosition(true);
        _assertRedeemStopsAtThePosition(false);
    }

    function test_unlendAssets_zeroAssetsRevertsInvalidAmount() public {
        _assertUnlendAssetsRefusesZero(true);
        _assertUnlendAssetsRefusesZero(false);
    }

    function test_supplyTokenWithdraw_zeroAssetsRevertsInvalidAmount() public {
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply0.withdraw(0, bob, bob);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply1.withdraw(0, bob, bob);
    }

    function test_unlendAssets_onePastThePositionValueRevertsInvalidAmount() public {
        _assertUnlendAssetsStopsAtThePositionValue(true);
        _assertUnlendAssetsStopsAtThePositionValue(false);
    }

    function test_unlendAssets_withoutAPositionRevertsInvalidAmount() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendAssets(true, 1, address(0));

        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendAssets(false, 1, address(0));
    }

    function test_supplyTokenWithdraw_onePastThePositionValueRevertsInvalidAmount() public {
        _assertWithdrawStopsAtThePositionValue(true);
        _assertWithdrawStopsAtThePositionValue(false);
    }

    function _assertLendSharesRefusesZero(bool isToken0) internal {
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.lendShares(isToken0, 0, address(0));

        (, uint128 sharesBefore,) = views.getSupplyPosition(bob, isToken0);
        vm.prank(bob);
        pair.lendShares(isToken0, 1, address(0));
        (, uint128 sharesAfter,) = views.getSupplyPosition(bob, isToken0);
        assertEq(sharesAfter - sharesBefore, 1, "one share is admitted");
    }

    function _assertUnlendSharesRefusesZero(bool isToken0) internal {
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendShares(isToken0, 0, address(0));

        (, uint128 sharesBefore,) = views.getSupplyPosition(bob, isToken0);
        vm.prank(bob);
        pair.unlendShares(isToken0, 1, address(0));
        (, uint128 sharesAfter,) = views.getSupplyPosition(bob, isToken0);
        assertEq(sharesBefore - sharesAfter, 1, "one share is redeemed");
    }

    function _assertUnlendAssetsRefusesZero(bool isToken0) internal {
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendAssets(isToken0, 0, address(0));

        uint256 balanceBefore = _token(isToken0).balanceOf(bob);
        vm.prank(bob);
        pair.unlendAssets(isToken0, 1, address(0));
        assertEq(_token(isToken0).balanceOf(bob) - balanceBefore, 1, "one unit is withdrawn");
    }

    function _assertUnlendSharesStopsAtThePosition(bool isToken0) internal {
        uint128 shares = _sharesOfTheSmallerSupplier(isToken0);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendShares(isToken0, shares + 1, address(0));

        vm.prank(bob);
        pair.unlendShares(isToken0, shares, address(0));
        (, uint128 sharesAfter,) = views.getSupplyPosition(bob, isToken0);
        assertEq(sharesAfter, 0, "the whole position is redeemed");
    }

    function _assertRedeemStopsAtThePosition(bool isToken0) internal {
        uint128 shares = _sharesOfTheSmallerSupplier(isToken0);
        UniPoolSupplyToken supply = isToken0 ? supply0 : supply1;

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply.redeem(uint256(shares) + 1, bob, bob);

        vm.prank(bob);
        supply.redeem(shares, bob, bob);
        assertEq(supply.balanceOf(bob), 0, "the whole position is redeemed");
    }

    function _assertUnlendAssetsStopsAtThePositionValue(bool isToken0) internal {
        uint256 value = _valueOfTheSmallerSupplier(isToken0);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.unlendAssets(isToken0, uint128(value + 1), address(0));

        uint256 balanceBefore = _token(isToken0).balanceOf(bob);
        vm.prank(bob);
        pair.unlendAssets(isToken0, uint128(value), address(0));
        assertEq(_token(isToken0).balanceOf(bob) - balanceBefore, value, "the whole position value is withdrawn");
    }

    function _assertWithdrawStopsAtThePositionValue(bool isToken0) internal {
        uint256 value = _valueOfTheSmallerSupplier(isToken0);
        UniPoolSupplyToken supply = isToken0 ? supply0 : supply1;

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply.withdraw(value + 1, bob, bob);

        uint256 balanceBefore = _token(isToken0).balanceOf(bob);
        vm.prank(bob);
        supply.withdraw(value, bob, bob);
        assertEq(_token(isToken0).balanceOf(bob) - balanceBefore, value, "the whole position value is withdrawn");
    }

    function _sharesOfTheSmallerSupplier(bool isToken0) internal view returns (uint128 shares_) {
        (, shares_,) = views.getSupplyPosition(bob, isToken0);
        (, uint128 whaleShares,) = views.getSupplyPosition(alice, isToken0);
        assertGt(shares_, 0, "arrangement: the smaller supplier holds no position");
        assertGt(whaleShares, shares_, "arrangement: the side holds no more than the smaller position");
    }

    function _valueOfTheSmallerSupplier(bool isToken0) internal view returns (uint256 value_) {
        uint128 raw;
        (raw,, value_) = views.getSupplyPosition(bob, isToken0);
        (,, uint256 whaleValue) = views.getSupplyPosition(alice, isToken0);
        assertGt(value_, raw, "arrangement: the supply index never grew");
        assertGt(whaleValue, value_, "arrangement: the side holds no more than the smaller position");
    }

    function _token(bool isToken0) internal view returns (MockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _fund(address who) internal {
        token0.mint(who, 1_000_000e18);
        token1.mint(who, 1_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _lend(address who, bool isToken0, uint128 assets) internal {
        vm.prank(who);
        pair.lendAssets(isToken0, assets, address(0));
    }

    function _openToken0Loan() internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 liqTick = views.calcTickAtPrice(
            (r1 * WAD) / r0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        ) + views.getTickBuffer() + 4;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: LOAN, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }
}
