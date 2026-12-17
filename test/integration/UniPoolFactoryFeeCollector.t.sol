// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryFeeCollectorTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant GENESIS = 1_000_000e18;

    address internal next = address(0xC011EC7);
    address internal later = address(0x1A7E2);

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _create() internal returns (IUniPoolPair created_) {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (created_,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );
    }

    function _swapToken1Out(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _earnFeesOnBothSides() internal returns (uint256 pending0_, uint256 pending1_) {
        _swapToken0Out(20_000e18);
        _swapToken1Out(40_000e18);
        pending0_ = _views().getRealizedFeeReserve(true);
        pending1_ = _views().getRealizedFeeReserve(false);
        assertGt(pending0_, 0, "no token0 fee is pending");
        assertGt(pending1_, 0, "no token1 fee is pending");
    }

    function _factoryCollectorEvents(Vm.Log[] memory logs) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(factory)) continue;
            if (logs[i].topics[0] == IUniPoolFactory.FeeCollectorUpdated.selector) ++count_;
        }
    }

    function test_setFeeCollector_emptyListSetsTheFactoryDefaultAndEmitsTheFactoryEvent() public {
        vm.expectEmit(true, true, true, true, address(factory));
        emit IUniPoolFactory.FeeCollectorUpdated(next);
        factory.setFeeCollector(next, new IUniPoolPair[](0));

        assertEq(factory.getFeeCollector(), next, "the factory default");
        assertEq(_views().getFeeCollector(), feeCollector, "a live pair keeps its collector");
    }

    function test_setFeeCollector_emptyListReachesThePairsCreatedAfterwards() public {
        IUniPoolPair before = _create();
        factory.setFeeCollector(next, new IUniPoolPair[](0));

        vm.recordLogs();
        IUniPoolPair created = _create();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(created.getFeeCollector(), next, "a new pair takes the new default");
        assertEq(before.getFeeCollector(), feeCollector, "a pair created before keeps the old one");
        uint256 announced;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(created)) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.FeeCollectorUpdated.selector) continue;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), next, "the baseline names the new default");
            ++announced;
        }
        assertEq(announced, 1, "the baseline announces the collector once");
    }

    function test_setFeeCollector_withAListLeavesTheFactoryDefaultAndEmitsNoFactoryEvent() public {
        vm.recordLogs();
        factory.setFeeCollector(later, _pairs());
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_factoryCollectorEvents(logs), 0, "the factory announces no new default");
        assertEq(factory.getFeeCollector(), feeCollector, "the factory default is untouched");
        assertEq(_views().getFeeCollector(), later, "the listed pair is switched");
        assertEq(_create().getFeeCollector(), feeCollector, "a new pair still takes the factory default");
    }

    function test_setFeeCollector_withAListSwitchesEveryListedPairAndNoOther() public {
        IUniPoolPair second = _create();
        IUniPoolPair third = _create();
        IUniPoolPair[] memory listed = new IUniPoolPair[](2);
        listed[0] = _views();
        listed[1] = third;

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.FeeCollectorUpdated(later);
        vm.expectEmit(true, true, true, true, address(third));
        emit IUniPoolPairCore.FeeCollectorUpdated(later);
        factory.setFeeCollector(later, listed);

        assertEq(_views().getFeeCollector(), later, "first listed pair");
        assertEq(third.getFeeCollector(), later, "second listed pair");
        assertEq(second.getFeeCollector(), feeCollector, "the pair left out of the list");
    }

    function test_setFeeCollector_pendingFeesGoToTheNewCollector() public {
        (uint256 pending0, uint256 pending1) = _earnFeesOnBothSides();
        uint256 old0 = token0.balanceOf(feeCollector);
        uint256 old1 = token1.balanceOf(feeCollector);

        factory.setFeeCollector(next, _pairs());
        vm.expectEmit(true, false, false, false, address(pair));
        emit IUniPoolPairCore.ProtocolFeesDistributed(next, 0, 0, 0, 0);
        pair.distributeProtocolFees();

        assertEq(token0.balanceOf(next), pending0, "token0 earned before the switch");
        assertEq(token1.balanceOf(next), pending1, "token1 earned before the switch");
        assertEq(token0.balanceOf(feeCollector), old0, "the old collector gets no token0");
        assertEq(token1.balanceOf(feeCollector), old1, "the old collector gets no token1");
        assertEq(_views().getRealizedFeeReserve(true), 0, "token0 pot paid out");
        assertEq(_views().getRealizedFeeReserve(false), 0, "token1 pot paid out");
    }

    function test_setFeeCollector_feesEarnedAfterTheSwitchGoToTheNewCollector() public {
        _earnFeesOnBothSides();
        pair.distributeProtocolFees();
        uint256 old0 = token0.balanceOf(feeCollector);
        uint256 old1 = token1.balanceOf(feeCollector);
        assertGt(old0, 0, "the genesis collector was paid token0 before the switch");
        assertGt(old1, 0, "the genesis collector was paid token1 before the switch");

        factory.setFeeCollector(next, _pairs());
        (uint256 pending0, uint256 pending1) = _earnFeesOnBothSides();
        pair.distributeProtocolFees();

        assertEq(token0.balanceOf(next), pending0, "token0 earned after the switch");
        assertEq(token1.balanceOf(next), pending1, "token1 earned after the switch");
        assertEq(token0.balanceOf(feeCollector), old0, "the old collector gets no more token0");
        assertEq(token1.balanceOf(feeCollector), old1, "the old collector gets no more token1");
    }

    function test_setFeeCollector_aMintAndABurnPayTheNewCollector() public {
        factory.setFeeCollector(next, _pairs());
        (uint256 pending0, uint256 pending1) = _earnFeesOnBothSides();
        uint256 old0 = token0.balanceOf(feeCollector);
        uint256 old1 = token1.balanceOf(feeCollector);

        (uint256 basis0, uint256 basis1) = _views().previewMintBasis();
        uint128 amount0 = 10_000e18;
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        token0.mint(maker, amount0);
        token1.mint(maker, amount1);
        vm.startPrank(maker);
        token0.approve(address(pair), amount0);
        token1.approve(address(pair), amount1);
        pair.mint(amount0, amount1, maker, "");
        vm.stopPrank();

        assertEq(token0.balanceOf(next), pending0, "the mint pays token0 to the new collector");
        assertEq(token1.balanceOf(next), pending1, "the mint pays token1 to the new collector");

        (uint256 more0, uint256 more1) = _earnFeesOnBothSides();
        uint256 minted = lpOf(address(pair)).balanceOf(maker);
        vm.prank(maker);
        pair.burn(minted, maker);

        assertEq(token0.balanceOf(next), pending0 + more0, "the burn pays token0 to the new collector");
        assertEq(token1.balanceOf(next), pending1 + more1, "the burn pays token1 to the new collector");
        assertEq(token0.balanceOf(feeCollector), old0, "the old collector gets no token0");
        assertEq(token1.balanceOf(feeCollector), old1, "the old collector gets no token1");
    }
}
