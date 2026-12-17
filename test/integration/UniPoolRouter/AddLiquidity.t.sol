// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterAddLiquidityTest is UniPoolRouterFixture {
    using SafeCastLib for uint256;

    uint128 internal constant ADD_DESIRED = 20_000e18;

    uint128 internal constant DISPLACE_IN = 20_000e18;

    uint256 internal constant WIDE = 1e30;

    uint256 internal constant ROUNDING = 1e6;

    uint256 internal constant ONE_BLOCK = 12;

    uint256 internal constant FLOOR_PCT = 99;

    uint256 internal constant IDLE_DEPOSITS = 40;

    uint256 internal constant IDLE_DESIRED = 1000e18;

    uint256 internal constant IDLE_STEP = 37e15;

    function setUp() public override {
        super.setUp();
        token0.mint(lp, 1_000_000e18);
        token1.mint(lp, 1_000_000e18);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _addLiquidity(uint256 vr0MaxDelta, uint256 vr1MaxDelta) internal {
        _addLiquidity(ADD_DESIRED, ADD_DESIRED, 0, 0, vr0MaxDelta, vr1MaxDelta);
    }

    function _addLiquidity(
        uint256 amount0,
        uint256 amount1,
        uint128 amount0Min,
        uint128 amount1Min,
        uint256 vr0MaxDelta,
        uint256 vr1MaxDelta
    ) internal {
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: amount0,
            amountBDesired: amount1,
            amountAMin: amount0Min,
            amountBMin: amount1Min,
            vrAMaxDelta: vr0MaxDelta,
            vrBMaxDelta: vr1MaxDelta,
            to: lp
        });
        bytes memory commands = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(lp);
        router.execute(commands, inputs);
    }

    function _expectSpreadTooHigh() internal {
        vm.expectRevert(IUniPoolModule.UniPoolModuleSpreadTooHigh.selector);
    }

    function _band() internal view returns (uint256 priceBuy_, uint256 priceSell_) {
        (priceBuy_, priceSell_) = IUniPoolPair(address(pair)).getPriceBand();
    }

    function test_addLiquidity_atRestPassesWithRoundingSlackOnly() public {
        uint256 supplyBefore = lpOf(address(pair)).totalSupply();
        _addLiquidity(ROUNDING, ROUNDING);
        assertGt(lpOf(address(pair)).totalSupply(), supplyBefore, "the proportional mint went through");
    }

    function test_addLiquidity_onAnIdlePoolPassesWithZeroSlack() public {
        uint256 decay = IUniPoolPair(address(pair)).getPriceDecay();
        for (uint256 i = 1; i <= IDLE_DEPOSITS; ++i) {
            vm.warp(vm.getBlockTimestamp() + decay + 1);
            _addLiquidity(IDLE_DESIRED + i * IDLE_STEP, IDLE_DESIRED + i * IDLE_STEP, 0, 0, 0, 0);
        }
    }

    function test_addLiquidity_token1OverSuppliedNeedsTheToken1Slack() public {
        (, uint256 priceSellBefore) = _band();
        _swapOnPair(DISPLACE_IN, true, trader);
        (, uint256 priceSellAfter) = _band();
        assertEq(priceSellAfter, priceSellBefore, "the band is frozen within the block");

        _expectSpreadTooHigh();
        _addLiquidity(WIDE, 0);

        _addLiquidity(0, WIDE);
    }

    function test_addLiquidity_token0OverSuppliedNeedsTheToken0Slack() public {
        (uint256 priceBuyBefore,) = _band();
        _swapOnPair(DISPLACE_IN, false, trader);
        (uint256 priceBuyAfter,) = _band();
        assertEq(priceBuyAfter, priceBuyBefore, "the band is frozen within the block");

        _expectSpreadTooHigh();
        _addLiquidity(0, WIDE);

        _addLiquidity(WIDE, 0);
    }

    function test_addLiquidity_afterDecayTheBandFollowsAndNoSlackIsNeeded() public {
        _swapOnPair(DISPLACE_IN, true, trader);
        vm.warp(vm.getBlockTimestamp() + IUniPoolPair(address(pair)).getPriceDecay() + 1);
        pair.updateState();
        _addLiquidity(ROUNDING, ROUNDING);
    }

    function test_addLiquidity_aDisplacementHeldIntoTheNextBlockPassesTheBandGuard() public {
        _swapOnPair(DISPLACE_IN, true, trader);
        (, uint256 priceSellFrozen) = _band();

        _expectSpreadTooHigh();
        _addLiquidity(ROUNDING, ROUNDING);

        vm.warp(vm.getBlockTimestamp() + ONE_BLOCK);
        _addLiquidity(ROUNDING, ROUNDING);

        (, uint256 priceSellAfter) = _band();
        assertLt(priceSellAfter, priceSellFrozen, "the mint's preamble moved the band onto the displaced spot");
    }

    function test_addLiquidity_aDisplacementHeldIntoTheNextBlockIsRefusedByTheAmountFloors() public {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint256 amount1 = uint256(ADD_DESIRED) * basis1 / basis0;
        uint128 amount0Min = (uint256(ADD_DESIRED) * FLOOR_PCT / 100).toUint128();
        uint128 amount1Min = (amount1 * FLOOR_PCT / 100).toUint128();

        _addLiquidity(ADD_DESIRED, amount1, amount0Min, amount1Min, ROUNDING, ROUNDING);

        _swapOnPair(DISPLACE_IN, true, trader);
        vm.warp(vm.getBlockTimestamp() + ONE_BLOCK);

        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        _addLiquidity(ADD_DESIRED, amount1, amount0Min, amount1Min, WIDE, WIDE);
    }

    function _divergeIndices() internal {
        _openToken0Loan(borrower, 10_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    function _addLiquidityMinted(uint128 amountADesired, uint128 amountBDesired) internal returns (uint256 minted_) {
        uint256 before = lpOf(address(pair)).balanceOf(lp);
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: amountADesired,
            amountBDesired: amountBDesired,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: ROUNDING,
            vrBMaxDelta: ROUNDING,
            to: lp
        });
        bytes memory commands = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(lp);
        router.execute(commands, inputs);
        minted_ = lpOf(address(pair)).balanceOf(lp) - before;
    }

    function test_addLiquidity_quotesFromMintBasisWhenIndicesDiverge() public {
        _divergeIndices();
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        assertGt(basis0 * reserve1, basis1 * reserve0);

        uint256 bal0Before = token0.balanceOf(lp);
        uint256 bal1Before = token1.balanceOf(lp);
        uint256 minted = _addLiquidityMinted(ADD_DESIRED, ADD_DESIRED);

        assertGt(minted, 0);
        assertEq(bal0Before - token0.balanceOf(lp), ADD_DESIRED);
        assertEq(bal1Before - token1.balanceOf(lp), (uint256(ADD_DESIRED) * basis1) / basis0);
    }

    function test_addLiquidity_keepsSpotWhenIndicesDiverge() public {
        _divergeIndices();
        (uint256 reserve0Before, uint256 reserve1Before) = IUniPoolPair(address(pair)).getReserves();
        _addLiquidityMinted(ADD_DESIRED, ADD_DESIRED);
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        assertApproxEqAbs(reserve0 * reserve1Before, reserve1 * reserve0Before, reserve0Before + reserve1Before);
    }

    function test_addLiquidity_quotesTheAccruedBasisWithoutAPriorPoke() public {
        _openToken0Loan(borrower, 10_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        (uint256 stale0, uint256 stale1) = IUniPoolPair(address(pair)).getMintBasis();
        (uint256 fresh0, uint256 fresh1) = IUniPoolPair(address(pair)).previewMintBasis();
        assertTrue(fresh0 * stale1 != fresh1 * stale0);

        uint256 bal1Before = token1.balanceOf(lp);
        uint256 minted = _addLiquidityMinted(ADD_DESIRED, ADD_DESIRED);
        assertGt(minted, 0);
        assertEq(bal1Before - token1.balanceOf(lp), (uint256(ADD_DESIRED) * fresh1) / fresh0);
    }

    function test_addLiquidity_stillQuotesFromReservesAtGenesisIndex() public {
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        assertEq(basis0, reserve0);
        assertEq(basis1, reserve1);

        uint256 bal1Before = token1.balanceOf(lp);
        _addLiquidityMinted(ADD_DESIRED, ADD_DESIRED);
        assertEq(bal1Before - token1.balanceOf(lp), (uint256(ADD_DESIRED) * reserve1) / reserve0);
    }
}
