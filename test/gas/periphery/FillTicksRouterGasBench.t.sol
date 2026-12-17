// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { TickFill } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { CurvePresets } from "../fixtures/CurvePresets.sol";
import { GasBenchGrids } from "../fixtures/GasBenchGrids.sol";

contract FillTicksRouterGasBenchTest is GasBenchGrids {
    uint128 internal constant FILL_OFFER = 50_000_000e18;

    UniPoolRouter internal router;

    function setUp() public override {
        super.setUp();
        router = deployRouter(
            owner,
            address(factory),
            address(new DeployPermit2().deployPermit2()),
            address(new WETH9()),
            address(0xE450),
            address(0),
            address(0)
        );
    }

    function _placesEvery(int24[] memory ticks, uint8 orderTypes) internal returns (bool ok_) {
        for (uint256 i; i < ticks.length; ++i) {
            if (
                orderTypes & UNLENT != 0
                    && !_places(
                        abi.encodeCall(IUniPoolPairCore.placeOrder, (true, ticks[i], WALL_SIZE, false, address(0)))
                    )
            ) return false;
            if (
                orderTypes & LENT != 0
                    && !_places(
                        abi.encodeCall(IUniPoolPairCore.placeOrder, (true, ticks[i], WALL_SIZE, true, address(0)))
                    )
            ) return false;
            if (
                orderTypes & LIQUIDITY != 0
                    && !_places(
                        abi.encodeCall(IUniPoolPairCore.placeLiquidity, (ticks[i], WALL_SIZE, 0, 0, address(0)))
                    )
            ) return false;
        }
        ok_ = true;
    }

    function _places(bytes memory data) internal returns (bool ok_) {
        vm.prank(maker);
        (ok_,) = address(pair).call(data);
    }

    function _book(uint256 n, uint8 orderTypes)
        internal
        returns (bool ok_, TickFill[] memory fills_, uint128 amountIn_)
    {
        int24[] memory ticks = _ticksDown(_spotTick() - 1, n);
        if (!_placesEvery(ticks, orderTypes)) return (false, fills_, 0);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
        fills_ = new TickFill[](n);
        uint256 total;
        for (uint256 i; i < n; ++i) {
            (uint128 out, uint128 used) = pair.quoteFillTick(true, ticks[i], FILL_OFFER);
            fills_[i] = TickFill({ tick: ticks[i], amountOut: out - out / 200 });
            total += used;
        }
        amountIn_ = uint128(total + total / 100);
        ok_ = true;
    }

    function _chain(TickFill[] memory fills, uint128 amountIn)
        internal
        view
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        uint256 n = fills.length;
        commands_ = new bytes(n + 1);
        inputs_ = new bytes[](n + 1);
        for (uint256 i; i < n; ++i) {
            commands_[i] = bytes1(uint8(Commands.UNIPOOL_FILL_TICK));
            inputs_[i] = abi.encode(
                address(pair),
                true,
                fills[i].tick,
                i == 0 ? uint256(amountIn) : ActionConstants.CONTRACT_BALANCE,
                fills[i].amountOut,
                taker,
                i == 0 ? IUniPoolModule.PaymentType.TransferFrom : IUniPoolModule.PaymentType.Transfer
            );
        }
        commands_[n] = bytes1(uint8(Commands.SWEEP));
        inputs_[n] = abi.encode(address(token1), taker, uint256(0), uint256(0));
    }

    function _batch(TickFill[] memory fills, uint128 amountIn)
        internal
        view
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        commands_ = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FILL_TICKS)), bytes1(uint8(Commands.SWEEP)));
        inputs_ = new bytes[](2);
        inputs_[0] =
            abi.encode(address(pair), true, uint256(amountIn), fills, taker, IUniPoolModule.PaymentType.TransferFrom);
        inputs_[1] = abi.encode(address(token1), taker, uint256(0), uint256(0));
    }

    function _execute(bytes memory commands, bytes[] memory inputs, uint256 n)
        internal
        returns (uint256 gas_, uint256 out_)
    {
        bytes memory data = abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs);
        uint256 before = token0.balanceOf(taker);
        vm.recordLogs();
        vm.prank(taker);
        (gas_,) = _measureCall(address(router), data);
        (uint256 ticks,,) = _fillCounts();
        assertEq(ticks, n, "every wall of the book fills");
        assertEq(token1.balanceOf(address(router)), 0, "the sweep leaves nothing on the router");
        out_ = token0.balanceOf(taker) - before;
        _assertPoolNotShort("after the fills");
    }

    function _row(string memory book, uint8 orderTypes, uint256 n) internal {
        string memory variant = string.concat(vm.toString(n), " walls, ", book);
        (bool ok, TickFill[] memory fills, uint128 amountIn) = _book(n, orderTypes);
        if (!ok) {
            _recordSkip("ROUTER-15", _at(string.concat(variant, ", UNIPOOL_FILL_TICK each")), "a wall is refused");
            _recordSkip("ROUTER-15", _at(string.concat(variant, ", UNIPOOL_FILL_TICKS")), "a wall is refused");
            return;
        }
        uint256 snap = vm.snapshotState();
        (bytes memory commands, bytes[] memory inputs) = _chain(fills, amountIn);
        (uint256 chainGas, uint256 chainOut) = _execute(commands, inputs, n);
        vm.revertToState(snap);
        (commands, inputs) = _batch(fills, amountIn);
        (uint256 batchGas, uint256 batchOut) = _execute(commands, inputs, n);
        assertEq(batchOut, chainOut, "the batch delivers what the chain delivers");
        if (n > 1) assertLt(batchGas, chainGas, "the batch costs less than the chain");
        _record("ROUTER-15", _at(string.concat(variant, ", UNIPOOL_FILL_TICK each")), chainGas);
        _record("ROUTER-15", _at(string.concat(variant, ", UNIPOOL_FILL_TICKS")), batchGas);
    }

    function _rows() internal {
        vm.startPrank(taker);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        uint256[5] memory ns = [uint256(1), 2, 5, 10, 20];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            _row("unlent", UNLENT, ns[i]);
            vm.revertToState(root);
            _row("unlent, lent and liquidity", UNLENT | LENT | LIQUIDITY, ns[i]);
            vm.revertToState(root);
        }
    }

    function test_gas_routerFillTicks_chainAgainstOneCommandOnEveryCurve_empty() public {
        _onEveryCurveOf(CurvePresets.every(), OnePercentGrid.TIER, _rows);
    }

    function test_gas_routerFillTicks_chainAgainstOneCommandOnEveryGrid_empty() public {
        uint24[5] memory tiers =
            [FINEST_TIER, BASIS_POINT_TIER, FIVE_BASIS_POINTS_TIER, TEN_BASIS_POINTS_TIER, THIRTY_BASIS_POINTS_TIER];
        for (uint256 i; i < tiers.length; ++i) {
            _onEveryCurveOf(_theDefaultCurve(), tiers[i], _rows);
        }
    }
}
