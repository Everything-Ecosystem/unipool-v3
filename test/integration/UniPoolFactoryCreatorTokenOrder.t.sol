// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolRouterFixture } from "./UniPoolRouter/utils/RouterFixture.sol";

contract UniPoolFactoryCreatorTokenOrderTest is UniPoolRouterFixture {
    uint128 internal constant GENESIS_NUMERAIRE = 2_000_000e18;
    uint128 internal constant GENESIS_ASSET = 1_000_000e18;
    uint128 internal constant TRADE = 1000e18;
    uint256 internal constant WIDE = 1e30;

    MockERC20 internal orderedNumeraire;
    MockERC20 internal orderedAsset;
    MockERC20 internal reversedNumeraire;
    MockERC20 internal reversedAsset;
    IUniPoolPair internal ordered;
    IUniPoolPair internal reversed;

    function setUp() public override {
        super.setUp();
        (orderedNumeraire, orderedAsset) = _tokens(true);
        (reversedNumeraire, reversedAsset) = _tokens(false);
        ordered = _create(orderedNumeraire, orderedAsset);
        reversed = _create(reversedNumeraire, reversedAsset);
        _fund(trader);
        _fund(lp);
    }

    function _tokens(bool numeraireBelow) internal returns (MockERC20 numeraire_, MockERC20 asset_) {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (MockERC20 lower, MockERC20 higher) = address(a) < address(b) ? (a, b) : (b, a);
        (numeraire_, asset_) = numeraireBelow ? (lower, higher) : (higher, lower);
    }

    function _create(MockERC20 first, MockERC20 second) internal returns (IUniPoolPair pair_) {
        first.mint(owner, GENESIS_NUMERAIRE);
        second.mint(owner, GENESIS_ASSET);
        first.approve(address(factory), type(uint256).max);
        second.approve(address(factory), type(uint256).max);
        (pair_,) =
            createOpenPair(factory, address(first), address(second), 10_000, GENESIS_NUMERAIRE, GENESIS_ASSET, lp);
    }

    function _fund(address who) internal {
        MockERC20[4] memory all = [orderedNumeraire, orderedAsset, reversedNumeraire, reversedAsset];
        for (uint256 i; i < all.length; ++i) {
            all[i].mint(who, 10_000_000e18);
            vm.prank(who);
            all[i].approve(address(router), type(uint256).max);
        }
    }

    function _path(MockERC20 tokenIn, IUniPoolPair via, MockERC20 tokenOut)
        internal
        pure
        returns (address[] memory path_)
    {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (address(tokenIn), address(via), address(tokenOut));
    }

    function _execute(uint256 command, bytes memory input, address caller) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(caller);
        router.execute(abi.encodePacked(bytes1(uint8(command))), inputs);
    }

    function _swapExactIn(IUniPoolPair via, MockERC20 tokenIn, MockERC20 tokenOut, uint128 amountIn)
        internal
        returns (uint256 out_)
    {
        uint256 before = tokenOut.balanceOf(trader);
        _execute(
            Commands.UNIPOOL_SWAP_EXACT_IN,
            abi.encode(
                uint256(amountIn),
                uint128(0),
                _path(tokenIn, via, tokenOut),
                trader,
                IUniPoolModule.PaymentType.TransferFrom
            ),
            trader
        );
        out_ = tokenOut.balanceOf(trader) - before;
    }

    function _swapExactOut(IUniPoolPair via, MockERC20 tokenIn, MockERC20 tokenOut, uint128 amountIn, uint128 amountOut)
        internal
        returns (uint256 spent_, uint256 received_)
    {
        uint256 inBefore = tokenIn.balanceOf(trader);
        uint256 outBefore = tokenOut.balanceOf(trader);
        _execute(
            Commands.UNIPOOL_SWAP_EXACT_OUT,
            abi.encode(
                uint256(amountIn),
                amountOut,
                _path(tokenIn, via, tokenOut),
                trader,
                IUniPoolModule.PaymentType.TransferFrom
            ),
            trader
        );
        spent_ = inBefore - tokenIn.balanceOf(trader);
        received_ = tokenOut.balanceOf(trader) - outBefore;
    }

    function _addLiquidity(IUniPoolPair p, MockERC20 tokenA, MockERC20 tokenB, uint128 desiredA, uint128 desiredB)
        internal
        returns (uint256 spentA_, uint256 spentB_, uint256 minted_)
    {
        uint256 aBefore = tokenA.balanceOf(lp);
        uint256 bBefore = tokenB.balanceOf(lp);
        uint256 lpBefore = lpOf(address(p)).balanceOf(lp);
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(p),
            tokenA: address(tokenA),
            tokenB: address(tokenB),
            amountADesired: desiredA,
            amountBDesired: desiredB,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: WIDE,
            vrBMaxDelta: WIDE,
            to: lp
        });
        _execute(Commands.UNIPOOL_ADD_LIQUIDITY, abi.encode(params, IUniPoolModule.PaymentType.TransferFrom), lp);
        spentA_ = aBefore - tokenA.balanceOf(lp);
        spentB_ = bBefore - tokenB.balanceOf(lp);
        minted_ = lpOf(address(p)).balanceOf(lp) - lpBefore;
    }

    function _removeLiquidity(
        IUniPoolPair p,
        MockERC20 tokenA,
        MockERC20 tokenB,
        uint256 liquidity,
        uint256 minA,
        uint256 minB
    ) internal returns (uint256 outA_, uint256 outB_) {
        uint256 aBefore = tokenA.balanceOf(lp);
        uint256 bBefore = tokenB.balanceOf(lp);
        IERC20 lpToken = lpOf(address(p));
        vm.prank(lp);
        lpToken.approve(address(router), liquidity);
        IUniPoolModule.RemoveLiquidityParams memory params = IUniPoolModule.RemoveLiquidityParams({
            pair: address(p),
            tokenA: address(tokenA),
            tokenB: address(tokenB),
            liquidity: liquidity,
            amountAMin: minA,
            amountBMin: minB,
            to: lp
        });
        _execute(Commands.UNIPOOL_REMOVE_LIQUIDITY, abi.encode(params, IUniPoolModule.PaymentType.TransferFrom), lp);
        outA_ = tokenA.balanceOf(lp) - aBefore;
        outB_ = tokenB.balanceOf(lp) - bBefore;
    }

    function test_createPairWithConfig_keepsTheCallersTokenOrder() public view {
        assertGt(uint160(address(reversedNumeraire)), uint160(address(reversedAsset)), "token0 has the higher address");
        (IERC20 token0, IERC20 token1) = reversed.getTokens();
        assertEq(address(token0), address(reversedNumeraire), "the first token is token0");
        assertEq(address(token1), address(reversedAsset), "the second token is token1");
        (uint256 reserve0, uint256 reserve1) = reversed.getReserves();
        assertEq(reserve0, GENESIS_NUMERAIRE, "amount0 seeds token0");
        assertEq(reserve1, GENESIS_ASSET, "amount1 seeds token1");
    }

    function test_createPairWithConfig_reversedPairIsTheSameCurveAsItsAddressOrderedTwin() public view {
        (uint64 annO, uint64 gammaO, uint256 scaleO, uint256 dO, uint64 p0O, uint64 p1O) = ordered.getCurveParams();
        (uint64 annR, uint64 gammaR, uint256 scaleR, uint256 dR, uint64 p0R, uint64 p1R) = reversed.getCurveParams();
        assertEq(annR, annO);
        assertEq(gammaR, gammaO);
        assertEq(scaleR, scaleO);
        assertEq(dR, dO);
        assertEq(p0R, p0O);
        assertEq(p1R, p1O);
        assertEq(lpOf(address(reversed)).totalSupply(), lpOf(address(ordered)).totalSupply());
    }

    function test_createPairWithConfig_emitsPairCreatedWithTheCallersToken0First() public {
        (MockERC20 numeraire, MockERC20 asset) = _tokens(false);
        vm.recordLogs();
        _create(numeraire, asset);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(factory) || logs[i].topics[0] != IUniPoolFactory.PairCreated.selector) {
                continue;
            }
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(address(numeraire)))), "token0 topic");
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(address(asset)))), "token1 topic");
            ++seen;
        }
        assertEq(seen, 1, "one PairCreated");
    }

    function test_getPairBySalt_resolvesTheReversedPairUnderEitherArgumentOrder() public view {
        address n = address(reversedNumeraire);
        address a = address(reversedAsset);
        assertEq(factory.getPairsOf(n, a)[0], address(reversed));
        assertEq(factory.getPairsOf(a, n)[0], address(reversed));
        assertEq(factory.getPairBySalt(n, a, 0), address(reversed));
        assertEq(factory.getPairBySalt(a, n, 0), address(reversed));
        assertEq(factory.getPairCount(n, a), 1);
        assertEq(factory.getPairCount(a, n), 1);
        assertTrue(factory.isPair(address(reversed)));
    }

    function test_createPairWithConfig_replacementMayReverseTheOrder() public {
        IUniPoolPair replacement = _create(orderedAsset, orderedNumeraire);
        address n = address(orderedNumeraire);
        address a = address(orderedAsset);
        (IERC20 token0,) = replacement.getTokens();
        assertEq(address(token0), a, "the replacement's token0 is its own creator's choice");
        assertEq(factory.getPairsOf(n, a)[1], address(replacement));
        assertEq(factory.getPairsOf(a, n)[1], address(replacement));
        assertEq(factory.getPairBySalt(a, n, 0), address(ordered));
        assertEq(factory.getPairBySalt(n, a, 1), address(replacement));
        assertEq(factory.getPairCount(n, a), 2);
        assertEq(factory.getPairCount(a, n), 2);
    }

    function test_createPairWithConfig_revertsOnAZeroAddressInEitherPosition() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.createPairWithConfig(
            address(0), address(orderedAsset), 10_000, GENESIS_NUMERAIRE, GENESIS_ASSET, lp, defaultPairCreationConfig()
        );
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.createPairWithConfig(
            address(orderedAsset), address(0), 10_000, GENESIS_NUMERAIRE, GENESIS_ASSET, lp, defaultPairCreationConfig()
        );
    }

    function test_swapExactIn_reversedPairPaysWhatItsAddressOrderedTwinPays() public {
        uint256 assetOut = _swapExactIn(ordered, orderedNumeraire, orderedAsset, TRADE);
        assertGt(assetOut, 0);
        assertEq(_swapExactIn(reversed, reversedNumeraire, reversedAsset, TRADE), assetOut);
        uint256 numeraireOut = _swapExactIn(ordered, orderedAsset, orderedNumeraire, TRADE);
        assertGt(numeraireOut, 0);
        assertEq(_swapExactIn(reversed, reversedAsset, reversedNumeraire, TRADE), numeraireOut);
    }

    function test_swapExactOut_reversedPairPaysWhatItsAddressOrderedTwinPays() public {
        (uint256 spent, uint256 received) = _swapExactOut(ordered, orderedAsset, orderedNumeraire, TRADE, TRADE);
        assertGe(received, TRADE);
        (uint256 spentR, uint256 receivedR) = _swapExactOut(reversed, reversedAsset, reversedNumeraire, TRADE, TRADE);
        assertEq(spentR, spent);
        assertEq(receivedR, received);
        (spent, received) = _swapExactOut(ordered, orderedNumeraire, orderedAsset, 2 * TRADE, TRADE / 2);
        (spentR, receivedR) = _swapExactOut(reversed, reversedNumeraire, reversedAsset, 2 * TRADE, TRADE / 2);
        assertEq(spentR, spent);
        assertEq(receivedR, received);
    }

    function test_addLiquidity_reversedPairMintsWhatItsAddressOrderedTwinMints() public {
        (uint256 spentN, uint256 spentA, uint256 minted) =
            _addLiquidity(ordered, orderedNumeraire, orderedAsset, 20_000e18, 20_000e18);
        assertGt(minted, 0);
        (uint256 spentNR, uint256 spentAR, uint256 mintedR) =
            _addLiquidity(reversed, reversedNumeraire, reversedAsset, 20_000e18, 20_000e18);
        assertEq(spentNR, spentN);
        assertEq(spentAR, spentA);
        assertEq(mintedR, minted);
        (spentA, spentN, minted) = _addLiquidity(ordered, orderedAsset, orderedNumeraire, 5000e18, 20_000e18);
        (spentAR, spentNR, mintedR) = _addLiquidity(reversed, reversedAsset, reversedNumeraire, 5000e18, 20_000e18);
        assertEq(spentAR, spentA);
        assertEq(spentNR, spentN);
        assertEq(mintedR, minted);
    }

    function test_removeLiquidity_paysEachTokenOnItsOwnSideOfTheReversedPair() public {
        uint256 liquidity = lpOf(address(reversed)).balanceOf(lp) / 10;
        (uint256 assetOut, uint256 numeraireOut) =
            _removeLiquidity(ordered, orderedAsset, orderedNumeraire, liquidity, 0, 0);
        assertGt(numeraireOut, assetOut, "the 2:1 pool pays more numeraire than asset");
        (uint256 assetOutR, uint256 numeraireOutR) =
            _removeLiquidity(reversed, reversedAsset, reversedNumeraire, liquidity, assetOut, numeraireOut);
        assertEq(assetOutR, assetOut);
        assertEq(numeraireOutR, numeraireOut);
    }

    function test_quoter_reversedPairQuotesWhatItsAddressOrderedTwinQuotes() public view {
        address nO = address(orderedNumeraire);
        address aO = address(orderedAsset);
        address nR = address(reversedNumeraire);
        address aR = address(reversedAsset);
        address o = address(ordered);
        address r = address(reversed);
        assertEq(quoter.getAmountOut(r, aR, TRADE), quoter.getAmountOut(o, aO, TRADE));
        assertEq(quoter.getAmountOut(r, nR, TRADE), quoter.getAmountOut(o, nO, TRADE));
        assertEq(quoter.getAmountIn(r, aR, TRADE), quoter.getAmountIn(o, aO, TRADE));
        address[] memory pathO = _path(orderedAsset, ordered, orderedNumeraire);
        address[] memory pathR = _path(reversedAsset, reversed, reversedNumeraire);
        assertEq(quoter.getAmountsOut(TRADE, pathR)[1], quoter.getAmountsOut(TRADE, pathO)[1]);
        assertEq(quoter.getAmountsIn(TRADE, pathR)[0], quoter.getAmountsIn(TRADE, pathO)[0]);
        (uint128 outO,,,) = quoter.quoteAmountOut(o, aO, TRADE);
        (uint128 outR,,,) = quoter.quoteAmountOut(r, aR, TRADE);
        assertEq(outR, outO);
        (uint128 inO,) = quoter.quoteAmountIn(o, aO, TRADE);
        (uint128 inR,) = quoter.quoteAmountIn(r, aR, TRADE);
        assertEq(inR, inO);
        (, uint128 bySaltO,,,) = quoter.quoteAmountOutBySalt(aO, nO, 0, TRADE);
        (, uint128 bySaltR,,,) = quoter.quoteAmountOutBySalt(aR, nR, 0, TRADE);
        assertEq(bySaltR, bySaltO);
    }

    function test_getSwapInfo_readsTheDirectionFromTheReversedPair() public view {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(reversed), address(reversedAsset));
        assertEq(address(info.pair), address(reversed));
        assertTrue(info.isToken0Out, "the numeraire is token0 although its address is the higher one");
        info = quoter.getSwapInfo(address(reversed), address(reversedNumeraire));
        assertFalse(info.isToken0Out);
    }

    function test_quoteAmountOut_matchesTheRoutedSwapOnTheReversedPair() public {
        (uint128 quoted,,,) = quoter.quoteAmountOut(address(reversed), address(reversedAsset), TRADE);
        assertEq(_swapExactIn(reversed, reversedAsset, reversedNumeraire, TRADE), quoted);
        (quoted,,,) = quoter.quoteAmountOut(address(reversed), address(reversedNumeraire), TRADE);
        assertEq(_swapExactIn(reversed, reversedNumeraire, reversedAsset, TRADE), quoted);
    }

    function test_createPairWithConfig_usdAsToken0SeedsTheBtcPairThatTheBtcFirstOrderRefuses() public {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 btc, DecimalMockERC20 usd) = address(a) < address(b) ? (a, b) : (b, a);
        btc.setDecimals(8);
        usd.setDecimals(6);
        btc.mint(owner, 2e6);
        usd.mint(owner, 2000e6);
        btc.approve(address(factory), type(uint256).max);
        usd.approve(address(factory), type(uint256).max);

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        factory.createPairWithConfig(address(btc), address(usd), 10_000, 2e6, 2000e6, lp, defaultPairCreationConfig());

        (IUniPoolPair p,) = createOpenPair(factory, address(usd), address(btc), 10_000, 2000e6, 2e6, lp);
        (IERC20 token0,) = p.getTokens();
        assertEq(address(token0), address(usd));
        assertEq(p.getCurveStatus(), 0, "priced");

        usd.mint(trader, 10e6);
        vm.startPrank(trader);
        usd.approve(address(p), type(uint256).max);
        p.swap(SwapParams({ amountIn: 10e6, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        vm.stopPrank();
        assertGt(btc.balanceOf(trader), 0, "the pair trades");
    }
}
