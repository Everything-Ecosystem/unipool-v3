// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { LiquidationResult, TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLiquidateCommit as LiquidateCommit } from "../../src/libraries/UniPoolPairLiquidateCommit.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

struct BorrowedState {
    uint128 pricingReserve;
    uint128 totalBorrowed;
    uint128 reserveShares;
    uint128 reserveDust;
    uint256 supplyIndex;
    uint256 interestMultiplier;
    uint256 scaledBorrow;
    uint256 totalSupplyShares;
    uint128 unrealizedInterestCut;
    int128 frontedYield;
    uint96 reserveDustFraction;
}

struct PassSeed {
    uint256 debtBefore;
    uint128 principalRemoved;
}

contract WriteDownHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seedAndWriteDown(BorrowedState memory st, PassSeed memory pass) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.pricingReserve = st.pricingReserve;
        t.totalBorrowed = st.totalBorrowed + pass.principalRemoved;
        t.reserveShares = st.reserveShares;
        t.reserveDust = st.reserveDust;
        t.reserveDustFraction = st.reserveDustFraction;
        t.supplyIndex = st.supplyIndex;
        t.interestMultiplier = uint184(st.interestMultiplier);
        t.scaledBorrow = st.scaledBorrow;
        t.totalSupplyShares = uint160(st.totalSupplyShares);
        t.unrealizedInterestCut = st.unrealizedInterestCut;
        t.frontedYield = st.frontedYield;
        LiquidationResult memory r;
        r.reserve0 = st.pricingReserve;
        r.reserve1 = Utils._getMainStorage().token1.pricingReserve;
        r.totalAmount0 = pass.principalRemoved;
        r.debtBefore0 = pass.debtBefore;
        LiquidateCommit._updateLiquidationStorage(Utils._getMainStorage(), 0, type(int24).max, r);
    }

    function read() external view returns (BorrowedState memory st) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        st = BorrowedState({
            pricingReserve: t.pricingReserve,
            totalBorrowed: t.totalBorrowed,
            reserveShares: t.reserveShares,
            reserveDust: t.reserveDust,
            supplyIndex: t.supplyIndex,
            interestMultiplier: t.interestMultiplier,
            scaledBorrow: t.scaledBorrow,
            totalSupplyShares: t.totalSupplyShares,
            unrealizedInterestCut: t.unrealizedInterestCut,
            frontedYield: t.frontedYield,
            reserveDustFraction: t.reserveDustFraction
        });
    }
}

function deployWriteDownHarness() returns (WriteDownHarness harness_) {
    harness_ = WriteDownHarness(deployArtifact("test/harness/WriteDownHarness.t.sol:WriteDownHarness", ""));
}
