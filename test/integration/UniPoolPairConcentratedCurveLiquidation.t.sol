// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    LiquidationResult,
    LoanParams,
    PairCreationConfig,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { CurvePreset, DefaultPairConfig, GridPreset, logUniform, randomCurve } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairConcentratedCurveLiquidationTest is UniPoolPairFillFixture {
    uint24 internal constant BASIS_POINT_TIER = 100;

    uint64 internal curveAnn = DefaultPairConfig.ANN;
    uint64 internal curveGamma = DefaultPairConfig.GAMMA;
    uint24 internal curveTier = BASIS_POINT_TIER;
    uint8 internal decimals0 = 18;
    uint8 internal decimals1 = 18;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = curveTier;
    }

    function _genesisTokens() internal override returns (MockERC20 a_, MockERC20 b_) {
        DecimalMockERC20 low = new DecimalMockERC20();
        DecimalMockERC20 high = new DecimalMockERC20();
        if (address(high) < address(low)) (low, high) = (high, low);
        low.setDecimals(decimals0);
        high.setDecimals(decimals1);
        (a_, b_) = (MockERC20(address(low)), MockERC20(address(high)));
    }

    function _createGenesisPair(uint128 genesis0, uint128 genesis1) internal override returns (IUniPoolPair pair_) {
        pair_ = super._createGenesisPair(
            uint128(genesis0 / 10 ** (18 - decimals0)), uint128(genesis1 / 10 ** (18 - decimals1))
        );
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = super._pairConfig();
        config_.curve.ann = curveAnn;
        config_.curve.gamma = curveGamma;
    }

    function _reopenAt(uint64 ann, uint64 gamma) internal {
        curveAnn = ann;
        curveGamma = gamma;
        setUp();
    }

    function _reopenAt(uint64 ann, uint64 gamma, uint24 tier, uint8 dec0, uint8 dec1) internal {
        (curveTier, decimals0, decimals1) = (tier, dec0, dec1);
        _reopenAt(ann, gamma);
    }

    function _token1LendingTick() internal view returns (int24 tick_) {
        tick_ = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                pair.spotWad(),
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            );
    }

    function _capacityAt(int16 offset) internal view returns (uint256 cap_) {
        int24 tick = _token1LendingTick() + IUniPoolPair(address(pair)).getTickBuffer() + offset;
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, false);
        cap_ = FixedPointMathLib.min(onTick, inRange);
    }

    function _admits(int256 offset) internal view returns (bool) {
        (, uint128 smallestLoan) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        return _capacityAt(int16(offset)) >= smallestLoan;
    }

    function _farthestAdmittedOffset() internal view returns (int16 offset_) {
        if (!_admits(1)) return 0;
        int256 good = 1;
        int256 bad = 2;
        while (bad <= type(int16).max && _admits(bad)) {
            good = bad;
            bad *= 2;
        }
        if (bad > type(int16).max) {
            if (_admits(type(int16).max)) return type(int16).max;
            bad = type(int16).max;
        }
        while (bad - good > 1) {
            int256 mid = (good + bad) / 2;
            if (_admits(mid)) good = mid;
            else bad = mid;
        }
        offset_ = int16(good);
    }

    function _tryCrash(uint128 amountIn) internal returns (bool ok_) {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _tryReflux(uint128 amountIn) internal returns (bool ok_) {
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

    function _probeSwap(bool isCrash, uint128 amountIn, int24 liqTick) internal returns (bool priced_, bool due_) {
        uint256 snapshot = vm.snapshotState();
        priced_ = isCrash ? _tryCrash(amountIn) : _tryReflux(amountIn);
        due_ = priced_ && _token1LendingTick() > liqTick;
        vm.revertToStateAndDelete(snapshot);
    }

    function _smallestCrossingCrash(uint256 crossing, int24 liqTick) internal returns (uint128 amountIn_) {
        uint256 short;
        while (crossing - short > crossing / 1e4 + 1) {
            uint256 mid = (short + crossing) / 2;
            (, bool due) = _probeSwap(true, uint128(mid), liqTick);
            if (due) crossing = mid;
            else short = mid;
        }
        amountIn_ = uint128(crossing);
    }

    function _driveSpotPast(int24 liqTick) internal returns (bool crossed_) {
        uint256 refusedHours;
        for (uint256 i; i < 600 && refusedHours < 24; ++i) {
            if (_token1LendingTick() > liqTick) return true;
            (uint256 r0,) = IUniPoolPair(address(pair)).getReserves();
            bool landed;
            for (uint256 d = 4; d <= 4_000_000 && !landed; d *= 10) {
                uint256 amount = r0 / d + 10 ** decimals0 / 1000;
                (bool priced, bool due) = _probeSwap(true, uint128(amount), liqTick);
                if (due) {
                    _tryCrash(_smallestCrossingCrash(amount, liqTick));
                    return _token1LendingTick() > liqTick;
                }
                if (priced) landed = _tryCrash(uint128(amount));
            }
            refusedHours = landed ? 0 : refusedHours + 1;
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            pair.updateState();
        }
        crossed_ = _token1LendingTick() > liqTick;
    }

    function _crashToTheDomainEdge() internal {
        (uint256 r0,) = IUniPoolPair(address(pair)).getReserves();
        uint256 priced;
        uint256 unpriced = 4 * r0;
        while (unpriced - priced > 1e18) {
            uint256 mid = (priced + unpriced) / 2;
            (bool ok,) = _probeSwap(true, uint128(mid), 0);
            if (ok) priced = mid;
            else unpriced = mid;
        }
        _crashToken0In(uint128(priced));
    }

    function _refluxKeepingTheTickDue(int24 liqTick) internal {
        (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 due;
        uint256 healed = r1;
        while (healed - due > healed / 1e4 + 1) {
            uint256 mid = (due + healed) / 2;
            (, bool stillDue) = _probeSwap(false, uint128(mid), liqTick);
            if (stillDue) due = mid;
            else healed = mid;
        }
        _swapToken0Out(uint128(due));
    }

    function _openTheFarthestAdmittedLoan() internal returns (int24 liqTick_, uint232 versionAtBorrow_) {
        int16 offset = _farthestAdmittedOffset();
        assertGt(offset, 0, "the curve admits a token1 loan at the nearest tick");
        (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 amount = uint128(FixedPointMathLib.min(_capacityAt(offset), r1 / 20));
        liqTick_ = _token1BorrowParams(borrower, amount, offset).loanParams.liquidationTick;
        _openToken1Loan(borrower, amount, offset);
        versionAtBorrow_ = IUniPoolPair(address(pair)).getTickVersion(liqTick_, false);
    }

    function _assertTheFarthestAdmittedLoanIsLiquidated() internal {
        (int24 liqTick, uint232 versionAtBorrow) = _openTheFarthestAdmittedLoan();
        assertTrue(_driveSpotPast(liqTick), "the curve reaches the farthest admitted liquidation tick");
        for (uint256 i; i < 8 && IUniPoolPair(address(pair)).getTickVersion(liqTick, false) == versionAtBorrow; ++i) {
            if (i != 0) {
                (uint256 r0,) = IUniPoolPair(address(pair)).getReserves();
                _tryReflux(uint128(r0 / 1000));
            }
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
            pair.liquidate(100);
        }
        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(liqTick, false), versionAtBorrow, "the loan's tick is liquidated"
        );
        _assertWedgeBoth();
    }

    function _assertTheFarthestAdmittedLaddersAreLiquidated(uint256 count, uint256 sizeDivisor) internal {
        int24[] memory ticks = new int24[](count);
        uint232[] memory versions = new uint232[](count);
        int24 farthest;
        for (uint256 i; i < count; ++i) {
            int16 offset = _farthestAdmittedOffset();
            assertGt(offset, 0, "the curve admits another token1 loan at the nearest tick");
            (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
            (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
            uint256 amount =
                FixedPointMathLib.max(FixedPointMathLib.min(_capacityAt(offset), r1 / sizeDivisor), uint256(min1));
            ticks[i] = _token1LendingTick() + IUniPoolPair(address(pair)).getTickBuffer() + offset;
            _borrowToken1At(ticks[i], amount);
            versions[i] = IUniPoolPair(address(pair)).getTickVersion(ticks[i], false);
            if (i == 0 || ticks[i] > farthest) farthest = ticks[i];
        }
        assertTrue(_driveSpotPast(farthest), "the curve reaches the farthest admitted liquidation tick");
        for (uint256 i; i < 8 && !_everyTickLiquidated(ticks, versions); ++i) {
            if (i != 0) {
                (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
                _tryReflux(uint128(r1 / 1000));
            }
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
            pair.liquidate(100);
        }
        assertTrue(_everyTickLiquidated(ticks, versions), "every farthest admitted loan's tick is liquidated");
        _assertWedgeBoth();
    }

    function _borrowToken1At(int24 liqTick, uint256 amount) internal {
        token0.mint(borrower, type(uint128).max / 8);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _everyTickLiquidated(int24[] memory ticks, uint232[] memory versions) internal view returns (bool all_) {
        all_ = true;
        for (uint256 i; i < ticks.length && all_; ++i) {
            all_ = IUniPoolPair(address(pair)).getTickVersion(ticks[i], false) > versions[i];
        }
    }

    function _decimalsAt(uint256 pick) internal pure returns (uint8 dec0_, uint8 dec1_) {
        pick %= 5;
        if (pick == 0) return (18, 18);
        if (pick == 1) return (6, 18);
        if (pick == 2) return (18, 6);
        if (pick == 3) return (8, 6);
        (dec0_, dec1_) = (6, 6);
    }

    /// forge-config: default.fuzz.runs = 24
    /// forge-config: ci.fuzz.runs = 24
    function testFuzz_liquidation_anyFineTierDecimalsSizeAndCountLiquidatesTheFarthestAdmittedLoans(
        uint256 curveSeed,
        uint256 tierSeed,
        uint8 decimalsPick,
        uint256 sizeSeed,
        uint8 countSeed
    ) public {
        (uint64 ann, uint64 gamma) = randomCurve(curveSeed);
        (uint8 dec0, uint8 dec1) = _decimalsAt(decimalsPick);
        _reopenAt(
            ann, gamma, uint24(logUniform(tierSeed, GridPreset.FINEST_TIER, GridPreset.BASIS_POINT_TIER)), dec0, dec1
        );
        _assertTheFarthestAdmittedLaddersAreLiquidated(bound(countSeed, 1, 4), logUniform(sizeSeed, 20, 1e6));
    }

    function test_liquidation_sixByEighteenOnTheFinestTierLiquidatesFourFarthestAdmittedLoans() public {
        _reopenAt(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, GridPreset.FINEST_TIER, 6, 18);
        _assertTheFarthestAdmittedLaddersAreLiquidated(4, 20);
    }

    function test_liquidation_eighteenBySixOnTheBasisPointTierLiquidatesAMillionthSizedFarthestAdmittedLoan() public {
        _reopenAt(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, GridPreset.BASIS_POINT_TIER, 18, 6);
        _assertTheFarthestAdmittedLaddersAreLiquidated(1, 1e6);
    }

    function test_liquidation_defaultCurveLiquidatesItsFarthestAdmittedLoan() public {
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_stableSettingLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(uint64(4 * 10_000 * 10_000), 1e17);
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_ceilingCornerLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(uint64(MAX_A), uint64(MAX_GAMMA));
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_maxAMinGammaLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(uint64(MAX_A), uint64(MIN_GAMMA));
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_minAMaxGammaLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(uint64(MIN_A), uint64(MAX_GAMMA));
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_minAMinGammaLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(uint64(MIN_A), uint64(MIN_GAMMA));
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_gammaKneeLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(CurvePreset.GAMMA_KNEE_ANN, CurvePreset.GAMMA_KNEE);
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_pastGammaKneeLiquidatesItsFarthestAdmittedLoan() public {
        _reopenAt(CurvePreset.GAMMA_KNEE_ANN, CurvePreset.PAST_GAMMA_KNEE);
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_liquidation_anyLogUniformCurveLiquidatesItsFarthestAdmittedLoan(uint256 curveSeed) public {
        (uint64 ann, uint64 gamma) = randomCurve(curveSeed);
        _reopenAt(ann, gamma);
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_liquidation_anyAdmittedCurveLiquidatesItsFarthestAdmittedLoan(uint64 ann, uint64 gamma) public {
        _reopenAt(uint64(bound(ann, MIN_A, MAX_A)), uint64(bound(gamma, MIN_GAMMA, MAX_GAMMA)));
        _assertTheFarthestAdmittedLoanIsLiquidated();
    }

    function test_liquidation_aCrashToTheDomainEdgeParksTheLoanUntilARefluxKeepsItsTickDue() public {
        _reopenAt(276_766_995, 144_115_428_594_024_320);
        (int24 liqTick, uint232 versionAtBorrow) = _openTheFarthestAdmittedLoan();
        _crashToTheDomainEdge();
        assertGt(_token1LendingTick(), liqTick, "the crash carries the spot past the liquidation tick");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        LiquidationResult memory parked = pair.liquidate(100);
        assertEq(parked.liquidatedTicks1, 0, "a seizure that would leave the domain settles nothing");
        assertTrue(parked.parked1, "the due token1 side parks");
        assertEq(IUniPoolPair(address(pair)).getCurveStatus(), 0, "the curve stays priced at the edge");
        assertEq(IUniPoolPair(address(pair)).getTickVersion(liqTick, false), versionAtBorrow, "the loan is still open");
        _assertWedgeBoth();

        _refluxKeepingTheTickDue(liqTick);
        assertGt(_token1LendingTick(), liqTick, "the reflux keeps the liquidation tick due");
        LiquidationResult memory settled = pair.liquidate(100);
        assertGt(settled.liquidatedTicks1, 0, "the liquidation passes once the seizure fits the domain");
        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(liqTick, false), versionAtBorrow, "the loan's tick is liquidated"
        );
        _assertWedgeBoth();
    }
}
