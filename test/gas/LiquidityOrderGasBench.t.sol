// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLiquidityTransferCallback } from "../../src/interfaces/IUniPoolPairLiquidityTransferCallback.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";

contract GasBenchLiquidityReceiver is IUniPoolPairLiquidityTransferCallback {
    function uniPoolPairLiquidityTransferCallback(address, int24, uint128, bytes calldata) external pure { }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId || id == type(IUniPoolPairLiquidityTransferCallback).interfaceId;
    }
}

contract LiquidityOrderGasBenchTest is GasBenchFixture {
    function _measurePlace(
        string memory id,
        string memory variant,
        address who,
        int24 tick,
        uint128 amount0,
        uint128 amount1
    ) internal {
        bytes memory ret = _recordCallAs(
            id,
            variant,
            who,
            address(pair),
            abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, amount0, amount1, 0, address(0)))
        );
        (uint128 shares,,) = abi.decode(ret, (uint128, uint128, uint128));
        assertGt(shares, 0, string.concat(id, ": shares minted"));
    }

    function _measureClose(string memory id, string memory variant, address who, int24 tick, uint256 fractionWad)
        internal
    {
        _recordCallAs(
            id,
            variant,
            who,
            address(pair),
            abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, fractionWad, address(0)))
        );
    }

    function _deposit(address who, int24 tick, uint128 amount0) internal {
        vm.prank(who);
        pair.placeLiquidity(tick, amount0, 0, 0, address(0));
    }

    function _fillTick(int24 tick, uint128 amountIn) internal {
        vm.prank(taker2);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker2 }));
    }

    function _oneSided(State state) internal {
        int24 tick = _spotTick() - 2;
        _enterState(state);
        _measurePlace("LIQ-ORDER-01", "one-sided, new cell", maker, tick, WALL_SIZE, 0);
    }

    function test_gas_placeLiquidity_oneSided_empty() public {
        _oneSided(State.Empty);
    }

    function test_gas_liquidityOps_withDueTicks_due() public {
        int24 st = _spotTick();
        _deposit(maker, st - 10, WALL_SIZE);
        _enterState(State.Due);
        uint256 root = vm.snapshotState();
        _measurePlace("LIQ-ORDER-01", "one-sided, new cell", maker2, st - 14, WALL_SIZE, 0);
        vm.revertToState(root);
        _measureClose("LIQ-ORDER-03", "whole, unfilled", maker, st - 10, 1e18);
    }

    function test_gas_placeLiquidity_oneSided_loans() public {
        _oneSided(State.Loans);
    }

    function test_gas_placeLiquidity_twoSidedJoin_empty() public {
        int24 tick = _spotTick();
        _deposit(maker, tick, WALL_SIZE);
        _fillTick(tick, 5000e18);
        assertGt(pair.getFlipCell(tick).idle1 + pair.getExecBucketDead(tick, false).potNorm, 0, "the cell holds token1");
        _measurePlace("LIQ-ORDER-01", "two-sided join", maker2, tick, WALL_SIZE, WALL_SIZE);
    }

    function test_gas_placeLiquidity_existingOrNewCell_empty() public {
        _onReferenceOnly();
        int24 tick = _spotTick() - 2;
        _deposit(maker, tick, WALL_SIZE);
        uint256 root = vm.snapshotState();
        _measurePlace("LIQ-ORDER-02", "cell with shares, other owner", maker2, tick, WALL_SIZE, 0);
        vm.revertToState(root);
        _measurePlace("LIQ-ORDER-02", "cell with shares, same owner", maker, tick, WALL_SIZE, 0);
        vm.revertToState(root);
        _measurePlace("LIQ-ORDER-02", "new cell, owner with a position", maker, tick - 1, WALL_SIZE, 0);
    }

    function test_gas_closeLiquidity_wholeOrFraction_empty() public {
        int24 tick = _spotTick() - 2;
        _deposit(maker, tick, WALL_SIZE);
        uint256 root = vm.snapshotState();
        _measureClose("LIQ-ORDER-03", "whole, unfilled", maker, tick, 1e18);
        vm.revertToState(root);
        _measureClose("LIQ-ORDER-03", "half, unfilled", maker, tick, 5e17);
    }

    function test_gas_closeLiquidity_afterAFlipOrShared_empty() public {
        _onReferenceOnly();
        int24 tick = _spotTick() - 2;
        _deposit(maker, tick, WALL_SIZE);
        _deposit(maker2, tick, WALL_SIZE);
        _fillTick(tick, 5000e18);
        uint256 root = vm.snapshotState();
        _measureClose("LIQ-ORDER-04", "whole, flipped cell, not last", maker, tick, 1e18);
        _measureClose("LIQ-ORDER-04", "whole, flipped cell, last", maker2, tick, 1e18);
        vm.revertToState(root);
        _measureClose("LIQ-ORDER-04", "half, flipped cell", maker, tick, 5e17);
    }

    function test_gas_closeLiquidity_drainedSlotThenPlace_empty() public {
        _onReferenceOnly();
        int24 tick = _spotTick() - 2;
        _deposit(maker, tick, WALL_SIZE);
        _fillTick(tick, 100_000e18);
        _measureClose("LIQ-ORDER-05", "whole, after a drain", maker, tick, 1e18);
        int24 next = tick - 1;
        _deposit(maker, next, WALL_SIZE);
        _fillTick(next, 100_000e18);
        _measurePlaceOrder("LIQ-ORDER-05", "placeOrder into the drained slot", maker2, next, WALL_SIZE, false);
    }

    function test_gas_closeLiquidity_onAMixedTickAfterAPartialFill_empty() public {
        _onReferenceOnly();
        int24 tick = _spotTick() - 2;
        _placeWall(true, tick, UNLENT | LENT | LIQUIDITY, WALL_SIZE);
        _fillTick(tick, 10_000e18);
        _measureClose("LIQ-ORDER-06", "whole, all-three tick", maker, tick, 1e18);
    }

    function _measureTransfer(string memory variant, int24 tick, address to) internal {
        uint128 shares = pair.getLiquidityPosition(maker, tick).shares;
        _recordCallAs(
            "LIQ-ORDER-07",
            variant,
            maker,
            address(pair),
            abi.encodeCall(IUniPoolPairCore.transferLiquidity, (tick, shares, to, ""))
        );
        assertEq(pair.getLiquidityPosition(to, tick).shares, shares, "LIQ-ORDER-07: the shares moved");
    }

    function test_gas_transferLiquidity_recipients_empty() public {
        _onReferenceOnly();
        int24 tick = _spotTick() - 2;
        _deposit(maker, tick, WALL_SIZE);
        uint256 root = vm.snapshotState();
        _measureTransfer("to a new holder", tick, maker2);
        vm.revertToState(root);
        _deposit(maker2, tick - 1, WALL_SIZE);
        _measureTransfer("to a holder with a position", tick, maker2);
        vm.revertToState(root);
        _measureTransfer("to a callback contract", tick, address(new GasBenchLiquidityReceiver()));
    }
}
