// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairHeldPotNewCollectorTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint64 internal constant FEE_BIT = 0x400000;

    address internal next = address(0xC011EC7);

    IUniPoolPair internal views;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _swapToken1Out(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _earnFeesOnBothSides() internal returns (uint256 pot0_, uint256 pot1_) {
        _swapToken0Out(20_000e18);
        _swapToken1Out(40_000e18);
        (pot0_, pot1_) = _pots();
        assertGt(pot0_, 0, "no token0 fee is pending");
        assertGt(pot1_, 0, "no token1 fee is pending");
    }

    function _pots() internal view returns (uint256 pot0_, uint256 pot1_) {
        pot0_ = views.getRealizedFeeReserve(true);
        pot1_ = views.getRealizedFeeReserve(false);
    }

    function _blockTheCollector() internal {
        vm.mockCallRevert(
            address(token1), abi.encodeWithSelector(IERC20.transfer.selector, feeCollector), bytes("BLOCKLISTED")
        );
    }

    function _burnOnePercent() internal returns (uint128 amount0_, uint128 amount1_) {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;
        vm.prank(lp);
        (amount0_, amount1_) = pair.burn(lpAmount, lp);
    }

    function _mintProportional() internal {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint128 amount0 = 10_000e18;
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        token0.mint(maker, amount0);
        token1.mint(maker, amount1);
        vm.startPrank(maker);
        token0.approve(address(pair), amount0);
        token1.approve(address(pair), amount1);
        pair.mint(amount0, amount1, maker, "");
        vm.stopPrank();
    }

    function test_setFeeCollector_aPotHeldForACollectorThatCannotReceiveIsPaidToTheNewOne() public {
        _earnFeesOnBothSides();
        uint256 old0 = token0.balanceOf(feeCollector);
        uint256 old1 = token1.balanceOf(feeCollector);
        _blockTheCollector();

        vm.expectRevert(bytes("BLOCKLISTED"));
        pair.distributeProtocolFees();
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;
        vm.prank(lp);
        vm.expectRevert(bytes("BLOCKLISTED"));
        pair.burn(lpAmount, lp);

        factory.pause(FEE_BIT, _pairs());
        (uint128 burned0, uint128 burned1) = _burnOnePercent();
        assertGt(burned0, 0, "the burn pays token0 again");
        assertGt(burned1, 0, "the burn pays token1 again");
        assertEq(token0.balanceOf(feeCollector), old0, "the pause pays the old collector no token0");

        factory.setFeeCollector(next, _pairs());
        factory.unpause(FEE_BIT, _pairs());
        (uint256 held0, uint256 held1) = _pots();
        assertGt(held0, 0, "the token0 pot was held");
        assertGt(held1, 0, "the token1 pot was held");

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.ProtocolFeesDistributed(next, uint128(held0), uint128(held1), 0, 0);
        pair.distributeProtocolFees();

        assertEq(token0.balanceOf(next), held0, "the new collector gets the whole token0 pot");
        assertEq(token1.balanceOf(next), held1, "the new collector gets the whole token1 pot");
        assertEq(token0.balanceOf(feeCollector), old0, "the old collector gets no token0");
        assertEq(token1.balanceOf(feeCollector), old1, "the old collector gets no token1");
        (uint256 left0, uint256 left1) = _pots();
        (uint256 gross0, uint256 gross1) = views.getAccumulatedProtocolFees();
        assertEq(left0 + left1, 0, "the realized pots read zero");
        assertEq(gross0 + gross1, 0, "the accumulated pots read zero");
    }

    function test_setFeeCollector_rotatedUnderTheFeePauseThePotStaysInThePairUntilTheUnpause() public {
        (uint256 pot0, uint256 pot1) = _earnFeesOnBothSides();
        uint256 pairBalance0 = token0.balanceOf(address(pair));
        uint256 pairBalance1 = token1.balanceOf(address(pair));
        factory.pause(FEE_BIT, _pairs());

        factory.setFeeCollector(next, _pairs());

        assertEq(views.getFeeCollector(), next, "the collector is rotated under the pause");
        assertEq(token0.balanceOf(address(pair)), pairBalance0, "the rotation moves no token0");
        assertEq(token1.balanceOf(address(pair)), pairBalance1, "the rotation moves no token1");
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES
            )
        );
        pair.distributeProtocolFees();
        _mintProportional();
        _burnOnePercent();
        (uint256 held0, uint256 held1) = _pots();
        assertGe(held0, pot0, "a mint and a burn leave the token0 pot");
        assertGe(held1, pot1, "a mint and a burn leave the token1 pot");
        assertEq(token0.balanceOf(next) + token1.balanceOf(next), 0, "nothing is paid while the bit is set");

        factory.unpause(FEE_BIT, _pairs());
        pair.distributeProtocolFees();

        assertEq(token0.balanceOf(next), held0, "the unpause frees the token0 pot for the new collector");
        assertEq(token1.balanceOf(next), held1, "the unpause frees the token1 pot for the new collector");
        assertEq(token0.balanceOf(feeCollector) + token1.balanceOf(feeCollector), 0, "the old collector gets nothing");
    }

    function test_setFeeCollector_afterTheRotationAMintPaysTheNewCollector() public {
        _earnFeesOnBothSides();
        _blockTheCollector();
        factory.pause(FEE_BIT, _pairs());
        factory.setFeeCollector(next, _pairs());
        factory.unpause(FEE_BIT, _pairs());
        pair.distributeProtocolFees();
        uint256 paid0 = token0.balanceOf(next);
        uint256 paid1 = token1.balanceOf(next);

        (uint256 more0, uint256 more1) = _earnFeesOnBothSides();
        _mintProportional();

        assertEq(token0.balanceOf(next), paid0 + more0, "the mint pays the new token0 fees to the new collector");
        assertEq(token1.balanceOf(next), paid1 + more1, "the mint pays the new token1 fees to the new collector");
        assertEq(token0.balanceOf(feeCollector) + token1.balanceOf(feeCollector), 0, "the old collector gets nothing");
    }
}
