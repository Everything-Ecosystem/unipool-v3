// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolQuoterOnAPausedPairTest is UniPoolPairSwapWithHintFixture {
    uint128 internal constant AMOUNT = 1000e18;
    uint256 internal constant BORN_SALT = 1;

    IUniPoolPair internal born;

    function setUp() public override {
        super.setUp();
        (uint128 genesis0, uint128 genesis1) = _genesis();
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = _ann();
        config.curve.gamma = _gamma();
        (born,) =
            factory.createPairWithConfig(address(token0), address(token1), _tier(), genesis0, genesis1, lp, config);
    }

    function _list(IUniPoolPair target) internal pure returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = target;
    }

    function _simulations(address target) internal view returns (bytes[3] memory calls_) {
        calls_ = [
            abi.encodeWithSignature("simulateAmountOut(address,address,uint128)", target, address(token1), AMOUNT),
            abi.encodeWithSignature("simulateAmountIn(address,address,uint128)", target, address(token1), AMOUNT),
            abi.encodeWithSignature("previewSwapPlan(address,address,uint128)", target, address(token1), AMOUNT)
        ];
    }

    function _views(address target) internal view returns (bytes[3] memory calls_) {
        calls_ = [
            abi.encodeWithSignature("quoteAmountOut(address,address,uint128)", target, address(token1), AMOUNT),
            abi.encodeWithSignature("quoteAmountIn(address,address,uint128)", target, address(token1), AMOUNT),
            abi.encodeCall(IUniPoolPairViews.quoteSwapPlan, (true, AMOUNT))
        ];
    }

    function _viewQuotes(address target) internal view returns (bytes memory encoded_) {
        address[] memory path = new address[](3);
        path[0] = address(token1);
        path[1] = target;
        path[2] = address(token0);
        bytes[3] memory calls = _views(target);
        bytes[3] memory answers;
        for (uint256 i; i < 2; ++i) {
            bool ok;
            (ok, answers[i]) = address(quoter).staticcall(calls[i]);
            assertTrue(ok, "a view quote of the quoter answers");
        }
        encoded_ = abi.encode(
            answers[0],
            answers[1],
            quoter.getAmountOut(target, address(token1), AMOUNT),
            quoter.getAmountIn(target, address(token1), AMOUNT),
            quoter.getAmountsOut(AMOUNT, path),
            quoter.getAmountsIn(AMOUNT, path),
            IUniPoolPair(target).quoteSwapPlan(true, AMOUNT)
        );
    }

    function _assertEverySimulationRevertsPaused(address target) internal {
        bytes[3] memory calls = _simulations(target);
        bytes memory paused =
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, PairConstants.PAUSE_STABILIZE);
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(quoter).call(calls[i]);
            assertFalse(ok, "a simulation ran the preamble of a pair whose preamble is paused");
            assertEq(ret, paused, "the pair's own refusal comes back");
        }
    }

    function _assertEverySimulationEqualsItsView(address target) internal {
        bytes[3] memory simulations = _simulations(target);
        bytes[3] memory views = _views(target);
        for (uint256 i; i < simulations.length; ++i) {
            (bool ok, bytes memory simulated) = address(quoter).call(simulations[i]);
            assertTrue(ok, "the simulation runs");
            (bool viewOk, bytes memory viewed) = (i == 2 ? target : address(quoter)).staticcall(views[i]);
            assertTrue(viewOk, "the view answers");
            assertEq(simulated, viewed, "on a settled pair the simulation is the view quote");
        }
    }

    function test_simulate_onAPairItsCreationLeftPausedRevertsOnThePausedPreamble() public {
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL, "the pair is born fully paused");
        _assertEverySimulationRevertsPaused(address(born));
    }

    function test_viewQuotes_onAPairItsCreationLeftPausedReadAsTheyDoOnceItIsOpen() public {
        bytes memory paused = _viewQuotes(address(born));
        (bool ok, bytes memory bySalt) = address(quoter)
            .staticcall(
                abi.encodeWithSignature(
                    "quoteAmountOutBySalt(address,address,uint256,uint128)",
                    address(token1),
                    address(token0),
                    BORN_SALT,
                    AMOUNT
                )
            );
        assertTrue(ok, "the salt-addressed quote answers on the paused pair");
        assertEq(abi.decode(bySalt, (address)), address(born), "the salt names the paused pair");

        factory.unpause(PairConstants.PAUSE_ALL, _list(born));

        assertEq(_viewQuotes(address(born)), paused, "every view quote reads the same on the open pair");
        _assertEverySimulationEqualsItsView(address(born));
    }

    function test_simulate_underPauseAllOnALivePairRevertsWhileItsViewQuotesStillAnswer() public {
        bytes memory open = _viewQuotes(address(pair));

        factory.pause(PairConstants.PAUSE_ALL, _pairList());

        _assertEverySimulationRevertsPaused(address(pair));
        assertEq(_viewQuotes(address(pair)), open, "the view quotes read the same under the pause");
    }

    function test_simulate_withOnlySwapsPausedRunsThePreambleAndEqualsTheViewQuote() public {
        factory.pause(PairConstants.PAUSE_SWAP, _pairList());

        _assertEverySimulationEqualsItsView(address(pair));

        token1.mint(taker, AMOUNT);
        vm.startPrank(taker);
        token1.approve(address(pair), AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, PairConstants.PAUSE_SWAP));
        pair.swap(SwapParams({ amountIn: AMOUNT, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_simulate_withEntriesAndExitsPausedRunsThePreambleAndEqualsTheViewQuote() public {
        factory.pause(PairConstants.PAUSE_ENTRY | PairConstants.PAUSE_EXIT, _pairList());

        _assertEverySimulationEqualsItsView(address(pair));
    }
}
