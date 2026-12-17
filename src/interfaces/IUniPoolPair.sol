// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IUniPoolPairCore } from "./IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "./IUniPoolPairViews.sol";

/**
 * @title UniPool Pair Interface
 * @notice Interface for UniPool liquidity pairs that represent trading pairs with lending functionality; the
 * long-tail views resolve through the pair's fallback to the {UniPoolPairViews} satellite.
 */
interface IUniPoolPair is IUniPoolPairCore, IUniPoolPairViews { }
