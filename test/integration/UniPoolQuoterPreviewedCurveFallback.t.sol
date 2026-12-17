// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import {
    UniPoolPairReservePokeHarness,
    deployUniPoolPairReservePokeHarness
} from "../harness/UniPoolPairReservePokeHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolQuoterPreviewedCurveFallbackTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DRAIN_DIVISOR = 1e6;
    uint128 internal constant QUOTE_OUT = 1000e18;

    UniPoolQuoter internal quoter;

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(address(this), address(factory));
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairReservePokeHarness()));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _poke() internal view returns (UniPoolPairReservePokeHarness harness_) {
        harness_ = UniPoolPairReservePokeHarness(address(pair));
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        uint256 m0 = _view().getInterestMultiplier0();
        uint256 yieldAcc = _view().previewYieldAccumulator(true);
        int24 currentTick = _view().calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount,
                liquidationTick: currentTick + _view().getTickBuffer() + tickOffset,
                maxCollateralIn: type(uint128).max
            }),
            owner: maker,
            to: maker,
            callbackData: ""
        });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _makeLiquidationPending() internal {
        _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _swapToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
    }

    function test_getSwapInfo_keepsTheCachedDWhenThePreviewedLiquidationLeavesTheRatioDomain() public {
        _makeLiquidationPending();
        (,,, uint256 cachedD,,) = _view().getCurveParams();
        assertTrue(
            quoter.getSwapInfo(address(pair), address(token1)).curve.d != cachedD,
            "a priced preview re-solves D off the cache"
        );

        (uint256 stored0,) = _view().getReserves();
        _poke().pokePricingReserve(true, uint128(stored0 / DRAIN_DIVISOR));
        (uint256 committed0, uint256 committed1) = _view().getReserves();
        (uint128 preview0, uint128 preview1,) = _view().getReservesAndFees();
        assertTrue(preview0 != committed0 || preview1 != committed1, "the pending liquidation moves the preview");
        assertFalse(_previewSolves(preview0, preview1), "the previewed reserves are out of the ratio domain");

        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token1));
        assertEq(info.curve.reserve0, preview0, "the quoter prices the previewed token0 reserve");
        assertEq(info.curve.reserve1, preview1, "the quoter prices the previewed token1 reserve");
        assertEq(info.curve.d, cachedD, "an unsolvable preview keeps the cached D");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        quoter.getAmountIn(address(pair), address(token1), QUOTE_OUT);

        pair.liquidate(type(uint256).max);
        (uint256 after0, uint256 after1) = _view().getReserves();
        assertEq(after0, preview0, "the commit lands on the previewed token0 reserve");
        assertEq(after1, preview1, "the commit lands on the previewed token1 reserve");
        (,,, uint256 cachedAfter,,) = _view().getCurveParams();
        assertEq(cachedAfter, cachedD, "the commit keeps the stale checkpoint too");
        assertEq(quoter.getSwapInfo(address(pair), address(token1)).curve.d, cachedD, "the committed quote agrees");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        quoter.getAmountIn(address(pair), address(token1), QUOTE_OUT);
    }

    function _previewSolves(uint128 preview0, uint128 preview1) internal view returns (bool ok_) {
        (uint256 ann, uint256 gamma, uint256 priceScale,, uint256 precision0, uint256 precision1) =
            _view().getCurveParams();
        uint256 value0 = uint256(preview0) * precision0;
        uint256 value1 = (uint256(preview1) * precision1).fullMulDiv(priceScale, WAD);
        (, ok_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }
}
