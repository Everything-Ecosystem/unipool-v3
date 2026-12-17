// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract RemoveLiquiditySlippageFloorsTest is UniPoolRouterFixture {
    bytes internal constant REMOVE = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));

    IERC20 internal lpToken;
    uint256 internal liquidity;

    function setUp() public override {
        super.setUp();
        lpToken = lpOf(address(pair));
        liquidity = lpToken.balanceOf(lp) / 10;
        vm.prank(lp);
        lpToken.approve(address(router), type(uint256).max);
    }

    function test_removeLiquidity_floorsAtTheOutputs_passInBothTokenOrders() public {
        (uint256 out0, uint256 out1) = _previewedOutputs();
        uint256 token0Before = token0.balanceOf(lp);
        uint256 token1Before = token1.balanceOf(lp);

        uint256 snapshot = vm.snapshotState();
        _remove(address(token0), address(token1), out0, out1);
        assertEq(token0.balanceOf(lp) - token0Before, out0, "token0 named first: paid at its floor");
        assertEq(token1.balanceOf(lp) - token1Before, out1, "token1 named second: paid at its floor");
        vm.revertToState(snapshot);

        _remove(address(token1), address(token0), out1, out0);
        assertEq(token0.balanceOf(lp) - token0Before, out0, "token0 named second: paid at its floor");
        assertEq(token1.balanceOf(lp) - token1Before, out1, "token1 named first: paid at its floor");
    }

    function test_removeLiquidity_firstTokenOneWeiBelowItsFloor_revertsSlippageTooHighInBothTokenOrders() public {
        (uint256 out0, uint256 out1) = _previewedOutputs();

        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        _remove(address(token0), address(token1), out0 + 1, 0);

        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        _remove(address(token1), address(token0), out1 + 1, 0);
    }

    function test_removeLiquidity_secondTokenOneWeiBelowItsFloor_revertsSlippageTooHighInBothTokenOrders() public {
        (uint256 out0, uint256 out1) = _previewedOutputs();

        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        _remove(address(token0), address(token1), 0, out1 + 1);

        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        _remove(address(token1), address(token0), 0, out0 + 1);
    }

    function _previewedOutputs() internal returns (uint256 out0_, uint256 out1_) {
        uint256 token0Before = token0.balanceOf(lp);
        uint256 token1Before = token1.balanceOf(lp);
        uint256 snapshot = vm.snapshotState();
        _remove(address(token0), address(token1), 0, 0);
        out0_ = token0.balanceOf(lp) - token0Before;
        out1_ = token1.balanceOf(lp) - token1Before;
        vm.revertToState(snapshot);
        assertGt(out1_, 0, "setup: the removal pays token1");
        assertGt(out0_, out1_ + 1, "setup: the two outputs differ, so a swapped floor is told apart");
    }

    function _remove(address tokenA, address tokenB, uint256 amountAMin, uint256 amountBMin) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(pair),
                tokenA: tokenA,
                tokenB: tokenB,
                liquidity: liquidity,
                amountAMin: amountAMin,
                amountBMin: amountBMin,
                to: ActionConstants.MSG_SENDER
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(lp);
        router.execute(REMOVE, inputs);
    }
}
