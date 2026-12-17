// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/// @notice A snapshot of one token side's supply/claim ledger, read straight out of the pair's namespaced storage.
struct Ledger {
    uint128 pricingReserve;
    uint128 reserveShares;
    uint128 collateralBalance;
    uint256 supplyIndex;
    uint256 scaledBorrow;
    uint256 totalSupplyShares;
    uint256 totalBorrowed;
    uint256 interestMultiplier;
    uint256 protocolFeesAccumulated;
}

/// @title Test harness pair: `UniPoolPair` plus raw read-only windows into the two-ledger state.
/// @notice The production interface exposes `pricingReserve` (via {getReserves}) and each side's `supplyIndex` (via
/// {getLastYieldAccumulator}) but NOT `reserveShares` / `totalSupplyShares` / `scaledBorrow`. The wedge invariant
/// `reserveShares · supplyIndex / RAY >= pricingReserve` and the debt identity need those raw fields, so this harness
/// reads them through the exact same {UniPoolPairUtils._getMainStorage} accessor the contract itself uses (a fixed
/// ERC-7201 namespaced slot) — no hand-computed slot offsets, no production-code change. Storage layout is identical
/// to
/// `UniPoolPair` (no new state), so it is deploy-compatible behind the beacon.
contract UniPoolPairLedgerHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function ledger0() external view returns (Ledger memory l_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        l_ = _read(s.token0);
    }

    function ledger1() external view returns (Ledger memory l_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        l_ = _read(s.token1);
    }

    function _read(TokenStorage storage t) private view returns (Ledger memory l_) {
        l_ = Ledger({
            pricingReserve: t.pricingReserve,
            reserveShares: t.reserveShares,
            collateralBalance: t.collateralBalance,
            supplyIndex: t.supplyIndex,
            scaledBorrow: t.scaledBorrow,
            totalSupplyShares: t.totalSupplyShares,
            totalBorrowed: t.totalBorrowed,
            interestMultiplier: t.interestMultiplier,
            protocolFeesAccumulated: t.protocolFeesAccumulated
        });
    }
}

function deployUniPoolPairLedgerHarness() returns (UniPoolPairLedgerHarness harness_) {
    harness_ = UniPoolPairLedgerHarness(
        deployArtifact("test/harness/UniPoolPairLedgerHarness.t.sol:UniPoolPairLedgerHarness", "")
    );
}
