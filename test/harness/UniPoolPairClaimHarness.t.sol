// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/// @notice A snapshot of one token side's supply/claim ledger, read straight out of the pair's namespaced storage.
struct Ledger {
    uint128 pricingReserve;
    uint128 reserveShares;
    uint128 collateralBalance;
    uint128 orderBalance;
    uint128 protocolFeesAccumulated;
    uint256 fillClaimsOwed;
    uint256 supplyIndex;
    uint256 totalSupplyShares;
    uint256 totalBorrowed;
}

/// @title Claim harness pair: `UniPoolPair` plus a raw read-only window into the two-ledger state.
/// @dev The production interface does NOT expose the per-side aggregate `fillClaimsOwed` or
/// `reserveShares`/`totalSupplyShares`/`orderBalance`. The seniority assertions (a claim is reserved out of
/// skim/burn surplus) need them. Reads them through the exact same {UniPoolPairUtils._getMainStorage} accessor the
/// contract uses (fixed ERC-7201 slot) — no hand-computed offsets, no production-code change. Layout identical →
/// deploy-compatible behind the beacon.
contract UniPoolPairClaimHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function ledger0() external view returns (Ledger memory l_) {
        l_ = _read(Utils._getMainStorage().token0);
    }

    function ledger1() external view returns (Ledger memory l_) {
        l_ = _read(Utils._getMainStorage().token1);
    }

    function _read(TokenStorage storage t) private view returns (Ledger memory l_) {
        l_ = Ledger({
            pricingReserve: t.pricingReserve,
            reserveShares: t.reserveShares,
            collateralBalance: t.collateralBalance,
            orderBalance: t.orderBalance,
            protocolFeesAccumulated: t.protocolFeesAccumulated,
            fillClaimsOwed: t.fillClaimsOwed,
            supplyIndex: t.supplyIndex,
            totalSupplyShares: t.totalSupplyShares,
            totalBorrowed: t.totalBorrowed
        });
    }
}

function deployUniPoolPairClaimHarness() returns (UniPoolPairClaimHarness harness_) {
    harness_ = UniPoolPairClaimHarness(
        deployArtifact("test/harness/UniPoolPairClaimHarness.t.sol:UniPoolPairClaimHarness", "")
    );
}
