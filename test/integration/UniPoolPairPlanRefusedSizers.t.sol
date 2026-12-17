// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_X, MIN_X_RATIO } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairPlanRefusedSizersTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant CHUNK = 30e18;
    uint256 internal constant LOAN_COUNT = 10;
    uint256 internal constant TARGET_RATIO_WAD = 1.8e14;
    uint128 internal constant SUPPLIED = 500e18;

    address internal supplier = address(0x5EED);

    function _value1() internal view returns (uint256 value1_) {
        (,, uint256 priceScale,,,) = IUniPoolPair(address(pair)).getCurveParams();
        value1_ = uint256(pair.ledger1().pricingReserve).fullMulDiv(priceScale, WAD);
    }

    function _residualRatioWad() internal view returns (uint256 ratio_) {
        Ledger memory l0 = pair.ledger0();
        ratio_ = uint256(l0.pricingReserve).zeroFloorSub(l0.totalBorrowed).fullMulDiv(WAD, _value1());
    }

    function _priceable(uint256 r0, uint256 r1) internal view returns (bool priceable_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) =
            IUniPoolPair(address(pair)).getCurveParams();
        uint256 value0 = r0 * precision0;
        uint256 value1 = (r1 * precision1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return false;
        (, priceable_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _swapToken0In(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _drainToken0ToRatio(uint256 targetWad) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 64; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            uint256 ratio = ok ? _residualRatioWad() : 0;
            vm.revertToState(snap);
            if (ok && ratio >= targetWad) lo = mid;
            else hi = mid;
        }
        assertTrue(_trySwapToken1In(lo), "the drain swap");
    }

    function _seedRefusedBacklogWithAToken0Supplier() internal {
        token0.mint(supplier, SUPPLIED);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, SUPPLIED, address(0));
        vm.stopPrank();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < LOAN_COUNT; ++j) {
            _tryBorrowToken0(CHUNK, int16(int256(6 + j)));
        }
        assertEq(loans.length, LOAN_COUNT, "setup: the ladder opened every rung");
        _drainToken0ToRatio(TARGET_RATIO_WAD);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
        Ledger memory l0 = pair.ledger0();
        uint256 residual = uint256(l0.pricingReserve) - l0.totalBorrowed;
        assertTrue(_priceable(l0.pricingReserve, pair.ledger1().pricingReserve), "setup: the stored state prices");
        assertGe(_residualRatioWad(), MIN_X_RATIO, "setup: the walk stays above the soft floor");
        assertFalse(_priceable(residual, pair.ledger1().pricingReserve), "setup: the walk leaves the domain");
        (uint256 r0Proj, uint256 r1Proj) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(r0Proj, l0.pricingReserve, "setup: the plan refuses, token0 keeps its stored reserve");
        assertEq(r1Proj, pair.ledger1().pricingReserve, "setup: the plan refuses, token1 keeps its stored reserve");
    }

    function _liveLoans0() internal view returns (uint256 live_) {
        (live_,) = LiveLoans.count(IUniPoolPair(address(pair)));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_matchesTheDoorWhileThePlanRefusesTheWalk() public {
        _seedRefusedBacklogWithAToken0Supplier();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        uint128 quoted = IUniPoolPair(address(pair)).getMaxUnlendShares(supplier, true);
        assertGt(quoted, 0, "the sizer quotes an exit on the parked side");
        assertLt(quoted, held, "the exit gates never bound: the boundary probe is vacuous");

        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, quoted + 1, address(0));

        vm.prank(supplier);
        pair.unlendShares(true, quoted, address(0));

        assertEq(_liveLoans0(), LOAN_COUNT, "the exit's preamble parked the walk without settling a tick");
        (, uint128 left,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        assertEq(left, held - quoted, "the door burned the quoted shares");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_previewMintBasis_readsTheStoredBasisWhileThePlanRefusesTheWalk() public {
        _seedRefusedBacklogWithAToken0Supplier();
        (uint256 previewed0, uint256 previewed1) = IUniPoolPair(address(pair)).previewMintBasis();
        (uint256 stored0, uint256 stored1) = IUniPoolPair(address(pair)).getMintBasis();
        assertEq(previewed0, stored0, "token0 basis: the refused walk was priced");
        assertEq(previewed1, stored1, "token1 basis: the refused walk was priced");

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0, "the plan parks token0");
        assertEq(res.liquidatedTicks0, 0, "the plan refusal commits no tick");
        (uint256 after0, uint256 after1) = IUniPoolPair(address(pair)).getMintBasis();
        assertEq(after0, stored0, "the refused walk moved the token0 basis");
        assertEq(after1, stored1, "the refused walk moved the token1 basis");

        _swapToken0In(60e18);
        (uint256 settled0, uint256 settled1) = IUniPoolPair(address(pair)).previewMintBasis();
        (uint256 committed0, uint256 committed1) = IUniPoolPair(address(pair)).getMintBasis();
        assertTrue(
            settled0 != committed0 || settled1 != committed1, "an admitted walk of the same backlog moves the basis"
        );
        pair.stabilize();
        assertEq(_liveLoans0(), 0, "the admitted walk settles the backlog");
        (committed0, committed1) = IUniPoolPair(address(pair)).getMintBasis();
        assertEq(settled0, committed0, "the admitted token0 basis");
        assertEq(settled1, committed1, "the admitted token1 basis");
    }
}
