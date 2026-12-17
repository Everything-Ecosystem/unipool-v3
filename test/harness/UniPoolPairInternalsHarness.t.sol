// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/// @notice A window into one token side's supply/claim ledger, read straight out of the pair's namespaced storage.
struct SideView {
    uint128 pricingReserve;
    uint128 reserveShares;
    uint128 reserveDust;
    uint256 supplyIndex;
    uint256 totalSupplyShares;
    uint128 collateralBalance;
    uint128 orderBalance;
    uint256 totalBorrowed;
    uint128 protocolFeesAccumulated;
}

/// @title Harness exposing the raw per-side ledger + a supply-index forcer (to seed the realized-interest state the
/// reserve-floor dust case needs) — read/write through the SAME ERC-7201 accessor the contract uses, layout
/// unchanged.
contract UniPoolPairInternalsHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function forceSupplyIndex(bool isToken0, uint256 newIndex) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).supplyIndex = newIndex;
    }

    function sideView(bool isToken0) external view returns (SideView memory v_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        v_ = SideView({
            pricingReserve: t.pricingReserve,
            reserveShares: t.reserveShares,
            reserveDust: t.reserveDust,
            supplyIndex: t.supplyIndex,
            totalSupplyShares: t.totalSupplyShares,
            collateralBalance: t.collateralBalance,
            orderBalance: t.orderBalance,
            totalBorrowed: t.totalBorrowed,
            protocolFeesAccumulated: t.protocolFeesAccumulated
        });
    }
}

function deployUniPoolPairInternalsHarness() returns (UniPoolPairInternalsHarness harness_) {
    harness_ = UniPoolPairInternalsHarness(
        deployArtifact("test/harness/UniPoolPairInternalsHarness.t.sol:UniPoolPairInternalsHarness", "")
    );
}
