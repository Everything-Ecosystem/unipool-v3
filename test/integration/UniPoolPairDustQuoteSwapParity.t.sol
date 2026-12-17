// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { logUniform } from "../utils/PairCreationConfig.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

contract UniPoolPairDustQuoteSwapParityTest is UniPoolPairWallSwapMatrixFixture {
    struct Legs {
        bool ok;
        bytes4 err;
        uint256 out;
        uint256 wallOut;
        uint256 residualNetIn;
        uint256 residualOut;
    }

    struct Tally {
        uint256 agreed;
        uint256 refusedAlike;
        uint256 virtualPriceOnly;
        uint256 wallFills;
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_quoteAmountOut_isTheSwapForADustInput_anyMatrixPairAndRandomBook(uint256 seed, uint256 amountSeed)
        public
    {
        Shape memory s = _seededShape(seed);
        bool isToken0Out = (seed >> 250) & 1 == 1;
        _openShape(s);
        _randomBook(seed, isToken0Out);
        if ((seed >> 200) % 2 == 0) _staleTheBook(isToken0Out);
        pair.stabilize();
        uint128 amountIn = uint128(logUniform(amountSeed, 1, _reserveIn(isToken0Out) / 10_000));
        Tally memory t;
        _assertDustParity(isToken0Out, amountIn, _shapeName(s), t);
    }

    function test_quoteAmountOut_isTheSwapForDustInputsAtTheEdges_freshAndStaleWalls() public {
        Tally memory t;
        for (uint256 dir; dir < 2; ++dir) {
            bool isToken0Out = dir == 0;
            for (uint256 stale; stale < 2; ++stale) {
                uint256 root = vm.snapshotState();
                Shape memory s = Shape({ tier: 10_000, curve: 4, fee: MAKER_FEE, decimals0: 18, decimals1: 18 });
                _openShape(s);
                _walls(4, 1500, isToken0Out, true);
                _liquidityWalls(3, 1500, isToken0Out);
                if (stale == 1) assertTrue(_staleTheBook(isToken0Out), "a curve-only swap leaves the walls stale");
                uint256 edge = _reserveIn(isToken0Out) / 10_000;
                uint128[6] memory amounts = [uint128(1), 2, 3, 1e6, uint128(edge - 1), uint128(edge)];
                for (uint256 k; k < amounts.length; ++k) {
                    _assertDustParity(isToken0Out, amounts[k], _shapeName(s), t);
                }
                vm.revertToStateAndDelete(root);
            }
        }
        emit log_named_uint("agreed", t.agreed);
        emit log_named_uint("refused alike", t.refusedAlike);
        emit log_named_uint("virtual price only", t.virtualPriceOnly);
        emit log_named_uint("wall fills", t.wallFills);
        assertGt(t.agreed, 0, "dust swaps land and match their quotes");
        assertGt(t.wallFills, 0, "a dust swap fills a stale wall");
    }

    function _staleTheBook(bool isToken0Out) internal returns (bool stale_) {
        if (wallTicks.length == 0) return false;
        uint256 nearest = TickMath._calcPriceAtTick(wallTicks[0], grid);
        uint256 reserveIn = _reserveIn(isToken0Out);
        for (uint256 amountIn = reserveIn / 64; amountIn <= reserveIn / 4 && !stale_; amountIn *= 2) {
            uint256 snap = vm.snapshotState();
            _curveOnlySwap(isToken0Out, uint128(amountIn));
            uint256 spot = pair.spotWad();
            stale_ = isToken0Out ? nearest > spot : nearest < spot;
            if (!stale_) vm.revertToState(snap);
        }
    }

    function _curveOnlySwap(bool isToken0Out, uint128 amountIn) internal {
        MockERC20Flex tokenIn = _tokenIn(isToken0Out);
        tokenIn.mint(arb, amountIn);
        vm.startPrank(arb);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: arb, callBackData: "" }), 0
        );
        vm.stopPrank();
    }

    function _quoteLegs(bool isToken0Out, uint128 amountIn) internal view returns (Legs memory legs_) {
        try _p().quoteAmountOut(isToken0Out, amountIn) returns (
            uint128 out, uint256 wallOut, uint256 residualNetIn, uint256 residualOut
        ) {
            (legs_.ok, legs_.out, legs_.wallOut, legs_.residualNetIn, legs_.residualOut) =
            (true, out, wallOut, residualNetIn, residualOut);
        } catch (bytes memory reason) {
            legs_.err = bytes4(reason);
        }
    }

    function _swapLegs(bool isToken0Out, uint128 amountIn) internal returns (Legs memory legs_) {
        (Run memory r, Vm.Log[] memory logs) = _swapRunLogged(isToken0Out, amountIn, 0, false, 0);
        (legs_.ok, legs_.out) = (r.ok, r.out);
        if (!r.ok) {
            legs_.err = bytes4(r.ret);
            return legs_;
        }
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Swap.selector) continue;
            SwapFlowData memory d = abi.decode(logs[i].data, (SwapFlowData));
            (legs_.wallOut, legs_.residualNetIn, legs_.residualOut) = (d.wallOut, d.residualNetIn, d.residualOut);
        }
    }

    function _assertDustParity(bool isToken0Out, uint128 amountIn, string memory shape, Tally memory t) internal {
        string memory what = string.concat(
            shape, isToken0Out ? ", token0 out, " : ", token1 out, ", vm.toString(uint256(amountIn)), " in"
        );
        Legs memory q = _quoteLegs(isToken0Out, amountIn);
        uint256 snap = vm.snapshotState();
        Legs memory x = _swapLegs(isToken0Out, amountIn);
        vm.revertToState(snap);
        if (q.ok && x.ok) {
            assertEq(x.out, q.out, string.concat(what, ": the swap delivers the quote"));
            assertEq(x.wallOut, q.wallOut, string.concat(what, ": the swap fills the walls the quote names"));
            assertEq(x.residualNetIn, q.residualNetIn, string.concat(what, ": the curve takes the quoted net input"));
            assertEq(x.residualOut, q.residualOut, string.concat(what, ": the curve pays the quoted output"));
            ++t.agreed;
            if (x.wallOut != 0) ++t.wallFills;
        } else if (!q.ok && !x.ok) {
            assertEq(q.err, x.err, string.concat(what, ": the quote refuses with the swap's own error"));
            ++t.refusedAlike;
        } else {
            assertTrue(q.ok, string.concat(what, ": the quote never refuses a swap that lands"));
            assertEq(
                x.err,
                IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector,
                string.concat(what, ": the only quote-then-revert is the virtual-price check")
            );
            (uint24 lpSwapFeePips,,) = _p().getFeesPips();
            assertLe(
                uint256(amountIn) * lpSwapFeePips / PIPS, 1, string.concat(what, ": only a trade whose fee is dust")
            );
            ++t.virtualPriceOnly;
        }
    }
}
