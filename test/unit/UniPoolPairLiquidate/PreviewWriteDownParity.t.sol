// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult, TickData, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../../src/libraries/UniPoolPairLiquidate.sol";
import {
    UniPoolPairLiquidatePreview as LiquidatePreview
} from "../../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract PreviewWriteDownHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    struct Seed {
        uint128 seniorShares;
        uint128 fronted;
        uint256 multiplier;
        uint24 feePips;
        bool bothSides;
        uint128 surviving;
        uint128 credit;
        uint128 dust;
    }

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant INITIAL_RESERVE = 1_000_000e18;
    uint128 internal constant PRINCIPAL = 2e18;
    uint192 internal constant SCALED_DEBT = 2e18;
    uint128 internal constant COLLATERAL = 20e18;
    int16 internal constant LOAN_TICK = -100;
    int16 internal constant SAFE_TICK = 20_000;
    uint128 internal constant SAFE_COLLATERAL = 4000e18;

    function seed(IERC20 token0, IERC20 token1, Seed memory params) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.tokenAddress = token0;
        s.token1.tokenAddress = token1;
        s.futureAnn = ANN;
        s.futureGamma = GAMMA;
        s.initialAnn = ANN;
        s.initialGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = uint64(block.timestamp);
        s.priceScale = WAD;
        s.precision0 = 1;
        s.tickGrid = OnePercentGrid.GRID;
        s.precision1 = 1;
        s.priceBuy = WAD;
        s.priceSell = WAD;
        s.priceOracle = WAD;
        s.lastPrices = WAD;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        s.maTime = 866;
        s.priceDecay = 120;
        s.lastUpdateTimestamp = uint64(block.timestamp);
        s.token0.pricingReserve = INITIAL_RESERVE;
        s.token1.pricingReserve = INITIAL_RESERVE;
        s.token0.supplyIndex = RAY;
        s.token1.supplyIndex = RAY;
        s.token0.reserveShares = INITIAL_RESERVE;
        s.token1.reserveShares = INITIAL_RESERVE;
        s.token0.totalSupplyShares = INITIAL_RESERVE;
        s.token1.totalSupplyShares = uint160(uint256(INITIAL_RESERVE) + params.seniorShares);
        s.token0.interestMultiplier = uint184(RAY);
        s.token1.interestMultiplier = uint184(params.multiplier);
        s.token1.frontedYield = params.credit == 0 ? int128(params.fronted) : -int128(params.credit);
        s.token1.reserveDust = params.dust;
        s.token0.protocolInterestFeePips = params.feePips;
        s.token1.protocolInterestFeePips = params.feePips;
        s.token0.lowestTick = type(int24).max;
        s.invariantD = CryptoSwapMath._getD(ANN, GAMMA, INITIAL_RESERVE, INITIAL_RESERVE);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        Utils._getMainStorage().lpSupply = 2 * uint256(INITIAL_RESERVE);
        _seedSide(s.token1, s.token0, PRINCIPAL, SCALED_DEBT);
        if (params.surviving != 0) {
            _seedSurvivor(s.token1, s.token0, params.surviving);
        }
        if (params.bothSides) {
            s.token0.totalSupplyShares += params.seniorShares;
            s.token0.interestMultiplier = uint184(params.multiplier);
            s.token0.frontedYield = int128(params.fronted);
            _seedSide(s.token0, s.token1, PRINCIPAL, SCALED_DEBT);
        }
    }

    function previewReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        (LiquidationResult memory result,,) = LiquidatePreview._previewLiquidation(type(uint256).max);
        reserve0_ = result.reserve0;
        reserve1_ = result.reserve1;
    }

    function previewLedgers()
        external
        view
        returns (uint256 basis0_, uint256 basis1_, uint256 supply0_, uint256 supply1_)
    {
        (,, Liquidate.PreviewPass memory pass) = LiquidatePreview._previewLiquidation(type(uint256).max);
        basis0_ = SupplyIndex._lpPricingBasis(
            pass.p0.reserveShares, pass.p0.supplyIndex, pass.p0.reserveDust, pass.p0.reserveDustFraction
        );
        basis1_ = SupplyIndex._lpPricingBasis(
            pass.p1.reserveShares, pass.p1.supplyIndex, pass.p1.reserveDust, pass.p1.reserveDustFraction
        );
        supply0_ = pass.p0.totalSupplyShares;
        supply1_ = pass.p1.totalSupplyShares;
    }

    function committedLedgers()
        external
        view
        returns (uint256 basis0_, uint256 basis1_, uint256 supply0_, uint256 supply1_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        basis0_ = SupplyIndex._lpPricingBasis(
            s.token0.reserveShares, s.token0.supplyIndex, s.token0.reserveDust, s.token0.reserveDustFraction
        );
        basis1_ = SupplyIndex._lpPricingBasis(
            s.token1.reserveShares, s.token1.supplyIndex, s.token1.reserveDust, s.token1.reserveDustFraction
        );
        supply0_ = s.token0.totalSupplyShares;
        supply1_ = s.token1.totalSupplyShares;
    }

    function seedAdvances(uint128 advance0, uint128 advance1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.surplusAdvance0, s.surplusAdvance1) = (advance0, advance1);
        s.token0.surplusAdvanced = advance0 != 0;
        s.token1.surplusAdvanced = advance1 != 0;
    }

    function committedAdvances() external view returns (uint256 advance0_, uint256 advance1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        advance0_ = s.token0.surplusAdvanced ? s.surplusAdvance0 : 0;
        advance1_ = s.token1.surplusAdvanced ? s.surplusAdvance1 : 0;
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        reserve0_ = s.token0.pricingReserve;
        reserve1_ = s.token1.pricingReserve;
    }

    function storedLoans() external view returns (uint256 loans0_, uint256 loans1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        loans0_ = _liveLoans(s.token0);
        loans1_ = _liveLoans(s.token1);
    }

    function _liveLoans(TokenStorage storage token) private view returns (uint256 loans_) {
        loans_ = token.tick[Ticks._calcTickId(LOAN_TICK, token.tickVersion[LOAN_TICK])].loans
            + token.tick[Ticks._calcTickId(SAFE_TICK, token.tickVersion[SAFE_TICK])].loans;
    }

    function _seedSurvivor(TokenStorage storage borrowed, TokenStorage storage collateral, uint128 amount) private {
        borrowed.totalBorrowed += amount;
        borrowed.scaledBorrow += amount;
        collateral.collateralBalance += SAFE_COLLATERAL;
        TickData storage td = borrowed.tick[Ticks._calcTickId(SAFE_TICK, uint232(0))];
        td.loans = 1;
        td.scaledDebt = amount;
        td.amount = amount;
        td.collateral = SAFE_COLLATERAL;
        borrowed.tickBitmap.set(Utils._calcBitmapIndex(SAFE_TICK));
    }

    function _seedSide(TokenStorage storage borrowed, TokenStorage storage collateral, uint128 amount, uint192 scaled)
        private
    {
        borrowed.lowestTick = LOAN_TICK;
        borrowed.totalBorrowed = amount;
        borrowed.scaledBorrow = scaled;
        collateral.collateralBalance += COLLATERAL;
        TickData storage td = borrowed.tick[Ticks._calcTickId(LOAN_TICK, uint232(0))];
        td.loans = 1;
        td.scaledDebt = scaled;
        td.amount = amount;
        td.collateral = COLLATERAL;
        borrowed.tickBitmap.set(Utils._calcBitmapIndex(LOAN_TICK));
    }
}

contract PreviewWriteDownParityTest is Test {
    PreviewWriteDownHarness harness;
    MockERC20 token0;
    MockERC20 token1;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        harness = new PreviewWriteDownHarness();
        token0 = new MockERC20("Mock A", "MCKA");
        token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness), 3_000_000e18);
        token1.mint(address(harness), 3_000_000e18);
    }

    function _assertParity(PreviewWriteDownHarness.Seed memory params) internal {
        harness.seed(IERC20(address(token0)), IERC20(address(token1)), params);
        _assertSeededParity(params);
    }

    function _assertParityWithAdvances(PreviewWriteDownHarness.Seed memory params, uint128 advance0, uint128 advance1)
        internal
        returns (uint256 committed0_, uint256 committed1_)
    {
        harness.seed(IERC20(address(token0)), IERC20(address(token1)), params);
        harness.seedAdvances(advance0, advance1);
        _assertSeededParity(params);
        (committed0_, committed1_) = harness.committedAdvances();
    }

    function _assertSeededParity(PreviewWriteDownHarness.Seed memory params) internal {
        (uint128 previewR0, uint128 previewR1) = harness.previewReserves();
        uint256[4] memory previewed = _previewedLedgers();
        harness.executeStable();
        (uint128 committedR0, uint128 committedR1) = harness.committedReserves();
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans1, params.surviving == 0 ? 0 : 1, "token1 backlog settled");
        assertEq(loans0, 0, "token0 backlog drained");
        assertEq(uint256(previewR0), uint256(committedR0), "previewed reserve0 matches stabilized reserve0");
        assertEq(uint256(previewR1), uint256(committedR1), "previewed reserve1 matches stabilized reserve1");
        _assertLedgerParity(previewed);
    }

    function _previewedLedgers() internal view returns (uint256[4] memory ledgers_) {
        (ledgers_[0], ledgers_[1], ledgers_[2], ledgers_[3]) = harness.previewLedgers();
    }

    function _assertLedgerParity(uint256[4] memory previewed) internal view {
        (uint256 basis0, uint256 basis1, uint256 supply0, uint256 supply1) = harness.committedLedgers();
        assertEq(previewed[0], basis0, "previewed claim basis0 matches the committed one");
        assertEq(previewed[1], basis1, "previewed claim basis1 matches the committed one");
        assertEq(previewed[2], supply0, "previewed total supply shares0 match the committed ones");
        assertEq(previewed[3], supply1, "previewed total supply shares1 match the committed ones");
    }

    function test_previewReserves_matchesStabilizationWithFrontWriteOff() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 0,
                fronted: 3e16,
                multiplier: 11 * RAY / 10,
                feePips: 0,
                bothSides: false,
                surviving: 0,
                credit: 0,
                dust: 0
            })
        );
    }

    function test_previewReserves_matchesStabilizationWhenFrontExceedsCashAnchoredCap() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 0,
                fronted: 3e17 + 1,
                multiplier: 11 * RAY / 10 + 1,
                feePips: 0,
                bothSides: false,
                surviving: 3e18,
                credit: 0,
                dust: 0
            })
        );
    }

    function test_previewReserves_matchesStabilizationWithSeniorDeadInterestCharge() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 1_000_000e18,
                fronted: 0,
                multiplier: 11 * RAY / 10,
                feePips: 0,
                bothSides: false,
                surviving: 0,
                credit: 0,
                dust: 0
            })
        );
    }

    function test_previewReserves_matchesStabilizationWithBothWriteDownLegs() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 1_000_000e18,
                fronted: 3e16,
                multiplier: 11 * RAY / 10,
                feePips: 150_000,
                bothSides: false,
                surviving: 0,
                credit: 0,
                dust: 0
            })
        );
    }

    function test_previewReserves_matchesStabilizationWhenTheFrontLossParksTheWalk() public {
        harness.seed(
            IERC20(address(token0)),
            IERC20(address(token1)),
            PreviewWriteDownHarness.Seed({
                seniorShares: 0,
                fronted: 1_000_000e18,
                multiplier: 11 * RAY / 10,
                feePips: 0,
                bothSides: false,
                surviving: 0,
                credit: 0,
                dust: 0
            })
        );
        (, uint128 previewR1) = harness.previewReserves();
        LiquidationResult memory res = harness.executeStable();
        (, uint128 committedR1) = harness.committedReserves();
        (, uint256 loans1) = harness.storedLoans();

        assertTrue(res.parked1, "a front the reserve cannot absorb parks the walk");
        assertEq(loans1, 1, "the parked tick stays open");
        assertGt(committedR1, 0, "the parked walk never clamps the reserve");
        assertEq(uint256(previewR1), uint256(committedR1), "the preview parks the same prefix the commit does");
    }

    function test_previewReserves_matchesStabilizationWhenBothSidesLiquidate() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 1_000_000e18,
                fronted: 3e16,
                multiplier: 11 * RAY / 10,
                feePips: 150_000,
                bothSides: true,
                surviving: 0,
                credit: 0,
                dust: 0
            })
        );
    }

    function test_previewLedgers_matchStabilizationWithAPrepaidCredit() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 1_000_000e18,
                fronted: 0,
                multiplier: 11 * RAY / 10,
                feePips: 150_000,
                bothSides: false,
                surviving: 3e18,
                credit: 5e17,
                dust: 0
            })
        );
    }

    function test_previewLedgers_matchStabilizationWithBankedDust() public {
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: 0,
                fronted: 3e16,
                multiplier: 11 * RAY / 10,
                feePips: 0,
                bothSides: true,
                surviving: 0,
                credit: 0,
                dust: 1
            })
        );
    }

    function _advanceSeed(uint128 fronted, uint128 surviving, bool bothSides)
        internal
        pure
        returns (PreviewWriteDownHarness.Seed memory params_)
    {
        params_ = PreviewWriteDownHarness.Seed({
            seniorShares: 1_000_000e18,
            fronted: fronted,
            multiplier: 11 * RAY / 10,
            feePips: 0,
            bothSides: bothSides,
            surviving: surviving,
            credit: 0,
            dust: 0
        });
    }

    function test_previewReserves_matchesStabilizationWhenTheWriteDownDropsTheWholeAdvance() public {
        (, uint256 kept) = _assertParityWithAdvances(_advanceSeed(0, 0, false), 0, 1e17);
        assertEq(kept, 0, "the last loan's write-down kept an advance no receivable backs");
    }

    function test_previewReserves_matchesStabilizationWhenTheWriteDownDropsPartOfTheAdvance() public {
        (, uint256 kept) = _assertParityWithAdvances(_advanceSeed(0, 3e18, false), 0, 45e16);
        assertGt(kept, 0, "the surviving loan's interest backs part of the advance");
        assertLt(kept, 45e16, "the dead loan's interest backed part of the advance");
    }

    function test_previewReserves_matchesStabilizationWhenTheSurvivingInterestKeepsTheAdvance() public {
        (, uint256 kept) = _assertParityWithAdvances(_advanceSeed(0, 3e18, false), 0, 1e17);
        assertEq(kept, 1e17, "the surviving loan's interest backs the whole advance");
    }

    function test_previewReserves_matchesStabilizationWithAnAdvanceBehindAFrontItWritesOff() public {
        _assertParityWithAdvances(_advanceSeed(3e17 + 1, 3e18, false), 0, 2e17);
    }

    function test_previewReserves_matchesStabilizationWithAnAdvanceOnBothSides() public {
        (uint256 kept0, uint256 kept1) = _assertParityWithAdvances(_advanceSeed(3e16, 0, true), 7e16, 1e17);
        assertEq(kept0, 0, "token0's write-down kept an advance no receivable backs");
        assertEq(kept1, 0, "token1's write-down kept an advance no receivable backs");
    }

    function testFuzz_previewReserves_matchesStabilizationWithASurplusAdvance(
        uint128 fronted,
        uint128 surviving,
        bool bothSides,
        uint128 advance0,
        uint128 advance1
    ) public {
        PreviewWriteDownHarness.Seed memory params = _advanceSeed(
            uint128(bound(fronted, 0, 1e18)), bothSides ? 0 : uint128(bound(surviving, 0, 10e18)), bothSides
        );
        _assertParityWithAdvances(
            params, bothSides ? uint128(bound(advance0, 0, 2e18)) : 0, uint128(bound(advance1, 0, 2e18))
        );
    }

    function testFuzz_previewReserves_matchesStabilization(
        uint128 seniorShares,
        uint128 fronted,
        uint256 multiplier,
        uint24 feePips,
        bool bothSides,
        uint128 credit,
        bool dust
    ) public {
        fronted = uint128(bound(fronted, 0, 1e18));
        _assertParity(
            PreviewWriteDownHarness.Seed({
                seniorShares: uint128(bound(seniorShares, 0, 5_000_000e18)),
                fronted: fronted,
                multiplier: bound(multiplier, RAY, 5 * RAY),
                feePips: uint24(bound(feePips, 0, 1_000_000)),
                bothSides: bothSides,
                surviving: 0,
                credit: fronted == 0 ? uint128(bound(credit, 0, 1e18)) : 0,
                dust: dust ? 1 : 0
            })
        );
    }
}
