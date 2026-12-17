// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";

import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { deployUniPoolQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolQuoterSwitchQuotesTest is UniPoolPairSwapWithHintFixture {
    uint128 internal constant TOKEN0_OUT_IN = 1_000_000e18;
    uint128 internal constant TOKEN1_OUT_IN = 600_000e18;
    uint128 internal constant EXACT_OUT = 50_000e18;
    uint256 internal constant ENTRIES = 13;

    function setUp() public override {
        super.setUp();
        _leaveGenesis();
        assertTrue(_borrowFar(), "a loan accrues interest");
        _walls(4, 20_000, true, false);
        _walls(2, 10_000, false, false);
        _nextBlock(600);
    }

    function test_switch_everyQuoteEntryAnswersBitIdenticalAcrossTheImplementationSwitch() public {
        bytes[] memory before = _answers();
        _assertTheWallsAreQuoted();
        address next = address(deployUniPoolQuoter());

        UUPSUpgradeable(address(quoter)).upgradeToAndCall(next, "");

        assertEq(
            address(uint160(uint256(vm.load(address(quoter), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "the proxy points at the new implementation"
        );
        bytes[] memory afterSwitch = _answers();
        assertEq(afterSwitch.length, before.length, "the same entries answer");
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterSwitch[i], before[i], string.concat("entry ", vm.toString(i), " is bit-identical"));
        }
    }

    function _assertTheWallsAreQuoted() internal view {
        (, uint256 wallOut0,,) = quoter.quoteAmountOut(address(pair), address(token1), TOKEN0_OUT_IN);
        (, uint256 wallOut1,,) = quoter.quoteAmountOut(address(pair), address(token0), TOKEN1_OUT_IN);
        assertGt(wallOut0, 0, "the token0-out quote fills walls");
        assertGt(wallOut1, 0, "the token1-out quote fills walls");
    }

    function _answers() internal returns (bytes[] memory answers_) {
        answers_ = new bytes[](2 * ENTRIES + 1);
        answers_[2 * ENTRIES] = abi.encode(quoter.getFactory());
        bool[2] memory directions = [true, false];
        for (uint256 d; d < directions.length; ++d) {
            bytes[ENTRIES] memory side = _answersFor(directions[d]);
            for (uint256 i; i < ENTRIES; ++i) {
                answers_[d * ENTRIES + i] = side[i];
            }
        }
    }

    function _answersFor(bool isToken0Out) internal returns (bytes[ENTRIES] memory answers_) {
        address tokenIn = address(_tokenIn(isToken0Out));
        address tokenOut = address(_tokenOut(isToken0Out));
        uint128 amountIn = isToken0Out ? TOKEN0_OUT_IN : TOKEN1_OUT_IN;
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (tokenIn, address(pair), tokenOut);
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);

        answers_[0] = abi.encode(info);
        answers_[1] = abi.encode(quoter.getAmountOut(info.curve, isToken0Out, amountIn, info.fees));
        answers_[2] = abi.encode(quoter.getAmountOut(address(pair), tokenIn, amountIn));
        answers_[3] = abi.encode(quoter.getAmountIn(info.curve, isToken0Out, EXACT_OUT, info.fees));
        answers_[4] = abi.encode(quoter.getAmountIn(address(pair), tokenIn, EXACT_OUT));
        answers_[5] = abi.encode(quoter.getAmountsOut(amountIn, path));
        answers_[6] = abi.encode(quoter.getAmountsIn(EXACT_OUT, path));
        answers_[7] = _quoteAmountOut(tokenIn, amountIn);
        answers_[8] = _quoteAmountOutBySalt(tokenIn, tokenOut, amountIn);
        answers_[9] = _quoteAmountIn(tokenIn);
        answers_[10] = _simulateAmountOut(tokenIn, amountIn);
        answers_[11] = _simulateAmountIn(tokenIn);
        answers_[12] = abi.encode(quoter.previewSwapPlan(address(pair), tokenIn, amountIn));
    }

    function _quoteAmountOut(address tokenIn, uint128 amountIn) internal view returns (bytes memory answer_) {
        (uint128 amountOut, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
            quoter.quoteAmountOut(address(pair), tokenIn, amountIn);
        answer_ = abi.encode(amountOut, wallOut, residualNetIn, residualOut);
    }

    function _quoteAmountOutBySalt(address tokenIn, address tokenOut, uint128 amountIn)
        internal
        view
        returns (bytes memory answer_)
    {
        (address answered, uint128 amountOut, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
            quoter.quoteAmountOutBySalt(tokenIn, tokenOut, 0, amountIn);
        assertEq(answered, address(pair), "salt 0 names the pair");
        answer_ = abi.encode(answered, amountOut, wallOut, residualNetIn, residualOut);
    }

    function _quoteAmountIn(address tokenIn) internal view returns (bytes memory answer_) {
        (uint128 amountIn, uint128 delivered) = quoter.quoteAmountIn(address(pair), tokenIn, EXACT_OUT);
        answer_ = abi.encode(amountIn, delivered);
    }

    function _simulateAmountOut(address tokenIn, uint128 amountIn) internal returns (bytes memory answer_) {
        (uint128 amountOut, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
            quoter.simulateAmountOut(address(pair), tokenIn, amountIn);
        answer_ = abi.encode(amountOut, wallOut, residualNetIn, residualOut);
    }

    function _simulateAmountIn(address tokenIn) internal returns (bytes memory answer_) {
        (uint128 amountIn, uint128 delivered) = quoter.simulateAmountIn(address(pair), tokenIn, EXACT_OUT);
        answer_ = abi.encode(amountIn, delivered);
    }
}
