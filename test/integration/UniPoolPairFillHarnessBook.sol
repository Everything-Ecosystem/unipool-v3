// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairFillHarness } from "../harness/UniPoolPairFillHarness.t.sol";
import { OrderBook } from "../utils/OrderBook.sol";

library FillHarnessBook {
    function memberResting(UniPoolPairFillHarness pair, uint256 orderId)
        internal
        view
        returns (uint256 principal_, uint256 shares_, uint256 value_)
    {
        (principal_, shares_, value_) = pair.memberResting(OrderBook.batchOf(address(pair), orderId), orderId);
    }

    function memberOutput(UniPoolPairFillHarness pair, uint256 orderId) internal view returns (uint256 output_) {
        output_ = pair.memberOutput(OrderBook.batchOf(address(pair), orderId), orderId);
    }
}
