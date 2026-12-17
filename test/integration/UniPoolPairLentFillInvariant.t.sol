// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm, console } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { SurplusSkimJudge } from "./SurplusSkimJudge.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairLentFillInvariantHandler {
    UniPoolPairLentFillInvariantBase internal immutable SUITE;

    constructor(UniPoolPairLentFillInvariantBase suite) {
        SUITE = suite;
    }

    function swap(uint256 seed) external {
        SUITE.actSwap(seed);
    }

    function fillTick(uint256 seed) external {
        SUITE.actFillTick(seed);
    }

    function placeLent(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actPlace(seed, true);
        SUITE.assertAdvanceNeverRose(advance, "placeLent");
    }

    function placeNonLent(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actPlace(seed, false);
        SUITE.assertAdvanceNeverRose(advance, "placeNonLent");
    }

    function cancelLent(uint256 seed) external {
        SUITE.actCancel(seed, true);
    }

    function cancelNonLent(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actCancel(seed, false);
        SUITE.assertAdvanceNeverRose(advance, "cancelNonLent");
    }

    function collect(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actCollect(seed);
        SUITE.assertAdvanceNeverRose(advance, "collect");
    }

    function lend(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actLend(seed);
        SUITE.assertAdvanceNeverRose(advance, "lend");
    }

    function unlend(uint256 seed) external {
        SUITE.actUnlend(seed);
    }

    function borrow(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actBorrow(seed);
        SUITE.assertAdvanceNeverRose(advance, "borrow");
    }

    function borrowLadder(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actBorrowLadder(seed);
        SUITE.assertAdvanceNeverRose(advance, "borrowLadder");
    }

    function repay(uint256 seed) external {
        SUITE.actRepay(seed);
    }

    function unlendCollateral(uint256 seed) external {
        SUITE.actUnlendCollateral(seed);
    }

    function warp(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actWarp(seed);
        SUITE.assertAdvanceNeverRose(advance, "warp");
    }

    function liquidate(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actLiquidate(seed);
        SUITE.assertAdvanceNeverRose(advance, "liquidate");
    }

    function mint(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actMint(seed);
        SUITE.assertAdvanceNeverRose(advance, "mint");
    }

    function burn(uint256 seed) external {
        SUITE.actBurn(seed);
    }

    function setLendKnobs(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actSetKnobs(seed);
        SUITE.assertAdvanceNeverRose(advance, "setLendKnobs");
    }

    function skim(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actSkim(seed);
        SUITE.assertAdvanceNeverRose(advance, "skim");
    }

    function distributeFees(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actDistributeFees(seed);
        SUITE.assertAdvanceNeverRose(advance, "distributeFees");
    }
}

abstract contract UniPoolPairLentFillInvariantBase is UniPoolPairAvailabilityFixture, SurplusSkimJudge {
    using FixedPointMathLib for uint256;

    uint256 internal constant SLICE_RESOLUTION = 1e9;
    uint256 internal constant SLICE_ROUNDING = 2;
    int256 internal constant PHANTOM_ONCE_REPAID_WEI = 1e4;
    uint128 internal constant FILL_ALL = 1e30;
    uint256 internal constant FUNDS = 1e30;

    struct Act {
        bool isFill;
        bool isToken0Out;
        int24 tick;
        uint128 amountIn;
    }

    struct Landing {
        bool ok;
        bytes4 err;
        uint256 out;
        uint256 used;
        uint256 received;
        uint256 paid;
        bool liquidated;
    }

    struct Members {
        uint256[] ids;
        address[] owners;
        int24[] ticks;
        uint256[] before;
        uint256[] afterFill;
        bool[] grown;
    }

    struct Differential {
        bool ran;
        uint256 residueFloor;
        uint256 alone;
        uint256 residueGaps;
        uint256 worstResidueGap;
        uint256 compared;
        uint256 matched;
        uint256 fallbacks;
        uint256 grown;
        uint256 whole;
        uint256 over;
        uint256 worstExcess;
        uint256 worstId;
        uint256 worstFilled;
        uint256 worstHand;
        bytes4 worstErr;
    }

    UniPoolPairLentFillInvariantHandler internal handler;

    address[4] internal makers = [address(0x5101), address(0x5102), address(0x5103), address(0x5104)];
    address[3] internal lenders = [address(0x1E01), address(0x1E02), address(0x1E03)];
    uint256[] internal orderIds;
    LoanId[] internal loanIds;

    uint256 public fillsOverHand;
    uint256 public residueFloorGaps;
    uint256 public worstResidueFloorGap;
    uint256 public membersComparedAlone;
    uint256 public worstOverHand;
    uint256 public worstOverHandId;
    uint256 public worstOverHandFilled;
    uint256 public worstOverHandHand;
    bytes4 public worstOverHandErr;
    uint256 public quoteMismatches;
    string internal firstQuoteMismatch;
    uint256 public capBreaches;
    uint256 public worstCapBreach;

    uint256 public swapsLanded;
    uint256 public fillsLanded;
    uint256 public membersCompared;
    uint256 public membersMatched;
    uint256 public handFallbacks;
    uint256 public grownCompared;
    uint256 public wholeCompared;
    uint256 public capChecks;
    uint256 public liquidationStandDowns;
    uint256 public parkedStandDowns;
    uint256 public feeSweeps;
    uint256 public advanceChecks;
    uint256 public largestAdvance;
    SkimCensus internal skimCensus;

    function _curve() internal pure virtual returns (uint256 index_);

    function _lendBorrowBps() internal pure virtual returns (uint16 bps_);

    function setUp() public override {
        super.setUp();
        _openOnCurve(_curve());
        _seedBook();
        skimCensus.deepestCoverAfter = type(int256).max;
        handler = new UniPoolPairLentFillInvariantHandler(this);
        _target();
    }

    function _target() internal virtual {
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: _selectors() }));
    }

    function _campaign() internal view virtual returns (string memory name_) {
        name_ = string.concat("UNIPOOL_LENT_FILL_", vm.toString(_curve()), "_", vm.toString(uint256(_lendBorrowBps())));
    }

    function _foldCreditCover() internal returns (int256 deepest_, uint256 underCredit_, uint256 largest_) {
        string memory key = _campaign();
        deepest_ = vm.envOr(string.concat(key, "_DEEPEST"), type(int256).max);
        underCredit_ = vm.envOr(string.concat(key, "_CHECKS"), uint256(0)) + checksUnderCredit;
        largest_ = vm.envOr(string.concat(key, "_LARGEST"), uint256(0));
        for (uint256 i; i < 2; ++i) {
            if (minCreditCoverUnderCredit[i] < deepest_) deepest_ = minCreditCoverUnderCredit[i];
            if (maxCredit[i] > largest_) largest_ = maxCredit[i];
        }
        vm.setEnv(string.concat(key, "_DEEPEST"), vm.toString(deepest_));
        vm.setEnv(string.concat(key, "_CHECKS"), vm.toString(underCredit_));
        vm.setEnv(string.concat(key, "_LARGEST"), vm.toString(largest_));
    }

    function _selectors() internal pure returns (bytes4[] memory s_) {
        s_ = new bytes4[](32);
        s_[0] = UniPoolPairLentFillInvariantHandler.swap.selector;
        s_[1] = UniPoolPairLentFillInvariantHandler.swap.selector;
        s_[2] = UniPoolPairLentFillInvariantHandler.swap.selector;
        s_[3] = UniPoolPairLentFillInvariantHandler.fillTick.selector;
        s_[4] = UniPoolPairLentFillInvariantHandler.fillTick.selector;
        s_[5] = UniPoolPairLentFillInvariantHandler.fillTick.selector;
        s_[6] = UniPoolPairLentFillInvariantHandler.fillTick.selector;
        s_[7] = UniPoolPairLentFillInvariantHandler.placeLent.selector;
        s_[8] = UniPoolPairLentFillInvariantHandler.placeLent.selector;
        s_[26] = UniPoolPairLentFillInvariantHandler.fillTick.selector;
        s_[27] = UniPoolPairLentFillInvariantHandler.placeLent.selector;
        s_[28] = UniPoolPairLentFillInvariantHandler.placeLent.selector;
        s_[9] = UniPoolPairLentFillInvariantHandler.placeNonLent.selector;
        s_[10] = UniPoolPairLentFillInvariantHandler.cancelLent.selector;
        s_[11] = UniPoolPairLentFillInvariantHandler.cancelLent.selector;
        s_[12] = UniPoolPairLentFillInvariantHandler.cancelNonLent.selector;
        s_[13] = UniPoolPairLentFillInvariantHandler.collect.selector;
        s_[14] = UniPoolPairLentFillInvariantHandler.lend.selector;
        s_[15] = UniPoolPairLentFillInvariantHandler.unlend.selector;
        s_[16] = UniPoolPairLentFillInvariantHandler.borrow.selector;
        s_[17] = UniPoolPairLentFillInvariantHandler.borrowLadder.selector;
        s_[18] = UniPoolPairLentFillInvariantHandler.repay.selector;
        s_[19] = UniPoolPairLentFillInvariantHandler.unlendCollateral.selector;
        s_[20] = UniPoolPairLentFillInvariantHandler.warp.selector;
        s_[21] = UniPoolPairLentFillInvariantHandler.warp.selector;
        s_[22] = UniPoolPairLentFillInvariantHandler.liquidate.selector;
        s_[23] = UniPoolPairLentFillInvariantHandler.mint.selector;
        s_[24] = UniPoolPairLentFillInvariantHandler.burn.selector;
        s_[25] = UniPoolPairLentFillInvariantHandler.setLendKnobs.selector;
        s_[29] = UniPoolPairLentFillInvariantHandler.skim.selector;
        s_[30] = UniPoolPairLentFillInvariantHandler.skim.selector;
        s_[31] = UniPoolPairLentFillInvariantHandler.distributeFees.selector;
    }

    function _skimVia(bool isT0, uint256 maxAmount) internal override returns (uint256 skimmed_) {
        skimmed_ = factory.skimSurplus(_views(), isT0, SKIM_TO, maxAmount);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _openOnCurve(uint256 index) internal {
        CurvePreset memory curve = CurvePresets.every()[index];
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            10_000,
            1000e18,
            500e18,
            lp,
            atMinTickBuffer(factory, 10_000, config)
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        factory.setLendBorrowBps(_lendBorrowBps(), _pairs());
    }

    function _seedBook() internal {
        _setLendFactor(true, 20_000);
        _setLendFactor(false, 20_000);
        _lendAs(lenders[0], true, 300e18);
        _lendAs(lenders[1], false, 150e18);
        (bool ok, int24 spot) = _trySpotTick();
        assertTrue(ok, "the seeded pair has no spot tick");
        _placeAt(makers[0], true, spot - 2, 150e18, true);
        _placeAt(makers[1], true, spot - 2, 90e18, true);
        _placeAt(makers[2], true, spot - 3, 120e18, true);
        _placeAt(makers[3], true, spot - 2, 40e18, false);
        _placeAt(makers[0], false, spot + 2, 70e18, true);
        _placeAt(makers[1], false, spot + 3, 50e18, true);
        _placeAt(makers[2], false, spot + 2, 20e18, false);
        _ladder(false, 7000, 60);
        _ladder(true, 9500, 60);
        _check("the seeded book");
    }

    function _setLendFactor(bool isToken0, uint32 bps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _views(), isToken0: isToken0 });
        try factory.setLendFactor(bps, tokens) { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _ladder(bool isToken0, uint256 bps, uint256 rungs) internal {
        for (uint256 j; j < rungs; ++j) {
            uint256 reached = _ledger(isToken0).totalBorrowed;
            uint256 target = pair.committedSideCap(isToken0) * bps / 10_000;
            if (reached >= target) break;
            (bool ok, int24 liqTick) = _liqTick(isToken0, int16(int256(6 + j)));
            if (!ok) break;
            uint256 amount = FixedPointMathLib.min(target - reached, _borrowRoom(liqTick, isToken0));
            if (amount < 1e16) continue;
            _borrowAt(isToken0, uint128(amount), liqTick, j % 2 == 0);
        }
    }

    function _borrowRoom(int24 liqTick, bool isToken0) internal view returns (uint256 room_) {
        try _views().getAvailableBorrow(liqTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _liqTick(bool isToken0, int16 margin) internal view returns (bool ok_, int24 tick_) {
        int24 current;
        (ok_, current) = _currentLiqTick(isToken0);
        if (!ok_) return (false, 0);
        int256 wide = int256(current) + int256(_views().getTickBuffer()) + int256(margin);
        if (!_inGrid(wide)) return (false, 0);
        tick_ = int24(wide);
    }

    function _currentLiqTick(bool isToken0) internal view returns (bool ok_, int24 tick_) {
        IUniPoolPair v = _views();
        (uint256 r0, uint256 r1) = v.getReserves();
        if (r0 == 0 || r1 == 0) return (false, 0);
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 multiplier = isToken0 ? v.getInterestMultiplier0() : v.getInterestMultiplier1();
        try v.calcTickAtPrice(price, multiplier, v.previewYieldAccumulator(isToken0), true) returns (int24 t) {
            (ok_, tick_) = (true, t);
        } catch { }
    }

    function _borrowAt(bool isToken0, uint128 amount, int24 liqTick, bool lentCollateral) internal {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, FUNDS);
        BorrowParams memory params = _borrowParams(isToken0, amount, liqTick);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(params) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loanIds.push(id);
            if (lentCollateral) _lendCollateral(id);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
    }

    function _borrowParams(bool isToken0, uint128 amount, int24 liqTick)
        internal
        view
        returns (BorrowParams memory params_)
    {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _lendCollateral(LoanId id) internal {
        try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
    }

    function _lendAs(address who, bool isToken0, uint256 amount) internal {
        MockERC20 t = isToken0 ? token0 : token1;
        t.mint(who, amount);
        vm.startPrank(who);
        t.approve(address(pair), type(uint256).max);
        try pair.lendAssets(isToken0, uint128(amount), address(0)) { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
    }

    function _placeAt(address who, bool isToken0, int24 tick, uint256 size, bool isLent) internal {
        if (isLent) size = FixedPointMathLib.min(size, _lentRoom(tick, isToken0));
        if (size == 0) return;
        MockERC20 t = isToken0 ? token0 : token1;
        t.mint(who, size);
        vm.startPrank(who);
        t.approve(address(pair), type(uint256).max);
        try pair.placeOrder(isToken0, tick, uint128(size), isLent, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            orderIds.push(id);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
    }

    function _lentRoom(int24 tick, bool isToken0) internal view returns (uint256 room_) {
        try _views().getAvailableLentOrder(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _trySpotTick() internal view returns (bool ok_, int24 tick_) {
        try pair.spotWad() returns (uint256 spot) {
            if (spot < OnePercentGrid.MIN_PRICE * 2 || spot > TickMath.MAX_PRICE / 2) return (false, 0);
            (ok_, tick_) = (true, TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, OnePercentGrid.GRID));
        } catch { }
    }

    function _inGrid(int256 tick) internal pure returns (bool in_) {
        in_ = tick > OnePercentGrid.MIN_TICK + 1 && tick < int256(OnePercentGrid.MAX_TICK) - 1;
    }

    function _logUniform(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 x_) {
        x_ = hi >> (seed % 41);
        x_ += (x_ / 2) * ((seed >> 8) % 3) / 2;
        if (x_ > hi) x_ = hi;
        if (x_ < lo) x_ = lo;
    }

    function _order(uint256 id) internal view returns (Order memory o_) {
        o_ = OrderBook.getOrder(IUniPoolPairViews(address(pair)), id);
    }

    function _orderValue(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
    }

    function _value(uint256 id) internal view returns (uint256 value_) {
        value_ = _orderValue(id).value;
    }

    function _selector(bytes memory err) internal pure returns (bytes4 s_) {
        if (err.length >= 4) s_ = bytes4(err);
    }

    function _rethrowPanic(bytes memory err) internal pure {
        if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }

    function _pick(uint256 seed, bool isLent) internal view returns (bool found_, uint256 id_, Order memory o_) {
        uint256 n;
        for (uint256 i; i < orderIds.length; ++i) {
            if (_isAlive(orderIds[i], isLent)) ++n;
        }
        if (n == 0) return (false, 0, o_);
        uint256 target = seed % n;
        for (uint256 i; i < orderIds.length; ++i) {
            if (!_isAlive(orderIds[i], isLent)) continue;
            if (target == 0) return (true, orderIds[i], _order(orderIds[i]));
            --target;
        }
    }

    function _isAlive(uint256 id, bool isLent) internal view returns (bool alive_) {
        Order memory o = _order(id);
        alive_ = o.owner != address(0) && o.isLent == isLent;
    }

    function _loan(LoanId id) internal view returns (bool alive_, LoanInfo memory l_) {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        try _views().getLoan(batch, id) returns (LoanInfo memory l) {
            l_ = l;
        } catch {
            return (false, l_);
        }
        if (l_.owner == address(0) || l_.amount == 0) return (false, l_);
        try _views().getIsLoanActive(batch, id) returns (bool active) {
            alive_ = active;
        } catch { }
    }

    function _pickLoan(uint256 seed, bool needLent) internal view returns (bool found_, LoanId id_) {
        uint256 n;
        for (uint256 i; i < loanIds.length; ++i) {
            if (_isLoanPickable(loanIds[i], needLent)) ++n;
        }
        if (n == 0) return (false, id_);
        uint256 target = seed % n;
        for (uint256 i; i < loanIds.length; ++i) {
            if (!_isLoanPickable(loanIds[i], needLent)) continue;
            if (target == 0) return (true, loanIds[i]);
            --target;
        }
    }

    function _isLoanPickable(LoanId id, bool needLent) internal view returns (bool pickable_) {
        (bool alive, LoanInfo memory l) = _loan(id);
        pickable_ = alive && (!needLent || l.isLent);
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed & 1 == 0;
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 reserveIn = isToken0Out ? r1 : r0;
        if (reserveIn < 1e16) return;
        uint256 amountIn = _logUniform(seed >> 8, 1e15, reserveIn);
        _landAndCompare(Act({ isFill: false, isToken0Out: isToken0Out, tick: 0, amountIn: uint128(amountIn) }));
    }

    function actFillTick(uint256 seed) external {
        bool isToken0Out = seed & 1 == 0;
        bool ok;
        int24 tick;
        if ((seed >> 8) % 5 != 0) {
            (ok, tick) = _restingLentTick(isToken0Out, seed >> 16);
            if (!ok) {
                isToken0Out = !isToken0Out;
                (ok, tick) = _restingLentTick(isToken0Out, seed >> 16);
            }
        }
        if (!ok) (ok, tick) = _makerTick(isToken0Out, seed >> 24);
        if (!ok) return;
        uint128 amountIn = (seed >> 64) % 4 == 1 ? uint128(bound(seed >> 72, 1e12, 1e24)) : FILL_ALL;
        _landAndCompare(Act({ isFill: true, isToken0Out: isToken0Out, tick: tick, amountIn: amountIn }));
    }

    function _restingLentTick(bool inputIsToken0, uint256 seed) internal view returns (bool ok_, int24 tick_) {
        Members memory m = _members(inputIsToken0);
        uint256 resting;
        for (uint256 k; k < m.ids.length; ++k) {
            if (m.before[k] != 0) ++resting;
        }
        if (resting == 0) return (false, 0);
        uint256 target = seed % resting;
        for (uint256 k; k < m.ids.length; ++k) {
            if (m.before[k] == 0) continue;
            if (target == 0) return (true, m.ticks[k]);
            --target;
        }
    }

    function _makerTick(bool inputIsToken0, uint256 seed) internal view returns (bool ok_, int24 tick_) {
        int24 spot;
        (ok_, spot) = _trySpotTick();
        if (!ok_) return (false, 0);
        int256 away = int256(bound(seed, 1, 12));
        int256 tick = inputIsToken0 ? int256(spot) - away : int256(spot) + away;
        if (!_inGrid(tick)) return (false, 0);
        tick_ = int24(tick);
    }

    function _landAndCompare(Act memory a) internal {
        if (!_stabilize()) return;
        Landing memory quoted = _quote(a);
        bool[2] memory within = [_within(true), _within(false)];
        (Landing memory dry, Differential memory d) = _differential(a);
        vm.recordLogs();
        Landing memory real = _land(a);
        real.liquidated = _liquidated(vm.getRecordedLogs());
        if (d.ran) _assertSameLanding(dry, real);
        _recordDifferential(d);
        _recordQuote(a, quoted, real);
        if (a.isFill && real.ok) _recordCap(within, real.liquidated);
        _check(a.isFill ? "after the fillTick" : "after the swap");
    }

    function _stabilize() internal returns (bool ok_) {
        try pair.stabilize() {
            ok_ = true;
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        if (ok_) _check("after the stabilize");
    }

    function _quote(Act memory a) internal view returns (Landing memory q_) {
        if (a.isFill) {
            try _views().quoteFillTick(a.isToken0Out, a.tick, a.amountIn) returns (uint128 out, uint128 used) {
                (q_.ok, q_.out, q_.used) = (true, out, used);
            } catch (bytes memory err) {
                q_.err = _selector(err);
            }
        } else {
            try _views().quoteAmountOut(a.isToken0Out, a.amountIn) returns (uint128 out, uint256, uint256, uint256) {
                (q_.ok, q_.out, q_.used) = (true, out, a.amountIn);
            } catch (bytes memory err) {
                q_.err = _selector(err);
            }
        }
    }

    function _land(Act memory a) internal returns (Landing memory l_) {
        MockERC20 tin = a.isToken0Out ? token1 : token0;
        MockERC20 tout = a.isToken0Out ? token0 : token1;
        tin.mint(taker, a.amountIn);
        uint256 inBefore = tin.balanceOf(taker);
        uint256 outBefore = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        if (a.isFill) _tryFillTick(a, l_);
        else _trySwap(a, l_);
        vm.stopPrank();
        l_.received = tout.balanceOf(taker) - outBefore;
        l_.paid = inBefore - tin.balanceOf(taker);
        if (!a.isFill && l_.ok) (l_.out, l_.used) = (l_.received, l_.paid);
    }

    function _tryFillTick(Act memory a, Landing memory l) internal {
        FillTickParams memory params =
            FillTickParams({ isToken0Out: a.isToken0Out, tick: a.tick, amountIn: a.amountIn, amountOut: 0, to: taker });
        try pair.fillTick(params) returns (uint128 out, uint128 used) {
            l.ok = true;
            l.out = out;
            l.used = used;
        } catch (bytes memory err) {
            _rethrowPanic(err);
            l.err = _selector(err);
        }
    }

    function _trySwap(Act memory a, Landing memory l) internal {
        SwapParams memory params =
            SwapParams({ amountIn: a.amountIn, amountOut: 0, isToken0Out: a.isToken0Out, to: taker, callBackData: "" });
        try pair.swap(params) {
            l.ok = true;
        } catch (bytes memory err) {
            _rethrowPanic(err);
            l.err = _selector(err);
        }
    }

    function _liquidated(Vm.Log[] memory logs) internal view returns (bool liquidated_) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IUniPoolPairCore.LiquidationCommitted.selector
            ) return true;
        }
    }

    function _assertSameLanding(Landing memory dry, Landing memory real) internal pure {
        assertEq(dry.ok, real.ok, "the dry run and the landing disagree on success");
        assertEq(dry.out, real.out, "the dry run and the landing paid out differently");
        assertEq(dry.used, real.used, "the dry run and the landing took in differently");
    }

    function _members(bool inputIsToken0) internal view returns (Members memory m_) {
        uint256 n;
        for (uint256 i; i < orderIds.length; ++i) {
            Order memory o = _order(orderIds[i]);
            if (o.owner != address(0) && o.isLent && o.inputIsToken0 == inputIsToken0) ++n;
        }
        m_.ids = new uint256[](n);
        m_.owners = new address[](n);
        m_.ticks = new int24[](n);
        m_.before = new uint256[](n);
        m_.afterFill = new uint256[](n);
        m_.grown = new bool[](n);
        n = 0;
        for (uint256 i; i < orderIds.length; ++i) {
            if (_readMember(m_, n, orderIds[i], inputIsToken0)) ++n;
        }
    }

    function _readMember(Members memory m, uint256 n, uint256 id, bool inputIsToken0)
        internal
        view
        returns (bool read_)
    {
        Order memory o = _order(id);
        if (o.owner == address(0) || !o.isLent || o.inputIsToken0 != inputIsToken0) return false;
        OrderValue memory v = _orderValue(id);
        m.ids[n] = id;
        m.owners[n] = o.owner;
        m.ticks[n] = o.tick;
        m.before[n] = v.value;
        m.grown[n] = v.value > v.principal;
        read_ = true;
    }

    function _differential(Act memory a) internal returns (Landing memory dry_, Differential memory d_) {
        Members memory m = _members(a.isToken0Out);
        if (m.ids.length == 0) return (dry_, d_);
        d_.ran = true;
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        dry_ = _land(a);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 k; k < m.ids.length; ++k) {
            m.afterFill[k] = _value(m.ids[k]);
        }
        vm.revertToState(snap);
        if (dry_.ok) {
            d_.residueFloor = _minTokenAmount(a.isToken0Out);
            _eachAlone(m, d_);
            (int24[] memory ticks, uint256[] memory delivered) = _lentTicksInPassOrder(logs, a.isToken0Out);
            _tickByTick(m, ticks, delivered, d_);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _minTokenAmount(bool isToken0) internal view returns (uint256 min_) {
        (uint128 min0, uint128 min1) = _views().getMinTokenAmounts();
        min_ = isToken0 ? min0 : min1;
    }

    function _eachAlone(Members memory m, Differential memory d) internal {
        for (uint256 k; k < m.ids.length; ++k) {
            if (m.afterFill[k] >= m.before[k]) continue;
            ++d.alone;
            uint256 filled = m.before[k] - m.afterFill[k];
            (bool ok, bytes4 err) = _cancelProbe(m.ids[k], m.owners[k], m.afterFill[k] == 0 ? 0 : filled);
            if (!ok) _judge(d, m.ids[k], filled, _handMax(m.ids[k], m.owners[k]), SLICE_RESOLUTION, err);
        }
    }

    function _lentTicksInPassOrder(Vm.Log[] memory logs, bool inputIsToken0)
        internal
        view
        returns (int24[] memory ticks_, uint256[] memory delivered_)
    {
        int24[] memory all = new int24[](logs.length);
        uint256[] memory out = new uint256[](logs.length);
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            (bool isLentFill, int24 tick, uint256 filled) = _lentFillTick(logs[i], inputIsToken0);
            if (!isLentFill) continue;
            uint256 at = _indexOf(all, count, tick);
            if (at == count) all[count++] = tick;
            out[at] += filled;
        }
        ticks_ = new int24[](count);
        delivered_ = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            (ticks_[i], delivered_[i]) = (all[i], out[i]);
        }
    }

    function _lentFillTick(Vm.Log memory log, bool inputIsToken0)
        internal
        view
        returns (bool isLentFill_, int24 tick_, uint256 filled_)
    {
        if (
            log.emitter != address(pair) || log.topics.length < 2
                || log.topics[0] != IUniPoolPairCore.OrderFilled.selector
        ) return (false, 0, 0);
        OrderFilledData memory d = abi.decode(log.data, (OrderFilledData));
        isLentFill_ = d.isLent && d.inputIsToken0 == inputIsToken0;
        tick_ = int24(int256(uint256(log.topics[1])) >> 232);
        filled_ = d.filledInput;
    }

    function _indexOf(int24[] memory ticks, uint256 count, int24 tick) internal pure returns (uint256 at_) {
        for (; at_ < count; ++at_) {
            if (ticks[at_] == tick) return at_;
        }
    }

    function _restingOn(Members memory m, int24 tick) internal pure returns (uint256 n_) {
        for (uint256 k; k < m.ids.length; ++k) {
            if (m.ticks[k] == tick && m.before[k] != 0) ++n_;
        }
    }

    function _tickByTick(Members memory m, int24[] memory ticks, uint256[] memory delivered, Differential memory d)
        internal
    {
        for (uint256 t; t < ticks.length; ++t) {
            bool alone = _restingOn(m, ticks[t]) == 1;
            for (uint256 k; k < m.ids.length; ++k) {
                if (m.ticks[k] != ticks[t] || m.afterFill[k] >= m.before[k]) continue;
                if (alone) _firstOnItsTick(m, k, d, delivered[t], 0);
                else _firstOnItsTick(m, k, d, m.before[k] - m.afterFill[k], SLICE_ROUNDING);
            }
            for (uint256 k; k < m.ids.length; ++k) {
                if (m.ticks[k] != ticks[t] || m.afterFill[k] >= m.before[k]) continue;
                if (!_exitLikeItsFill(m, k, alone ? delivered[t] : m.before[k] - m.afterFill[k])) return;
            }
        }
    }

    function _firstOnItsTick(Members memory m, uint256 k, Differential memory d, uint256 filled, uint256 rounding)
        internal
    {
        bool whole = m.afterFill[k] == 0;
        ++d.compared;
        if (m.grown[k]) ++d.grown;
        if (whole) ++d.whole;
        (bool ok, bytes4 err) = _cancelProbe(m.ids[k], m.owners[k], whole ? 0 : filled);
        if (ok) {
            ++d.matched;
            return;
        }
        ++d.fallbacks;
        _judge(d, m.ids[k], filled, _handMax(m.ids[k], m.owners[k]), rounding, err);
    }

    function _exitLikeItsFill(Members memory m, uint256 k, uint256 filled) internal returns (bool exited_) {
        (exited_,) = _cashCancel(m.ids[k], m.owners[k], m.afterFill[k] == 0 ? 0 : filled);
    }

    function _judge(Differential memory d, uint256 id, uint256 filled, uint256 hand, uint256 tolerance, bytes4 err)
        internal
        pure
    {
        if (filled <= hand + tolerance) return;
        if (err == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector && filled - hand < d.residueFloor) {
            ++d.residueGaps;
            if (filled - hand > d.worstResidueGap) d.worstResidueGap = filled - hand;
            return;
        }
        ++d.over;
        if (filled - hand <= d.worstExcess) return;
        d.worstExcess = filled - hand;
        d.worstId = id;
        d.worstFilled = filled;
        d.worstHand = hand;
        d.worstErr = err;
    }

    function _cashCancel(uint256 id, address who, uint256 ask) internal returns (bool ok_, bytes4 err_) {
        vm.prank(who);
        try pair.cancelOrder(id, ask, true, who, OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch (bytes memory err) {
            _rethrowPanic(err);
            err_ = _selector(err);
        }
    }

    function _cancelProbe(uint256 id, address who, uint256 ask) internal returns (bool ok_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        (ok_, err_) = _cashCancel(id, who, ask);
        vm.revertToStateAndDelete(snap);
    }

    function _cancelPasses(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        (ok_,) = _cancelProbe(id, who, ask);
    }

    function _handMax(uint256 id, address who) internal returns (uint256 max_) {
        uint256 resting = _value(id);
        if (resting == 0) return 0;
        if (_cancelPasses(id, who, 0)) return resting;
        uint256 hi = resting;
        while (hi - max_ > 1) {
            uint256 mid = max_ + (hi - max_) / 2;
            if (_cancelPasses(id, who, mid)) max_ = mid;
            else hi = mid;
        }
    }

    function _recordDifferential(Differential memory d) internal {
        membersCompared += d.compared;
        membersMatched += d.matched;
        handFallbacks += d.fallbacks;
        grownCompared += d.grown;
        wholeCompared += d.whole;
        membersComparedAlone += d.alone;
        residueFloorGaps += d.residueGaps;
        if (d.worstResidueGap > worstResidueFloorGap) worstResidueFloorGap = d.worstResidueGap;
        if (d.over == 0) return;
        fillsOverHand += d.over;
        if (d.worstExcess <= worstOverHand) return;
        worstOverHand = d.worstExcess;
        worstOverHandId = d.worstId;
        worstOverHandFilled = d.worstFilled;
        worstOverHandHand = d.worstHand;
        worstOverHandErr = d.worstErr;
    }

    function _recordQuote(Act memory a, Landing memory q, Landing memory real) internal {
        if (real.ok) {
            if (a.isFill) ++fillsLanded;
            else ++swapsLanded;
        }
        if (real.liquidated) {
            ++liquidationStandDowns;
            return;
        }
        if (q.ok && !real.ok && real.err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) {
            ++parkedStandDowns;
            return;
        }
        bool same = q.ok == real.ok
            && (!real.ok
                || (q.out == real.out && q.used == real.used && real.received == real.out && real.paid == real.used));
        if (same) return;
        ++quoteMismatches;
        if (bytes(firstQuoteMismatch).length != 0) return;
        firstQuoteMismatch = string.concat(
            a.isFill ? "fillTick quote " : "swap quote ",
            _landingText(q),
            " vs landing ",
            _landingText(real),
            " received ",
            vm.toString(real.received),
            " paid ",
            vm.toString(real.paid)
        );
    }

    function _landingText(Landing memory l) internal pure returns (string memory text_) {
        text_ = string.concat(
            "ok ",
            vm.toString(l.ok),
            " out ",
            vm.toString(l.out),
            " used ",
            vm.toString(l.used),
            " error ",
            vm.toString(abi.encodePacked(l.err))
        );
    }

    function _within(bool isToken0) internal view returns (bool within_) {
        within_ = _capExcess(isToken0) == 0;
    }

    function _capExcess(bool isToken0) internal view returns (uint256 excess_) {
        Ledger memory l = _ledger(isToken0);
        excess_ = (l.totalBorrowed + l.frontedYield).zeroFloorSub(pair.committedSideCap(isToken0));
    }

    function _recordCap(bool[2] memory within, bool liquidated) internal {
        if (liquidated) return;
        ++capChecks;
        for (uint256 s; s < 2; ++s) {
            if (!within[s]) continue;
            uint256 excess = _capExcess(s == 0);
            if (excess == 0) continue;
            ++capBreaches;
            if (excess > worstCapBreach) worstCapBreach = excess;
        }
    }

    function actPlace(uint256 seed, bool isLent) external {
        bool isToken0 = seed & 1 == 0;
        uint256 count = 1 + (seed >> 200) % 3;
        for (uint256 k; k < count; ++k) {
            (bool ok, int24 tick) = _makerTick(isToken0, (seed >> 8) % 12 + k);
            if (!ok) return;
            uint256 size = _placeSize(isToken0, isLent, tick, uint256(keccak256(abi.encode(seed, k))));
            if (size != 0) _placeAt(makers[((seed >> 128) + k) % 4], isToken0, tick, size, isLent);
        }
        _check("after a placement");
    }

    function _placeSize(bool isToken0, bool isLent, int24 tick, uint256 seed) internal view returns (uint256 size_) {
        (uint128 min0, uint128 min1) = _views().getMinTokenAmounts();
        uint256 lo = isToken0 ? min0 : min1;
        uint256 hi = isToken0 ? 400e18 : 200e18;
        if (isLent) hi = FixedPointMathLib.min(hi, _lentRoom(tick, isToken0));
        if (hi < lo || hi == 0) return 0;
        size_ = _logUniform(seed, lo, hi);
    }

    function actCancel(uint256 seed, bool isLent) external {
        (bool found, uint256 id, Order memory o) = _pick(seed, isLent);
        if (!found) return;
        uint256 resting = _value(id);
        uint256 ask = (seed >> 64) % 3 == 0 && resting > 1 ? bound(seed >> 72, 1, resting - 1) : 0;
        vm.prank(o.owner);
        try pair.cancelOrder(id, ask, (seed >> 66) & 1 == 0, o.owner, OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after a cancel");
    }

    function actCollect(uint256 seed) external {
        (bool found, uint256 id, Order memory o) = _pick(seed >> 1, seed & 1 == 0);
        if (!found) return;
        vm.prank(o.owner);
        try pair.collectOrder(id, o.owner, OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after a collect");
    }

    function _supplier(uint256 seed) internal view returns (address who_) {
        uint256 i = seed % 7;
        who_ = i < 3 ? lenders[i] : makers[i - 3];
    }

    function actLend(uint256 seed) external {
        bool isToken0 = seed & 1 == 0;
        _lendAs(_supplier(seed >> 8), isToken0, _logUniform(seed >> 16, 1e15, isToken0 ? 400e18 : 200e18));
        _check("after a lend");
    }

    function actUnlend(uint256 seed) external {
        bool isToken0 = seed & 1 == 0;
        address who = _supplier(seed >> 8);
        (, uint128 held,) = _views().getSupplyPosition(who, isToken0);
        if (held == 0) return;
        uint128 shares =
            (seed >> 16) % 3 == 0 ? _views().getMaxUnlendShares(who, isToken0) : uint128(bound(seed >> 24, 1, held));
        if (shares == 0) return;
        vm.prank(who);
        try pair.unlendShares(isToken0, shares, address(0)) { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after an unlend");
    }

    function actBorrow(uint256 seed) external {
        bool isToken0 = seed & 1 == 0;
        (bool ok, int24 liqTick) = _liqTick(isToken0, int16(int256(bound(seed >> 8, 1, 40))));
        if (!ok) return;
        uint256 room = _borrowRoom(liqTick, isToken0);
        if (room < 1e15) return;
        _borrowAt(isToken0, uint128(_logUniform(seed >> 32, 1e15, room)), liqTick, (seed >> 16) & 1 == 0);
        _check("after a borrow");
    }

    function actBorrowLadder(uint256 seed) external {
        _ladder(seed & 1 == 0, bound(seed >> 8, 8000, 10_000), 12);
        _check("after a borrow ladder");
    }

    function actRepay(uint256 seed) external {
        (bool found, LoanId id) = _pickLoan(seed, false);
        if (!found) return;
        (, LoanInfo memory l) = _loan(id);
        RepayParams memory params = _repayParams(id, l.amount, seed);
        MockERC20 t = l.isToken0 ? token0 : token1;
        t.mint(borrower, FUNDS);
        bytes memory loanBatch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(borrower);
        t.approve(address(pair), type(uint256).max);
        try pair.repay(params, loanBatch) returns (bool, uint256, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
        _check("after a repay");
    }

    function _repayParams(LoanId id, uint128 owed, uint256 seed) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: id,
            amount: (seed >> 64) % 2 == 0 ? owed : uint128(bound(seed >> 72, 1, owed)),
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: (seed >> 66) & 1 == 0,
            callbackData: ""
        });
    }

    function actUnlendCollateral(uint256 seed) external {
        (bool found, LoanId id) = _pickLoan(seed, true);
        if (!found) return;
        vm.prank(borrower);
        try pair.unlendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after an unlend of collateral");
    }

    function actWarp(uint256 seed) external {
        vm.warp(vm.getBlockTimestamp() + bound(seed, 1 hours, 20 days));
        vm.roll(vm.getBlockNumber() + 1);
        try pair.updateState() { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after a warp");
    }

    function actLiquidate(uint256 seed) external {
        if (seed & 1 == 0) {
            try pair.stabilize() { }
            catch (bytes memory err) {
                _rethrowPanic(err);
            }
        } else {
            try pair.liquidate(bound(seed >> 8, 0, 20)) { }
            catch (bytes memory err) {
                _rethrowPanic(err);
            }
        }
        _check("after a liquidation");
    }

    function actMint(uint256 seed) external {
        uint256 basis0;
        uint256 basis1;
        try _views().previewMintBasis() returns (uint256 b0, uint256 b1) {
            (basis0, basis1) = (b0, b1);
        } catch {
            return;
        }
        if (basis0 == 0 || basis1 == 0) return;
        uint256 a0 = _logUniform(seed >> 8, 1e15, 300e18);
        uint256 a1 = a0.fullMulDiv(basis1, basis0);
        if (a1 == 0 || a1 > 1e27) return;
        token0.mint(lp, a0);
        token1.mint(lp, a1);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(uint128(a0), uint128(a1), lp, "") { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
        _check("after a mint");
    }

    function actBurn(uint256 seed) external {
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        uint256 amount = held * bound(seed >> 8, 1, 6000) / 10_000;
        if (amount == 0) return;
        vm.prank(lp);
        try pair.burn(amount, lp) { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after a burn");
    }

    function actSetKnobs(uint256 seed) external {
        uint256 knob = seed % 3;
        if (knob == 0) {
            uint32[4] memory marks = [uint32(0), 2500, 10_000, 50_000];
            uint32 bps = (seed >> 9) % 4 == 0 ? marks[(seed >> 11) % 4] : uint32(bound(seed >> 16, 0, 60_000));
            _setLendFactor((seed >> 8) & 1 == 0, bps);
        } else if (knob == 1) {
            uint16[3] memory marks = [uint16(0), 9000, 10_000];
            uint16 bps = (seed >> 9) % 3 == 0 ? marks[(seed >> 11) % 3] : uint16(bound(seed >> 16, 0, 10_000));
            try factory.setLendBorrowBps(bps, _pairs()) { }
            catch (bytes memory err) {
                _rethrowPanic(err);
            }
        } else {
            try factory.setBorrowLimitBps(uint16(bound(seed >> 16, 5000, 9999)), _pairs()) { }
            catch (bytes memory err) {
                _rethrowPanic(err);
            }
        }
        _check("after a knob change");
    }

    function actSkim(uint256 seed) external {
        try pair.stabilize() { }
        catch (bytes memory err) {
            _rethrowPanic(err);
            return;
        }
        bool isToken0 = seed & 1 == 0;
        uint256 maxAmount = (seed >> 8) % 3 == 0 ? _logUniform(seed >> 16, 1, 1e21) : type(uint256).max;
        SkimCensus memory c = skimCensus;
        _judgedSkim(isToken0, maxAmount, c);
        skimCensus = c;
    }

    function actDistributeFees(uint256) external {
        try pair.distributeProtocolFees() {
            ++feeSweeps;
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after a protocol fee sweep");
    }

    function _foldSkimCount(string memory name, uint256 count) internal returns (uint256 total_) {
        string memory key = string.concat(_campaign(), "_SKIM_", name);
        total_ = vm.envOr(key, uint256(0)) + count;
        vm.setEnv(key, vm.toString(total_));
    }

    function _foldSkimCover() internal returns (int256 deepest_) {
        string memory key = string.concat(_campaign(), "_DEEPEST_AFTER_SKIM");
        deepest_ = vm.envOr(key, type(int256).max);
        if (skimCensus.deepestCoverAfter < deepest_) deepest_ = skimCensus.deepestCoverAfter;
        vm.setEnv(key, vm.toString(deepest_));
    }

    function _logSkimFolds() internal {
        console.log("skims, every run so far:", _foldSkimCount("ALL", skimCensus.skims));
        console.log("  that took something:", _foldSkimCount("TOOK", skimCensus.nonZero));
        console.log("  under a prepaid credit:", _foldSkimCount("UNDER_CREDIT", skimCensus.underCredit));
        console.log("  held back by the prepaid credit:", _foldSkimCount("HELD", skimCensus.heldBackByTheCredit));
        console.log("  refused on a parked side:", _foldSkimCount("PARKED", skimCensus.parkedRefusals));
        console.log("protocol fee sweeps, every run so far:", _foldSkimCount("FEES", feeSweeps));
        console.log("smallest X - credit right after a skim, every run so far:", _foldSkimCover());
    }

    function invariant_neitherSideIsShortOfBacking() public {
        _check("invariant");
    }

    function invariant_everyNonLentEscrowCancelsWholeInCash() public {
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < orderIds.length; ++i) {
            Order memory o = _order(orderIds[i]);
            if (o.owner == address(0) || o.isLent) continue;
            _assertCancelsWholeInCash(orderIds[i], o);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertCancelsWholeInCash(uint256 id, Order memory o) internal {
        uint256 resting = _value(id);
        MockERC20 t = o.inputIsToken0 ? token0 : token1;
        uint256 before = t.balanceOf(o.owner);
        vm.prank(o.owner);
        try pair.cancelOrder(id, 0, true, o.owner, OrderBook.batchOf(address(pair), id)) returns (
            uint256 cancelled, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            assertEq(cancelled, resting, "a non-lent whole cancel paid other than its resting escrow");
            assertEq(t.balanceOf(o.owner) - before, cancelled, "a non-lent whole cancel moved other than it returned");
        } catch (bytes memory err) {
            fail(
                string.concat("a non-lent order cannot cancel whole in cash: ", vm.toString(id), " ", vm.toString(err))
            );
        }
    }

    function invariant_everyFillClaimCollects() public {
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < orderIds.length; ++i) {
            Order memory o = _order(orderIds[i]);
            if (o.owner == address(0)) continue;
            OrderValue memory v = _orderValue(orderIds[i]);
            if (v.fixedOutput + v.yieldOutput == 0) continue;
            _assertCollects(orderIds[i], o, v.fixedOutput + v.yieldOutput);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertCollects(uint256 id, Order memory o, uint256 owed) internal {
        MockERC20 t = o.inputIsToken0 ? token1 : token0;
        uint256 before = t.balanceOf(o.owner);
        vm.prank(o.owner);
        try pair.collectOrder(id, o.owner, OrderBook.batchOf(address(pair), id)) returns (
            uint256 collected, uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            assertEq(collected, owed, "a collect paid other than the claim the view owes");
            assertEq(t.balanceOf(o.owner) - before, collected, "a collect moved other than it returned");
        } catch (bytes memory err) {
            fail(string.concat("a fill claim cannot be collected: ", vm.toString(id), " ", vm.toString(err)));
        }
    }

    function invariant_noLentFillExitsMoreThanItsHandCancelFirstOnItsTick() public view {
        assertEq(
            fillsOverHand,
            0,
            string.concat(
                "a lent fill exited more than its hand cancel as the first exit of its tick: order ",
                vm.toString(worstOverHandId),
                " filled ",
                vm.toString(worstOverHandFilled),
                " hand max ",
                vm.toString(worstOverHandHand),
                " exact cancel error ",
                vm.toString(abi.encodePacked(worstOverHandErr))
            )
        );
    }

    function invariant_everyLandedSwapAndFillPaysItsQuote() public view {
        assertEq(quoteMismatches, 0, firstQuoteMismatch);
    }

    function invariant_noFillPushesASideWithinItsCapPastIt() public view {
        assertEq(capBreaches, 0, string.concat("a fill pushed a side past its cap by ", vm.toString(worstCapBreach)));
    }

    function invariant_theSurplusCoversThePrepaidCredit() public {
        _checkCreditCover("invariant");
    }

    function invariant_theSurplusAdvanceStaysInsideTheReceivableItsFrontLeaves() public {
        for (uint256 i; i < 2; ++i) {
            bool isT0 = i == 0;
            uint256 advance = IUniPoolPair(address(pair)).getSurplusAdvance(isT0);
            if (advance == 0) continue;
            ++advanceChecks;
            if (advance > largestAdvance) largestAdvance = advance;
            Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
            uint256 room = l.totalBorrowed == 0 ? 0 : pair.supplierReceivableOf(isT0).zeroFloorSub(l.frontedYield);
            assertLe(advance, room, "a surplus advance stood past the receivable its front leaves");
        }
    }

    function advancesNow() external view returns (uint256 advances_) {
        advances_ =
            IUniPoolPair(address(pair)).getSurplusAdvance(true) + IUniPoolPair(address(pair)).getSurplusAdvance(false);
    }

    function assertAdvanceNeverRose(uint256 before, string calldata door) external view {
        assertLe(
            this.advancesNow(), before, string.concat("a door that pays no lent growth raised the advance: ", door)
        );
    }

    function _foldPhantom() internal returns (int256 largest_, int256 smallest_) {
        string memory key = string.concat(_campaign(), "_PHANTOM");
        largest_ = vm.envOr(string.concat(key, "_LARGEST"), type(int256).min);
        smallest_ = vm.envOr(string.concat(key, "_SMALLEST"), type(int256).max);
        for (uint256 i; i < 2; ++i) {
            if (maxPhantom[i] > largest_) largest_ = maxPhantom[i];
            if (minPhantom[i] < smallest_) smallest_ = minPhantom[i];
        }
        vm.setEnv(string.concat(key, "_LARGEST"), vm.toString(largest_));
        vm.setEnv(string.concat(key, "_SMALLEST"), vm.toString(smallest_));
    }

    function _foldAdvance() internal returns (uint256 checks_, uint256 largest_) {
        string memory key = string.concat(_campaign(), "_ADVANCE");
        checks_ = vm.envOr(string.concat(key, "_CHECKS"), uint256(0)) + checksUnderAdvance;
        largest_ = FixedPointMathLib.max(
            vm.envOr(string.concat(key, "_LARGEST"), uint256(0)),
            FixedPointMathLib.max(maxSurplusAdvance[0], maxSurplusAdvance[1])
        );
        vm.setEnv(string.concat(key, "_CHECKS"), vm.toString(checks_));
        vm.setEnv(string.concat(key, "_LARGEST"), vm.toString(largest_));
    }

    function _repayEveryLoanInFull() internal returns (uint256 repaid_) {
        for (uint256 i; i < loanIds.length; ++i) {
            (bool alive, LoanInfo memory l) = _loan(loanIds[i]);
            if (!alive) continue;
            MockERC20 t = l.isToken0 ? token0 : token1;
            t.mint(borrower, FUNDS);
            RepayParams memory params = _repayParams(loanIds[i], l.amount, 0);
            params.requireCash = false;
            vm.startPrank(borrower);
            t.approve(address(pair), type(uint256).max);
            try pair.repay(params, LoanBook.batchOf(address(pair), loanIds[i])) returns (
                bool, uint256, bytes memory batch
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                ++repaid_;
            } catch (bytes memory err) {
                _rethrowPanic(err);
            }
            vm.stopPrank();
        }
    }

    function _gaps() internal view returns (string memory gaps_) {
        gaps_ = string.concat(vm.toString(_phantomGap(true)), " / ", vm.toString(_phantomGap(false)));
    }

    function _phantomOnceEveryLoanRepaid() internal returns (int256 largest_, bool repaidAll_, string memory stages_) {
        uint256 snap = vm.snapshotState();
        stages_ = string.concat("token0 / token1 gaps: before ", _gaps());
        pair.stabilize();
        stages_ = string.concat(stages_, ", after the walk ", _gaps());
        _repayEveryLoanInFull();
        stages_ = string.concat(stages_, ", after the repays ", _gaps());
        repaidAll_ = _ledger(true).totalBorrowed == 0 && _ledger(false).totalBorrowed == 0;
        largest_ = FixedPointMathLib.max(_phantomGap(true), _phantomGap(false));
        if (repaidAll_) {
            assertEq(IUniPoolPair(address(pair)).getSurplusAdvance(true), 0, "every loan repaid left a token0 advance");
            assertEq(IUniPoolPair(address(pair)).getSurplusAdvance(false), 0, "every loan repaid left a token1 advance");
        }
        vm.revertToStateAndDelete(snap);
    }

    function afterInvariant() public virtual {
        (int256 phantomOnceRepaid, bool repaidAll, string memory stages) = _phantomOnceEveryLoanRepaid();
        string memory repaidKey = string.concat(_campaign(), "_PHANTOM_REPAID");
        int256 foldedOnceRepaid = vm.envOr(repaidKey, type(int256).min);
        if (repaidAll && phantomOnceRepaid > foldedOnceRepaid) foldedOnceRepaid = phantomOnceRepaid;
        vm.setEnv(repaidKey, vm.toString(foldedOnceRepaid));
        uint256 repaidRuns = vm.envOr(string.concat(repaidKey, "_RUNS"), uint256(0)) + (repaidAll ? 1 : 0);
        vm.setEnv(string.concat(repaidKey, "_RUNS"), vm.toString(repaidRuns));
        console.log("runs whose every loan repaid, every run so far:", repaidRuns);
        console.log(
            "largest ownerless past X - credit + advance once every loan repaid, every run so far:", foldedOnceRepaid
        );
        if (repaidAll) {
            assertLe(
                phantomOnceRepaid,
                PHANTOM_ONCE_REPAID_WEI,
                string.concat("every loan repaid left a phantom credit past the rounding; ", stages)
            );
        }
        console.log("swaps landed:", swapsLanded);
        console.log("fillTicks landed:", fillsLanded);
        console.log("lent members compared alone with their hand cancel:", membersComparedAlone);
        console.log("lent members compared with their hand cancel as the first exit of their tick:", membersCompared);
        console.log("  exact hand cancel passed:", membersMatched);
        console.log("  hand maximum bisected:", handFallbacks);
        console.log("  grown members:", grownCompared);
        console.log("  consumed whole:", wholeCompared);
        console.log("joint gaps below the minimum residue:", residueFloorGaps);
        console.log("  worst (wei):", worstResidueFloorGap);
        console.log("fills checked against the cap:", capChecks);
        console.log("landings that liquidated (quote stood down):", liquidationStandDowns);
        console.log("landings refused by the parked fence (quote stood down):", parkedStandDowns);
        (int256 deepest, uint256 underCredit, uint256 largest) = _foldCreditCover();
        console.log("side checks with a prepaid credit standing, every run so far:", underCredit);
        console.log("largest prepaid credit, every run so far:", largest);
        console.log("smallest X - credit under a credit, every run so far:", deepest);
        (uint256 advanceSideChecks, uint256 advanceLargest) = _foldAdvance();
        console.log("side checks with a surplus advance standing, every run so far:", advanceSideChecks);
        console.log("largest surplus advance, every run so far:", advanceLargest);
        (int256 phantomLargest, int256 phantomSmallest) = _foldPhantom();
        console.log("largest ownerless past X - credit + advance, every run so far:", phantomLargest);
        console.log("smallest ownerless past X - credit + advance, every run so far:", phantomSmallest);
        string memory key = string.concat(_campaign(), "_PHANTOM_STEP");
        int256 step = vm.envOr(key, type(int256).min);
        string memory at = vm.envOr(string.concat(key, "_AT"), string(""));
        if (largestPhantomStep > step) (step, at) = (largestPhantomStep, largestPhantomStepAt);
        vm.setEnv(key, vm.toString(step));
        vm.setEnv(string.concat(key, "_AT"), bytes(at).length == 0 ? "-" : at);
        console.log("largest rise of it in one step, every run so far:", step);
        console.log("  at:", at);
        _logSkimFolds();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handler_fillsTheSeededLentTicksNoFurtherThanTheirHandCancels() public {
        handler.fillTick(1 << 8);
        handler.fillTick(1 + (1 << 8));
        handler.warp(7 days);
        handler.fillTick((1 << 8) + (1 << 16));
        handler.swap(uint256(3) << 8);
        handler.swap(1 + (uint256(4) << 8));
        assertGt(fillsLanded + swapsLanded, 0, "no fill or swap landed");
        assertGt(membersCompared, 0, "no lent fill was compared with its hand cancel");
        assertGt(membersMatched, 0, "no exact hand cancel ran");
        invariant_neitherSideIsShortOfBacking();
        invariant_everyNonLentEscrowCancelsWholeInCash();
        invariant_everyFillClaimCollects();
        invariant_noLentFillExitsMoreThanItsHandCancelFirstOnItsTick();
        invariant_everyLandedSwapAndFillPaysItsQuote();
        invariant_noFillPushesASideWithinItsCapPastIt();
        invariant_theSurplusCoversThePrepaidCredit();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handler_skimsUnderAPrepaidCreditTakeOnlyWhatNobodyIsOwed() public {
        handler.fillTick(1 << 8);
        handler.fillTick(1 + (1 << 8));
        handler.warp(9 days);
        for (uint256 i; i < 6; ++i) {
            handler.repay(i << 8);
            handler.repay(1 + (i << 8));
        }
        handler.skim(0);
        handler.skim(1);
        handler.cancelLent(0);
        handler.cancelLent(1);
        handler.burn(4000 << 8);
        handler.skim(3 << 8);
        handler.skim(1 + (3 << 8));
        handler.distributeFees(0);
        handler.skim(0);
        assertGt(skimCensus.nonZero, 0, "no skim took anything");
        assertGt(skimCensus.underCredit, 0, "no skim ran under a prepaid credit");
        assertGe(skimCensus.deepestCoverAfter, 0, "a skim left X under the prepaid credit");
        invariant_neitherSideIsShortOfBacking();
        invariant_everyNonLentEscrowCancelsWholeInCash();
        invariant_everyFillClaimCollects();
        invariant_theSurplusCoversThePrepaidCredit();
        _logSkimCensus(skimCensus);
    }
}

contract UniPoolPairLentFillInvariantFlattestCurveTest is UniPoolPairLentFillInvariantBase {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 0;
    }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) {
        bps_ = 9000;
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_partialFillOfASharedLentBucketExitsNoMoreThanEachHandCancel() public {
        handler.placeLent(4078);
        handler.fillTick(86_232_439_396_696);
        assertGt(membersComparedAlone, 0, "the fill was not compared with each hand cancel");
        invariant_noLentFillExitsMoreThanItsHandCancelFirstOnItsTick();
        emit log_named_uint("joint gaps below the minimum residue", residueFloorGaps);
        emit log_named_uint("worst joint gap (wei)", worstResidueFloorGap);
    }
}

contract UniPoolPairLentFillInvariantDefaultCurveTest is UniPoolPairLentFillInvariantBase {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 4;
    }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) {
        bps_ = 10_000;
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_partialFillOfASharedLentBucketExitsNoMoreThanEachHandCancel() public {
        handler.placeLent(170_062_674_149_742_442);
        handler.placeLent(13_544_376_592_985_975_234_901_191_334_589_750_160_480);
        handler.placeLent(1_750_847_408_995_753_586_352_475_004_268_394_086);
        handler.setLendKnobs(1_174_510_690_058_624_613_828_050_208_340_558_523_097_362_927_300_959_571);
        handler.fillTick(177_394_934_301_517_724_443_888_257_402_173_825_685_846_664_053_617_642_615_841_867_882);
        assertGt(membersComparedAlone, 0, "the fill was not compared with each hand cancel");
        invariant_noLentFillExitsMoreThanItsHandCancelFirstOnItsTick();
        emit log_named_uint("joint gaps below the minimum residue", residueFloorGaps);
        emit log_named_uint("worst joint gap (wei)", worstResidueFloorGap);
    }
}

contract UniPoolPairLentFillInvariantMaxAmplificationCurveTest is UniPoolPairLentFillInvariantBase {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 8;
    }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) {
        bps_ = 5000;
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_partialFillOfASharedLentBucketExitsNoMoreThanEachHandCancel() public {
        handler.placeLent(4_057_249_582_658_068_379_446_529_337_684_045_073_330_985_868_423_896);
        handler.fillTick(71_000_645_271_628_404);
        assertGt(membersComparedAlone, 0, "the fill was not compared with each hand cancel");
        invariant_noLentFillExitsMoreThanItsHandCancelFirstOnItsTick();
        emit log_named_uint("joint gaps below the minimum residue", residueFloorGaps);
        emit log_named_uint("worst joint gap (wei)", worstResidueFloorGap);
    }
}
