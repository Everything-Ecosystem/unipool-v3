// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolQuoterPendingLiquidationTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    UniPoolQuoter internal quoter;

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(address(this), address(factory));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount,
                liquidationTick: currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset,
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
        (uint256 stored0, uint256 stored1) = IUniPoolPair(address(pair)).getReserves();
        (uint128 preview0, uint128 preview1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        assertTrue(uint256(preview0) != stored0 || uint256(preview1) != stored1);
    }

    function _recomputedD(CryptoSwapMath.CurveState memory curve) internal pure returns (uint256) {
        uint256 value0 = uint256(curve.reserve0) * curve.precision0;
        uint256 value1 = (uint256(curve.reserve1) * curve.precision1).fullMulDiv(curve.priceScale, WAD);
        return CryptoSwapMath._getD(curve.ann, curve.gamma, value0, value1);
    }

    function test_getSwapInfo_dSolvedForPreviewReserves() public {
        _makeLiquidationPending();

        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token1));

        assertEq(info.curve.d, _recomputedD(info.curve));
    }

    function test_getAmountOut_matchesCommittedLiquidationQuote() public {
        _makeLiquidationPending();

        uint128 quoteBefore = quoter.getAmountOut(address(pair), address(token1), 1000e18);
        pair.liquidate(100);
        uint128 quoteAfter = quoter.getAmountOut(address(pair), address(token1), 1000e18);

        assertEq(quoteBefore, quoteAfter);
    }

    function test_getAmountIn_matchesCommittedLiquidationQuote() public {
        _makeLiquidationPending();

        uint128 quoteBefore = quoter.getAmountIn(address(pair), address(token1), 1000e18);
        pair.liquidate(100);
        uint128 quoteAfter = quoter.getAmountIn(address(pair), address(token1), 1000e18);

        assertEq(quoteBefore, quoteAfter);
    }

    function test_getAmountsOut_pricesEachHopAsTheSingleHopQuoteWhileALiquidationIsPending() public {
        _makeLiquidationPending();
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(token1), address(pair), address(token0));

        assertEq(quoter.getAmountsOut(1000e18, path)[1], quoter.getAmountOut(address(pair), address(token1), 1000e18));
        assertEq(quoter.getAmountsIn(1000e18, path)[0], quoter.getAmountIn(address(pair), address(token1), 1000e18));
    }

    function test_getSwapInfo_keepsCachedDWithoutPendingLiquidation() public view {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token1));
        (,,, uint256 cachedD,,) = IUniPoolPair(address(pair)).getCurveParams();

        assertEq(info.curve.d, cachedD);
    }
}
