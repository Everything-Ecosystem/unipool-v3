// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult, TickData, TokenStorage } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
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
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract LiquidationPlanPassDomainHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    mapping(bool => int24[]) internal seededTicks;

    function seed(IERC20 token0, IERC20 token1, uint128 reserve0, uint128 reserve1) external {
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
        s.precision1 = 1;
        s.tickGrid = OnePercentGrid.GRID;
        s.priceBuy = WAD;
        s.priceSell = WAD;
        s.priceOracle = WAD;
        s.lastPrices = WAD;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        s.maTime = 866;
        s.priceDecay = 120;
        s.lastUpdateTimestamp = uint64(block.timestamp);
        (s.invariantD,) = CryptoSwapMath._tryGetD(ANN, GAMMA, reserve0, reserve1);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        s.lpSupply = uint256(reserve0) + reserve1;
        _seedSide(s.token0, reserve0);
        _seedSide(s.token1, reserve1);
    }

    function _seedSide(TokenStorage storage token, uint128 reserve) private {
        token.pricingReserve = reserve;
        token.interestMultiplier = uint184(RAY);
        token.supplyIndex = RAY;
        token.reserveShares = reserve;
        token.totalSupplyShares = uint160(reserve);
        token.lowestTick = type(int24).max;
    }

    function setBand(uint256 priceBuy, uint256 priceSell) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.priceBuy, s.priceSell) = (priceBuy, priceSell);
    }

    function addTick(bool isToken0, int24 tick, uint128 debt, uint128 collateral) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage borrowed = isToken0 ? s.token0 : s.token1;
        TokenStorage storage collateralSide = isToken0 ? s.token1 : s.token0;
        _seed(isToken0, tick);
        borrowed.totalBorrowed += debt;
        borrowed.scaledBorrow += debt;
        if (tick < borrowed.lowestTick) borrowed.lowestTick = tick;
        TickData storage td = borrowed.tick[Ticks._calcTickId(tick, uint232(0))];
        td.loans = 1;
        td.scaledDebt = uint192(debt);
        td.amount = debt;
        td.collateral = collateral;
        borrowed.tickBitmap.set(Utils._calcBitmapIndex(tick));
        collateralSide.collateralBalance += collateral;
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function plan(bool untilStable) external view returns (bool planned_, bool admits_) {
        Liquidate.EntryTicks memory unknown;
        (planned_, admits_,,,) = LiquidatePreview.planLiquidation(
            Constants.PREAMBLE_LIQUIDATION_ITER, State._previewUpdateState(), untilStable, unknown
        );
    }

    function previewPreamble() external view returns (LiquidationResult memory result_) {
        result_ = LiquidatePreview.previewPreamble();
    }

    function spotDownAt(uint128 reserve0, uint128 reserve1) external view returns (uint256 spot_) {
        spot_ = PriceEma.spotWadAt(Utils._getMainStorage(), reserve0, reserve1, false);
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserve0_, reserve1_) = (s.token0.pricingReserve, s.token1.pricingReserve);
    }

    function storedLoans() external view returns (uint256 loans0_, uint256 loans1_) {
        (loans0_, loans1_) = (_liveLoans(true), _liveLoans(false));
    }

    function committedStatus() external view returns (PriceEma.Priceability status_) {
        status_ = PriceEma.committedStatus(Utils._getMainStorage());
    }

    function _seed(bool isToken0, int24 tick) private {
        int24[] storage ticks = seededTicks[isToken0];
        for (uint256 i; i < ticks.length; ++i) {
            if (ticks[i] == tick) return;
        }
        ticks.push(tick);
    }

    function _liveLoans(bool isToken0) private view returns (uint256 loans_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        int24[] storage ticks = seededTicks[isToken0];
        for (uint256 i; i < ticks.length; ++i) {
            loans_ += token.tick[Ticks._calcTickId(ticks[i], token.tickVersion[ticks[i]])].loans;
        }
    }
}

contract PreviewIdlePassHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    struct SideLedger {
        uint256 reserveShares;
        uint256 totalSupplyShares;
        uint256 reserveDust;
    }

    mapping(bool => int24[]) internal seededTicks;

    function seed(uint256 scale) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.futureAnn = ANN;
        s.initialAnn = ANN;
        s.futureGamma = GAMMA;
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
        _seedSide(s.token0, scale);
        _seedSide(s.token1, scale);
        s.invariantD = CryptoSwapMath._getD(ANN, GAMMA, scale, scale);
        s.invariantDAnn = ANN;
        s.invariantDGamma = GAMMA;
        s.lpSupply = 2 * scale;
    }

    function addTick(bool isToken0, int16 tick, uint256 debt, uint256 collateral, uint256 lentCollateral) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage borrowed = isToken0 ? s.token0 : s.token1;
        TokenStorage storage collateralSide = isToken0 ? s.token1 : s.token0;
        _seed(isToken0, tick);
        borrowed.totalBorrowed += uint128(debt);
        borrowed.scaledBorrow += uint128(debt);
        if (tick < borrowed.lowestTick) borrowed.lowestTick = tick;
        TickData storage td = borrowed.tick[Ticks._calcTickId(tick, uint232(0))];
        td.loans = 1;
        td.scaledDebt = uint192(debt);
        td.amount = uint128(debt);
        td.collateral = uint128(collateral);
        td.lentCollateral = uint128(lentCollateral);
        td.collateralShares = uint128(lentCollateral);
        borrowed.tickBitmap.set(Utils._calcBitmapIndex(tick));
        collateralSide.collateralBalance += uint128(collateral);
        collateralSide.lentCollatTotal += uint128(lentCollateral);
        collateralSide.totalSupplyShares += uint128(lentCollateral);
    }

    function executeStable() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function planVerdict() external view returns (bool planned_, bool admits_) {
        Liquidate.EntryTicks memory unknown;
        (planned_, admits_,,,) = LiquidatePreview.planLiquidation(
            Constants.PREAMBLE_LIQUIDATION_ITER, State._previewUpdateState(), true, unknown
        );
    }

    function previewStable()
        external
        view
        returns (LiquidationResult memory result_, Liquidate.PreviewPass memory pass_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        State.UpdatedState memory state = State._previewUpdateState();
        (Liquidate.EntryTicks memory entry,) = Liquidate._entryTicks(s, state, result_);
        pass_ = Liquidate._computeStableLiquidation(Constants.PREAMBLE_LIQUIDATION_ITER, state, result_, entry);
    }

    function committedReserves() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (reserve0_, reserve1_) = (s.token0.pricingReserve, s.token1.pricingReserve);
    }

    function committedLedger0() external view returns (SideLedger memory ledger_) {
        TokenStorage storage token = Utils._getMainStorage().token0;
        ledger_ = SideLedger({
            reserveShares: token.reserveShares,
            totalSupplyShares: token.totalSupplyShares,
            reserveDust: token.reserveDust
        });
    }

    function openLoans() external view returns (uint256 loans_) {
        loans_ = _liveLoans(true) + _liveLoans(false);
    }

    function _seedSide(TokenStorage storage token, uint256 scale) private {
        token.pricingReserve = uint128(scale);
        token.reserveShares = uint128((scale * 55) / 100);
        token.totalSupplyShares = uint128((scale * 66) / 100);
        token.supplyIndex = 2 * RAY;
        token.interestMultiplier = uint184((105 * RAY) / 100);
        token.lowestTick = type(int24).max;
    }

    function _seed(bool isToken0, int24 tick) private {
        int24[] storage ticks = seededTicks[isToken0];
        for (uint256 i; i < ticks.length; ++i) {
            if (ticks[i] == tick) return;
        }
        ticks.push(tick);
    }

    function _liveLoans(bool isToken0) private view returns (uint256 loans_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        int24[] storage ticks = seededTicks[isToken0];
        for (uint256 i; i < ticks.length; ++i) {
            loans_ += token.tick[Ticks._calcTickId(ticks[i], token.tickVersion[ticks[i]])].loans;
        }
    }
}

contract LiquidationPlanPassDomainTest is Test {
    uint128 internal constant DUST_RESERVE = 5.6e16;

    uint256 internal constant LAGGED_BUY = 1.5e18;

    uint256 internal constant LAGGED_SELL = 1.4e18;

    int24 internal constant DEEP_TICK = -100;

    uint128 internal constant DEEP_DEBT = 1.6e16;

    uint128 internal constant DEEP_COLLATERAL = 1e15;

    int24 internal constant BAND_TICK = 18;

    uint128 internal constant BAND_DEBT = 2e15;

    uint128 internal constant BAND_COLLATERAL = 1e16;

    uint256 internal constant SCALE = 1_000_000e18;

    uint256 internal constant DOMAIN_EDGE_SCALE = 2.437e32;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
    }

    function _harness(uint128 reserve0, uint128 reserve1) internal returns (LiquidationPlanPassDomainHarness h_) {
        h_ = new LiquidationPlanPassDomainHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        h_.seed(IERC20(address(token0)), IERC20(address(token1)), reserve0, reserve1);
    }

    function _laggedBandPool(uint128 deepCollateral) internal returns (LiquidationPlanPassDomainHarness h_) {
        h_ = _harness(DUST_RESERVE, DUST_RESERVE);
        h_.setBand(LAGGED_BUY, LAGGED_SELL);
        h_.addTick(true, DEEP_TICK, DEEP_DEBT, deepCollateral);
        h_.addTick(false, BAND_TICK, BAND_DEBT, BAND_COLLATERAL);
    }

    function test_liquidateUntilStable_parksAnArmedWalkWhoseLaterPassStartsUnpriceable() public {
        LiquidationPlanPassDomainHarness h = _laggedBandPool(DEEP_COLLATERAL);
        assertEq(uint8(h.committedStatus()), uint8(PriceEma.Priceability.Priced));
        LiquidationResult memory preview = h.previewPreamble();

        LiquidationResult memory executed = h.executeStable();

        assertEq(executed.liquidatedTicks0 + executed.liquidatedTicks1, 0);
        assertTrue(executed.parked0);
        assertFalse(executed.parked1);
        (uint256 loans0, uint256 loans1) = h.storedLoans();
        assertEq(loans0, 1);
        assertEq(loans1, 1);
        (uint128 r0, uint128 r1) = h.committedReserves();
        assertEq(r0, DUST_RESERVE);
        assertEq(r1, DUST_RESERVE);
        assertEq(preview.reserve0, r0);
        assertEq(preview.reserve1, r1);
        assertEq(preview.parked0, executed.parked0);
        assertEq(preview.parked1, executed.parked1);
    }

    function test_planLiquidation_multiPassRefusesWhereTheSinglePassRefuses() public {
        LiquidationPlanPassDomainHarness h = _laggedBandPool(DEEP_COLLATERAL);

        (bool plannedStable, bool admitsStable) = h.plan(true);
        (bool plannedSingle, bool admitsSingle) = h.plan(false);

        assertTrue(plannedStable);
        assertFalse(admitsStable);
        assertTrue(plannedSingle);
        assertFalse(admitsSingle);
    }

    function test_liquidateUntilStable_settlesWhenEveryPassStaysPriced() public {
        LiquidationPlanPassDomainHarness h = _laggedBandPool(6e15);

        LiquidationResult memory executed = h.executeStable();

        assertEq(executed.liquidatedTicks0, 1);
        assertEq(executed.liquidatedTicks1, 0);
        (uint256 loans0, uint256 loans1) = h.storedLoans();
        assertEq(loans0, 0);
        assertEq(loans1, 1);
        assertEq(uint8(h.committedStatus()), uint8(PriceEma.Priceability.Priced));
    }

    function test_liquidateUntilStable_disarmedOutOfBoundsEntryStillSettles() public {
        LiquidationPlanPassDomainHarness h = _harness(4e16, 5.7e16);
        h.setBand(LAGGED_BUY, LAGGED_SELL);
        h.addTick(false, BAND_TICK, BAND_DEBT, BAND_COLLATERAL);
        assertEq(uint8(h.committedStatus()), uint8(PriceEma.Priceability.OutOfBounds));

        LiquidationResult memory executed = h.executeStable();

        assertEq(executed.liquidatedTicks1, 1);
        (, uint256 loans1) = h.storedLoans();
        assertEq(loans1, 0);
        assertEq(uint8(h.committedStatus()), uint8(PriceEma.Priceability.Priced));
    }

    function test_liquidateUntilStable_sameBlockSecondWalkParksWhenItsLaterPassStartsUnpriceable() public {
        LiquidationPlanPassDomainHarness h = _harness(6e16, 6e16);
        uint256 spot = h.spotDownAt(6e16, 6e16);
        h.setBand(spot, spot);
        for (uint256 i; i < Constants.PREAMBLE_LIQUIDATION_ITER; ++i) {
            h.addTick(true, int24(-200 + int256(i)), 2.34375e14, 1e12);
            h.addTick(false, int24(-150 + int256(i)), 1e12, 2e12);
        }
        h.addTick(true, DEEP_TICK, 1e16, 1e12);
        h.addTick(false, 0, BAND_DEBT, 1.2e16);

        LiquidationResult memory first = h.executeStable();
        assertEq(first.liquidatedTicks0, Constants.PREAMBLE_LIQUIDATION_ITER);
        assertEq(first.liquidatedTicks1, Constants.PREAMBLE_LIQUIDATION_ITER);
        assertEq(uint8(h.committedStatus()), uint8(PriceEma.Priceability.Priced));
        (uint128 r0, uint128 r1) = h.committedReserves();

        LiquidationResult memory second = h.executeStable();

        assertEq(second.liquidatedTicks0 + second.liquidatedTicks1, 0);
        assertTrue(second.parked0);
        assertFalse(second.parked1);
        (uint256 loans0, uint256 loans1) = h.storedLoans();
        assertEq(loans0, 1);
        assertEq(loans1, 1);
        (uint128 r0After, uint128 r1After) = h.committedReserves();
        assertEq(r0After, r0);
        assertEq(r1After, r1);
    }

    function test_computeStableLiquidation_matchesTheCommitOnASideIdleForAPass() public {
        PreviewIdlePassHarness harness = _idleHarness(SCALE);
        (LiquidationResult memory preview, Liquidate.PreviewPass memory pass) = harness.previewStable();

        LiquidationResult memory executed = harness.executeStable();
        (uint128 committedR0, uint128 committedR1) = harness.committedReserves();
        PreviewIdlePassHarness.SideLedger memory ledger0 = harness.committedLedger0();

        assertEq(executed.liquidatedTicks0, 2);
        assertEq(executed.liquidatedTicks1, 2);
        assertEq(uint256(preview.reserve0), uint256(committedR0));
        assertEq(uint256(preview.reserve1), uint256(committedR1));
        assertEq(pass.p0.reserveShares, ledger0.reserveShares);
        assertEq(pass.p0.totalSupplyShares, ledger0.totalSupplyShares);
        assertEq(pass.p0.reserveDust, ledger0.reserveDust);
    }

    function test_liquidateUntilStable_parksAtTheDomainEdgeInsteadOfReverting() public {
        PreviewIdlePassHarness harness = _idleHarness(DOMAIN_EDGE_SCALE);
        (bool planned, bool admits) = harness.planVerdict();

        LiquidationResult memory executed = harness.executeStable();

        assertTrue(planned);
        assertFalse(admits);
        assertTrue(executed.parked0);
        assertTrue(executed.parked1);
        assertEq(harness.openLoans(), 4);
    }

    function _idleHarness(uint256 scale) internal returns (PreviewIdlePassHarness harness_) {
        harness_ = new PreviewIdlePassHarness();
        harness_.seed(scale);
        harness_.addTick(true, -10_000, (scale * 20) / 100, (scale * 120) / 100, 0);
        harness_.addTick(true, -9999, (scale * 80) / 100, (scale * 300) / 100, 0);
        harness_.addTick(false, -10_000, (scale * 50) / 100, (scale * 2) / 100, (scale * 2) / 100);
        harness_.addTick(false, -9999, (scale * 160) / 100, (scale * 120) / 100, (scale * 120) / 100);
    }
}
