// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/Test.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract AddLiquidityBandSlackOrientationTest is UniPoolRouterFixture {
    bytes internal constant ADD = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));

    uint128 internal constant ADD_DESIRED = 20_000e18;
    uint128 internal constant DISPLACE_IN = 20_000e18;
    uint256 internal constant WIDE = 1e30;
    uint256 internal constant HALF_RANGE = 1 << 255;

    function setUp() public override {
        super.setUp();
        token0.mint(lp, 1_000_000e18);
        token1.mint(lp, 1_000_000e18);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _execute(bool token0First, uint256 slackOfToken0, uint256 slackOfToken1) internal {
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: token0First ? address(token0) : address(token1),
            tokenB: token0First ? address(token1) : address(token0),
            amountADesired: ADD_DESIRED,
            amountBDesired: ADD_DESIRED,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: token0First ? slackOfToken0 : slackOfToken1,
            vrBMaxDelta: token0First ? slackOfToken1 : slackOfToken0,
            to: lp
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(lp);
        router.execute(ADD, inputs);
    }

    function _add(bool token0First, uint256 slackOfToken0, uint256 slackOfToken1) internal returns (uint256 minted_) {
        uint256 before = lpOf(address(pair)).balanceOf(lp);
        _execute(token0First, slackOfToken0, slackOfToken1);
        minted_ = lpOf(address(pair)).balanceOf(lp) - before;
    }

    function _expectSpreadTooHigh() internal {
        vm.expectRevert(IUniPoolModule.UniPoolModuleSpreadTooHigh.selector);
    }

    function test_addLiquidity_unorderedTokens_token1OverSuppliedNeedsTheSlackNamedForToken1() public {
        _swapOnPair(DISPLACE_IN, true, trader);

        _expectSpreadTooHigh();
        _execute(false, WIDE, 0);

        assertGt(_add(false, 0, WIDE), 0, "token1's own slack admits the mint");
    }

    function test_addLiquidity_unorderedTokens_token0OverSuppliedNeedsTheSlackNamedForToken0() public {
        _swapOnPair(DISPLACE_IN, false, trader);

        _expectSpreadTooHigh();
        _execute(false, 0, WIDE);

        assertGt(_add(false, WIDE, 0), 0, "token0's own slack admits the mint");
    }

    function test_addLiquidity_unorderedTokens_noSlackIsRefusedOnEitherDisplacement() public {
        uint256 snapshot = vm.snapshotState();
        _swapOnPair(DISPLACE_IN, true, trader);
        _expectSpreadTooHigh();
        _execute(false, 0, 0);

        vm.revertToState(snapshot);
        _swapOnPair(DISPLACE_IN, false, trader);
        _expectSpreadTooHigh();
        _execute(false, 0, 0);
    }

    function test_addLiquidity_eitherTokenOrderMintsTheSameForTheSamePerTokenSlacks() public {
        _swapOnPair(DISPLACE_IN, true, trader);
        uint256 snapshot = vm.snapshotState();

        uint256 ordered = _add(true, 0, WIDE);
        vm.revertToState(snapshot);
        uint256 unordered = _add(false, 0, WIDE);

        assertGt(ordered, 0, "the ordered deposit minted");
        assertEq(unordered, ordered, "naming the tokens in the other order mints the same");
    }

    function test_addLiquidity_aSlackOfTheWholeRangeOnTheToken1EdgePanicsInsteadOfMeaningNoLimit() public {
        vm.expectRevert(stdError.arithmeticError);
        _execute(true, 0, type(uint256).max);

        vm.expectRevert(stdError.arithmeticError);
        _execute(false, 0, type(uint256).max);
    }

    function test_addLiquidity_aSlackOfTheWholeRangeOnTheToken0EdgePanicsInsteadOfMeaningNoLimit() public {
        vm.expectRevert(stdError.arithmeticError);
        _execute(true, type(uint256).max, 0);

        vm.expectRevert(stdError.arithmeticError);
        _execute(false, type(uint256).max, 0);
    }

    function test_addLiquidity_aSlackOfHalfTheRangeOnBothEdgesAdmitsADisplacedMint() public {
        _swapOnPair(DISPLACE_IN, true, trader);

        assertGt(_add(true, HALF_RANGE, HALF_RANGE), 0, "half the range is a slack no price exceeds");
    }
}
