// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";

/// @notice A capacity model that reverts with the context the pair built for a borrow query at `captureTick` (the
/// queries at other ticks are answered unbounded) or for any lent placement, so a test reads the exact context a
/// borrow, one leg of a multi-loan borrow, a loan-tick move or a lent placement prices — the context a capacity hint
/// is recorded on.
contract CapacityContextSpy is ICapacityModel {
    error CapturedBorrow(BorrowCapacityContext ctx);
    error CapturedOrder(OrderCapacityContext ctx);

    int24 internal immutable CAPTURE_TICK;

    constructor(int24 captureTick) {
        CAPTURE_TICK = captureTick;
    }

    function grossBorrowCapacity(BorrowCapacityContext calldata ctx) external view returns (uint256, uint256) {
        if (ctx.tick != CAPTURE_TICK) return (type(uint128).max, type(uint128).max);
        revert CapturedBorrow(ctx);
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata ctx, uint256, uint256)
        external
        view
        returns (uint256, uint256)
    {
        if (ctx.tick != CAPTURE_TICK) return (type(uint128).max, type(uint128).max);
        revert CapturedBorrow(ctx);
    }

    function grossOrderCapacity(OrderCapacityContext calldata ctx) external pure returns (uint256, uint256) {
        revert CapturedOrder(ctx);
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata ctx, uint256, uint256)
        external
        pure
        returns (uint256, uint256)
    {
        revert CapturedOrder(ctx);
    }
}
