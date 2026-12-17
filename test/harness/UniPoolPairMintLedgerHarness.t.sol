// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/// @notice The genesis-only ledger fields {UniPoolPairMint} seeds directly, not exposed by any production getter.
struct MintLedger {
    uint128 reserveShares;
    uint256 supplyIndex;
    uint256 totalSupplyShares;
}

/// @title Test harness pair exposing the raw per-side supply ledger, read straight out of the pair's namespaced
/// storage (view getters only ⇒ deploy-compatible, mirrors the other integration harnesses' pattern).
contract UniPoolPairMintLedgerHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function ledger0() external view returns (MintLedger memory l) {
        l = _read(Utils._getMainStorage().token0);
    }

    function ledger1() external view returns (MintLedger memory l) {
        l = _read(Utils._getMainStorage().token1);
    }

    function _read(TokenStorage storage t) private view returns (MintLedger memory l) {
        l = MintLedger({
            reserveShares: t.reserveShares, supplyIndex: t.supplyIndex, totalSupplyShares: t.totalSupplyShares
        });
    }
}

function deployUniPoolPairMintLedgerHarness() returns (UniPoolPairMintLedgerHarness harness_) {
    harness_ = UniPoolPairMintLedgerHarness(
        deployArtifact("test/harness/UniPoolPairMintLedgerHarness.t.sol:UniPoolPairMintLedgerHarness", "")
    );
}
