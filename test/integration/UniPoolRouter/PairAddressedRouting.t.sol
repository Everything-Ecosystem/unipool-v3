// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSwap } from "../../../src/libraries/UniPoolPairSwap.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { amountOutMargin } from "../../utils/QuoterMargin.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { UniPoolRouterTwoTierFixture } from "./utils/TwoTierFixture.sol";

contract UniPoolRouterPairAddressedRoutingTest is UniPoolRouterTwoTierFixture {
    uint128 internal constant AMOUNT_IN = 1000e18;
    uint128 internal constant AMOUNT_OUT = 400e18;
    uint128 internal constant SKEW = 50_000e18;
    uint128 internal constant ADD = 20_000e18;

    struct Flows {
        uint256 payerIn;
        uint256 initiatorOut;
        uint256 recipientOut;
        uint256 namedIn;
        uint256 namedOut;
    }

    address internal recipient = makeAddr("recipient");
    address internal stranger = makeAddr("stranger");

    function test_getPairsOf_listsBothTiersOfTheCouple() public view {
        address[] memory generations = factory.getPairsOf(address(token0), address(token1));
        assertEq(generations.length, 2);
        assertEq(generations[0], address(coarse));
        assertEq(generations[1], address(fine));
        assertEq(factory.getPairTier(address(coarse)), COARSE_TIER);
        assertEq(factory.getPairTier(address(fine)), FINE_TIER);
        assertEq(factory.getPairBySalt(address(token1), address(token0), 0), address(coarse));
        assertEq(factory.getPairBySalt(address(token1), address(token0), 1), address(fine));
        assertEq(factory.getPairCount(address(token0), address(token1)), 2);
        assertEq(factory.getPairCount(address(token1), address(tokenC)), 2);
        assertTrue(factory.isPair(address(coarse)));
        assertTrue(factory.isPair(address(fine)));
    }

    function test_swapExactIn_throughTheCoarsePair_movesOnlyThatPair() public {
        _assertExactInMovesOnly(coarse, fine, address(token0), address(token1), AMOUNT_IN);
        _assertExactInMovesOnly(coarse, fine, address(token1), address(token0), AMOUNT_IN);
    }

    function test_swapExactIn_throughTheFinePair_movesOnlyThatPair() public {
        _assertExactInMovesOnly(fine, coarse, address(token0), address(token1), AMOUNT_IN);
        _assertExactInMovesOnly(fine, coarse, address(token1), address(token0), AMOUNT_IN);
    }

    function test_swapExactIn_afterOnePairMoved_eachPairDeliversItsOwnQuote() public {
        _swapIn(trader, _hop(address(token0), coarse, address(token1)), SKEW, 0, trader);

        (uint128 coarseQuote,,,) = quoter.quoteAmountOut(address(coarse), address(token0), AMOUNT_IN);
        (uint128 fineQuote,,,) = quoter.quoteAmountOut(address(fine), address(token0), AMOUNT_IN);
        assertLt(coarseQuote, fineQuote, "the pair that was sold into pays less");

        _assertExactInMovesOnly(coarse, fine, address(token0), address(token1), AMOUNT_IN);
        _assertExactInMovesOnly(fine, coarse, address(token0), address(token1), AMOUNT_IN);
    }

    function test_swapExactOut_throughEachNamedPair_settlesOnThatPairsQuote() public {
        _swapIn(trader, _hop(address(token0), coarse, address(token1)), SKEW, 0, trader);

        _assertExactOutMovesOnly(coarse, fine, address(token0), address(token1), AMOUNT_OUT);
        _assertExactOutMovesOnly(fine, coarse, address(token0), address(token1), AMOUNT_OUT);
        _assertExactOutMovesOnly(coarse, fine, address(token1), address(token0), AMOUNT_OUT);
        _assertExactOutMovesOnly(fine, coarse, address(token1), address(token0), AMOUNT_OUT);
    }

    function test_swapExactIn_twoHopsMixingTiers_deliversTheChainedQuote() public {
        _assertTwoHopsMoveOnly(fine, coarseBC, coarse, fineBC);
        _assertTwoHopsMoveOnly(coarse, fineBC, fine, coarseBC);
        _assertTwoHopsMoveOnly(fine, fineBC, coarse, coarseBC);
    }

    function test_swapExactIn_roundTripThroughBothPairsOfTheCouple_usesEachOnce() public {
        (uint128 hopA,,,) = quoter.quoteAmountOut(address(coarse), address(token0), AMOUNT_IN);
        (uint128 hopB,,,) = quoter.quoteAmountOut(address(fine), address(token1), hopA);
        PairState memory coarseBefore = _state(coarse);
        PairState memory fineBefore = _state(fine);
        uint256 traderBefore = token0.balanceOf(trader);

        _swapIn(trader, _hops(address(token0), coarse, address(token1), fine, address(token0)), AMOUNT_IN, 0, trader);

        assertEq(traderBefore - token0.balanceOf(trader), AMOUNT_IN - hopB, "the trader nets the round trip");
        assertEq(_state(coarse).balance0 - coarseBefore.balance0, AMOUNT_IN, "the coarse pair took the input");
        assertEq(coarseBefore.balance1 - _state(coarse).balance1, hopA, "the coarse pair paid hop one");
        assertEq(_state(fine).balance1 - fineBefore.balance1, hopA, "the fine pair took hop one's output");
        assertEq(fineBefore.balance0 - _state(fine).balance0, hopB, "the fine pair paid hop two");
        _assertRouterEmpty();
        _assertNotShort(coarse, "coarse");
        _assertNotShort(fine, "fine");
    }

    function test_swapExactOut_twoHopsMixingTiers_paysTheRequestAndRefundsTheSurplus() public {
        address[] memory path = _hops(address(token0), coarse, address(token1), fineBC, address(tokenC));
        (uint128 sent, uint128 delivered) = _sizeTwoHops(coarse, fineBC, AMOUNT_OUT);
        PairState memory fineBefore = _state(fine);
        PairState memory coarseBCBefore = _state(coarseBC);
        uint256 traderInBefore = token0.balanceOf(trader);
        uint256 traderOutBefore = tokenC.balanceOf(trader);

        _swapOut(trader, path, sent, AMOUNT_OUT, recipient);

        assertEq(traderInBefore - token0.balanceOf(trader), sent, "the payer pays exactly what was sent");
        assertEq(tokenC.balanceOf(recipient), AMOUNT_OUT, "the recipient gets the request");
        assertEq(tokenC.balanceOf(trader) - traderOutBefore, delivered - AMOUNT_OUT, "the initiator gets the surplus");
        _assertUntouched(fine, fineBefore, "fine");
        _assertUntouched(coarseBC, coarseBCBefore, "coarseBC");
        _assertRouterEmpty();
    }

    function _sizeTwoHops(IUniPoolPair first, IUniPoolPair second, uint128 amountOut)
        internal
        returns (uint128 sent_, uint128 delivered_)
    {
        (uint128 hopBIn,) = quoter.simulateAmountIn(address(second), address(token1), amountOut);
        hopBIn += hopBIn / 1000;
        (sent_,) = quoter.simulateAmountIn(address(first), address(token0), hopBIn);
        (uint128 hopAOut,,,) = quoter.quoteAmountOut(address(first), address(token0), sent_);
        (delivered_,,,) = quoter.quoteAmountOut(address(second), address(token1), hopAOut);
    }

    function test_addLiquidity_intoEachNamedPair_mintsThatPairsLpOnly() public {
        _assertAddMintsOnly(coarse, fine, address(token0), address(token1));
        _assertAddMintsOnly(fine, coarse, address(token0), address(token1));
    }

    function test_addLiquidity_tokensInEitherOrder_depositTheSameOnTheNamedPair() public {
        uint256 snap = vm.snapshotState();
        (uint256 spent0, uint256 spent1, uint256 minted) = _add(fine, address(token0), address(token1), ADD, ADD);
        vm.revertToState(snap);

        (uint256 spent1Reversed, uint256 spent0Reversed, uint256 mintedReversed) =
            _add(fine, address(token1), address(token0), ADD, ADD);

        assertEq(spent0Reversed, spent0);
        assertEq(spent1Reversed, spent1);
        assertEq(mintedReversed, minted);
        assertGt(minted, 0);
    }

    function test_removeLiquidity_fromEachNamedPair_burnsThatPairsLpOnly() public {
        _assertRemoveBurnsOnly(coarse, fine);
        _assertRemoveBurnsOnly(fine, coarse);
    }

    function test_addLiquidity_namingANonPair_revertsInvalidPair() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.execute(ADD_LIQUIDITY, _addInputs(IUniPoolPair(stranger), address(token0), address(token1), ADD, ADD));

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.execute(
            ADD_LIQUIDITY, _addInputs(IUniPoolPair(address(token0)), address(token0), address(token1), ADD, ADD)
        );
    }

    function test_addLiquidity_tokensOfAnotherPair_revertInvalidTokens() public {
        uint256 lpToken1Before = token1.balanceOf(lp);
        uint256 lpTokenCBefore = tokenC.balanceOf(lp);

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        router.execute(ADD_LIQUIDITY, _addInputs(fine, address(token1), address(tokenC), ADD, ADD));

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        router.execute(ADD_LIQUIDITY, _addInputs(fineBC, address(token0), address(token1), ADD, ADD));

        assertEq(token1.balanceOf(lp), lpToken1Before);
        assertEq(tokenC.balanceOf(lp), lpTokenCBefore);
    }

    function test_removeLiquidity_tokensOfAnotherPair_revertInvalidTokens() public {
        IERC20 lpToken = lpOf(address(fine));
        uint256 lpBalance = lpToken.balanceOf(lp);
        vm.prank(lp);
        lpToken.approve(address(router), type(uint256).max);

        vm.prank(lp);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        router.execute(REMOVE_LIQUIDITY, _removeInputs(fine, address(token1), address(tokenC), 1e18));

        assertEq(lpToken.balanceOf(lp), lpBalance);
    }

    function test_swapExactIn_pathNamingANonPair_revertsInvalidPair() public {
        uint256 traderBefore = token0.balanceOf(trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _swapIn(trader, _hop(address(token0), IUniPoolPair(stranger), address(token1)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _swapIn(trader, _hop(address(token0), IUniPoolPair(address(token1)), address(token1)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _swapIn(trader, _hop(address(token0), IUniPoolPair(address(0)), address(token1)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _swapIn(
            trader,
            _hops(address(token0), coarse, address(token1), IUniPoolPair(stranger), address(tokenC)),
            AMOUNT_IN,
            0,
            trader
        );

        assertEq(token0.balanceOf(trader), traderBefore, "no input left the payer");
    }

    function test_swapExactIn_pathTokensOtherThanThePairs_revertInvalidTokens() public {
        uint256 trader0Before = token0.balanceOf(trader);
        uint256 trader1Before = token1.balanceOf(trader);
        uint256 traderCBefore = tokenC.balanceOf(trader);
        PairState memory fineBefore = _state(fine);
        PairState memory fineBCBefore = _state(fineBC);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        _swapIn(trader, _hop(address(token0), fine, address(tokenC)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        _swapIn(trader, _hop(address(tokenC), fine, address(token1)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        _swapIn(trader, _hop(address(token0), fine, address(token0)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        _swapIn(trader, _hop(address(token0), fineBC, address(token1)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        _swapIn(trader, _hops(address(token0), fine, address(token1), fineBC, address(token0)), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidTokens.selector);
        _swapOut(trader, _hop(address(token0), fine, address(tokenC)), AMOUNT_IN, AMOUNT_OUT, trader);

        assertEq(token0.balanceOf(trader), trader0Before, "no token0 moved");
        assertEq(token1.balanceOf(trader), trader1Before, "no token1 moved");
        assertEq(tokenC.balanceOf(trader), traderCBefore, "no tokenC moved");
        _assertUntouched(fine, fineBefore, "fine");
        _assertUntouched(fineBC, fineBCBefore, "fineBC");
        _assertRouterEmpty();
    }

    function test_swapExactIn_malformedPathLength_revertsInvalidPath() public {
        address[] memory couple = new address[](2);
        (couple[0], couple[1]) = (address(token0), address(token1));
        address[] memory dangling = new address[](4);
        (dangling[0], dangling[1], dangling[2], dangling[3]) =
        (address(token0), address(fine), address(token1), address(fineBC));

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPath.selector);
        _swapIn(trader, couple, AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPath.selector);
        _swapIn(trader, dangling, AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPath.selector);
        _swapIn(trader, new address[](0), AMOUNT_IN, 0, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPath.selector);
        _swapOut(trader, couple, AMOUNT_IN, AMOUNT_OUT, trader);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPath.selector);
        _swapOut(trader, dangling, AMOUNT_IN, AMOUNT_OUT, trader);
    }

    function test_quoter_afterOnePairMoved_quotesEachNamedPairOnItsOwnState() public {
        uint128 coarseOutBefore = quoter.getAmountOut(address(coarse), address(token0), AMOUNT_IN);
        uint128 fineOutBefore = quoter.getAmountOut(address(fine), address(token0), AMOUNT_IN);
        uint128 fineInBefore = quoter.getAmountIn(address(fine), address(token0), AMOUNT_OUT);
        (uint128 fineQuoteBefore,,,) = quoter.quoteAmountOut(address(fine), address(token0), AMOUNT_IN);
        (uint128 fineQuoteInBefore,) = quoter.quoteAmountIn(address(fine), address(token0), AMOUNT_OUT);
        assertEq(coarseOutBefore, fineOutBefore, "twin geneses quote alike");

        _swapIn(trader, _hop(address(token0), coarse, address(token1)), SKEW, 0, trader);

        assertLt(quoter.getAmountOut(address(coarse), address(token0), AMOUNT_IN), coarseOutBefore);
        assertEq(quoter.getAmountOut(address(fine), address(token0), AMOUNT_IN), fineOutBefore);
        assertEq(quoter.getAmountIn(address(fine), address(token0), AMOUNT_OUT), fineInBefore);
        assertGt(quoter.getAmountIn(address(coarse), address(token0), AMOUNT_OUT), fineInBefore);
        (uint128 fineQuote,,,) = quoter.quoteAmountOut(address(fine), address(token0), AMOUNT_IN);
        assertEq(fineQuote, fineQuoteBefore);
        (uint128 fineQuoteIn,) = quoter.quoteAmountIn(address(fine), address(token0), AMOUNT_OUT);
        assertEq(fineQuoteIn, fineQuoteInBefore);
        (uint128 coarseQuoteIn,) = quoter.quoteAmountIn(address(coarse), address(token0), AMOUNT_OUT);
        assertGt(coarseQuoteIn, fineQuoteIn);
    }

    function test_getSwapInfo_readsTheNamedPairAndTheDirection() public view {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(fine), address(token0));
        assertEq(address(info.pair), address(fine));
        assertFalse(info.isToken0Out);
        info = quoter.getSwapInfo(address(fine), address(token1));
        assertEq(address(info.pair), address(fine));
        assertTrue(info.isToken0Out);
        info = quoter.getSwapInfo(address(coarseBC), address(tokenC));
        assertEq(address(info.pair), address(coarseBC));
        assertEq(info.isToken0Out, _isToken0Of(coarseBC, address(token1)));
    }

    function test_getAmountsOut_chainsTheNamedPairsOfAMixedTierPath() public {
        _swapIn(trader, _hop(address(token0), coarse, address(token1)), SKEW, 0, trader);
        address[] memory viaCoarse = _hops(address(token0), coarse, address(token1), fineBC, address(tokenC));
        address[] memory viaFine = _hops(address(token0), fine, address(token1), fineBC, address(tokenC));

        uint128[] memory amounts = quoter.getAmountsOut(AMOUNT_IN, viaCoarse);
        assertEq(amounts.length, 3);
        assertEq(amounts[0], AMOUNT_IN);
        assertEq(amounts[1], quoter.getAmountOut(address(coarse), address(token0), AMOUNT_IN));
        assertEq(amounts[2], quoter.getAmountOut(address(fineBC), address(token1), amounts[1]));
        assertLt(amounts[2], quoter.getAmountsOut(AMOUNT_IN, viaFine)[2], "the route through the moved pair pays less");

        uint128[] memory amountsIn = quoter.getAmountsIn(AMOUNT_OUT, viaCoarse);
        assertEq(amountsIn.length, 3);
        assertEq(amountsIn[2], AMOUNT_OUT);
        assertEq(amountsIn[1], quoter.getAmountIn(address(fineBC), address(token1), AMOUNT_OUT));
        assertEq(amountsIn[0], quoter.getAmountIn(address(coarse), address(token0), amountsIn[1]));
        assertGt(
            amountsIn[0], quoter.getAmountsIn(AMOUNT_OUT, viaFine)[0], "the route through the moved pair costs more"
        );
    }

    function test_getAmountsOut_floorsTheRoutedSwapOnAMixedTierPath_eachHopWithinItsMargin() public {
        address[] memory path = _hops(address(token0), fine, address(token1), coarseBC, address(tokenC));
        uint128[] memory amounts = quoter.getAmountsOut(AMOUNT_IN, path);
        (uint128 firstHop,,,) = quoter.quoteAmountOut(address(fine), address(token0), AMOUNT_IN);
        _assertFloorWithinItsMargin(address(fine), address(token0), amounts[1], firstHop);
        (uint128 secondHopOnTheFloor,,,) = quoter.quoteAmountOut(address(coarseBC), address(token1), amounts[1]);
        _assertFloorWithinItsMargin(address(coarseBC), address(token1), amounts[2], secondHopOnTheFloor);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(coarseBC), address(token1), firstHop);
        uint256 before = tokenC.balanceOf(recipient);

        _swapIn(trader, path, AMOUNT_IN, amounts[2], recipient);

        assertEq(tokenC.balanceOf(recipient) - before, delivered);
        assertLe(amounts[2], delivered);
    }

    function _assertFloorWithinItsMargin(address named, address tokenIn, uint128 floor, uint128 delivered)
        internal
        view
    {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(named, tokenIn);
        assertLe(floor, delivered);
        assertLe(delivered - floor, amountOutMargin(info.curve, info.isToken0Out, info.fees));
    }

    function test_quoteAmountOutBySalt_answersForEachGenerationOfTheCouple() public {
        _swapIn(trader, _hop(address(token0), coarse, address(token1)), SKEW, 0, trader);

        (address first, uint128 firstOut,,,) =
            quoter.quoteAmountOutBySalt(address(token0), address(token1), 0, AMOUNT_IN);
        (address second, uint128 secondOut,,,) =
            quoter.quoteAmountOutBySalt(address(token0), address(token1), 1, AMOUNT_IN);
        (uint128 coarseOut,,,) = quoter.quoteAmountOut(address(coarse), address(token0), AMOUNT_IN);
        (uint128 fineOut,,,) = quoter.quoteAmountOut(address(fine), address(token0), AMOUNT_IN);

        assertEq(first, address(coarse));
        assertEq(second, address(fine));
        assertEq(firstOut, coarseOut);
        assertEq(secondOut, fineOut);
        assertLt(firstOut, secondOut);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.quoteAmountOutBySalt(address(token0), address(token1), 2, AMOUNT_IN);
    }

    function test_quoter_namingANonPair_revertsPairNotFound() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.getAmountOut(stranger, address(token0), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.getAmountIn(address(token1), address(token0), AMOUNT_OUT);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.getSwapInfo(address(0), address(token0));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.quoteAmountOut(stranger, address(token0), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.quoteAmountIn(stranger, address(token0), AMOUNT_OUT);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.simulateAmountOut(stranger, address(token0), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.simulateAmountIn(stranger, address(token0), AMOUNT_OUT);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.getAmountsOut(
            AMOUNT_IN, _hops(address(token0), fine, address(token1), IUniPoolPair(stranger), address(tokenC))
        );
    }

    function test_quoter_tokenOutsideTheNamedPair_revertsInvalidPath() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountOut(address(fine), address(tokenC), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountIn(address(fineBC), address(token0), AMOUNT_OUT);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.quoteAmountOut(address(fine), address(tokenC), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.quoteAmountIn(address(fine), address(tokenC), AMOUNT_OUT);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.simulateAmountOut(address(fine), address(tokenC), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.simulateAmountIn(address(fine), address(tokenC), AMOUNT_OUT);
    }

    function test_getAmountsOut_malformedOrMismatchedPath_revertsInvalidPath() public {
        address[] memory couple = new address[](2);
        (couple[0], couple[1]) = (address(token0), address(token1));
        address[] memory dangling = new address[](4);
        (dangling[0], dangling[1], dangling[2], dangling[3]) =
        (address(token0), address(fine), address(token1), address(fineBC));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsOut(AMOUNT_IN, couple);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsIn(AMOUNT_OUT, couple);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsOut(AMOUNT_IN, dangling);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsIn(AMOUNT_OUT, dangling);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsOut(AMOUNT_IN, _hop(address(token0), fine, address(tokenC)));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsIn(AMOUNT_OUT, _hop(address(token0), fine, address(token0)));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.getAmountsOut(AMOUNT_IN, _hops(address(token0), fine, address(token1), fineBC, address(token0)));
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_swapExactIn_deliversTheNamedPairsQuote(
        uint128 skew,
        uint128 amountIn,
        bool skewFine,
        bool throughFine,
        bool sellToken0
    ) public {
        skew = uint128(bound(skew, 1e18, 100_000e18));
        amountIn = uint128(bound(amountIn, 1e12, 50_000e18));
        _swapIn(trader, _hop(address(token0), skewFine ? fine : coarse, address(token1)), skew, 0, trader);

        (IUniPoolPair named, IUniPoolPair other) = throughFine ? (fine, coarse) : (coarse, fine);
        (address tokenIn, address tokenOut) =
            sellToken0 ? (address(token0), address(token1)) : (address(token1), address(token0));
        _assertExactInMovesOnly(named, other, tokenIn, tokenOut, amountIn);
    }

    function _flows(IUniPoolPair named, address tokenIn, address tokenOut) internal view returns (Flows memory f_) {
        f_.payerIn = MockERC20(tokenIn).balanceOf(trader);
        f_.initiatorOut = MockERC20(tokenOut).balanceOf(trader);
        f_.recipientOut = MockERC20(tokenOut).balanceOf(recipient);
        f_.namedIn = MockERC20(tokenIn).balanceOf(address(named));
        f_.namedOut = MockERC20(tokenOut).balanceOf(address(named));
    }

    function _assertExactInMovesOnly(
        IUniPoolPair named,
        IUniPoolPair other,
        address tokenIn,
        address tokenOut,
        uint128 amountIn
    ) internal {
        (uint128 quoted,,,) = quoter.quoteAmountOut(address(named), tokenIn, amountIn);
        PairState memory otherBefore = _state(other);
        Flows memory before = _flows(named, tokenIn, tokenOut);

        _swapIn(trader, _hop(tokenIn, named, tokenOut), amountIn, quoted, recipient);

        Flows memory current = _flows(named, tokenIn, tokenOut);
        assertEq(current.recipientOut - before.recipientOut, quoted, "the named pair's quote is paid");
        assertEq(before.payerIn - current.payerIn, amountIn, "the payer pays the input");
        assertEq(current.namedIn - before.namedIn, amountIn, "the named pair is paid");
        assertEq(before.namedOut - current.namedOut, quoted, "the named pair pays");
        _assertUntouched(other, otherBefore, "the other pair");
        _assertRouterEmpty();
        _assertNotShort(named, "named");
    }

    function _assertExactOutMovesOnly(
        IUniPoolPair named,
        IUniPoolPair other,
        address tokenIn,
        address tokenOut,
        uint128 amountOut
    ) internal {
        (uint128 sized,) = quoter.simulateAmountIn(address(named), tokenIn, amountOut);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(named), tokenIn, sized);
        PairState memory otherBefore = _state(other);
        Flows memory before = _flows(named, tokenIn, tokenOut);

        _swapOut(trader, _hop(tokenIn, named, tokenOut), sized, amountOut, recipient);

        Flows memory current = _flows(named, tokenIn, tokenOut);
        assertEq(before.payerIn - current.payerIn, sized, "the payer pays the sized input");
        assertEq(current.recipientOut - before.recipientOut, amountOut, "the request is paid");
        assertEq(current.initiatorOut - before.initiatorOut, delivered - amountOut, "the surplus is refunded");
        assertEq(before.namedOut - current.namedOut, delivered, "the named pair pays");
        _assertUntouched(other, otherBefore, "the other pair");
        _assertRouterEmpty();
        _assertNotShort(named, "named");
    }

    function _assertTwoHopsMoveOnly(IUniPoolPair first, IUniPoolPair second, IUniPoolPair idleA, IUniPoolPair idleB)
        internal
    {
        (uint128 hopA,,,) = quoter.quoteAmountOut(address(first), address(token0), AMOUNT_IN);
        (uint128 hopB,,,) = quoter.quoteAmountOut(address(second), address(token1), hopA);
        PairState[4] memory before = [_state(first), _state(second), _state(idleA), _state(idleB)];
        uint256 recipientBefore = tokenC.balanceOf(recipient);
        address[] memory path = _hops(address(token0), first, address(token1), second, address(tokenC));

        _swapIn(trader, path, AMOUNT_IN, hopB, recipient);

        assertEq(tokenC.balanceOf(recipient) - recipientBefore, hopB, "the chained quote is paid");
        assertEq(_state(first).balance0 - before[0].balance0, AMOUNT_IN, "the first named pair took the input");
        assertEq(before[0].balance1 - _state(first).balance1, hopA, "the first named pair paid hop one");
        assertEq(_state(second).balance0 - before[1].balance0, hopA, "the second named pair took hop one");
        assertEq(before[1].balance1 - _state(second).balance1, hopB, "the second named pair paid hop two");
        _assertUntouched(idleA, before[2], "the unnamed pair of the first couple");
        _assertUntouched(idleB, before[3], "the unnamed pair of the second couple");
        _assertRouterEmpty();
        _assertNotShort(first, "first");
        _assertNotShort(second, "second");
    }

    function _add(IUniPoolPair target, address tokenA, address tokenB, uint256 amountA, uint256 amountB)
        internal
        returns (uint256 spentA_, uint256 spentB_, uint256 minted_)
    {
        uint256 aBefore = MockERC20(tokenA).balanceOf(lp);
        uint256 bBefore = MockERC20(tokenB).balanceOf(lp);
        uint256 lpBefore = lpOf(address(target)).balanceOf(lp);
        bytes[] memory inputs = _addInputs(target, tokenA, tokenB, amountA, amountB);
        vm.prank(lp);
        router.execute(ADD_LIQUIDITY, inputs);
        spentA_ = aBefore - MockERC20(tokenA).balanceOf(lp);
        spentB_ = bBefore - MockERC20(tokenB).balanceOf(lp);
        minted_ = lpOf(address(target)).balanceOf(lp) - lpBefore;
    }

    function _assertAddMintsOnly(IUniPoolPair named, IUniPoolPair other, address tokenA, address tokenB) internal {
        PairState memory namedBefore = _state(named);
        PairState memory otherBefore = _state(other);

        (uint256 spentA, uint256 spentB, uint256 minted) = _add(named, tokenA, tokenB, ADD, ADD);

        PairState memory namedAfter = _state(named);
        assertGt(minted, 0, "the named pair minted");
        assertEq(namedAfter.lpSupply - namedBefore.lpSupply, minted, "the named pair's LP supply grew");
        assertEq(namedAfter.balance0 - namedBefore.balance0, spentA, "the named pair holds the token0 deposit");
        assertEq(namedAfter.balance1 - namedBefore.balance1, spentB, "the named pair holds the token1 deposit");
        _assertUntouched(other, otherBefore, "the other pair");
        _assertRouterEmpty();
        _assertNotShort(named, "named");
    }

    function _approveTenthOfLp(IUniPoolPair target) internal returns (uint256 burned_) {
        IERC20 lpToken = lpOf(address(target));
        burned_ = lpToken.balanceOf(lp) / 10;
        vm.prank(lp);
        lpToken.approve(address(router), burned_);
    }

    function _assertRemoveBurnsOnly(IUniPoolPair named, IUniPoolPair other) internal {
        uint256 burned = _approveTenthOfLp(named);
        PairState memory namedBefore = _state(named);
        PairState memory otherBefore = _state(other);
        uint256 lp0Before = token0.balanceOf(lp);
        uint256 lp1Before = token1.balanceOf(lp);
        bytes[] memory inputs = _removeInputs(named, address(token1), address(token0), burned);

        vm.prank(lp);
        router.execute(REMOVE_LIQUIDITY, inputs);

        PairState memory namedAfter = _state(named);
        assertEq(namedBefore.lpSupply - namedAfter.lpSupply, burned, "the named pair's LP was burned");
        assertEq(token0.balanceOf(lp) - lp0Before, namedBefore.balance0 - namedAfter.balance0, "token0 is paid out");
        assertEq(token1.balanceOf(lp) - lp1Before, namedBefore.balance1 - namedAfter.balance1, "token1 is paid out");
        assertGt(token0.balanceOf(lp), lp0Before);
        assertGt(token1.balanceOf(lp), lp1Before);
        _assertUntouched(other, otherBefore, "the other pair");
        _assertRouterEmpty();
        _assertNotShort(named, "named");
    }
}
