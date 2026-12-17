// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { SwapCapture, UniPoolPairSwapFeeFixture } from "./UniPoolPairSwapFeeFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairSwapFeeEventExactTest is UniPoolPairSwapFeeFixture {
    uint24 internal constant MAKER_SHARE_LENT = 100_000;
    uint24 internal constant MAKER_SHARE_NON_LENT = 900_000;

    struct Expected {
        uint24 rate;
        uint128 quotedOut;
        uint256 quotedResidualNetIn;
        int24 tick;
        uint256 recipientBefore;
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        factory.setDynamicFee(140_000, 23e14, _pairList());
    }

    function _tokenOut(bool isToken0Out) internal view returns (MockERC20 token_) {
        token_ = isToken0Out ? token0 : token1;
    }

    function _swapPartlyFillingOneWall(bool isToken0Out, uint128 amountIn) internal {
        Expected memory e;
        e.tick = isToken0Out ? _spotTick() : _spotTick() + 1;
        _placeWall(isToken0Out, isToken0Out ? 1_500_000e18 : 750_000e18, e.tick, false);
        e.rate = _preStateRate(isToken0Out, amountIn);
        (e.quotedOut,, e.quotedResidualNetIn,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, amountIn);
        e.recipientBefore = _tokenOut(isToken0Out).balanceOf(recipient);
        Ledger memory inBefore = _ledger(!isToken0Out);
        Ledger memory outBefore = _ledger(isToken0Out);

        SwapCapture memory c = _swapCaptured(isToken0Out, amountIn, recipient);

        _assertHeader(c, e, isToken0Out, amountIn);
        _assertFees(c, e);
        _assertRoute(c, inBefore, outBefore, isToken0Out);
        _assertPartialWallFill(c, e, isToken0Out);
    }

    function _assertHeader(SwapCapture memory c, Expected memory e, bool isToken0Out, uint128 amountIn) internal view {
        assertEq(c.swaps, 1, "one Swap");
        assertEq(c.sender, taker, "sender topic is the caller");
        assertEq(c.to, recipient, "to topic is the recipient");
        assertTrue(c.to != c.sender, "sender and recipient differ");
        assertEq(c.flow.isToken0Out, isToken0Out, "direction");
        assertEq(c.flow.amountIn, amountIn, "gross input");
        assertEq(
            c.flow.amountOut,
            _tokenOut(isToken0Out).balanceOf(recipient) - e.recipientBefore,
            "amountOut is what the recipient received"
        );
        assertEq(c.flow.amountOut, e.quotedOut, "amountOut is the same-state quote");
    }

    function _assertFees(SwapCapture memory c, Expected memory e) internal view {
        (uint24 lpPips, uint24 protocolPips,) = IUniPoolPair(address(pair)).getFeesPips();
        assertGt(e.rate, uint256(lpPips) + protocolPips, "the dynamic LP rate is above its mid");
        assertLe(e.rate, 140_000 + uint256(protocolPips), "the dynamic LP rate is within its out bound");
        _assertExactFeeSplit(c, e.rate, "partly filled wall");
        assertEq(c.fills, 1, "one wall fill");
        assertGt(c.makerFee, 0, "the maker earns its share");
        assertEq(
            c.makerFee,
            c.makerOutput * lpPips / PIPS * MAKER_SHARE_NON_LENT / PIPS,
            "maker fee: the non-lent share of the mid-rate LP fee on its output, floored twice"
        );
        assertGt(c.flow.lpFee, 0, "the LPs keep the rest");
    }

    function _assertRoute(SwapCapture memory c, Ledger memory inBefore, Ledger memory outBefore, bool isToken0Out)
        internal
        view
    {
        Ledger memory inAfter = _ledger(!isToken0Out);
        Ledger memory outAfter = _ledger(isToken0Out);
        assertGt(c.flow.residualNetIn, 0, "the curve walks to the wall first");
        assertEq(
            uint256(inAfter.pricingReserve) - inBefore.pricingReserve - c.flow.residualNetIn,
            c.flow.lpFee,
            "lpFee is the in-reserve growth less the residual"
        );
        assertEq(
            uint256(outBefore.pricingReserve) - outAfter.pricingReserve,
            c.flow.residualOut,
            "residualOut is the out-reserve drop"
        );
        assertEq(c.flow.wallOut, c.filledInput, "wallOut is the filled maker input");
        assertEq(c.flow.wallOut + c.flow.residualOut, c.flow.amountOut, "the route splits the output");
        assertEq(
            uint256(inAfter.protocolFeesAccumulated) - inBefore.protocolFeesAccumulated,
            c.flow.protocolFee,
            "the protocol fee accrues to the in-side pot"
        );
    }

    function _assertPartialWallFill(SwapCapture memory c, Expected memory e, bool isToken0Out) internal view {
        assertEq(c.flow.residualNetIn, e.quotedResidualNetIn, "residualNetIn is the same-state quote's");
        uint256 b = TickMath._calcPriceAtTick(e.tick, tickGrid);
        uint256 net = uint256(c.flow.amountIn) * (PIPS - e.rate) / PIPS;
        uint256 wallFlow = net - c.flow.residualNetIn;
        assertLe(
            Sweep._outToInCeil(isToken0Out, c.filledInput, b, 1, 1),
            wallFlow,
            "the wall's flow pays for what it filled at B"
        );
        assertLt(
            wallFlow,
            Sweep._outToInCeil(isToken0Out, c.filledInput + 1, b, 1, 1),
            "the wall took the whole rest of the net budget, floored at B"
        );
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(e.tick, isToken0Out);
        assertGt(bucket.remainingFactor, 0, "the wall still rests");
        assertLt(bucket.remainingFactor, RAY, "the wall is partly filled");
    }

    function test_swap_partlyFilledWallToken0Out_emitsTheExactFeeSplitAndRoute() public {
        _swapPartlyFillingOneWall(true, 400_000e18 + 12_345);
    }

    function test_swap_partlyFilledWallToken1Out_emitsTheExactFeeSplitAndRoute() public {
        _swapPartlyFillingOneWall(false, 400_000e18 + 12_345);
    }
}
