// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { IMintableToken } from "../utils/MatrixReach.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { SwapCapture, UniPoolPairSwapFeeFixture } from "./UniPoolPairSwapFeeFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairSwapFeeSplitFloorsTest is UniPoolPairSwapFeeFixture {
    struct Venue {
        UniPoolPairFillHarness pair;
        address token0;
        address token1;
    }

    function _eighteenDecimals() internal view returns (Venue memory v_) {
        v_ = Venue({ pair: pair, token0: address(token0), token1: address(token1) });
    }

    function _sixDecimals() internal returns (Venue memory v_) {
        MockERC20Flex a = new MockERC20Flex("Six A", "SIXA", 6);
        MockERC20Flex b = new MockERC20Flex("Six B", "SIXB", 6);
        (MockERC20Flex t0, MockERC20Flex t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(owner, 2_000_000e6);
        t1.mint(owner, 1_000_000e6);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(t0), address(t1), _tier(), 2_000_000e6, 1_000_000e6, lp);
        v_ = Venue({ pair: UniPoolPairFillHarness(address(p)), token0: address(t0), token1: address(t1) });
    }

    function _side(Venue memory v, bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? v.pair.ledger0() : v.pair.ledger1();
    }

    function _swapOn(Venue memory v, bool isToken0Out, uint128 amountIn) internal returns (SwapFlowData memory d_) {
        IMintableToken tin = IMintableToken(isToken0Out ? v.token1 : v.token0);
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(v.pair), type(uint256).max);
        vm.recordLogs();
        v.pair
            .swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
            );
        vm.stopPrank();
        SwapCapture memory c = _decodeSwap(vm.getRecordedLogs(), address(v.pair));
        assertEq(c.swaps, 1, "one Swap");
        assertEq(c.fills, 0, "wall-free");
        d_ = c.flow;
    }

    function _assertFlooredSplit(Venue memory v, bool isToken0Out, uint128 amountIn)
        internal
        returns (SwapFlowData memory d_)
    {
        Ledger memory inBefore = _side(v, !isToken0Out);
        Ledger memory outBefore = _side(v, isToken0Out);
        d_ = _swapOn(v, isToken0Out, amountIn);
        (uint24 lpPips, uint24 protocolPips,) = IUniPoolPair(address(v.pair)).getFeesPips();
        uint256 a = amountIn;
        uint256 total = uint256(lpPips) + protocolPips;
        assertGt((a * protocolPips) % PIPS, 0, "the protocol-fee division leaves a remainder");
        assertGt((a * (PIPS - total)) % PIPS, 0, "the net-budget division leaves a remainder");
        assertEq(d_.totalSwapFeePips, total, "static rate");
        assertEq(d_.protocolFee, a * protocolPips / PIPS, "protocol fee floored");
        assertEq(d_.residualNetIn, a * (PIPS - total) / PIPS, "wall-free: the whole floored net budget is the residual");
        assertEq(uint256(d_.lpFee) + d_.protocolFee + d_.residualNetIn, a, "the split conserves the gross input");
        assertGt(uint256(d_.lpFee) * PIPS, a * lpPips, "the floors' remainder lands in the LP fee");
        assertLt(uint256(d_.lpFee) * PIPS, a * lpPips + 2 * PIPS, "by less than one unit per floor");
        assertEq(d_.makerFee, 0, "no maker fee without walls");
        assertEq(d_.wallOut, 0, "no wall output");
        assertEq(d_.residualOut, d_.amountOut, "the whole output is the curve's");
        _assertInSideCredit(inBefore, _side(v, !isToken0Out), d_);
        assertEq(
            uint256(outBefore.pricingReserve) - _side(v, isToken0Out).pricingReserve,
            d_.residualOut,
            "out side drops by the curve output"
        );
    }

    function _assertInSideCredit(Ledger memory inBefore, Ledger memory inAfter, SwapFlowData memory d) internal pure {
        uint256 credit = uint256(d.amountIn) - d.protocolFee;
        assertEq(uint256(inAfter.pricingReserve) - inBefore.pricingReserve, credit, "in side grows by amountIn - fee");
        assertEq(
            _reserveValueRay(inAfter) - _reserveValueRay(inBefore),
            credit * RAY,
            "in-side share mirror credits amountIn - fee"
        );
        assertEq(
            uint256(inAfter.protocolFeesAccumulated) - inBefore.protocolFeesAccumulated,
            d.protocolFee,
            "the floored protocol fee accrues to the pot"
        );
    }

    function _assertGrid(Venue memory v, uint128[2] memory amounts) internal {
        for (uint256 i; i < 2; ++i) {
            for (uint256 dir; dir < 2; ++dir) {
                uint256 root = vm.snapshotState();
                _assertFlooredSplit(v, dir == 0, amounts[i]);
                vm.revertToStateAndDelete(root);
            }
        }
    }

    function test_swap_oddInputEighteenDecimals_floorsTheSplitWithTheRemainderInTheLpFee() public {
        _assertGrid(_eighteenDecimals(), [uint128(1e18 + 7), 7e18 + 999_999]);
    }

    function test_swap_oddInputSixDecimals_floorsTheSplitWithTheRemainderInTheLpFee() public {
        _assertGrid(_sixDecimals(), [uint128(1_000_003), 7_654_321]);
    }

    function test_swap_oneTokenPlusSevenWei_pinsTheSplitToTheWei() public {
        SwapFlowData memory d = _assertFlooredSplit(_eighteenDecimals(), true, 1e18 + 7);
        assertEq(d.protocolFee, 7_500_000_000_000_000, "protocol fee: 0.0075 token, the 0.0525 wei dropped");
        assertEq(d.residualNetIn, 950_000_000_000_000_006, "net: 0.95 token + 6 wei, the 0.65 wei dropped");
        assertEq(d.lpFee, 42_500_000_000_000_001, "LP fee: 0.0425 token + 1 wei, the dropped 0.7025 wei rounded in");
    }

    function test_swap_oneSixDecimalTokenPlusThreeUnits_pinsTheSplitToTheUnit() public {
        SwapFlowData memory d = _assertFlooredSplit(_sixDecimals(), false, 1_000_003);
        assertEq(d.protocolFee, 7500, "protocol fee: 7500.0225 floored");
        assertEq(d.residualNetIn, 950_002, "net: 950002.85 floored");
        assertEq(d.lpFee, 42_501, "LP fee: 42500.1275 plus the dropped 0.8725");
    }
}
