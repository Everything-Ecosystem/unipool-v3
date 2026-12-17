// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { TickGrid } from "../../src/UniPoolTypes.sol";
import { DefaultPairConfig } from "./PairCreationConfig.sol";

library OnePercentGrid {
    uint24 internal constant TIER = 10_000;
    uint64 internal constant LN_BASE = 9_950_330_853_168_083;
    int24 internal constant MIN_TICK = -3702;
    int24 internal constant MAX_TICK = 13_598;
    uint256 internal constant MIN_PRICE = 100;
    TickGrid internal constant GRID = TickGrid.wrap(
        uint128(DefaultPairConfig.TICK_RANGE_SIZE) << 112 | uint128(uint24(MAX_TICK)) << 88 | uint128(uint24(MIN_TICK))
            << 64 | uint128(LN_BASE)
    );
}
