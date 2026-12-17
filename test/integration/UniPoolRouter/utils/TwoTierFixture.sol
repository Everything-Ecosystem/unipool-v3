// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { Commands } from "../../../../src/UniPoolRouter/Commands.sol";
import { PairCreationConfig } from "../../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../../src/interfaces/IUniPoolPair.sol";
import { lpOf } from "../../../utils/LPToken.sol";
import { createOpenPairWithConfig } from "../../../utils/OpenPair.sol";
import { unguardedPairCreationConfig } from "../../../utils/PairCreationConfig.sol";
import { MockERC20 } from "../../UniPoolPairOrders.t.sol";
import { UniPoolRouterFixture } from "./RouterFixture.sol";

abstract contract UniPoolRouterTwoTierFixture is UniPoolRouterFixture {
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_OUT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));
    bytes internal constant ADD_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
    bytes internal constant REMOVE_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));

    uint24 internal constant COARSE_TIER = 10_000;
    uint24 internal constant FINE_TIER = 100;
    uint256 internal constant BAND_SLACK = 1e30;

    struct PairState {
        uint256 reserve0;
        uint256 reserve1;
        uint256 balance0;
        uint256 balance1;
        uint256 lpSupply;
    }

    IUniPoolPair internal coarse;
    IUniPoolPair internal fine;
    IUniPoolPair internal coarseBC;
    IUniPoolPair internal fineBC;

    function setUp() public virtual override {
        super.setUp();
        coarse = IUniPoolPair(address(pair));
        coarseBC = pairBC;

        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.borrowRisk.tickRangeSize = 255;
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 2_500_000e18);
        tokenC.mint(owner, 1_500_000e18);
        (fine,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), FINE_TIER, 2_000_000e18, 1_000_000e18, lp, config
        );
        (fineBC,) = createOpenPairWithConfig(
            factory, address(token1), address(tokenC), FINE_TIER, 1_500_000e18, 1_500_000e18, lp, config
        );

        IUniPoolPair[] memory all = new IUniPoolPair[](4);
        (all[0], all[1], all[2], all[3]) = (coarse, fine, coarseBC, fineBC);
        factory.setSwapPriceToleranceBps(type(uint16).max, all);

        _fund(trader);
        _fund(lp);
    }

    function _fund(address who) internal {
        MockERC20[3] memory tokens = [token0, token1, tokenC];
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i].mint(who, 10_000_000e18);
            vm.prank(who);
            tokens[i].approve(address(router), type(uint256).max);
        }
    }

    function _hop(address tokenIn, IUniPoolPair via, address tokenOut) internal pure returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (tokenIn, address(via), tokenOut);
    }

    function _hops(address tokenIn, IUniPoolPair first, address mid, IUniPoolPair second, address tokenOut)
        internal
        pure
        returns (address[] memory path_)
    {
        path_ = new address[](5);
        (path_[0], path_[1], path_[2], path_[3], path_[4]) = (tokenIn, address(first), mid, address(second), tokenOut);
    }

    function _swapIn(address caller, address[] memory path, uint256 amountIn, uint128 amountOutMin, address to)
        internal
    {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(amountIn, amountOutMin, path, to, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(caller);
        router.execute(SWAP_IN, inputs);
    }

    function _swapOut(address caller, address[] memory path, uint256 amountIn, uint128 amountOut, address to) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(amountIn, amountOut, path, to, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(caller);
        router.execute(SWAP_OUT, inputs);
    }

    function _addInputs(IUniPoolPair target, address tokenA, address tokenB, uint256 amountA, uint256 amountB)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(target),
                tokenA: tokenA,
                tokenB: tokenB,
                amountADesired: amountA,
                amountBDesired: amountB,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: BAND_SLACK,
                vrBMaxDelta: BAND_SLACK,
                to: lp
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _removeInputs(IUniPoolPair target, address tokenA, address tokenB, uint256 liquidity)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(target),
                tokenA: tokenA,
                tokenB: tokenB,
                liquidity: liquidity,
                amountAMin: 0,
                amountBMin: 0,
                to: lp
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _state(IUniPoolPair p) internal view returns (PairState memory state_) {
        (IERC20 pairToken0, IERC20 pairToken1) = p.getTokens();
        (state_.reserve0, state_.reserve1) = p.getReserves();
        state_.balance0 = pairToken0.balanceOf(address(p));
        state_.balance1 = pairToken1.balanceOf(address(p));
        state_.lpSupply = lpOf(address(p)).totalSupply();
    }

    function _assertUntouched(IUniPoolPair p, PairState memory before, string memory label) internal view {
        PairState memory current = _state(p);
        assertEq(current.reserve0, before.reserve0, string.concat(label, " reserve0"));
        assertEq(current.reserve1, before.reserve1, string.concat(label, " reserve1"));
        assertEq(current.balance0, before.balance0, string.concat(label, " balance0"));
        assertEq(current.balance1, before.balance1, string.concat(label, " balance1"));
        assertEq(current.lpSupply, before.lpSupply, string.concat(label, " LP supply"));
    }

    function _assertNotShort(IUniPoolPair p, string memory label) internal view {
        (IERC20 pairToken0, IERC20 pairToken1) = p.getTokens();
        _assertPairNotShort(p, pairToken0, true, string.concat(label, " token0"));
        _assertPairNotShort(p, pairToken1, false, string.concat(label, " token1"));
    }

    function _assertRouterEmpty() internal view {
        assertEq(token0.balanceOf(address(router)), 0, "token0 strands on the router");
        assertEq(token1.balanceOf(address(router)), 0, "token1 strands on the router");
        assertEq(tokenC.balanceOf(address(router)), 0, "tokenC strands on the router");
    }
}
