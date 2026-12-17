// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolSupplyTokenQuoteFallbackTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    error QuoteUnavailable();

    uint256 internal constant ASSETS = 10_000e18;

    address internal alice = address(0xA71CE);

    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public override {
        super.setUp();
        (address s0, address s1) = IUniPoolPair(address(pair)).getSupplyTokens();
        (supply0, supply1) = (UniPoolSupplyToken(s0), UniPoolSupplyToken(s1));
        _deposit(true, ASSETS);
        _deposit(false, ASSETS);
        _borrow(true, 100_000e18);
        _borrow(false, 50_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 7 days);
    }

    function test_maxViews_eachReadsZeroWhenOnlyItsOwnQuoteReverts() public {
        _assertEachQuoteFallsBackAlone(true);
        _assertEachQuoteFallsBackAlone(false);
    }

    function test_maxViews_readZeroWhenThePairCannotQuoteAtAll() public {
        _assertQuotesOpen(supply0);
        _assertQuotesOpen(supply1);
        vm.mockCallRevert(address(pair), abi.encodeWithSelector(IUniPoolPairViews.getMaxLendAssets.selector), "");
        vm.mockCallRevert(
            address(pair),
            abi.encodeWithSelector(IUniPoolPairViews.getMaxUnlendAssets.selector),
            abi.encodeWithSelector(QuoteUnavailable.selector)
        );
        vm.mockCallRevert(
            address(pair),
            abi.encodeWithSelector(IUniPoolPairViews.getMaxUnlendShares.selector),
            abi.encodeWithSignature("Panic(uint256)", 0x11)
        );

        _assertQuotesZero(supply0);
        _assertQuotesZero(supply1);
    }

    function test_convertToShares_isThePreviewDepositFlooredAtTheGrownIndex() public view {
        _assertConvertToSharesFloors(supply0, true);
        _assertConvertToSharesFloors(supply1, false);
    }

    function _assertEachQuoteFallsBackAlone(bool isToken0) internal {
        UniPoolSupplyToken supply = isToken0 ? supply0 : supply1;
        _assertQuotesOpen(supply);
        uint256 withdrawQuote = supply.maxWithdraw(alice);
        uint256 redeemQuote = supply.maxRedeem(alice);
        uint256 depositQuote = supply.maxDeposit(alice);
        uint256 mintQuote = supply.maxMint(alice);

        vm.mockCallRevert(
            address(pair),
            abi.encodeCall(IUniPoolPairViews.getMaxLendAssets, (isToken0)),
            abi.encodeWithSelector(QuoteUnavailable.selector)
        );
        assertEq(supply.maxDeposit(alice), 0, "maxDeposit reads zero");
        assertEq(supply.maxMint(alice), 0, "maxMint reads zero");
        assertEq(supply.maxWithdraw(alice), withdrawQuote, "maxWithdraw keeps its own quote");
        assertEq(supply.maxRedeem(alice), redeemQuote, "maxRedeem keeps its own quote");
        vm.clearMockedCalls();

        vm.mockCallRevert(
            address(pair),
            abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (alice, isToken0)),
            abi.encodeWithSelector(QuoteUnavailable.selector)
        );
        assertEq(supply.maxWithdraw(alice), 0, "maxWithdraw reads zero");
        assertEq(supply.maxDeposit(alice), depositQuote, "maxDeposit keeps its own quote");
        assertEq(supply.maxMint(alice), mintQuote, "maxMint keeps its own quote");
        assertEq(supply.maxRedeem(alice), redeemQuote, "maxRedeem keeps its own quote");
        vm.clearMockedCalls();

        vm.mockCallRevert(
            address(pair),
            abi.encodeCall(IUniPoolPairViews.getMaxUnlendShares, (alice, isToken0)),
            abi.encodeWithSelector(QuoteUnavailable.selector)
        );
        assertEq(supply.maxRedeem(alice), 0, "maxRedeem reads zero");
        assertEq(supply.maxDeposit(alice), depositQuote, "maxDeposit keeps its own quote");
        assertEq(supply.maxMint(alice), mintQuote, "maxMint keeps its own quote");
        assertEq(supply.maxWithdraw(alice), withdrawQuote, "maxWithdraw keeps its own quote");
        vm.clearMockedCalls();
    }

    function _assertQuotesOpen(UniPoolSupplyToken supply) internal view {
        assertGt(supply.maxDeposit(alice), 0, "maxDeposit is open before the quote fails");
        assertGt(supply.maxMint(alice), 0, "maxMint is open before the quote fails");
        assertGt(supply.maxWithdraw(alice), 0, "maxWithdraw is open before the quote fails");
        assertGt(supply.maxRedeem(alice), 0, "maxRedeem is open before the quote fails");
    }

    function _assertQuotesZero(UniPoolSupplyToken supply) internal view {
        assertEq(supply.maxDeposit(alice), 0, "maxDeposit");
        assertEq(supply.maxMint(alice), 0, "maxMint");
        assertEq(supply.maxWithdraw(alice), 0, "maxWithdraw");
        assertEq(supply.maxRedeem(alice), 0, "maxRedeem");
    }

    function _assertConvertToSharesFloors(UniPoolSupplyToken supply, bool isToken0) internal view {
        uint256 index = IUniPoolPair(address(pair)).previewYieldAccumulator(!isToken0);
        assertGt(index, RAY, "the side's index grew");
        uint256[5] memory amounts = [uint256(1), 2, 1e18 + 1, 12_345e18 + 7, 987_654_321e18 + 3];
        for (uint256 i; i < amounts.length; ++i) {
            uint256 assets = amounts[i];
            uint256 shares = supply.convertToShares(assets);
            assertEq(shares, assets.fullMulDiv(RAY, index), "assets * RAY / index, floored");
            assertEq(shares, supply.previewDeposit(assets), "the deposit preview");
            assertLe(supply.convertToAssets(shares), assets, "the shares are worth no more than the assets");
            assertGe(supply.convertToAssets(shares + 1), assets, "one share more is worth at least the assets");
            assertLe(supply.convertToShares(supply.convertToAssets(shares)), shares, "the round trip never grows");
        }
        assertEq(supply.convertToShares(1), 0, "one raw unit is worth no share at a grown index");
    }

    function _deposit(bool isToken0, uint256 assets) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        UniPoolSupplyToken supply = isToken0 ? supply0 : supply1;
        token.mint(alice, assets);
        vm.startPrank(alice);
        token.approve(address(supply), type(uint256).max);
        supply.deposit(assets, alice);
        vm.stopPrank();
    }

    function _borrow(bool isToken0, uint128 amount) internal {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 multiplier = isToken0 ? p.getInterestMultiplier0() : p.getInterestMultiplier1();
        int24 tick = p.calcTickAtPrice(price, multiplier, p.previewYieldAccumulator(isToken0), true);
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        p.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick + p.getTickBuffer() + 4, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }
}
