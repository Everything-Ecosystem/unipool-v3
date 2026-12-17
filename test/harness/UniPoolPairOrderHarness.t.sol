// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/// @notice A snapshot of one token side's supply/order ledger, read straight out of the pair's namespaced storage.
struct Ledger {
    uint128 pricingReserve;
    uint128 reserveShares;
    uint128 collateralBalance;
    uint128 orderBalance;
    uint256 supplyIndex;
    uint256 totalSupplyShares;
    uint256 totalBorrowed;
}

/// @title Ledger harness pair: `UniPoolPair` plus raw read-only windows into the two-ledger + order state.
/// @dev The production interface does not expose `reserveShares` / `totalSupplyShares`, but the
/// order-safety assertions (order capital lands in `totalSupplyShares` + `orderBalance` and NEVER in `reserveShares`)
/// need them. Reads them through the exact same {UniPoolPairUtils._getMainStorage} accessor the contract uses (fixed
/// ERC-7201 slot) — no hand-computed offsets, no production-code change. Layout identical → deploy-compatible.
contract UniPoolPairOrderHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function ledger0() external view returns (Ledger memory l_) {
        l_ = _read(Utils._getMainStorage().token0);
    }

    function ledger1() external view returns (Ledger memory l_) {
        l_ = _read(Utils._getMainStorage().token1);
    }

    function setSupplyIndex(bool isToken0, uint256 supplyIndex) external {
        if (isToken0) {
            Utils._getMainStorage().token0.supplyIndex = supplyIndex;
        } else {
            Utils._getMainStorage().token1.supplyIndex = supplyIndex;
        }
    }

    function _read(TokenStorage storage t) private view returns (Ledger memory l_) {
        l_ = Ledger({
            pricingReserve: t.pricingReserve,
            reserveShares: t.reserveShares,
            collateralBalance: t.collateralBalance,
            orderBalance: t.orderBalance,
            supplyIndex: t.supplyIndex,
            totalSupplyShares: t.totalSupplyShares,
            totalBorrowed: t.totalBorrowed
        });
    }
}

function deployUniPoolPairOrderHarness() returns (UniPoolPairOrderHarness harness_) {
    harness_ = UniPoolPairOrderHarness(
        deployArtifact("test/harness/UniPoolPairOrderHarness.t.sol:UniPoolPairOrderHarness", "")
    );
}
