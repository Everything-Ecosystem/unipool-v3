// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { InterestParams, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, CUT_FRACTION_SCALE, PIPS, RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairGetters as Getters } from "../../../src/libraries/UniPoolPairGetters.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";

struct SideSeed {
    uint128 totalBorrowed;
    int128 frontedYield;
    uint184 interestMultiplier;
    uint72 interestCutFraction;
    uint256 supplyIndex;
    uint256 scaledBorrow;
    uint160 totalSupplyShares;
    uint128 protocolFeesAccumulated;
    uint128 unrealizedInterestCut;
    uint128 pricingReserve;
    uint128 lentOrderTotal;
    uint128 lentCollatTotal;
    uint128 supplyBalance;
    uint24 protocolInterestFeePips;
    uint16 optimalPointBps;
    uint32 lendFactorBps;
    uint32 interestRateBaseBps;
    uint32 interestRateOptimalBps;
    uint32 interestRateAddBps;
}

contract InterestPreviewReadsHarness {
    function seed(bool isToken0, SideSeed memory side, uint16 borrowLimitBps, uint16 lendBorrowBps) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.borrowLimitBps = borrowLimitBps;
        s.lendBorrowBps = lendBorrowBps;
        TokenStorage storage t = _side(isToken0);
        t.totalBorrowed = side.totalBorrowed;
        t.frontedYield = side.frontedYield;
        t.interestMultiplier = side.interestMultiplier;
        t.interestCutFraction = side.interestCutFraction;
        t.supplyIndex = side.supplyIndex;
        t.scaledBorrow = side.scaledBorrow;
        t.totalSupplyShares = side.totalSupplyShares;
        t.protocolFeesAccumulated = side.protocolFeesAccumulated;
        t.unrealizedInterestCut = side.unrealizedInterestCut;
        t.pricingReserve = side.pricingReserve;
        t.lentOrderTotal = side.lentOrderTotal;
        t.lentCollatTotal = side.lentCollatTotal;
        t.supplyBalance = side.supplyBalance;
        t.protocolInterestFeePips = side.protocolInterestFeePips;
        t.optimalPointBps = side.optimalPointBps;
        t.lendFactorBps = side.lendFactorBps;
        t.interestRateBaseBps = side.interestRateBaseBps;
        t.interestRateOptimalBps = side.interestRateOptimalBps;
        t.interestRateAddBps = side.interestRateAddBps;
    }

    function previewSupplyIndex(bool isToken0, uint256 mNew) external view returns (uint256 index_) {
        index_ = State._previewSupplyIndex(_side(isToken0), mNew);
    }

    function previewSupplyAccrualIndex(bool isToken0, uint256 mNew) external view returns (uint256 index_) {
        (index_,,,,) = State._previewSupplyAccrual(_side(isToken0), mNew);
    }

    function previewInterestMultiplierElapsed(bool isToken0, uint256 elapsed)
        external
        view
        returns (uint256 multiplier_)
    {
        multiplier_ = Getters._previewInterestMultiplierElapsed(isToken0, elapsed);
    }

    function previewInterestMultiplierParamsFirst(bool isToken0, uint256 elapsed)
        external
        view
        returns (uint256 multiplier_)
    {
        TokenStorage storage token = _side(isToken0);
        uint128 totalBorrowed = token.totalBorrowed;
        InterestParams memory params = Getters._getInterestParams(token);
        uint256 interestMultiplier = token.interestMultiplier;
        if (totalBorrowed == 0) return RAY;
        if (elapsed == 0) return interestMultiplier;
        if (interestMultiplier >= State.MAX_INTEREST_MULTIPLIER) return State.MAX_INTEREST_MULTIPLIER;
        multiplier_ = State._calcInterestMultiplier(
            elapsed,
            totalBorrowed,
            uint256(totalBorrowed) + Availability._posFront(token),
            Availability._sideCap(token, false),
            params,
            interestMultiplier
        );
    }

    function _side(bool isToken0) private view returns (TokenStorage storage token_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        token_ = isToken0 ? s.token0 : s.token1;
    }
}

contract StateInterestPreviewReadsTest is Test {
    InterestPreviewReadsHarness internal h;

    function setUp() public {
        h = new InterestPreviewReadsHarness();
    }

    function testFuzz_previewSupplyIndex_matchesTheFullAccrual(
        SideSeed memory side,
        bool isToken0,
        uint256 mNew,
        uint8 position
    ) public {
        side.interestMultiplier = uint184(bound(side.interestMultiplier, RAY, State.MAX_INTEREST_MULTIPLIER - 1));
        side.interestCutFraction = uint72(bound(side.interestCutFraction, 0, CUT_FRACTION_SCALE - 1));
        side.supplyIndex = bound(side.supplyIndex, RAY, type(uint128).max);
        side.scaledBorrow = bound(side.scaledBorrow, 0, type(uint128).max);
        side.protocolInterestFeePips = uint24(bound(side.protocolInterestFeePips, 0, PIPS));
        position %= 3;
        if (position == 0) {
            mNew = bound(mNew, 0, uint256(side.interestMultiplier) - 1);
        } else if (position == 1) {
            mNew = side.interestMultiplier;
        } else {
            mNew = bound(mNew, uint256(side.interestMultiplier) + 1, State.MAX_INTEREST_MULTIPLIER);
        }
        h.seed(isToken0, side, 0, 0);
        _assertSameOutcome(
            abi.encodeCall(h.previewSupplyIndex, (isToken0, mNew)),
            abi.encodeCall(h.previewSupplyAccrualIndex, (isToken0, mNew))
        );
    }

    function testFuzz_previewInterestMultiplierElapsed_matchesTheParamsFirstRead(
        SideSeed memory side,
        bool isToken0,
        bool borrowed,
        uint256 elapsed,
        bool sameBlock,
        uint16 borrowLimitBps,
        uint16 lendBorrowBps
    ) public {
        side.totalBorrowed = borrowed ? uint128(bound(side.totalBorrowed, 1, type(uint128).max)) : 0;
        side.interestMultiplier = uint184(bound(side.interestMultiplier, RAY, State.MAX_INTEREST_MULTIPLIER));
        side.optimalPointBps = uint16(bound(side.optimalPointBps, 1, BPS - 1));
        elapsed = sameBlock ? 0 : bound(elapsed, 1, 3650 days);
        h.seed(isToken0, side, borrowLimitBps, lendBorrowBps);
        _assertSameOutcome(
            abi.encodeCall(h.previewInterestMultiplierElapsed, (isToken0, elapsed)),
            abi.encodeCall(h.previewInterestMultiplierParamsFirst, (isToken0, elapsed))
        );
    }

    function _assertSameOutcome(bytes memory callData, bytes memory referenceCallData) internal view {
        (bool ok, bytes memory ret) = address(h).staticcall(callData);
        (bool referenceOk, bytes memory referenceRet) = address(h).staticcall(referenceCallData);
        assertEq(ok, referenceOk);
        assertEq(ret, referenceRet);
    }
}
