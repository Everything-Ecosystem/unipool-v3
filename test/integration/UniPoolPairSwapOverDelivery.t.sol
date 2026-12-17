// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { ERC20 } from "@openzeppelin-contracts-5/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

contract OverDeliveringToken is ERC20 {
    address public surplusTarget;
    uint256 public surplus;

    constructor() ERC20("Over Delivering", "OVER") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setSurplus(address target, uint256 amount) external {
        (surplusTarget, surplus) = (target, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (to == surplusTarget && surplus != 0) super._update(address(0), to, surplus);
    }
}

contract SwapCallbackOverpayer is IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;
    uint256 public surplus;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setSurplus(uint256 amount) external {
        surplus = amount;
    }

    function swap(SwapParams calldata params) external {
        PAIR.swap(params);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, uint256(amount) + surplus);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IUniPoolSwapCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolPairSwapOverDeliveryTest is Test {
    uint128 internal constant AMOUNT_IN = 1000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);

    OverDeliveringToken internal token0;
    OverDeliveringToken internal token1;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;
    SwapCallbackOverpayer internal payer;

    function setUp() public {
        OverDeliveringToken a = new OverDeliveringToken();
        OverDeliveringToken b = new OverDeliveringToken();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), OnePercentGrid.TIER, 2_000_000e18, 1_000_000e18, lp
        );
        pair = UniPoolPair(address(p));
        payer = new SwapCallbackOverpayer(p);
        _fund(taker);
        _fund(address(payer));
    }

    function test_swap_callbackPayingOneWeiOverRevertsInsufficientInput() public {
        _assertCallbackOverpayRefused(true, 1);
        _assertCallbackOverpayRefused(false, 1);
    }

    function test_swap_callbackPayingTwiceTheInputRevertsInsufficientInput() public {
        _assertCallbackOverpayRefused(true, AMOUNT_IN);
        _assertCallbackOverpayRefused(false, AMOUNT_IN);
    }

    function test_swap_pullDeliveringOneWeiOverRevertsInsufficientInput() public {
        _assertPullOverDeliveryRefused(true);
        _assertPullOverDeliveryRefused(false);
    }

    function test_swap_cappedFillTicksPullDeliveringOneWeiOverRevertsInsufficientInput() public {
        SwapParams memory params = _swapParams(true, taker);
        _tokenIn(true).setSurplus(address(pair), 1);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.swap(params, 4);

        _tokenIn(true).setSurplus(address(pair), 0);
        uint256 balanceBefore = _tokenIn(true).balanceOf(address(pair));
        vm.prank(taker);
        pair.swap(params, 4);
        assertEq(_tokenIn(true).balanceOf(address(pair)) - balanceBefore, AMOUNT_IN, "the pair took the input alone");
    }

    function test_swapWithHint_pullDeliveringOneWeiOverRevertsInsufficientInput() public {
        SwapParams memory params = _swapParams(true, taker);
        _tokenIn(true).setSurplus(address(pair), 1);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.swapWithHint(params, 0);

        _tokenIn(true).setSurplus(address(pair), 0);
        uint256 balanceBefore = _tokenIn(true).balanceOf(address(pair));
        vm.prank(taker);
        pair.swapWithHint(params, 0);
        assertEq(_tokenIn(true).balanceOf(address(pair)) - balanceBefore, AMOUNT_IN, "the pair took the input alone");
    }

    function test_swap_paysTheTakerExactlyItsOutputAndTakesExactlyTheInputAtAFloorEqualToTheOutput() public {
        for (uint256 side; side < 2; ++side) {
            bool isToken0Out = side == 0;
            (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, AMOUNT_IN);
            assertGt(quoted, 0);
            SwapParams memory params = _swapParams(isToken0Out, taker);

            params.amountOut = quoted + 1;
            vm.prank(taker);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
            pair.swap(params);

            params.amountOut = quoted;
            OverDeliveringToken tokenOut = isToken0Out ? token0 : token1;
            uint256 takerOutBefore = tokenOut.balanceOf(taker);
            uint256 pairInBefore = _tokenIn(isToken0Out).balanceOf(address(pair));
            vm.prank(taker);
            pair.swap(params);
            assertEq(tokenOut.balanceOf(taker) - takerOutBefore, quoted);
            assertEq(_tokenIn(isToken0Out).balanceOf(address(pair)) - pairInBefore, AMOUNT_IN);
        }
    }

    function _assertCallbackOverpayRefused(bool isToken0Out, uint256 surplus) internal {
        SwapParams memory params = _swapParams(isToken0Out, address(payer));
        payer.setSurplus(surplus);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        payer.swap(params);

        payer.setSurplus(0);
        uint256 balanceBefore = _tokenIn(isToken0Out).balanceOf(address(pair));
        payer.swap(params);
        assertEq(
            _tokenIn(isToken0Out).balanceOf(address(pair)) - balanceBefore, AMOUNT_IN, "the pair took the input alone"
        );
    }

    function _assertPullOverDeliveryRefused(bool isToken0Out) internal {
        SwapParams memory params = _swapParams(isToken0Out, taker);
        _tokenIn(isToken0Out).setSurplus(address(pair), 1);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.swap(params);

        _tokenIn(isToken0Out).setSurplus(address(pair), 0);
        uint256 balanceBefore = _tokenIn(isToken0Out).balanceOf(address(pair));
        vm.prank(taker);
        pair.swap(params);
        assertEq(
            _tokenIn(isToken0Out).balanceOf(address(pair)) - balanceBefore, AMOUNT_IN, "the pair took the input alone"
        );
    }

    function _swapParams(bool isToken0Out, address to) internal pure returns (SwapParams memory params_) {
        params_ = SwapParams({ amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: isToken0Out, to: to, callBackData: "" });
    }

    function _tokenIn(bool isToken0Out) internal view returns (OverDeliveringToken token_) {
        token_ = isToken0Out ? token1 : token0;
    }

    function _fund(address who) internal {
        token0.mint(who, 1_000_000e18);
        token1.mint(who, 1_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }
}
