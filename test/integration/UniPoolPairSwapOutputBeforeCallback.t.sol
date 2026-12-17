// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract SwapOutputWatchingPayer is IUniPoolSwapCallback {
    struct Watch {
        IERC20 tokenOut;
        address holder;
        address forwardTo;
        uint256 forwardAmount;
    }

    IUniPoolPair internal immutable PAIR;
    Watch internal watch;
    uint256 public seenBalance;
    uint256 public callbacks;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function swap(SwapParams calldata params, Watch calldata watch_) external {
        watch = watch_;
        PAIR.swap(params);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        require(msg.sender == address(PAIR), "only the pair calls back");
        ++callbacks;
        seenBalance = watch.tokenOut.balanceOf(watch.holder);
        if (watch.forwardAmount != 0) watch.tokenOut.transfer(watch.forwardTo, watch.forwardAmount);
        token.transfer(msg.sender, amount);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IUniPoolSwapCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolPairSwapOutputBeforeCallbackTest is UniPoolPairFillFixture {
    uint128 internal constant AMOUNT_IN = 1000e18;

    address internal recipient = address(0xBEEF);
    address internal sink = address(0x5111C);

    SwapOutputWatchingPayer internal payer;

    function setUp() public override {
        super.setUp();
        payer = new SwapOutputWatchingPayer(IUniPoolPair(address(pair)));
        token0.mint(address(payer), 1_000_000e18);
        token1.mint(address(payer), 1_000_000e18);
    }

    function test_swap_theRecipientHoldsTheWholeOutputWhenTheCallbackRuns() public {
        _assertRecipientHoldsOutputInCallback(true);
        _assertRecipientHoldsOutputInCallback(false);
    }

    function test_swap_theCallbackSpendsTheWholeOutputBeforePayingTheInput() public {
        _assertCallbackSpendsOutput(true);
        _assertCallbackSpendsOutput(false);
    }

    function _assertRecipientHoldsOutputInCallback(bool isToken0Out) internal {
        (IERC20 tokenOut, IERC20 tokenIn) = _tokens(isToken0Out);
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, AMOUNT_IN);
        uint256 recipientBefore = tokenOut.balanceOf(recipient);
        uint256 pairInBefore = tokenIn.balanceOf(address(pair));
        uint256 callbacksBefore = payer.callbacks();

        payer.swap(
            _params(isToken0Out, recipient),
            SwapOutputWatchingPayer.Watch({
                tokenOut: tokenOut, holder: recipient, forwardTo: address(0), forwardAmount: 0
            })
        );

        assertEq(payer.callbacks(), callbacksBefore + 1, "the pair called back once");
        assertGt(quoted, 0, "the swap delivers a nonzero output");
        assertEq(payer.seenBalance(), recipientBefore + quoted, "the whole output sat at the recipient in the callback");
        assertEq(tokenOut.balanceOf(recipient), recipientBefore + quoted, "the recipient keeps exactly the output");
        assertEq(tokenIn.balanceOf(address(pair)) - pairInBefore, AMOUNT_IN, "the pair received exactly the input");
    }

    function _assertCallbackSpendsOutput(bool isToken0Out) internal {
        (IERC20 tokenOut, IERC20 tokenIn) = _tokens(isToken0Out);
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, AMOUNT_IN);
        uint256 payerOutBefore = tokenOut.balanceOf(address(payer));
        uint256 sinkBefore = tokenOut.balanceOf(sink);
        uint256 pairInBefore = tokenIn.balanceOf(address(pair));

        vm.prank(address(payer));
        tokenOut.transfer(sink, payerOutBefore);
        (isToken0Out ? token1 : token0).mint(address(payer), AMOUNT_IN);
        payer.swap(
            _params(isToken0Out, address(payer)),
            SwapOutputWatchingPayer.Watch({
                tokenOut: tokenOut, holder: address(payer), forwardTo: sink, forwardAmount: quoted
            })
        );

        assertEq(payer.seenBalance(), quoted, "the payer held exactly the output in its callback");
        assertEq(tokenOut.balanceOf(address(payer)), 0, "the payer forwarded all of the output");
        assertEq(tokenOut.balanceOf(sink) - sinkBefore - payerOutBefore, quoted, "the sink got the output");
        assertEq(tokenIn.balanceOf(address(pair)) - pairInBefore, AMOUNT_IN, "the pair received exactly the input");
    }

    function _params(bool isToken0Out, address to) internal pure returns (SwapParams memory params_) {
        params_ = SwapParams({ amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: isToken0Out, to: to, callBackData: "" });
    }

    function _tokens(bool isToken0Out) internal view returns (IERC20 tokenOut_, IERC20 tokenIn_) {
        (tokenOut_, tokenIn_) = isToken0Out
            ? (IERC20(address(token0)), IERC20(address(token1)))
            : (IERC20(address(token1)), IERC20(address(token0)));
    }
}
