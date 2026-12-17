// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { InterestParams, LoanId, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

/// @title The {UniPoolPairSupplyExitDriver} twin that NEVER calls {_stabilize} before it measures.
/// @notice Every other supply-exit suite normalises the pair first, so it can only ever see the sizers at
/// `elapsed == 0` with an empty backlog — the one state where reading raw storage happens to be right. This suite
/// measures in the two states the exit doors actually meet: one second of un-accrued interest, and an unsettled
/// liquidation cascade. The oracle is the DOOR itself, bisected, never a re-derived formula.
abstract contract ExitSizerProjectionBase is UniPoolPairSupplyExitDriver {
    function _assertSolvent(string memory where) internal {
        _checkIdentity(where);
        assertGe(_X(true), 0, string.concat("token0 backing excess is negative @", where));
        assertGe(_X(false), 0, string.concat("token1 backing excess is negative @", where));
    }

    function _doorTakesShares(address who, uint128 shares) internal returns (bool ok_) {
        if (shares == 0) return false;
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        try pair.unlendShares(true, shares, address(0)) returns (uint256, uint128) {
            ok_ = true;
        } catch {
            ok_ = false;
        }
        vm.revertToState(snap);
    }

    function _doorTakesAssets(address who, uint128 assets) internal returns (bool ok_) {
        if (assets == 0) return false;
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        try pair.unlendAssets(true, assets, address(0)) returns (uint128, uint128) {
            ok_ = true;
        } catch {
            ok_ = false;
        }
        vm.revertToState(snap);
    }

    function _doorMaxShares(address who) internal returns (uint128 max_) {
        (, uint128 held,) = _v().getSupplyPosition(who, true);
        if (held == 0 || _doorTakesShares(who, held)) return held;
        uint256 lo = 1;
        uint256 hi = held;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_doorTakesShares(who, uint128(mid))) lo = mid + 1;
            else hi = mid;
        }
        max_ = uint128(lo - 1);
    }

    function _doorMaxAssets(address who) internal returns (uint128 max_) {
        (, uint128 held,) = _v().getSupplyPosition(who, true);
        if (held == 0) return 0;
        uint256 hi = SupplyIndex._toUnderlying(held, _committedIndexAfterThePreamble());
        if (hi > type(uint128).max) hi = type(uint128).max;
        if (hi == 0) return 0;
        if (_doorTakesAssets(who, uint128(hi))) return uint128(hi);
        uint256 lo = 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_doorTakesAssets(who, uint128(mid))) lo = mid + 1;
            else hi = mid;
        }
        max_ = uint128(lo - 1);
    }

    function _committedIndexAfterThePreamble() internal returns (uint256 index_) {
        uint256 snap = vm.snapshotState();
        pair.updateState();
        index_ = pair.ledger0().supplyIndex;
        vm.revertToState(snap);
    }

    function _assertSharesSizerMatchesTheDoor(address who, string memory where)
        internal
        returns (uint128 quoted_, uint128 held_)
    {
        (, uint128 held,) = _v().getSupplyPosition(who, true);
        uint128 quoted = _v().getMaxUnlendShares(who, true);
        (quoted_, held_) = (quoted, held);
        assertLe(quoted, held, string.concat("the sizer quoted more shares than the position holds @", where));
        assertEq(quoted, _doorMaxShares(who), string.concat("share sizer != what unlendShares accepts @", where));
        if (quoted > 0) {
            assertTrue(_doorTakesShares(who, quoted), string.concat("the door refused the quote @", where));
        }
        if (quoted < held) {
            assertFalse(
                _doorTakesShares(who, quoted + 1), string.concat("the door accepted one past the quote @", where)
            );
        }
        _assertSolvent(where);
    }

    function _assertAssetsSizerMatchesTheDoor(address who, string memory where) internal returns (uint128 quoted_) {
        uint128 quoted = _v().getMaxUnlendAssets(who, true);
        quoted_ = quoted;
        assertEq(quoted, _doorMaxAssets(who), string.concat("asset sizer != what unlendAssets accepts @", where));
        if (quoted > 0) {
            assertTrue(_doorTakesAssets(who, quoted), string.concat("the door refused the asset quote @", where));
        }
        if (quoted < type(uint128).max) {
            assertFalse(
                _doorTakesAssets(who, quoted + 1),
                string.concat("the door accepted one wei past the asset quote @", where)
            );
        }
        _assertSolvent(where);
    }

    function _runDoorPreamble() internal {
        pair.distributeProtocolFees();
    }

    function _assertQuoteSurvivesOnePreamble(string memory where) internal {
        uint256 quoted = _v().getLentExitCapacity(true);
        uint256 snap = vm.snapshotState();
        _runDoorPreamble();
        (uint256 previewed0, uint256 previewed1) = _v().previewReserves();
        assertEq(
            previewed0,
            pair.ledger0().pricingReserve,
            string.concat("one preamble left token0 work behind: the quotes are one preamble apart @", where)
        );
        assertEq(
            previewed1,
            pair.ledger1().pricingReserve,
            string.concat("one preamble left token1 work behind: the quotes are one preamble apart @", where)
        );
        uint256 settled = _v().getLentExitCapacity(true);
        vm.revertToState(snap);
        assertEq(quoted, settled, string.concat("getLentExitCapacity moved across the preamble it models @", where));
        _assertSolvent(where);
    }

    function _setToken0Rates(uint32 baseRateBps, uint24 protocolInterestFeePips) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: protocolInterestFeePips,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
    }

    function _assertCascadeIsPending(string memory where) internal view {
        (uint256 previewed0, uint256 previewed1) = _v().previewReserves();
        assertTrue(
            previewed0 != pair.ledger0().pricingReserve || previewed1 != pair.ledger1().pricingReserve,
            string.concat("setup: no liquidation cascade is pending @", where)
        );
    }

    function _assertBandAdvanceIsPending(string memory where) internal {
        (uint256 storedBuy, uint256 storedSell) = _v().getPriceBand();
        uint256 snap = vm.snapshotState();
        pair.updateState();
        (uint256 buy, uint256 sell) = _v().getPriceBand();
        vm.revertToState(snap);
        assertTrue(buy != storedBuy || sell != storedSell, string.concat("setup: no band advance is pending @", where));
    }

    function _assertSizersAreInertToTheBandAdvance(string memory where) internal {
        uint128 shares = _v().getMaxUnlendShares(lender, true);
        uint128 assets = _v().getMaxUnlendAssets(lender, true);
        uint256 capacity = _v().getLentExitCapacity(true);
        uint256 snap = vm.snapshotState();
        pair.updateState();
        assertEq(
            _v().getMaxUnlendShares(lender, true),
            shares,
            string.concat("the share sizer moved across the band advance it models @", where)
        );
        assertEq(
            _v().getMaxUnlendAssets(lender, true),
            assets,
            string.concat("the asset sizer moved across the band advance it models @", where)
        );
        assertEq(
            _v().getLentExitCapacity(true),
            capacity,
            string.concat("getLentExitCapacity moved across the band advance it models @", where)
        );
        vm.revertToState(snap);
    }

    function _seedTheBandBoundaryLadder() internal {
        _seasonAndLend(407_245_899_282_799_828_047_617);
        _ladderBorrowT0(borrower, 8401);
        vm.warp(vm.getBlockTimestamp() + 8_323_121);
        _assertBandAdvanceIsPending("band-advance");
        _assertCascadeIsPending("band-advance");
    }

    function _assertAccrualIsPending(string memory where) internal view {
        assertGt(
            _v().previewInterestMultiplier0(vm.getBlockTimestamp()),
            pair.ledger0().interestMultiplier,
            string.concat("setup: the stored token0 multiplier is already current @", where)
        );
    }
}

contract UniPoolPairExitSizerProjectionTest is ExitSizerProjectionBase {
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_matchesTheDoorOneSecondAfterAccrual() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        _stabilize();
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertAccrualIsPending("one-second");
        (uint128 quoted, uint128 held) = _assertSharesSizerMatchesTheDoor(lender, "one-second");
        assertLt(quoted, held, "the exit gates never bound: the boundary probe is vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_matchesTheDoorOneSecondAfterAccrual() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        _stabilize();
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertAccrualIsPending("one-second");
        uint128 quoted = _assertAssetsSizerMatchesTheDoor(lender, "one-second");
        (, uint128 held, uint256 value) = _v().getSupplyPosition(lender, true);
        assertGt(held, 0, "setup: the lender holds no supply shares");
        assertLt(quoted, value, "the exit gates never bound: the boundary probe is vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_matchesTheDoorWithAnUnsettledCascade() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9900), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        _assertCascadeIsPending("unsettled-cascade");
        (uint128 quoted, uint128 held) = _assertSharesSizerMatchesTheDoor(lender, "unsettled-cascade");
        assertLt(quoted, held, "the exit gates never bound: the boundary probe is vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_matchesTheDoorWithAnUnsettledCascade() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9900), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        _assertCascadeIsPending("unsettled-cascade");
        uint128 quoted = _assertAssetsSizerMatchesTheDoor(lender, "unsettled-cascade");
        (, uint128 held, uint256 value) = _v().getSupplyPosition(lender, true);
        assertGt(held, 0, "setup: the lender holds no supply shares");
        assertLt(quoted, value, "the exit gates never bound: the boundary probe is vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_matchesTheDoorWithBothDefectsAtOnce() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9900), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertAccrualIsPending("both-defects");
        _assertCascadeIsPending("both-defects");
        (uint128 quoted, uint128 held) = _assertSharesSizerMatchesTheDoor(lender, "both-defects");
        assertLt(quoted, held, "the exit gates never bound: the boundary probe is vacuous");
    }

    function test_getSupplyPosition_valuesSharesAtTheIndexTheExitPays() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        _stabilize();
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertAccrualIsPending("one-second");

        (, uint128 held, uint256 quoted) = _v().getSupplyPosition(lender, true);
        assertGt(held, 0, "setup: the lender holds no supply shares");
        uint256 stale = SupplyIndex._toUnderlying(held, pair.ledger0().supplyIndex);

        uint256 snap = vm.snapshotState();
        pair.updateState();
        assertEq(
            quoted,
            SupplyIndex._toUnderlying(held, pair.ledger0().supplyIndex),
            "getSupplyPosition did not value the shares at the index the exit pays"
        );
        vm.revertToState(snap);

        assertGt(quoted, stale, "the one-second window did not move the value: the probe is vacuous");
        _assertSolvent("one-second");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_matchesItsPostAccrualValue() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        _stabilize();
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertAccrualIsPending("one-second");
        _assertQuoteSurvivesOnePreamble("one-second");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_matchesItsPostCascadeValue() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 60 days);
        pair.updateState();
        _assertCascadeIsPending("cascade");
        _assertQuoteSurvivesOnePreamble("cascade");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_isInertToTheProtocolFeeLegOfTheOracleDoor() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        _stabilize();
        assertGt(
            _v().getRealizedFeeReserve(true) + _v().getRealizedFeeReserve(false),
            0,
            "setup: no protocol fee is pending, so the inertness control is vacuous"
        );
        (uint256 previewed0, uint256 previewed1) = _v().previewReserves();
        assertEq(previewed0, pair.ledger0().pricingReserve, "setup: token0 is not settled, the control is confounded");
        assertEq(previewed1, pair.ledger1().pricingReserve, "setup: token1 is not settled, the control is confounded");

        uint256 quoted = _v().getLentExitCapacity(true);
        _runDoorPreamble();
        assertEq(_v().getLentExitCapacity(true), quoted, "the fee leg of the oracle door moved the lent-exit envelope");
        _assertSolvent("fee-door");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_exitSizers_surviveTheMultiplierResetWindow() public {
        _seasonAndLend(400_000e18);
        LoanId id = _borrowToken0(indexer, 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0Full(id, indexer);

        assertEq(pair.ledger0().totalBorrowed, 0, "setup: the token0 side did not fully unwind");
        assertGt(pair.ledger0().interestMultiplier, RAY, "setup: the stored multiplier never grew");
        assertLt(
            _v().previewInterestMultiplier0(vm.getBlockTimestamp()),
            pair.ledger0().interestMultiplier,
            "setup: the reset window is not open, the previewed multiplier is not below the stored one"
        );

        _assertSharesSizerMatchesTheDoor(lender, "multiplier-reset");
        _assertAssetsSizerMatchesTheDoor(lender, "multiplier-reset");
        _v().getLentExitCapacity(true);
        _v().getSupplyPosition(lender, true);
        _v().previewReserves();
        _assertSolvent("multiplier-reset");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_matchesTheDoorWithALiveProtocolInterestCut() public {
        _seasonAndLend(400_000e18);
        _setToken0Rates(20_000, 200_000);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 1);
        assertGt(pair.ledger0().unrealizedInterestCut, 0, "setup: no protocol interest cut is booked on token0");
        _assertAccrualIsPending("live-cut");
        _assertCascadeIsPending("live-cut");
        (uint128 quoted, uint128 held) = _assertSharesSizerMatchesTheDoor(lender, "live-cut");
        assertLt(quoted, held, "the exit gates never bound: the boundary probe is vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_matchesTheDoorAcrossAPendingBandAdvance() public {
        _seedTheBandBoundaryLadder();
        _assertSharesSizerMatchesTheDoor(lender, "band-advance");
        _assertSizersAreInertToTheBandAdvance("band-advance");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_matchesTheDoorAcrossAPendingBandAdvance() public {
        _seedTheBandBoundaryLadder();
        _assertAssetsSizerMatchesTheDoor(lender, "band-advance");
        _assertSizersAreInertToTheBandAdvance("band-advance");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_matchesItsPostPreambleValueAcrossAPendingBandAdvance() public {
        _seedTheBandBoundaryLadder();
        _assertQuoteSurvivesOnePreamble("band-advance");
        _assertSizersAreInertToTheBandAdvance("band-advance");
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_getMaxUnlendShares_matchesTheDoorWithoutStabilizing(
        uint96 lendSeed,
        uint96 borrowSeed,
        uint32 warpSeed
    ) public {
        uint128 lendAmount = uint128(bound(uint256(lendSeed), 1e18, 500_000e18));
        uint256 borrowUtilBps = bound(uint256(borrowSeed), 0, 10_000);
        uint256 warpSecs = bound(uint256(warpSeed), 1, 400 days);

        _seasonAndLend(lendAmount);
        _ladderBorrowT0(borrower, borrowUtilBps);
        vm.warp(vm.getBlockTimestamp() + warpSecs);

        _assertSharesSizerMatchesTheDoor(lender, "fuzz");
    }
}
