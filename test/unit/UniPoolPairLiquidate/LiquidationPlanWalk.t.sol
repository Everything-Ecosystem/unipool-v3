// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, Vm } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult, TickData, TickId, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_X, MIN_X_RATIO } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../../src/libraries/UniPoolPairLiquidate.sol";
import {
    UniPoolPairLiquidatePreview as LiquidatePreview
} from "../../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

contract LiquidationPlanWalkHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant BALANCED = 1_000_000e18;
    int16 internal constant DUE_TICK = -1;

    function seed(IERC20 token0, IERC20 token1, uint128 reserve0, uint128 reserve1, uint128 loan0, uint128 loan1)
        external
    {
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
        s.invariantD = CryptoSwapMath._getD(ANN, GAMMA, BALANCED, BALANCED);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        Utils._getMainStorage().lpSupply = uint256(reserve0) + reserve1;
        _seedSide(s.token0, reserve0, loan0);
        _seedSide(s.token1, reserve1, loan1);
        if (loan0 != 0) s.token1.collateralBalance += loan0;
        if (loan1 != 0) s.token0.collateralBalance += loan1;
    }

    function _seedSide(TokenStorage storage token, uint128 reserve, uint128 loan) private {
        token.pricingReserve = reserve;
        token.interestMultiplier = uint184(RAY);
        token.supplyIndex = RAY;
        token.reserveShares = reserve;
        token.totalSupplyShares = uint160(reserve);
        token.lowestTick = loan != 0 ? DUE_TICK : type(int24).max;
        if (loan == 0) return;
        token.totalBorrowed = loan;
        token.scaledBorrow = loan;
        TickData storage td = token.tick[Ticks._calcTickId(DUE_TICK, uint232(0))];
        td.loans = 1;
        td.scaledDebt = uint192(loan);
        td.amount = loan;
        td.collateral = loan;
        token.tickBitmap.set(Utils._calcBitmapIndex(DUE_TICK));
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function previewPreamble() external view returns (LiquidationResult memory result_) {
        result_ = LiquidatePreview.previewPreamble();
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserve0_, reserve1_) = (s.token0.pricingReserve, s.token1.pricingReserve);
    }

    function storedLoans() external view returns (uint256 loans0_, uint256 loans1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (loans0_, loans1_) = (_liveLoans(s.token0), _liveLoans(s.token1));
    }

    function _liveLoans(TokenStorage storage token) private view returns (uint256 loans_) {
        loans_ = token.tick[Ticks._calcTickId(DUE_TICK, token.tickVersion[DUE_TICK])].loans;
    }

    function cachedD() external view returns (uint256 d_) {
        d_ = Utils._getMainStorage().invariantD;
    }

    function committedPriced() external view returns (bool priced_) {
        priced_ = PriceEma.committedStatus(Utils._getMainStorage()) == PriceEma.Priceability.Priced;
    }
}

/// @dev A token0-borrowed side carrying a positive front and two due ticks, walked by the real gate, plan and commit
/// code on the real storage layout. LP-only book: with no senior shares the gate's dead budget and the commit's
/// senior charge are both zero, so the front write-off is the ONLY reserve cut the two projections can disagree on.
contract GateDomainFrontLossHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;
    using FixedPointMathLib for uint256;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant BALANCED = 1_000_000e18;

    struct Due {
        int16 tick;
        uint128 amount;
    }

    int24[] internal seededTicks;

    function seed(
        IERC20 token0,
        IERC20 token1,
        uint128 reserve0,
        uint128 reserve1,
        uint256 multiplier,
        int128 front,
        Due[] calldata dues
    ) external {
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
        s.invariantD = CryptoSwapMath._getD(ANN, GAMMA, BALANCED, BALANCED);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        Utils._getMainStorage().lpSupply = uint256(reserve0) + reserve1;
        _seedLpSide(s.token1, reserve1);
        _seedLpSide(s.token0, reserve0);
        s.token1.collateralBalance += _seedBorrowed(s.token0, multiplier, front, dues);
    }

    function _seedLpSide(TokenStorage storage token, uint128 reserve) private {
        token.pricingReserve = reserve;
        token.interestMultiplier = uint184(RAY);
        token.supplyIndex = RAY;
        token.reserveShares = reserve;
        token.totalSupplyShares = uint160(reserve);
        token.lowestTick = type(int24).max;
    }

    /// @dev Every due tick entered at `M == RAY` (`scaledDebt == amount`), so the side's debt is `amount·multiplier`
    /// and its unpaid interest backs the front at walk entry; collateral == amount.
    function _seedBorrowed(TokenStorage storage token, uint256 multiplier, int128 front, Due[] calldata dues)
        private
        returns (uint128 collateral_)
    {
        token.interestMultiplier = uint184(multiplier);
        token.frontedYield = front;
        token.lowestTick = dues[0].tick;
        for (uint256 i; i < dues.length; ++i) {
            TickData storage td = token.tick[Ticks._calcTickId(dues[i].tick, uint232(0))];
            td.loans = 1;
            td.scaledDebt = uint192(dues[i].amount);
            td.amount = dues[i].amount;
            td.collateral = dues[i].amount;
            token.tickBitmap.set(Utils._calcBitmapIndex(dues[i].tick));
            seededTicks.push(dues[i].tick);
            token.totalBorrowed += dues[i].amount;
            token.scaledBorrow += dues[i].amount;
            collateral_ += dues[i].amount;
        }
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function executeExternal(uint256 maxIter) external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateExternal(maxIter);
    }

    function plan(uint256 budget, bool untilStable) external view returns (bool planned_, bool admits_) {
        Liquidate.EntryTicks memory unknown;
        (planned_, admits_,,,) =
            LiquidatePreview.planLiquidation(budget, State._previewUpdateState(), untilStable, unknown);
    }

    function previewPreamble() external view returns (LiquidationResult memory result_) {
        result_ = LiquidatePreview.previewPreamble();
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserve0_, reserve1_) = (s.token0.pricingReserve, s.token1.pricingReserve);
    }

    function committedFront0() external view returns (int128 front_) {
        front_ = Utils._getMainStorage().token0.frontedYield;
    }

    function storedLoans0() external view returns (uint256 loans0_) {
        TokenStorage storage token = Utils._getMainStorage().token0;
        for (uint256 i; i < seededTicks.length; ++i) {
            loans0_ += token.tick[Ticks._calcTickId(seededTicks[i], token.tickVersion[seededTicks[i]])].loans;
        }
    }

    function committedPriced() external view returns (bool priced_) {
        priced_ = PriceEma.committedStatus(Utils._getMainStorage()) == PriceEma.Priceability.Priced;
    }

    /// @dev The plan's classifier (the exact solve) on hypothetical reserves.
    function projectedPriceable(uint128 reserve0, uint128 reserve1) external view returns (bool ok_) {
        ok_ = PriceEma._projectedSolve(Utils._getMainStorage(), reserve0, reserve1).status
            == PriceEma.Priceability.Priced;
    }

    /// @dev The gate's cheap classifier stages on hypothetical reserves (precision 1, priceScale WAD).
    function cheapAdmits(uint256 reserve0, uint256 reserve1) external pure returns (bool ok_) {
        (uint256 hi, uint256 lo) = reserve0 >= reserve1 ? (reserve0, reserve1) : (reserve1, reserve0);
        ok_ = hi >= MIN_X && hi <= MAX_X && lo.fullMulDiv(WAD, hi) >= MIN_X_RATIO;
    }
}

contract WalkLedgerOnceHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;
    using FixedPointMathLib for uint256;

    struct Side {
        bool isToken0;
        uint256 multiplier;
        uint128 protocolFees;
        uint128 unrealizedCut;
        uint256 scaledBorrow;
        uint128 totalBorrowed;
        uint128 collateralBalance;
        uint128 reserve;
    }

    struct Due {
        int24 tick;
        uint64 loans;
        uint192 scaledDebt;
        uint128 amount;
        uint128 collateral;
        uint128 lentCollateral;
        uint128 collateralShares;
    }

    function seed(Side calldata side, Due[] calldata dues) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.priceScale = WAD;
        s.precision0 = 1;
        s.precision1 = 1;
        s.token0.pricingReserve = side.reserve;
        s.token1.pricingReserve = side.reserve;
        TokenStorage storage token = side.isToken0 ? s.token0 : s.token1;
        token.interestMultiplier = uint184(side.multiplier);
        token.protocolFeesAccumulated = side.protocolFees;
        token.unrealizedInterestCut = side.unrealizedCut;
        token.scaledBorrow = side.scaledBorrow;
        token.totalBorrowed = side.totalBorrowed;
        token.lowestTick = dues[0].tick;
        (side.isToken0 ? s.token1 : s.token0).collateralBalance = side.collateralBalance;
        for (uint256 i; i < dues.length; ++i) {
            TickData storage td = token.tick[Ticks._calcTickId(dues[i].tick, uint232(0))];
            td.loans = dues[i].loans;
            td.scaledDebt = dues[i].scaledDebt;
            td.amount = dues[i].amount;
            td.collateral = dues[i].collateral;
            td.lentCollateral = dues[i].lentCollateral;
            td.collateralShares = dues[i].collateralShares;
            token.tickBitmap.set(Utils._calcBitmapIndex(dues[i].tick));
        }
    }

    function walk(bool isToken0, uint256 maxIter, int24 currentTick, bool armed)
        external
        returns (int24 lastTick_, LiquidationResult memory result_)
    {
        result_ = _entryResult();
        lastTick_ = Liquidate._processLiquidation(isToken0, maxIter, currentTick, armed, result_);
    }

    function referenceWalk(bool isToken0, uint256 maxIter, int24 currentTick)
        external
        returns (int24 lastTick_, LiquidationResult memory result_)
    {
        result_ = _entryResult();
        lastTick_ = type(int24).max;
        TokenStorage storage token = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        if (token.lowestTick > currentTick) {
            return (lastTick_, result_);
        }
        uint256 debtBefore = SupplyIndex._aggregateDebt(token.scaledBorrow, token.interestMultiplier);
        if (isToken0) result_.debtBefore0 = debtBefore;
        else result_.debtBefore1 = debtBefore;
        Liquidate.LiquidationEffects memory effects;
        effects.unrealizedCutBefore = token.unrealizedInterestCut;
        effects.realizedFeeBefore =
            SupplyIndex._realizedFeeReserve(token.protocolFeesAccumulated, effects.unrealizedCutBefore);
        effects.unpaidBefore = debtBefore.zeroFloorSub(token.totalBorrowed);
        lastTick_ = _referenceLoop(token, isToken0, maxIter, currentTick, effects, result_);
    }

    function ledger(bool isToken0)
        external
        view
        returns (uint256 scaledBorrow_, uint128 protocolFees_, uint128 collateralBalance_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        scaledBorrow_ = token.scaledBorrow;
        protocolFees_ = token.protocolFeesAccumulated;
        collateralBalance_ = (isToken0 ? s.token1 : s.token0).collateralBalance;
    }

    function tickState(bool isToken0, int24 tick) external view returns (uint232 version_, bool populated_) {
        TokenStorage storage token = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        version_ = token.tickVersion[tick];
        populated_ = token.tickBitmap.get(Utils._calcBitmapIndex(tick));
    }

    function _entryResult() private view returns (LiquidationResult memory result_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
    }

    function _referenceLoop(
        TokenStorage storage token,
        bool isToken0,
        uint256 maxIter,
        int24 currentTick,
        Liquidate.LiquidationEffects memory effects,
        LiquidationResult memory result
    ) private returns (int24 lastTick_) {
        lastTick_ = type(int24).max;
        bool parked;
        uint256 iterations;
        int24 iTick = token.lowestTick;
        uint256 floorIndex = Utils._calcBitmapIndex(currentTick);
        do {
            uint256 index = token.tickBitmap.findLastSet(Utils._calcBitmapIndex(iTick), floorIndex);
            if (index == UniPoolBitmap.NOT_FOUND) break;
            iTick = Utils._calcTickFromIndex(index);
            if (iterations != 0 && iterations >= maxIter) {
                parked = true;
                break;
            }
            _referenceTick(token, isToken0, iTick, index, effects);
            lastTick_ = iTick;
            ++iterations;
        } while (true);
        if (parked) {
            if (isToken0) result.parked0 = true;
            else result.parked1 = true;
        }
        _referenceResult(isToken0, iterations, effects, result);
    }

    function _referenceTick(
        TokenStorage storage token,
        bool isToken0,
        int24 tick,
        uint256 index,
        Liquidate.LiquidationEffects memory effects
    ) private {
        uint232 tickVersion = token.tickVersion[tick];
        token.tickVersion[tick] = tickVersion + 1;
        token.tickBitmap.unset(index);
        TickId tickId = Ticks._calcTickId(tick, tickVersion);
        TickData memory td = token.tick[tickId];
        effects.totalLoans += td.loans;
        effects.decreaseBorrowedReserve += td.amount;
        effects.increaseCollateralReserve += td.collateral;
        effects.increaseLentCollateralReserve += td.lentCollateral;
        effects.seizedCollateralShares += td.collateralShares;
        TokenStorage storage collateralSide = isToken0 ? Utils._getMainStorage().token1 : Utils._getMainStorage().token0;
        collateralSide.collateralBalance =
            uint128(uint256(collateralSide.collateralBalance).zeroFloorSub(td.collateral));
        uint128 protocolFeeWriteOff = _referenceSettle(token, td.scaledDebt, effects);
        emit IUniPoolPairCore.LiquidatedTick(
            tickId,
            isToken0,
            td.loans,
            td.amount,
            td.collateral,
            td.lentCollateral,
            td.collateralShares,
            td.scaledDebt,
            protocolFeeWriteOff
        );
    }

    function _referenceSettle(
        TokenStorage storage token,
        uint256 tickScaledDebt,
        Liquidate.LiquidationEffects memory effects
    ) private returns (uint128 protocolFeeWriteOff_) {
        uint256 scaledBorrowAfter = token.scaledBorrow.zeroFloorSub(tickScaledDebt);
        token.scaledBorrow = scaledBorrowAfter;
        uint256 totalBorrowedAfter = uint256(token.totalBorrowed).zeroFloorSub(effects.decreaseBorrowedReserve);
        uint256 unpaidInterestAfter =
            SupplyIndex._aggregateDebt(scaledBorrowAfter, token.interestMultiplier).zeroFloorSub(totalBorrowedAfter);
        uint256 unrealizedCutAfter = totalBorrowedAfter == 0
            ? 0
            : SupplyIndex._survivingInterestCut(effects.unrealizedCutBefore, effects.unpaidBefore, unpaidInterestAfter);
        uint128 feeBefore = token.protocolFeesAccumulated;
        token.protocolFeesAccumulated =
            uint128(FixedPointMathLib.min(uint256(feeBefore), effects.realizedFeeBefore + unrealizedCutAfter));
        protocolFeeWriteOff_ = feeBefore - token.protocolFeesAccumulated;
    }

    function _referenceResult(
        bool isToken0,
        uint256 liquidatedTicks,
        Liquidate.LiquidationEffects memory effects,
        LiquidationResult memory result
    ) private pure {
        if (isToken0) {
            result.totalAmount0 += effects.decreaseBorrowedReserve;
            result.totalCollateral1 += effects.increaseCollateralReserve;
            result.totalLentCollateral1 += effects.increaseLentCollateralReserve;
            result.collateralShares1 += effects.seizedCollateralShares;
            result.reserve0 = uint128(uint256(result.reserve0).zeroFloorSub(effects.decreaseBorrowedReserve));
            result.reserve1 += effects.increaseCollateralReserve;
            result.liquidatedTicks0 += liquidatedTicks;
            result.totalPositions0 += effects.totalLoans;
        } else {
            result.totalAmount1 += effects.decreaseBorrowedReserve;
            result.totalCollateral0 += effects.increaseCollateralReserve;
            result.totalLentCollateral0 += effects.increaseLentCollateralReserve;
            result.collateralShares0 += effects.seizedCollateralShares;
            result.reserve1 = uint128(uint256(result.reserve1).zeroFloorSub(effects.decreaseBorrowedReserve));
            result.reserve0 += effects.increaseCollateralReserve;
            result.liquidatedTicks1 += liquidatedTicks;
            result.totalPositions1 += effects.totalLoans;
        }
    }
}

contract LiquidationPlanWalkTest is Test {
    uint128 internal constant BALANCED = 1_000_000e18;

    LiquidationPlanWalkHarness internal harness;

    uint128 internal constant R0 = 500e18;

    uint128 internal constant R1 = 1_000_000e18;

    uint128 internal constant TICK_A = 80e18;

    uint128 internal constant TICK_B = 300e18;

    int128 internal constant FRONT = 21e18;

    uint256 internal constant M = 12e26;

    GateDomainFrontLossHarness internal gateHarness;

    uint128 internal constant RESERVE = 1e24;

    uint256 internal constant MAX_DUES = 12;

    WalkLedgerOnceHarness internal live;

    WalkLedgerOnceHarness internal ref;

    function setUp() public {
        placePinnedLibraries();
    }

    function _seeded(uint128 reserve0, uint128 reserve1, uint128 loan0, uint128 loan1)
        internal
        returns (LiquidationPlanWalkHarness harness_)
    {
        vm.warp(1_000_000);
        harness_ = new LiquidationPlanWalkHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness_), 3 * uint256(BALANCED));
        token1.mint(address(harness_), 3 * uint256(BALANCED));
        harness_.seed(IERC20(address(token0)), IERC20(address(token1)), reserve0, reserve1, loan0, loan1);
    }

    function test_liquidateUntilStable_disarmedTerminalSweepStillSettlesAnUnpriceablePool() public {
        harness = _seeded(BALANCED, 1e15, 0, 5e14);
        assertFalse(harness.committedPriced());
        uint256 dBefore = harness.cachedD();
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks1, 1);
        assertFalse(executed.parked1);
        (, uint256 loans1) = harness.storedLoans();
        assertEq(loans1, 0);
        assertEq(harness.cachedD(), dBefore);
        (uint128 r0, uint128 r1) = harness.committedReserves();
        assertEq(preview.reserve0, r0);
        assertEq(preview.reserve1, r1);
    }

    function test_liquidateUntilStable_bothSidesSettleWhenTheJointProjectionStaysPriceable() public {
        harness = _seeded(BALANCED, BALANCED, 1000e18, 2500e18);
        uint256 dBefore = harness.cachedD();
        LiquidationResult memory preview = harness.previewPreamble();

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks0, 1);
        assertEq(executed.liquidatedTicks1, 1);
        assertFalse(executed.parked0);
        assertFalse(executed.parked1);
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans0 + loans1, 0);
        assertNotEq(harness.cachedD(), dBefore);
        assertTrue(harness.committedPriced());
        (uint128 r0, uint128 r1) = harness.committedReserves();
        assertEq(preview.reserve0, r0);
        assertEq(preview.reserve1, r1);
    }

    function test_liquidateUntilStable_parksAnArmedWalkWhoseSoftGatePassesButTheSolveFails() public {
        harness = _seeded(BALANCED, BALANCED, 0, 999_600e18);
        assertTrue(harness.committedPriced());
        uint256 dBefore = harness.cachedD();
        LiquidationResult memory preview = harness.previewPreamble();
        assertFalse(preview.parked0);
        assertTrue(preview.parked1);
        assertEq(preview.reserve1, BALANCED);

        LiquidationResult memory executed = harness.executeStable();

        assertEq(executed.liquidatedTicks1, 0);
        assertFalse(executed.parked0);
        assertTrue(executed.parked1);
        (, uint256 loans1) = harness.storedLoans();
        assertEq(loans1, 1);
        assertEq(harness.cachedD(), dBefore);
        (uint128 r0, uint128 r1) = harness.committedReserves();
        assertEq(r0, BALANCED);
        assertEq(r1, BALANCED);
    }

    function test_splitPassCut_aThirdSurvives_protocolKeepsTheFloor_theLossNetsTheFloor_oneUnitToNobody() public pure {
        (uint256 cutAfter, uint256 deadCut) = Liquidate._splitPassCut(100, 1000 + 100, 1000 + 300 + 50, 1000, 50);
        assertEq(cutAfter, 33, "the protocol keeps 100 x 100 / 300 = 33.33 rounded down");
        assertEq(deadCut, 66, "the loss nets 100 x 200 / 300 = 66.67 rounded down");
    }

    function test_splitPassCut_anExactSplit_leavesNothingToNobody() public pure {
        (uint256 cutAfter, uint256 deadCut) = Liquidate._splitPassCut(90, 1000 + 100, 1000 + 300 + 50, 1000, 50);
        assertEq(cutAfter, 30, "an exact surviving share is kept whole");
        assertEq(deadCut, 60, "an exact dead share is netted whole");
    }

    function test_splitPassCut_aFullyUnwoundSide_writesTheWholeCutOff() public pure {
        (uint256 cutAfter, uint256 deadCut) = Liquidate._splitPassCut(77, 5, 1000, 0, 900);
        assertEq(cutAfter, 0, "no survivor carries a cut");
        assertEq(deadCut, 77, "the whole cut dies with the pass");
    }

    function test_splitPassCut_nothingSurvives_theWholeCutDiesWithoutAUnitToNobody() public pure {
        (uint256 cutAfter, uint256 deadCut) = Liquidate._splitPassCut(77, 1000, 1000 + 300 + 50, 1000, 50);
        assertEq(cutAfter, 0, "no surviving interest carries a cut");
        assertEq(deadCut, 77, "the whole cut is netted out of the loss");
    }

    function testFuzz_splitPassCut_neitherTheProtocolNorTheLpsTakeTheInexactUnit(
        uint128 cut,
        uint128 unpaidBefore,
        uint128 unpaidAfter,
        uint128 totalBorrowed,
        uint128 principalRemoved
    ) public pure {
        unpaidBefore = uint128(bound(unpaidBefore, 1, type(uint128).max));
        cut = uint128(bound(cut, 0, unpaidBefore));
        unpaidAfter = uint128(bound(unpaidAfter, 0, unpaidBefore));
        totalBorrowed = uint128(bound(totalBorrowed, 1, type(uint128).max));
        uint256 debtBefore = uint256(unpaidBefore) + totalBorrowed + principalRemoved;
        uint256 debtAfter = uint256(unpaidAfter) + totalBorrowed;
        (uint256 cutAfter, uint256 deadCut) =
            Liquidate._splitPassCut(cut, debtAfter, debtBefore, totalBorrowed, principalRemoved);
        uint256 survivingTimesBefore = uint256(cut) * unpaidAfter;
        uint256 deadTimesBefore = uint256(cut) * (unpaidBefore - unpaidAfter);
        assertLe(cutAfter * unpaidBefore, survivingTimesBefore, "the protocol keeps at most its exact surviving share");
        assertGt((cutAfter + 1) * unpaidBefore, survivingTimesBefore, "the protocol keeps less than one unit under it");
        assertLe(deadCut * unpaidBefore, deadTimesBefore, "the loss nets at most the exact dead share");
        assertGt((deadCut + 1) * unpaidBefore, deadTimesBefore, "the loss nets less than one unit under it");
        assertEq(
            cut - cutAfter - deadCut,
            survivingTimesBefore % unpaidBefore == 0 ? 0 : 1,
            "an inexact split leaves exactly one unit to nobody, an exact one none"
        );
    }

    function _seededGate(int128 front) internal returns (GateDomainFrontLossHarness harness_) {
        GateDomainFrontLossHarness.Due[] memory dues = new GateDomainFrontLossHarness.Due[](2);
        dues[0] = GateDomainFrontLossHarness.Due({ tick: -2, amount: TICK_A });
        dues[1] = GateDomainFrontLossHarness.Due({ tick: -1, amount: TICK_B });
        harness_ = _seededGate(front, dues);
    }

    function _seededGate(int128 front, GateDomainFrontLossHarness.Due[] memory dues)
        internal
        returns (GateDomainFrontLossHarness harness_)
    {
        vm.warp(1_000_000);
        harness_ = new GateDomainFrontLossHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness_), 3 * uint256(R1));
        token1.mint(address(harness_), 3 * uint256(R1));
        harness_.seed(IERC20(address(token0)), IERC20(address(token1)), R0, R1, M, front, dues);
    }

    /// @dev The gate's domain stage must classify the reserve the commit LEAVES — principal, dead interest and the
    /// front write-off — or it over-admits at the `MIN_X_RATIO` edge and the plan refuses a walk whose prefix
    /// commits.
    /// Geometry: 500e18 against 1e6e18 (Priced, gate armed); ticks 80e18 then 300e18 at `M = 1.2·RAY`; a 21e18 front
    /// backed by the book's 76e18 of unpaid interest. After tick 1 the survivors still back the front and the curve
    /// prices. After tick 2 the book is gone, the whole front is written off, and the committed residual (99e18) sits
    /// below the cheap floor (~100e18) while the front-less projection (120e18) sits above it.
    function test_gate_projectionsBracketTheClassifierEdge() public {
        gateHarness = _seededGate(FRONT);
        uint128 afterBoth0 = R0 - TICK_A - TICK_B;
        uint128 afterBoth1 = R1 + TICK_A + TICK_B;

        assertTrue(gateHarness.committedPriced(), "the entry state prices, so the gate arms");
        assertTrue(
            gateHarness.cheapAdmits(afterBoth0, afterBoth1), "without the front leg tick 2 clears the cheap floor"
        );
        assertFalse(
            gateHarness.cheapAdmits(afterBoth0 - uint128(uint256(int256(FRONT))), afterBoth1),
            "with the front written off at the terminal the committed residual fails the cheap floor"
        );
        assertFalse(gateHarness.projectedPriceable(afterBoth0, afterBoth1), "the front-less residual fails the solve");
        assertTrue(gateHarness.projectedPriceable(R0 - TICK_A, R1 + TICK_A), "after tick 1 alone the curve prices");
    }

    function test_liquidateUntilStable_commitsThePriceablePrefixAndParksTheBoundaryTick() public {
        gateHarness = _seededGate(FRONT);
        (bool planned, bool admits) = gateHarness.plan(64, true);
        assertTrue(planned, "an armed walk previewed work");
        assertTrue(admits, "the plan admits the prefix the gate stops at");
        LiquidationResult memory preview = gateHarness.previewPreamble();

        LiquidationResult memory executed = gateHarness.executeStable();

        assertEq(executed.liquidatedTicks0, 1, "the priceable prefix commits");
        assertTrue(executed.parked0, "the boundary tick parks");
        (uint128 reserve0, uint128 reserve1) = gateHarness.committedReserves();
        assertEq(reserve0, R0 - TICK_A, "only tick 1's principal left the reserve");
        assertEq(reserve1, R1 + TICK_A);
        assertEq(preview.reserve0, reserve0, "the preview twin lands on the committed reserve");
        assertEq(preview.reserve1, reserve1);
        assertEq(gateHarness.committedFront0(), FRONT, "the survivors' interest still backs the front");
        assertEq(gateHarness.storedLoans0(), 1);
        assertTrue(gateHarness.committedPriced());
    }

    function test_liquidateExternal_fullBudgetCommitsThePrefixTheDripWouldCommit() public {
        gateHarness = _seededGate(FRONT);
        (bool planned, bool admits) = gateHarness.plan(type(uint256).max, false);
        assertTrue(planned);
        assertTrue(admits, "the single-pass plan admits the same prefix");

        LiquidationResult memory keeper = gateHarness.executeExternal(type(uint256).max);

        assertEq(keeper.liquidatedTicks0, 1, "liquidate(max) makes the progress liquidate(1) makes");
        assertTrue(keeper.parked0);
        (uint128 reserve0,) = gateHarness.committedReserves();
        assertEq(reserve0, R0 - TICK_A);
        assertEq(gateHarness.committedFront0(), FRONT);

        LiquidationResult memory again = gateHarness.executeExternal(type(uint256).max);

        assertEq(again.liquidatedTicks0, 0, "the boundary tick alone leaves the domain: it needs an inflow");
        assertTrue(again.parked0);
        assertEq(gateHarness.storedLoans0(), 1);
    }

    function test_liquidateExternal_dripCommitsTheSamePrefix() public {
        gateHarness = _seededGate(FRONT);

        LiquidationResult memory first = gateHarness.executeExternal(1);
        LiquidationResult memory second = gateHarness.executeExternal(1);

        assertEq(first.liquidatedTicks0, 1);
        assertEq(second.liquidatedTicks0, 0);
        assertTrue(second.parked0);
        (uint128 reserve0,) = gateHarness.committedReserves();
        assertEq(reserve0, R0 - TICK_A);
        assertEq(gateHarness.storedLoans0(), 1);
    }

    function test_liquidateUntilStable_frontlessTwinStillParksInsideTheSolveWindow() public {
        gateHarness = _seededGate(0);
        assertTrue(gateHarness.committedPriced());

        LiquidationResult memory executed = gateHarness.executeStable();

        assertEq(executed.liquidatedTicks0, 0, "without a front the residual is in the cheap-pass/solve-fail window");
        assertTrue(executed.parked0, "the plan-first park stays all-or-nothing there");
        assertFalse(executed.parked1, "the refused plan parks only the side it walked");
        (uint128 reserve0,) = gateHarness.committedReserves();
        assertEq(reserve0, R0);
        assertEq(gateHarness.storedLoans0(), 2);
    }

    function test_liquidateUntilStable_refusalAtTheFullTickBudgetParksOnlyTheSideWithDueTicks() public {
        uint256 count = Constants.PREAMBLE_LIQUIDATION_ITER;
        GateDomainFrontLossHarness.Due[] memory dues = new GateDomainFrontLossHarness.Due[](count);
        for (uint256 i; i < count; ++i) {
            dues[i] = GateDomainFrontLossHarness.Due({
                tick: int16(int256(i) - int256(count)), amount: (TICK_A + TICK_B) / uint128(count)
            });
        }
        gateHarness = _seededGate(0, dues);
        (bool planned, bool admits) = gateHarness.plan(count, true);
        assertTrue(planned);
        assertFalse(admits, "the walk the full budget previews leaves the solve window");
        LiquidationResult memory preview = gateHarness.previewPreamble();

        LiquidationResult memory executed = gateHarness.executeStable();

        assertEq(executed.liquidatedTicks0, 0);
        assertTrue(executed.parked0);
        assertFalse(executed.parked1, "the budget rule's blanket park does not reach the loan-free side");
        assertEq(preview.parked0, executed.parked0);
        assertEq(preview.parked1, executed.parked1);
        (uint128 reserve0,) = gateHarness.committedReserves();
        assertEq(reserve0, R0);
        assertEq(gateHarness.storedLoans0(), count);
    }

    function _dues(uint256 entropy, uint256 count, uint256 multiplier)
        internal
        pure
        returns (WalkLedgerOnceHarness.Due[] memory dues_)
    {
        dues_ = new WalkLedgerOnceHarness.Due[](count);
        int24 tick = -int24(int256(bound(uint256(keccak256(abi.encode(entropy, "start"))), 0, 2000)));
        for (uint256 i; i < count; ++i) {
            uint256 r = uint256(keccak256(abi.encode(entropy, i)));
            tick += int24(int256(bound(r % 1000, 1, 300)));
            uint128 amount = uint128(bound(r >> 16, 1e6, 1e20));
            uint128 collateral = uint128(bound(r >> 96, 0, 2e20));
            uint128 lentCollateral = uint128(bound(r >> 160, 0, collateral));
            dues_[i] = WalkLedgerOnceHarness.Due({
                tick: tick,
                loans: uint64(bound(r >> 200, 1, 5)),
                scaledDebt: uint192(bound(r >> 32, uint256(amount) * RAY / multiplier, amount)),
                amount: amount,
                collateral: collateral,
                lentCollateral: lentCollateral,
                collateralShares: uint128(bound(r >> 224, 0, lentCollateral))
            });
        }
    }

    function _side(uint256 entropy, bool isToken0, uint256 multiplier, WalkLedgerOnceHarness.Due[] memory dues)
        internal
        pure
        returns (WalkLedgerOnceHarness.Side memory side_)
    {
        uint256 scaledDebt;
        uint256 amount;
        uint256 collateral;
        for (uint256 i; i < dues.length; ++i) {
            scaledDebt += dues[i].scaledDebt;
            amount += dues[i].amount;
            collateral += dues[i].collateral;
        }
        uint256 r = uint256(keccak256(abi.encode(entropy, "side")));
        side_.isToken0 = isToken0;
        side_.multiplier = multiplier;
        side_.protocolFees = uint128(bound(r, 0, 1e20));
        side_.unrealizedCut = uint128(bound(r >> 64, 0, 2e20));
        side_.scaledBorrow = r & 1 == 0 ? scaledDebt - bound(r >> 8, 0, scaledDebt / 2) : scaledDebt + (r >> 192);
        side_.totalBorrowed =
            uint128(r & 2 == 0 ? amount - bound(r >> 16, 0, amount / 2) : amount + bound(r >> 200, 0, 1e18));
        side_.collateralBalance = uint128(
            r & 4 == 0 ? collateral - bound(r >> 24, 0, collateral / 2) : collateral + bound(r >> 208, 0, 1e18)
        );
        side_.reserve = RESERVE;
    }

    function _seededLedger(WalkLedgerOnceHarness.Side memory side, WalkLedgerOnceHarness.Due[] memory dues) internal {
        live = new WalkLedgerOnceHarness();
        ref = new WalkLedgerOnceHarness();
        live.seed(side, dues);
        ref.seed(side, dues);
    }

    function _assertSameLogs(Vm.Log[] memory a, Vm.Log[] memory b) internal pure {
        assertEq(a.length, b.length, "same number of events");
        for (uint256 i; i < a.length; ++i) {
            assertEq(a[i].topics, b[i].topics, "same event and tick id");
            assertEq(a[i].data, b[i].data, "same per-tick values, protocolFeeWriteOff included");
        }
    }

    function testFuzz_processLiquidation_matchesThePerTickStorageWalk(
        uint256 entropy,
        uint8 count,
        uint8 maxIter,
        uint8 stopAt,
        uint256 multiplier,
        bool isToken0,
        bool armed
    ) public {
        count = uint8(bound(count, 1, MAX_DUES));
        multiplier = bound(multiplier, RAY, 3 * RAY);
        WalkLedgerOnceHarness.Due[] memory dues = _dues(entropy, count, multiplier);
        _seededLedger(_side(entropy, isToken0, multiplier, dues), dues);
        stopAt = uint8(bound(stopAt, 0, count));

        _assertSameWalk(
            isToken0,
            bound(maxIter, 0, uint256(count) + 1),
            stopAt == 0 ? dues[0].tick - 1 : dues[stopAt - 1].tick,
            armed
        );
        _assertSameLedger(isToken0);
        _assertSameTicks(isToken0, dues);
    }

    function _assertSameWalk(bool isToken0, uint256 budget, int24 currentTick, bool armed) internal {
        vm.recordLogs();
        (int24 lastLive, LiquidationResult memory resultLive) = live.walk(isToken0, budget, currentTick, armed);
        Vm.Log[] memory logsLive = vm.getRecordedLogs();
        (int24 lastRef, LiquidationResult memory resultRef) = ref.referenceWalk(isToken0, budget, currentTick);
        Vm.Log[] memory logsRef = vm.getRecordedLogs();
        assertEq(lastLive, lastRef, "same last tick");
        assertEq(abi.encode(resultLive), abi.encode(resultRef), "same pass accumulator");
        _assertSameLogs(logsLive, logsRef);
    }

    function _assertSameTicks(bool isToken0, WalkLedgerOnceHarness.Due[] memory dues) internal view {
        for (uint256 i; i < dues.length; ++i) {
            (uint232 versionLive, bool populatedLive) = live.tickState(isToken0, dues[i].tick);
            (uint232 versionRef, bool populatedRef) = ref.tickState(isToken0, dues[i].tick);
            assertEq(versionLive, versionRef, "same version bump");
            assertEq(populatedLive, populatedRef, "same bitmap bit");
        }
    }

    function _assertSameLedger(bool isToken0) internal view {
        (uint256 scaledBorrowLive, uint128 feesLive, uint128 collateralLive) = live.ledger(isToken0);
        (uint256 scaledBorrowRef, uint128 feesRef, uint128 collateralRef) = ref.ledger(isToken0);
        assertEq(scaledBorrowLive, scaledBorrowRef, "same stored scaledBorrow");
        assertEq(feesLive, feesRef, "same stored fee pot");
        assertEq(collateralLive, collateralRef, "same stored collateral escrow");
    }

    function test_processLiquidation_writesTheWalkLedgerOnce() public {
        uint256 count = 6;
        WalkLedgerOnceHarness.Due[] memory dues = _dues(7, count, 2 * RAY);
        _seededLedger(_side(7, true, 2 * RAY, dues), dues);
        int24 top = dues[count - 1].tick;

        vm.startStateDiffRecording();
        (int24 lastLive,) = live.walk(true, count, top, true);
        VmSafe.StorageAccess[] memory writesLive = _writes(vm.stopAndReturnStateDiff(), address(live));
        vm.startStateDiffRecording();
        (int24 lastRef,) = ref.referenceWalk(true, count, top);
        VmSafe.StorageAccess[] memory writesRef = _writes(vm.stopAndReturnStateDiff(), address(ref));

        assertEq(lastLive, top, "the armed walk settles every tick");
        assertEq(lastRef, top);
        uint256 fewer;
        for (uint256 i; i < writesRef.length; ++i) {
            uint256 liveCount = _countOf(writesLive, writesRef[i].slot);
            uint256 refCount = _countOf(writesRef, writesRef[i].slot);
            assertLe(liveCount, refCount, "no slot is written more often");
            if (liveCount < refCount && _firstOf(writesRef, writesRef[i].slot) == i) {
                assertEq(liveCount, 1, "a ledger slot is written once per walk");
                assertEq(refCount, count, "the per-tick walk wrote it once per tick");
                ++fewer;
            }
        }
        assertEq(fewer, 3, "scaledBorrow, the fee pot and the collateral escrow");
        assertEq(writesLive.length, writesRef.length - 3 * (count - 1));
    }

    function test_processLiquidation_refusedFirstTickWritesNothing() public {
        WalkLedgerOnceHarness.Due[] memory dues = _dues(11, 3, RAY);
        WalkLedgerOnceHarness.Side memory side = _side(11, false, RAY, dues);
        side.reserve = dues[0].amount - 1;
        _seededLedger(side, dues);

        vm.startStateDiffRecording();
        (int24 last, LiquidationResult memory result) = live.walk(false, 3, dues[2].tick, true);
        VmSafe.StorageAccess[] memory writes = _writes(vm.stopAndReturnStateDiff(), address(live));

        assertEq(last, type(int24).max, "the gate refuses the first tick");
        assertTrue(result.parked1);
        assertEq(writes.length, 0, "a refused walk leaves storage untouched");
    }

    function _writes(VmSafe.AccountAccess[] memory accesses, address account)
        internal
        pure
        returns (VmSafe.StorageAccess[] memory writes_)
    {
        uint256 n;
        for (uint256 i; i < accesses.length; ++i) {
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                VmSafe.StorageAccess memory a = accesses[i].storageAccesses[j];
                if (a.account == account && a.isWrite && !a.reverted) ++n;
            }
        }
        writes_ = new VmSafe.StorageAccess[](n);
        n = 0;
        for (uint256 i; i < accesses.length; ++i) {
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                VmSafe.StorageAccess memory a = accesses[i].storageAccesses[j];
                if (a.account == account && a.isWrite && !a.reverted) writes_[n++] = a;
            }
        }
    }

    function _countOf(VmSafe.StorageAccess[] memory writes, bytes32 slot) internal pure returns (uint256 count_) {
        for (uint256 i; i < writes.length; ++i) {
            if (writes[i].slot == slot) ++count_;
        }
    }

    function _firstOf(VmSafe.StorageAccess[] memory writes, bytes32 slot) internal pure returns (uint256 index_) {
        while (writes[index_].slot != slot) ++index_;
    }
}
