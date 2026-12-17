// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairResidualPriceabilityFallingTest is UniPoolPairFillFixture {
    uint128 internal constant EXTREME_IN = 37_500e18;
    uint128 internal constant NORMAL_IN = 1000e18;

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (1000e18, 1000e18);
    }

    function setUp() public override {
        super.setUp();
        token1.mint(taker, 10_000_000e18);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _params(uint128 amountIn) internal view returns (SwapParams memory params_) {
        params_ = SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" });
    }

    function _disableSpreadGuard() internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = _view();
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
    }

    function _committedGetDOk() internal view returns (bool ok_) {
        (uint256 r0, uint256 r1) = _view().getReserves();
        (uint256 ann, uint256 gamma, uint256 ps,,,) = _view().getCurveParams();
        (, ok_) = CryptoSwapMath._tryGetD(ann, gamma, r0, (r1 * ps) / WAD);
    }

    function test_swap_extremeResidualCannotCommitUnpriceableState_token0Out() public {
        assertLt(_view().getSwapPriceToleranceBps(), type(uint16).max, "setup: the spread guard is on for this case");
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(_params(EXTREME_IN));
    }

    function test_swap_extremeResidualRevertsEvenWithGuardDisabled_token0Out() public {
        _disableSpreadGuard();
        uint256 free = _view().getFreeReserve(true);
        assertLt(pair.pureCurveOut(true, EXTREME_IN), free, "the residual clears the free-reserve gate");

        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(_params(EXTREME_IN));
        assertTrue(_committedGetDOk(), "the refused swap left the committed curve priceable");
    }

    function test_quoteAmountOut_extremeResidualRevertsWithSwapParity_token0Out() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _view().quoteAmountOut(true, EXTREME_IN);

        _disableSpreadGuard();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _view().quoteAmountOut(true, EXTREME_IN);
    }

    function test_swap_normalResidualSwapSucceedsAndStaysPriceable_token0Out() public {
        _disableSpreadGuard();
        (,,, uint256 invBefore,,) = _view().getCurveParams();
        (uint128 quoted,,,) = _view().quoteAmountOut(true, NORMAL_IN);

        uint256 before = token0.balanceOf(taker);
        vm.prank(taker);
        pair.swap(_params(NORMAL_IN));

        assertEq(token0.balanceOf(taker) - before, quoted, "the normal swap delivers its quote");
        assertTrue(_committedGetDOk(), "normal swap must leave a priceable state");
        (,,, uint256 invAfter,,) = _view().getCurveParams();
        assertGt(invAfter, invBefore, "normal swap must advance the invariant (no stale D)");
    }
}
