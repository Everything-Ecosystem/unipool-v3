// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    FeeParams,
    LiquidationCommittedData,
    LoanId,
    LoanInfo,
    PairCreationConfig,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { HumanSpecSwapFixture } from "./HumanSpecSwap.t.sol";

contract HumanSpecSplitSwapsActor {
    function trade(
        IUniPoolPair pair,
        MockERC20Flex paid,
        MockERC20Flex received,
        bool isToken0Out,
        uint256 amountIn,
        uint256 pieces
    ) public returns (uint256 out_) {
        paid.approve(address(pair), type(uint256).max);
        uint256 before = received.balanceOf(address(this));
        uint256 piece = amountIn / pieces;
        for (uint256 i; i < pieces; ++i) {
            uint256 size = i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece;
            pair.swap(
                SwapParams({
                    amountIn: uint128(size), amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
                })
            );
        }
        out_ = received.balanceOf(address(this)) - before;
    }

    function thereAndBack(
        IUniPoolPair pair,
        MockERC20Flex paid,
        MockERC20Flex received,
        bool isToken0Out,
        uint256 amountIn,
        uint256 piecesThere,
        uint256 piecesBack
    ) external returns (uint256 there_, uint256 back_) {
        there_ = trade(pair, paid, received, isToken0Out, amountIn, piecesThere);
        back_ = trade(pair, received, paid, !isToken0Out, there_, piecesBack);
    }

    function tradeAtLeast(
        IUniPoolPair pair,
        MockERC20Flex paid,
        MockERC20Flex received,
        bool isToken0Out,
        uint256 amountIn,
        uint256 minimumOut
    ) external returns (uint256 out_) {
        paid.approve(address(pair), type(uint256).max);
        uint256 before = received.balanceOf(address(this));
        pair.swap(
            SwapParams({
                amountIn: uint128(amountIn),
                amountOut: uint128(minimumOut),
                isToken0Out: isToken0Out,
                to: address(this),
                callBackData: ""
            })
        );
        out_ = received.balanceOf(address(this)) - before;
    }

    function rest(IUniPoolPair pair, MockERC20Flex token, int24 tick, bool isToken0, uint256 amount) external {
        token.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, isToken0 ? uint128(amount) : 0, isToken0 ? 0 : uint128(amount), 0, address(0));
    }

    function unrest(IUniPoolPair pair, int24 tick) external returns (uint256 amount0_, uint256 amount1_) {
        (amount0_, amount1_) = pair.closeLiquidity(tick, 1e18, address(this));
    }
}

abstract contract HumanSpecSplitSwapsFixture is HumanSpecSwapFixture {
    uint8 internal constant RECENTERING_OFF = 0;
    uint8 internal constant RECENTERING_AS_CREATED = 1;
    uint8 internal constant RECENTERING_EAGER = 2;
    uint8 internal constant RECENTERING_IN_JUMPS = 3;
    uint8 internal constant RECENTERING_SLOW = 4;

    uint8 internal constant PLAIN = 0;
    uint8 internal constant BAND = 1;
    uint8 internal constant DYNAMIC_FEE_OF_THE_TESTS = 2;
    uint8 internal constant DYNAMIC_FEE_REALISTIC = 3;
    uint8 internal constant RECENTERING = 4;
    uint8 internal constant SURCHARGE = 5;
    uint8 internal constant TICK_LIMIT = 6;
    uint8 internal constant PLAIN_AT_THE_FEE_FLOOR = 7;

    uint256 internal constant AS_CREATED = 0;
    uint256 internal constant FEE_FLOOR_NO_RECENTERING = 1;
    uint256 internal constant FEE_FLOOR = 2;
    uint256 internal constant FEE_FLOOR_EAGER_RECENTERING = 3;
    uint256 internal constant MOODS = 12;

    struct Mood {
        bool keepFees;
        uint24 lp;
        uint24 protocol;
        uint24 outFee;
        uint64 feeGamma;
        uint24 utilizationMax;
        uint64 priceDecay;
        uint8 recentering;
    }

    struct Trip {
        bool isToken0Out;
        uint256 amountIn;
        uint256 piecesThere;
        uint256 piecesBack;
        uint256 wait;
        uint256 blocksBack;
        uint256 gap;
        bool oneTransaction;
    }

    struct Tally {
        bool ok;
        uint256 there;
        uint256 back;
        int256 gainPpb;
        int256 lpPpb;
    }

    struct Squeeze {
        bool isToken0Out;
        uint256 attackIn;
        uint256 piecesThere;
        uint256 victimIn;
        uint256 piecesBack;
        uint256 wait;
    }

    struct SqueezeTally {
        bool ok;
        uint256 there;
        uint256 back;
        int256 gainPpb;
        int256 lpPpb;
        uint256 victimAlone;
        uint256 victimOut;
    }

    struct OrderTally {
        bool ok;
        uint256 there;
        uint256 left;
        uint256 earned;
        uint256 victimAlone;
        uint256 victimOut;
        int24 tick;
    }

    struct Watch {
        bool ok;
        uint256 out;
        int256 worstPpb;
        uint256 recenterings;
    }

    uint8 internal constant PEGGED = 0;
    uint8 internal constant MAJOR = 1;
    uint8 internal constant LONG_TAIL = 2;
    uint24 internal constant GUIDE_TIER = 10_000;
    uint256 internal constant BLOCK_TIME = 12;
    uint256 internal constant HIGH_A = 1;
    uint256 internal constant HIGH_GAMMA = 2;
    uint256 internal constant HIGH_FEE = 4;
    uint256 internal constant SLOW_BAND = 8;
    uint256 internal constant LIVED = 1.002e18;

    struct Market {
        uint64 ann;
        uint64 gamma;
        uint64 adjustmentStep;
        uint64 maTime;
        uint16 tolerance;
        uint64 priceDecay;
        uint24 lp;
        uint16 penalty;
    }

    struct Plan {
        bool isToken0Out;
        uint256 pushBps;
        uint256 pushes;
        uint256 wait;
        uint256 piecesBack;
        uint256 blocksBack;
        uint256 arbitrageFrom;
    }

    struct Outing {
        bool ok;
        uint256 pushesDone;
        uint256 paid;
        uint256 there;
        uint256 back;
    }

    uint8 internal constant ORDER_PLAIN = 0;
    uint8 internal constant ORDER_LENT = 1;
    uint8 internal constant ORDER_LIQUIDITY = 2;

    struct Ambush {
        bool isToken0Out;
        uint256 attackIn;
        uint256 victimIn;
        uint256 victimMinimum;
        uint256 steps;
        uint8 kind;
    }

    struct AmbushTally {
        bool pushed;
        bool placed;
        bool victimOk;
        uint256 there;
        uint256 left;
        uint256 earned;
        uint256 victimOut;
        int24 tick;
        bytes4 refusal;
    }

    struct Ledger {
        uint256 virtualPrice;
        uint256 xcpProfit;
        uint256 scale;
        uint256 spot;
        uint256 reserve0;
        uint256 reserve1;
        uint256 wealth;
    }

    HumanSpecSplitSwapsActor internal attacker;
    HumanSpecSplitSwapsActor internal victim;
    HumanSpecSplitSwapsActor internal arbitrageur;
    uint256 internal arbitrageGain;
    uint256 internal arbitrageTrades;
    uint24 internal marketTier;

    function setUp() public virtual override {
        super.setUp();
        attacker = new HumanSpecSplitSwapsActor();
        victim = new HumanSpecSplitSwapsActor();
        arbitrageur = new HumanSpecSplitSwapsActor();
    }

    function _guideMarket(uint8 pairType, uint256 corner) internal pure returns (Market memory k_) {
        bool highA = corner % 2 == 1;
        bool highGamma = (corner / 2) % 2 == 1;
        bool highFee = (corner / 4) % 2 == 1;
        bool slowBand = (corner / 8) % 2 == 1;
        if (pairType == PEGGED) {
            k_ = Market({
                ann: highA ? 400_000_000 : 8_000_000,
                gamma: highGamma ? 1e17 : 1e16,
                adjustmentStep: 5e14,
                maTime: 1800,
                tolerance: 200,
                priceDecay: 600,
                lp: highFee ? 1000 : 500,
                penalty: 500
            });
        } else if (pairType == MAJOR) {
            k_ = Market({
                ann: highA ? 4_000_000 : 400_000,
                gamma: highGamma ? 1e16 : 150_000_000_000_000,
                adjustmentStep: 2e15,
                maTime: 866,
                tolerance: 1000,
                priceDecay: slowBand ? 300 : 120,
                lp: highFee ? 5000 : 2500,
                penalty: 1500
            });
        } else {
            k_ = Market({
                ann: highA ? 400_000 : 80_000,
                gamma: highGamma ? 1e16 : 1e15,
                adjustmentStep: 3e15,
                maTime: 1200,
                tolerance: 1500,
                priceDecay: slowBand ? 900 : 300,
                lp: highFee ? 10_000 : 5000,
                penalty: 2000
            });
        }
    }

    function _firstExampleMarket(uint24 lp, uint16 tolerance) internal pure returns (Market memory k_) {
        k_ = Market({
            ann: DefaultPairConfig.ANN,
            gamma: DefaultPairConfig.GAMMA,
            adjustmentStep: DefaultPairConfig.ADJUSTMENT_STEP,
            maTime: DefaultPairConfig.MA_TIME,
            tolerance: tolerance,
            priceDecay: DefaultPairConfig.PRICE_DECAY,
            lp: lp,
            penalty: DefaultPairConfig.LIQUIDATION_PENALTY_BPS
        });
    }

    function _openMarket(Market memory k) internal {
        _openMarketOn(k, GUIDE_TIER);
    }

    function _openMarketOn(Market memory k, uint24 tier) internal {
        marketTier = tier;
        delete cellTicks;
        (token0, token1) = _orderedTokens(18, 18);
        (uint128 g0, uint128 g1) = _genesis();
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = (k.ann, k.gamma);
        (config.curve.adjustmentStep, config.curve.maTime) = (k.adjustmentStep, k.maTime);
        (config.curve.swapPriceToleranceBps, config.curve.priceDecay) = (k.tolerance, k.priceDecay);
        (config.fees.lpSwapFeePips, config.fees.protocolSwapFeePips) = (k.lp, 0);
        config.borrowRisk.liquidationPenaltyBps = k.penalty;
        int256 minBuffer = int256(factory.minTickBuffer(tier, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), tier, g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
    }

    function openMarket(Market memory k) external {
        _openMarket(k);
    }

    function _guidePlan(uint256 code, Market memory k) internal pure returns (Plan memory p_) {
        p_ = Plan({
            isToken0Out: code % 2 == 0,
            pushBps: 2000,
            pushes: (code / 2) % 2 == 0 ? 1 : 10,
            wait: (code / 4) % 2 == 0 ? 2 * k.priceDecay : k.priceDecay + k.maTime,
            piecesBack: (code / 8) % 3 == 0 ? 1 : 20,
            blocksBack: (code / 8) % 3 == 2 ? 20 : 1,
            arbitrageFrom: 0
        });
    }

    function _liveUntil(uint256 targetVirtualPrice) internal {
        uint256 decay = _p().getPriceDecay();
        for (uint256 i; i < 2500 && _virtualPrice() < targetVirtualPrice; ++i) {
            uint256 before = token0.balanceOf(arb);
            if (!_otherSwap(uint128(_reserveIn(true) / 50), true)) break;
            _nextBlock(decay + 1);
            _otherSwap(uint128(token0.balanceOf(arb) - before), false);
            _nextBlock(decay + 1);
        }
        _rest();
    }

    function _setGuard(uint24 tier, uint16 toleranceBps) internal {
        PairCreationConfig memory config = defaultPairCreationConfig();
        (config.fees.lpSwapFeePips, config.fees.protocolSwapFeePips,) = _p().getFeesPips();
        (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = _p().getDynamicFeeParams();
        (config.fees.utilizationFeeMaxPips,) = _p().getUtilizationFee();
        config.curve.swapPriceToleranceBps = toleranceBps;
        config.curve.priceDecay = _p().getPriceDecay();
        uint256 needed = factory.minTickBuffer(tier, config);
        if (needed > uint256(int256(_p().getTickBuffer()))) factory.setTickBuffer(int16(int256(needed)), _pairList());
        factory.setSwapPriceToleranceBps(toleranceBps, _pairList());
    }

    function _setBand(uint24 tier, uint64 priceDecay) internal {
        PairCreationConfig memory config = defaultPairCreationConfig();
        (config.fees.lpSwapFeePips, config.fees.protocolSwapFeePips,) = _p().getFeesPips();
        (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = _p().getDynamicFeeParams();
        (config.fees.utilizationFeeMaxPips,) = _p().getUtilizationFee();
        config.curve.swapPriceToleranceBps = _p().getSwapPriceToleranceBps();
        config.curve.priceDecay = priceDecay;
        uint256 needed = factory.minTickBuffer(tier, config);
        if (needed > uint256(int256(_p().getTickBuffer()))) factory.setTickBuffer(int16(int256(needed)), _pairList());
        factory.setPriceDecay(priceDecay, _pairList());
    }

    function collectFor(address who, uint256 id) external returns (uint256 collected_) {
        collected_ = _collect(who, id);
    }

    function _attackerOrder(bool isToken0Out, int24 tick, uint256 amount, bool lent)
        internal
        returns (bool placed_, uint256 id_)
    {
        MockERC20Flex token = _tokenOut(isToken0Out);
        vm.startPrank(address(attacker));
        token.approve(address(pair), type(uint256).max);
        try pair.placeOrder(isToken0Out, tick, uint128(amount), lent, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (placed_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _settleAttackerOrder(uint256 id) internal {
        if (_value(id).fixedOutput + _value(id).yieldOutput != 0) {
            try this.collectFor(address(attacker), id) returns (uint256) { } catch { }
        }
        if (!_value(id).closed) {
            try this.cancelWhole(address(attacker), id) returns (uint256) { } catch { }
        }
    }

    function _ambush(Ambush memory m) internal returns (AmbushTally memory y_) {
        MockERC20Flex paid = _tokenIn(m.isToken0Out);
        MockERC20Flex received = _tokenOut(m.isToken0Out);
        paid.mint(address(attacker), m.attackIn);
        (y_.pushed, y_.there) = _pieces(attacker, m.isToken0Out, m.attackIn, 1, false);
        uint256 id;
        if (y_.pushed) {
            y_.tick = _tickAway(m.isToken0Out, m.steps);
            if (m.kind == ORDER_LIQUIDITY) {
                try attacker.rest(_p(), received, y_.tick, m.isToken0Out, y_.there) {
                    y_.placed = true;
                } catch { }
            } else {
                (y_.placed, id) = _attackerOrder(m.isToken0Out, y_.tick, y_.there, m.kind == ORDER_LENT);
            }
        }
        paid.mint(address(victim), m.victimIn);
        try victim.tradeAtLeast(_p(), paid, received, m.isToken0Out, m.victimIn, m.victimMinimum) returns (
            uint256 out
        ) {
            (y_.victimOk, y_.victimOut) = (true, out);
        } catch (bytes memory reason) {
            if (reason.length >= 4) y_.refusal = bytes4(reason);
        }
        if (y_.placed && m.kind == ORDER_LIQUIDITY) {
            try attacker.unrest(_p(), y_.tick) returns (uint256, uint256) { } catch { }
        } else if (y_.placed) {
            _settleAttackerOrder(id);
        }
        y_.earned = paid.balanceOf(address(attacker));
        y_.left = received.balanceOf(address(attacker));
    }

    function _wealth(uint256 market) internal view returns (uint256 wealth_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        wealth_ = r0 + r1 * market / 1e18;
    }

    function _ledger(uint256 market) internal view returns (Ledger memory l_) {
        (,,, l_.xcpProfit, l_.virtualPrice) = _p().getOracleState();
        (l_.reserve0, l_.reserve1) = _p().getReserves();
        l_.scale = _scale();
        l_.spot = pair.spotWad();
        l_.wealth = l_.reserve0 + l_.reserve1 * market / 1e18;
    }

    function _largestPush(bool isToken0Out, uint256 cap) internal view returns (uint256 amountIn_) {
        uint256 hi = cap;
        if (hi == 0) return 0;
        (bool ok,) = _quotedOut(isToken0Out, uint128(hi));
        if (ok) return hi;
        uint256 lo;
        for (uint256 i; i < 24; ++i) {
            uint256 mid = (lo + hi) / 2;
            (ok,) = _quotedOut(isToken0Out, uint128(mid));
            if (ok) lo = mid;
            else hi = mid;
        }
        amountIn_ = lo * 995 / 1000;
    }

    function _makersValue(uint256 market) internal view returns (uint256 value_) {
        for (uint256 i; i < cellTicks.length; ++i) {
            (uint256 amount0, uint256 amount1) = _p().previewLiquidityClose(maker2, cellTicks[i], 1e18);
            value_ += amount0 + amount1 * market / 1e18;
        }
    }

    function _allFromOrders(bool isToken0Out, uint256 cap) internal view returns (uint256 amountIn_) {
        uint256 hi = cap;
        for (uint256 i; i < 24; ++i) {
            uint256 mid = (amountIn_ + hi) / 2;
            if (mid == 0) return 0;
            try _p().quoteAmountOut(isToken0Out, uint128(mid)) returns (
                uint128, uint256 wallOut, uint256 netIn, uint256
            ) {
                if (netIn == 0 && wallOut != 0) amountIn_ = mid;
                else hi = mid;
            } catch {
                hi = mid;
            }
        }
    }

    function _arbitrage(uint256 market) internal {
        for (uint256 i; i < 80; ++i) {
            bool traded;
            for (uint256 d; d < 2 && !traded; ++d) {
                uint256 amountIn = _reserveIn(d == 0) / 500;
                (bool ok, uint128 quoted) = _quotedOut(d == 0, uint128(amountIn));
                if (!ok) continue;
                uint256 paidValue = d == 0 ? amountIn * market / 1e18 : amountIn;
                uint256 receivedValue = d == 0 ? uint256(quoted) : uint256(quoted) * market / 1e18;
                if (receivedValue <= paidValue) continue;
                _tokenIn(d == 0).mint(address(arbitrageur), amountIn);
                uint256 out;
                (traded, out) = _pieces(arbitrageur, d == 0, amountIn, 1, false);
                if (!traded) continue;
                arbitrageGain += (d == 0 ? out : out * market / 1e18) - paidValue;
                ++arbitrageTrades;
            }
            if (!traded) return;
        }
    }

    function _marketCorrects(uint256 market) internal {
        uint256 visits = 2 * _p().getPriceDecay() / BLOCK_TIME + 10;
        for (uint256 i; i < visits; ++i) {
            _nextBlock(BLOCK_TIME);
            _arbitrage(market);
        }
    }

    function _waitWithArbitrage(uint256 wait, uint256 from, uint256 market) internal {
        if (from == 0) {
            _nextBlock(wait);
            return;
        }
        uint256 t;
        while (t < wait) {
            uint256 step = wait - t < BLOCK_TIME ? wait - t : BLOCK_TIME;
            _nextBlock(step);
            t += step;
            if (t >= from && t < wait) _arbitrage(market);
        }
    }

    function _pushes(Plan memory p, Outing memory a) internal {
        uint256 budget = _reserveIn(p.isToken0Out) * p.pushBps / 10_000;
        for (uint256 i; i < p.pushes && a.paid < budget; ++i) {
            if (i != 0) _nextBlock(BLOCK_TIME);
            uint256 amountIn = _largestPush(p.isToken0Out, budget - a.paid);
            if (amountIn == 0) return;
            _tokenIn(p.isToken0Out).mint(address(attacker), amountIn);
            (bool ok, uint256 out) = _pieces(attacker, p.isToken0Out, amountIn, 1, false);
            if (!ok) return;
            (a.paid, a.there, a.pushesDone) = (a.paid + amountIn, a.there + out, a.pushesDone + 1);
        }
    }

    function _plan(Plan memory p, uint256 market) internal returns (Outing memory a_) {
        _pushes(p, a_);
        if (a_.paid == 0) return a_;
        _waitWithArbitrage(p.wait, p.arbitrageFrom, market);
        Trip memory t = _sameBlock(p.isToken0Out, 1, p.piecesBack, false);
        (t.blocksBack, t.gap) = (p.blocksBack, BLOCK_TIME);
        (a_.ok, a_.back) = _backOverBlocks(t, a_.there);
    }

    function _ppb(uint256 a, uint256 b) internal pure returns (int256 ppb_) {
        ppb_ = (int256(a) - int256(b)) * 1e9 / int256(b);
    }

    function _units(uint256 x, uint256 unit) internal pure returns (string memory s_) {
        uint256 frac = (x % unit) * 10_000 / unit;
        string memory pad = frac < 10 ? "000" : frac < 100 ? "00" : frac < 1000 ? "0" : "";
        s_ = string.concat(vm.toString(x / unit), ".", pad, vm.toString(frac));
    }

    function _dirName(bool isToken0Out) internal pure returns (string memory name_) {
        name_ = isToken0Out ? "token0 out" : "token1 out";
    }

    function _virtualPrice() internal view returns (uint256 virtualPrice_) {
        (,,,, virtualPrice_) = _p().getOracleState();
    }

    function _scale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = _p().getCurveParams();
    }

    function _rest() internal {
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
    }

    function _setRecentering(uint8 kind) internal {
        (uint64 extra, uint64 step, uint64 time) = _p().getRepegParams();
        if (kind == RECENTERING_OFF) extra = uint64(1e18 - 1);
        if (kind == RECENTERING_EAGER) (extra, step, time) = (0, 0, uint64(FactoryConstants.MIN_MA_TIME));
        if (kind == RECENTERING_IN_JUMPS) (extra, step, time) = (0, 5e16, uint64(FactoryConstants.MIN_MA_TIME));
        if (kind == RECENTERING_SLOW) (extra, step, time) = (0, 0, uint64(FactoryConstants.MAX_MA_TIME));
        if (kind != RECENTERING_AS_CREATED) factory.setRepegParams(extra, step, time, _pairList());
    }

    function _setMood(Mood memory m) internal {
        if (!m.keepFees) {
            (uint24 makerLent, uint24 makerNonLent) = _p().getMakerFeesPips();
            settings = Settings({
                on: true,
                afterOrders: false,
                lp: m.lp,
                protocol: m.protocol,
                makerLent: makerLent,
                makerNonLent: makerNonLent,
                outFee: m.outFee,
                feeGamma: m.feeGamma,
                utilizationMax: m.utilizationMax,
                utilizationKink: uint16(BPS),
                priceDecay: 0
            });
            _applySettings();
        }
        if (m.priceDecay != 0) factory.setPriceDecay(m.priceDecay, _pairList());
        _setRecentering(m.recentering);
    }

    function _baseMood() internal pure returns (Mood memory m_) {
        m_ = Mood({
            keepFees: false,
            lp: DefaultPairConfig.LP_SWAP_FEE_PIPS,
            protocol: DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS,
            outFee: 0,
            feeGamma: 0,
            utilizationMax: 0,
            priceDecay: 0,
            recentering: RECENTERING_OFF
        });
    }

    function _moodAt(uint256 k) internal pure returns (Mood memory m_) {
        m_ = _baseMood();
        uint24 floor = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
        if (k == AS_CREATED) (m_.keepFees, m_.recentering) = (true, RECENTERING_AS_CREATED);
        if (k == FEE_FLOOR_NO_RECENTERING) (m_.lp, m_.protocol) = (floor, 0);
        if (k == FEE_FLOOR) (m_.lp, m_.protocol, m_.recentering) = (floor, 0, RECENTERING_AS_CREATED);
        if (k == FEE_FLOOR_EAGER_RECENTERING) (m_.lp, m_.protocol, m_.recentering) = (floor, 0, RECENTERING_EAGER);
        if (k == 4) (m_.lp, m_.protocol, m_.recentering) = (floor, 0, RECENTERING_IN_JUMPS);
        if (k == 5) (m_.outFee, m_.feeGamma, m_.recentering) = (140_000, 23e14, RECENTERING_AS_CREATED);
        if (k == 6) {
            (m_.lp, m_.protocol, m_.outFee, m_.feeGamma, m_.recentering) = (500, 0, 5000, 23e14, RECENTERING_AS_CREATED);
        }
        if (k == 7) {
            (m_.lp, m_.protocol, m_.outFee, m_.feeGamma, m_.recentering) =
            (floor, 0, uint24(_feeEnvelope()), 1, RECENTERING_EAGER);
        }
        if (k == 8) (m_.lp, m_.protocol, m_.priceDecay, m_.recentering) = (floor, 0, 1, RECENTERING_AS_CREATED);
        if (k == 9) {
            (m_.lp, m_.protocol, m_.priceDecay, m_.recentering) =
            (floor, 0, FactoryConstants.MAX_PRICE_DECAY, RECENTERING_EAGER);
        }
        if (k == 10) (m_.lp, m_.protocol, m_.recentering) = (500, 0, RECENTERING_AS_CREATED);
        if (k == 11) (m_.lp, m_.protocol, m_.recentering) = (3000, 0, RECENTERING_EAGER);
    }

    function _moodName(uint256 k) internal pure returns (string memory name_) {
        string[MOODS] memory names = [
            "fees and recentering as created",
            "fee floor, no recentering",
            "fee floor, recentering as created",
            "fee floor, eager recentering",
            "fee floor, recentering in jumps",
            "dynamic fee 4.25 to 14 %, recentering as created",
            "dynamic fee 0.05 to 0.5 %, recentering as created",
            "dynamic fee from the floor to the ceiling, eager recentering",
            "fee floor, band of 1 s, recentering as created",
            "fee floor, band of 3600 s, eager recentering",
            "fee 0.05 %, recentering as created",
            "fee 0.3 %, eager recentering"
        ];
        name_ = names[k];
    }

    function setMood(uint256 k) external {
        _setMood(_moodAt(k));
    }

    function _openDrawn(Shape memory s, uint256 seed, bool anyRecentering) internal {
        settings = _drawSettings(seed);
        _openShape(s);
        _applySettings();
        factory.setPriceDecay(uint64(_edge(_mix(seed, 20), 1, FactoryConstants.MAX_PRICE_DECAY)), _pairList());
        _setRecentering(anyRecentering ? uint8(_mix(seed, 21) % 5) : RECENTERING_OFF);
    }

    function _openFixedFeeDrawn(Shape memory s, uint256 seed) internal {
        s.fee = STATIC_FEE;
        _openShape(s);
        Mood memory m = _baseMood();
        m.lp = uint24(_edge(_mix(seed, 1), FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 100_000));
        m.protocol = uint24(_edge(_mix(seed, 2), 0, 50_000));
        m.priceDecay = uint64(_edge(_mix(seed, 20), 1, FactoryConstants.MAX_PRICE_DECAY));
        _setMood(m);
    }

    function _openQuietPool(uint256 curve, uint24 lp, uint8 recentering) internal {
        _openShape(Shape({ tier: 10_000, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 }));
        Mood memory m = _baseMood();
        (m.lp, m.protocol, m.recentering) = (lp, 0, recentering);
        _setMood(m);
        _rest();
    }

    function _pieces(
        HumanSpecSplitSwapsActor who,
        bool isToken0Out,
        uint256 amountIn,
        uint256 pieces,
        bool oneTransaction
    ) internal returns (bool ok_, uint256 out_) {
        if (pieces == 0 || amountIn / pieces == 0 || amountIn > type(uint128).max) return (false, 0);
        MockERC20Flex paid = _tokenIn(isToken0Out);
        MockERC20Flex received = _tokenOut(isToken0Out);
        if (oneTransaction) {
            try who.trade(_p(), paid, received, isToken0Out, amountIn, pieces) returns (uint256 out) {
                return (true, out);
            } catch {
                return (false, 0);
            }
        }
        uint256 piece = amountIn / pieces;
        for (uint256 i; i < pieces; ++i) {
            uint256 size = i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece;
            try who.trade(_p(), paid, received, isToken0Out, size, 1) returns (uint256 out) {
                out_ += out;
            } catch {
                return (false, out_);
            }
        }
        ok_ = true;
    }

    function _outInPieces(string memory what, bool isToken0Out, uint256 amountIn, uint256 pieces, bool oneTransaction)
        internal
        returns (bool ok_, uint256 out_)
    {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        (ok_, out_) = _pieces(attacker, isToken0Out, amountIn, pieces, oneTransaction);
        if (ok_) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _outOnceTheBandHasClosed(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, uint256 out_) {
        uint256 snap = vm.snapshotState();
        _rest();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        (ok_, out_) = _pieces(attacker, isToken0Out, amountIn, 1, false);
        vm.revertToStateAndDelete(snap);
    }

    function _backOverBlocks(Trip memory t, uint256 amountIn) internal returns (bool ok_, uint256 out_) {
        if (t.blocksBack <= 1) return _pieces(attacker, !t.isToken0Out, amountIn, t.piecesBack, t.oneTransaction);
        if (amountIn / t.piecesBack == 0) return (false, 0);
        uint256 perBlock = (t.piecesBack + t.blocksBack - 1) / t.blocksBack;
        uint256 piece = amountIn / t.piecesBack;
        for (uint256 i; i < t.piecesBack; ++i) {
            if (i != 0 && i % perBlock == 0) _nextBlock(t.gap);
            uint256 size = i + 1 == t.piecesBack ? amountIn - piece * (t.piecesBack - 1) : piece;
            (bool ok, uint256 out) = _pieces(attacker, !t.isToken0Out, size, 1, false);
            if (!ok) return (false, out_);
            out_ += out;
        }
        ok_ = true;
    }

    function _trip(Trip memory t) internal returns (Tally memory y_) {
        uint256 before = _virtualPrice();
        _tokenIn(t.isToken0Out).mint(address(attacker), t.amountIn);
        if (t.oneTransaction && t.wait == 0 && t.blocksBack <= 1) {
            if (t.amountIn / t.piecesThere == 0) return y_;
            try attacker.thereAndBack(
                _p(),
                _tokenIn(t.isToken0Out),
                _tokenOut(t.isToken0Out),
                t.isToken0Out,
                t.amountIn,
                t.piecesThere,
                t.piecesBack
            ) returns (
                uint256 there, uint256 back
            ) {
                (y_.there, y_.back) = (there, back);
            } catch {
                return y_;
            }
        } else {
            bool ok;
            (ok, y_.there) = _pieces(attacker, t.isToken0Out, t.amountIn, t.piecesThere, t.oneTransaction);
            if (!ok) return y_;
            if (t.wait != 0) _nextBlock(t.wait);
            (ok, y_.back) = _backOverBlocks(t, y_.there);
            if (!ok) return y_;
        }
        y_.ok = true;
        y_.gainPpb = _ppb(y_.back, t.amountIn);
        y_.lpPpb = _ppb(_virtualPrice(), before);
    }

    function _sameBlock(bool isToken0Out, uint256 n, uint256 m, bool oneTransaction)
        internal
        pure
        returns (Trip memory t_)
    {
        t_ = Trip({
            isToken0Out: isToken0Out,
            amountIn: 0,
            piecesThere: n,
            piecesBack: m,
            wait: 0,
            blocksBack: 1,
            gap: 0,
            oneTransaction: oneTransaction
        });
    }

    function _drawnTrip(uint256 seed, uint256 decay, bool sameBlock) internal pure returns (Trip memory t_) {
        t_ = Trip({
            isToken0Out: _mix(seed, 3) % 2 == 0,
            amountIn: 0,
            piecesThere: _mix(seed, 4) % 50 + 1,
            piecesBack: _mix(seed, 5) % 50 + 1,
            wait: sameBlock ? 0 : _mix(seed, 7) % (2 * decay + 1),
            blocksBack: sameBlock || _mix(seed, 8) % 4 != 0 ? 1 : _mix(seed, 9) % 10 + 2,
            gap: _mix(seed, 10) % 30 + 1,
            oneTransaction: _mix(seed, 11) % 2 == 0
        });
    }

    function _drawnSize(uint256 seed) internal pure returns (uint256 bps_) {
        uint256[15] memory sizes = [uint256(10), 14, 20, 30, 50, 70, 100, 150, 200, 300, 500, 700, 1000, 1500, 2000];
        bps_ = sizes[_mix(seed, 12) % 15];
    }

    function _pushedBefore(uint256 pre, bool isToken0Out) internal {
        if (pre == 0) return;
        bool pushDir = pre == 1 ? isToken0Out : !isToken0Out;
        _otherSwap(uint128(_reserveIn(pushDir) / 20), pushDir);
    }

    function _victimAlone(bool isToken0Out, uint256 victimIn) internal returns (bool ok_, uint256 out_) {
        _tokenIn(isToken0Out).mint(address(victim), victimIn);
        uint256 snap = vm.snapshotState();
        (ok_, out_) = _pieces(victim, isToken0Out, victimIn, 1, false);
        vm.revertToStateAndDelete(snap);
    }

    function _squeeze(Squeeze memory q) internal returns (SqueezeTally memory y_) {
        uint256 before = _virtualPrice();
        bool ok;
        (ok, y_.victimAlone) = _victimAlone(q.isToken0Out, q.victimIn);
        if (!ok) return y_;
        _tokenIn(q.isToken0Out).mint(address(attacker), q.attackIn);
        (ok, y_.there) = _pieces(attacker, q.isToken0Out, q.attackIn, q.piecesThere, false);
        if (!ok) return y_;
        (ok, y_.victimOut) = _pieces(victim, q.isToken0Out, q.victimIn, 1, false);
        if (!ok) return y_;
        if (q.wait != 0) _nextBlock(q.wait);
        (ok, y_.back) = _pieces(attacker, !q.isToken0Out, y_.there, q.piecesBack, false);
        if (!ok) return y_;
        y_.ok = true;
        y_.gainPpb = _ppb(y_.back, q.attackIn);
        y_.lpPpb = _ppb(_virtualPrice(), before);
    }

    function _restBehindThePrice(bool isToken0Out, uint256 amount) internal returns (bool placed_, int24 tick_) {
        for (uint256 steps; steps < 3 && !placed_; ++steps) {
            tick_ = _tickAway(isToken0Out, steps);
            try attacker.rest(_p(), _tokenOut(isToken0Out), tick_, isToken0Out, amount) {
                placed_ = true;
            } catch { }
        }
    }

    function _squeezeWithAnOrder(Squeeze memory q) internal returns (OrderTally memory y_) {
        bool ok;
        (ok, y_.victimAlone) = _victimAlone(q.isToken0Out, q.victimIn);
        if (!ok) return y_;
        _tokenIn(q.isToken0Out).mint(address(attacker), q.attackIn);
        (ok, y_.there) = _pieces(attacker, q.isToken0Out, q.attackIn, q.piecesThere, false);
        if (!ok) return y_;
        (ok, y_.tick) = _restBehindThePrice(q.isToken0Out, y_.there);
        if (!ok) return y_;
        (ok, y_.victimOut) = _pieces(victim, q.isToken0Out, q.victimIn, 1, false);
        if (!ok) return y_;
        try attacker.unrest(_p(), y_.tick) returns (uint256 amount0, uint256 amount1) {
            (y_.left, y_.earned) = q.isToken0Out ? (amount0, amount1) : (amount1, amount0);
            y_.ok = true;
        } catch { }
    }

    function _recenterings(Vm.Log[] memory logs) internal view returns (uint256 n_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.RepegCommitted.selector) ++n_;
        }
    }

    function _liquidations(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 n_, LiquidationCommittedData memory last_)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.LiquidationCommitted.selector) continue;
            (last_,) = abi.decode(logs[i].data, (LiquidationCommittedData, uint128));
            ++n_;
        }
    }

    function _watchedPiece(bool isToken0Out, uint256 size, Watch memory w) internal returns (bool ok_) {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        vm.recordLogs();
        uint256 out;
        (ok_, out) = _pieces(attacker, isToken0Out, size, 1, false);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok_) return false;
        w.out += out;
        w.recenterings += _recenterings(logs);
        Flow memory f = _decode(logs);
        if (f.d.residualNetIn == 0 || f.d.residualOut == 0) return true;
        uint256 price = _curvePriceWad(isToken0Out, f.d.residualNetIn, f.d.residualOut);
        int256 margin = isToken0Out ? _ppb(sell, price) : _ppb(price, buy);
        if (margin < w.worstPpb) w.worstPpb = margin;
    }

    function _piecesWatched(bool isToken0Out, uint256 amountIn, uint256 pieces) internal returns (Watch memory w_) {
        w_.worstPpb = type(int256).max;
        if (pieces == 0 || amountIn / pieces == 0) return w_;
        uint256 piece = amountIn / pieces;
        for (uint256 i; i < pieces; ++i) {
            uint256 size = i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece;
            if (!_watchedPiece(isToken0Out, size, w_)) return w_;
        }
        w_.ok = true;
    }

    function _bandIsOpenAgainst(bool isToken0Out) internal view returns (bool open_) {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 spot = pair.spotWad();
        open_ = isToken0Out ? sell + sell / 1e5 < spot : buy > spot + spot / 1e5;
    }

    function _plainShape(uint256 curve) internal pure returns (Shape memory s_) {
        s_ = _shapeAt(curve);
        s_.fee = STATIC_FEE;
    }

    function _borrowedShape(uint256 curve) internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _stage(uint8 mechanism, uint256 curve, bool isToken0Out) internal returns (bool ok_) {
        _openShape(mechanism == SURCHARGE ? _borrowedShape(curve) : _plainShape(curve));
        Mood memory m = _baseMood();
        if (mechanism == DYNAMIC_FEE_OF_THE_TESTS) (m.outFee, m.feeGamma) = (140_000, 23e14);
        if (mechanism == DYNAMIC_FEE_REALISTIC) (m.lp, m.protocol, m.outFee, m.feeGamma) = (500, 0, 5000, 23e14);
        if (mechanism == RECENTERING) m.recentering = RECENTERING_AS_CREATED;
        if (mechanism == PLAIN_AT_THE_FEE_FLOOR) (m.lp, m.protocol) = (FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0);
        if (mechanism == SURCHARGE) {
            uint256 limit = _p().getBorrowLimitBps();
            if (_borrowHeavily(isToken0Out, limit - 100) + 2000 < limit) return false;
            m.utilizationMax = 90_000;
        }
        _setMood(m);
        _rest();
        if (mechanism == BAND && !_otherSwap(uint128(_reserveIn(!isToken0Out) / 10), !isToken0Out)) return false;
        if (mechanism == TICK_LIMIT) {
            _walls(8, UNITS, isToken0Out, false);
            factory.setFillTicks(0, tickLimit, _pairList());
        }
        ok_ = true;
    }

    function _assertTripReturnsLess(string memory what, uint256 bps, uint256 pre, Trip memory t)
        internal
        returns (bool ran_)
    {
        uint256 snap = vm.snapshotState();
        _pushedBefore(pre, t.isToken0Out);
        t.amountIn = _reserveIn(t.isToken0Out) * bps / 10_000;
        vm.recordLogs();
        Tally memory y = _trip(t);
        if (y.ok) {
            if (y.back >= t.amountIn) {
                (uint256 liquidations,) = _liquidations(vm.getRecordedLogs());
                assertGt(
                    liquidations,
                    0,
                    string.concat(
                        what,
                        ": the round trip returns less than it paid,",
                        " unless a liquidation brought collateral in: back ",
                        vm.toString(y.back),
                        ", paid ",
                        vm.toString(t.amountIn),
                        ", liquidations"
                    )
                );
            }
            _check(what);
        }
        ran_ = y.ok;
        vm.revertToStateAndDelete(snap);
    }

    function _assertSqueezeReturnsLess(string memory what, uint256[2] memory bps, Squeeze memory q)
        internal
        returns (bool ran_)
    {
        uint256 snap = vm.snapshotState();
        q.attackIn = _reserveIn(q.isToken0Out) * bps[0] / 10_000;
        q.victimIn = _reserveIn(q.isToken0Out) * bps[1] / 10_000;
        SqueezeTally memory y = _squeeze(q);
        if (y.ok) {
            assertLt(y.back, q.attackIn, string.concat(what, ": the attacker returns with less than it paid"));
            _check(what);
        }
        ran_ = y.ok;
        vm.revertToStateAndDelete(snap);
    }

    function _assertNoPieceBeatsTheBand(string memory what, bool isToken0Out, uint256 amountIn, uint256 pieces)
        internal
        returns (bool ran_, uint256 out_)
    {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        Watch memory w = _piecesWatched(isToken0Out, amountIn, pieces);
        if (w.ok) {
            assertGe(w.worstPpb, 0, string.concat(what, ": no piece is paid better than the band price"));
            _check(what);
        }
        (ran_, out_) = (w.ok, w.out);
        vm.revertToStateAndDelete(snap);
    }

    struct Spread {
        bool isToken0Out;
        uint256 pushBps;
        uint256 wait;
        uint256 pieces;
        uint256 gap;
        uint256 arbitrageFrom;
    }

    struct SpreadTally {
        bool ok;
        uint256 paid;
        uint256 there;
        uint256 back;
        uint256 pushSteps;
        uint256 steps;
        uint256 mostStepsInABlock;
        int256 gainPpb;
        Ledger before;
        Ledger afterwards;
    }

    struct Repeg {
        uint64 extra;
        uint64 step;
        uint64 time;
    }

    function _baseSpread(bool isToken0Out, uint256 gap) internal pure returns (Spread memory p_) {
        p_ = Spread({ isToken0Out: isToken0Out, pushBps: 2000, wait: 240, pieces: 20, gap: gap, arbitrageFrom: 0 });
    }

    function _defaultRepeg() internal pure returns (Repeg memory r_) {
        r_ = Repeg({
            extra: DefaultPairConfig.ALLOWED_EXTRA_PROFIT,
            step: DefaultPairConfig.ADJUSTMENT_STEP,
            time: DefaultPairConfig.MA_TIME
        });
    }

    function _setRepeg(Repeg memory r) internal {
        factory.setRepegParams(r.extra, r.step, r.time, _pairList());
    }

    function _spreadBlock(Spread memory p, uint256 i, uint256 size, uint256 market, SpreadTally memory y)
        internal
        returns (bool ok_)
    {
        vm.recordLogs();
        if (p.arbitrageFrom != 0 && p.wait + i * p.gap >= p.arbitrageFrom) _arbitrage(market);
        uint256 out;
        (ok_, out) = _pieces(attacker, !p.isToken0Out, size, 1, false);
        uint256 n = _recenterings(vm.getRecordedLogs());
        (y.back, y.steps) = (y.back + out, y.steps + n);
        if (n > y.mostStepsInABlock) y.mostStepsInABlock = n;
    }

    function _spread(Spread memory p, uint256 market) internal returns (SpreadTally memory y_) {
        y_.before = _ledger(market);
        y_.paid = _reserveIn(p.isToken0Out) * p.pushBps / 10_000;
        _tokenIn(p.isToken0Out).mint(address(attacker), y_.paid);
        vm.recordLogs();
        bool ok;
        (ok, y_.there) = _pieces(attacker, p.isToken0Out, y_.paid, 1, false);
        y_.pushSteps = _recenterings(vm.getRecordedLogs());
        if (!ok || y_.there / p.pieces == 0) return y_;
        _waitWithArbitrage(p.wait, p.arbitrageFrom, market);
        uint256 piece = y_.there / p.pieces;
        for (uint256 i; i < p.pieces; ++i) {
            if (i != 0) _nextBlock(p.gap);
            uint256 size = i + 1 == p.pieces ? y_.there - piece * (p.pieces - 1) : piece;
            if (!_spreadBlock(p, i, size, market, y_)) return y_;
        }
        y_.ok = true;
        y_.gainPpb = _ppb(y_.back, y_.paid);
        y_.afterwards = _ledger(market);
    }

    function _spreadAlone(Spread memory p) internal returns (SpreadTally memory y_) {
        uint256 snap = vm.snapshotState();
        y_ = _spread(p, pair.spotWad());
        if (y_.ok) _check("a way back one piece per block");
        vm.revertToStateAndDelete(snap);
    }

    function _spreadWithRecenteringOff(Spread memory p) internal returns (SpreadTally memory y_) {
        uint256 snap = vm.snapshotState();
        _setRecentering(RECENTERING_OFF);
        y_ = _spreadAlone(p);
        vm.revertToStateAndDelete(snap);
    }

    function _spreadWithArbitrage(Spread memory p) internal returns (SpreadTally memory y_, uint256 gain_) {
        uint256 snap = vm.snapshotState();
        y_ = _spread(p, pair.spotWad());
        gain_ = arbitrageGain;
        if (y_.ok) _check("a way back one piece per block, an arbitrageur in the blocks");
        vm.revertToStateAndDelete(snap);
    }

    struct Sides {
        bool isToken0Out;
        uint256 attackIn;
        uint256 earned;
        uint256 left;
        uint256 got;
        uint256 alone;
        uint256 market;
        uint256 aloneWealth;
        uint256 attackWealth;
    }

    struct ShieldCase {
        bool isToken0Out;
        uint256 attackIn;
        uint256 victimIn;
        uint256 alone;
        uint256 aloneWealth;
        uint256 market;
        uint256 minimum;
        uint256 steps;
        uint8 kind;
    }

    function _victimAloneWithWealth(bool isToken0Out, uint256 victimIn, uint256 market)
        internal
        returns (uint256 out_, uint256 wealth_)
    {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(victim), victimIn);
        (, out_) = _pieces(victim, isToken0Out, victimIn, 1, false);
        wealth_ = _wealth(market);
        vm.revertToStateAndDelete(snap);
    }

    function _ambushMeasured(Ambush memory m, uint256 market)
        internal
        returns (AmbushTally memory y_, uint256 wealth_)
    {
        uint256 snap = vm.snapshotState();
        y_ = _ambush(m);
        wealth_ = _wealth(market);
        _check("a sandwich with an order on the victim's path");
        vm.revertToStateAndDelete(snap);
    }

    function _attackerValue(Sides memory w) internal pure returns (int256 v_) {
        v_ = w.isToken0Out
            ? int256(w.earned * w.market / 1e18) - int256(w.attackIn * w.market / 1e18) + int256(w.left)
            : int256(w.earned) - int256(w.attackIn) + int256(w.left * w.market / 1e18);
    }

    function _victimShortfallValue(Sides memory w) internal pure returns (int256 v_) {
        int256 shortfall = int256(w.alone) - int256(w.got);
        v_ = w.isToken0Out ? shortfall : shortfall * int256(w.market) / 1e18;
    }

    function _assertWhoPays(Sides memory w, string memory what) internal pure returns (int256 lpLoss_) {
        lpLoss_ = int256(w.aloneWealth) - int256(w.attackWealth);
        int256 gap = _attackerValue(w) - _victimShortfallValue(w) - lpLoss_;
        assertLe(
            gap < 0 ? -gap : gap,
            10,
            string.concat(
                what,
                ": the attacker's result is the victim's shortfall plus what the LPs lose against the victim alone,",
                " at the market price, to the valuation's rounding"
            )
        );
    }

    function _assertMinimumShields(ShieldCase memory c, string memory what)
        internal
        returns (bool placed_, bool landed_, int256 gain_)
    {
        Ambush memory m = Ambush({
            isToken0Out: c.isToken0Out,
            attackIn: c.attackIn,
            victimIn: c.victimIn,
            victimMinimum: 0,
            steps: c.steps,
            kind: c.kind
        });
        (AmbushTally memory free, uint256 freeWealth) = _ambushMeasured(m, c.market);
        m.victimMinimum = c.minimum;
        (AmbushTally memory held, uint256 heldWealth) = _ambushMeasured(m, c.market);
        assertEq(held.placed, free.placed, string.concat(what, ": the minimum does not change the attacker's order"));
        placed_ = held.placed;
        if (!free.victimOk) {
            assertFalse(held.victimOk, string.concat(what, ": refused without a minimum, refused with one"));
            return (placed_, false, 0);
        }
        _assertWhoPays(
            Sides({
                isToken0Out: c.isToken0Out,
                attackIn: c.attackIn,
                earned: free.earned,
                left: free.left,
                got: free.victimOut,
                alone: c.alone,
                market: c.market,
                aloneWealth: c.aloneWealth,
                attackWealth: freeWealth
            }),
            what
        );
        if (free.victimOut < c.minimum) {
            assertFalse(held.victimOk, string.concat(what, ": below its minimum, the victim's swap reverts"));
            assertEq(
                held.refusal,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                string.concat(what, ": refused by the victim's own minimum")
            );
            return (placed_, false, 0);
        }
        assertTrue(held.victimOk, string.concat(what, ": at or above its minimum, the victim's swap lands"));
        assertGe(held.victimOut, c.minimum, string.concat(what, ": the victim receives at least its minimum"));
        assertEq(held.victimOut, free.victimOut, string.concat(what, ": the minimum changes nothing else: the victim"));
        assertEq(held.earned, free.earned, string.concat(what, ": the minimum changes nothing else: the attacker"));
        assertEq(held.left, free.left, string.concat(what, ": the minimum changes nothing else: the order"));
        assertEq(heldWealth, freeWealth, string.concat(what, ": the minimum changes nothing else: the LPs"));
        (landed_, gain_) = (true, int256(held.earned) - int256(c.attackIn));
    }

    function _shieldCase(bool isToken0Out, uint256 attackBps, uint256 victimBps, uint256 tolerance)
        internal
        returns (ShieldCase memory c_)
    {
        c_.isToken0Out = isToken0Out;
        c_.attackIn = _reserveIn(isToken0Out) * attackBps / 10_000;
        c_.victimIn = _largestPush(isToken0Out, _reserveIn(isToken0Out) * victimBps / 10_000);
        c_.market = pair.spotWad();
        (c_.alone, c_.aloneWealth) = _victimAloneWithWealth(isToken0Out, c_.victimIn, c_.market);
        c_.minimum = c_.alone * (10_000 - tolerance) / 10_000;
    }

    function _logDrawn(uint256 seed, uint256 lo, uint256 hi, uint256 usual, uint256 orders)
        internal
        pure
        returns (uint256 v_)
    {
        if (seed % 8 == 0) return lo;
        if (seed % 8 == 1) return hi;
        if (seed % 8 == 2) return usual;
        v_ = ((seed >> 3) % 9 + 1) * 10 ** ((seed >> 8) % orders);
        if (v_ < lo) v_ = lo;
        if (v_ > hi) v_ = hi;
    }

    function _drawnRepeg(uint256 seed) internal pure returns (Repeg memory r_) {
        r_ = Repeg({
            extra: uint64(_logDrawn(_mix(seed, 30), 0, 1e18 - 1, DefaultPairConfig.ALLOWED_EXTRA_PROFIT, 18)),
            step: uint64(_logDrawn(_mix(seed, 31), 0, 1e18 - 1, DefaultPairConfig.ADJUSTMENT_STEP, 18)),
            time: uint64(
                _logDrawn(
                    _mix(seed, 32),
                    FactoryConstants.MIN_MA_TIME,
                    FactoryConstants.MAX_MA_TIME,
                    DefaultPairConfig.MA_TIME,
                    6
                )
            )
        });
    }

    function _drawnSpread(uint256 seed) internal pure returns (Spread memory p_) {
        uint256[5] memory pushes = [uint256(100), 200, 500, 1000, 2000];
        p_ = Spread({
            isToken0Out: _mix(seed, 33) % 2 == 0,
            pushBps: pushes[_mix(seed, 34) % 5],
            wait: _edge(_mix(seed, 35), 1, 900),
            pieces: _mix(seed, 36) % 29 + 2,
            gap: _mix(seed, 37) % 12 + 1,
            arbitrageFrom: 0
        });
    }

    function _openDrawnSpreadPool(uint256 seed) internal returns (Shape memory s_) {
        s_ = _seededShape(_mix(seed, 38));
        s_.fee = STATIC_FEE;
        if (_mix(seed, 40) % 4 != 0) s_.decimals1 = s_.decimals0;
        _openShape(s_);
        Mood memory m = _baseMood();
        (m.lp, m.protocol, m.recentering) =
        (uint24(_edge(_mix(seed, 39), FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 10_000)), 0, RECENTERING_AS_CREATED);
        _setMood(m);
        _rest();
        _setRepeg(_drawnRepeg(seed));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsTest is HumanSpecSplitSwapsFixture {
    uint256 internal constant COUNTEREXAMPLE_SHAPE =
        803_444_502_200_841_283_549_247_312_618_146_896_314_164_562_025_924_525_537_743;
    uint256 internal constant COUNTEREXAMPLE_SETTINGS =
        108_711_389_916_921_951_051_288_055_592_146_685_376_456_662_369_286_902_656_564_124_197_029_528_921_178;
    uint256 internal constant COUNTEREXAMPLE_TRIP =
        110_793_869_039_561_989_568_642_308_165_543_600_121_449_173_884_159_050_185_589_269_288_219_396_014_079;

    struct TickLimited {
        uint256 one;
        uint256 split;
        uint256 oneFills;
        uint256 closedByOne;
        uint256 closedByPieces;
        uint256[5] fills;
    }

    struct FeeSplit {
        uint256 one;
        uint256 split;
        uint256 oneRate;
        uint256 oneFee;
        uint256 splitFee;
        uint256 startRate;
        uint256 base;
        uint256[5] rates;
    }

    struct BaseCasePin {
        uint256 back;
        uint256 steps;
        uint256 virtualPrice;
        uint256 reserveIn;
    }

    struct ArbitragePin {
        uint256 from;
        uint256 back;
        uint256 gain;
        uint256 wealth;
    }

    struct SettingsPin {
        uint256 back;
        uint256 steps;
        uint256 arbitraged;
    }

    struct PlanPin {
        uint256 paid;
        uint256 back;
        uint256 virtualPrice;
        uint256 reserve0;
        uint256 reserve1;
    }

    struct SandwichPin {
        uint256 attackIn;
        uint256 there;
        uint256 earned;
        uint256 got;
        uint256 alone;
        uint256 aloneWealth;
        uint256 attackWealth;
    }

    struct ShieldPin {
        uint256 landed;
        uint256 bestSteps;
        int256 bestGain;
    }

    struct Probe {
        uint256 curve;
        uint24 lp;
        uint8 recentering;
        uint256 bps;
        uint256 n;
        uint256 m;
        uint256 wait;
        bool isToken0Out;
    }

    struct Late {
        uint256 attackIn;
        uint256 there;
        uint256 back;
        uint256 alone;
        uint256 got;
        uint256 spotAtRest;
        uint256 spotAfterTheVictim;
        uint256 buy;
        uint256 sell;
        uint256 spotAtTheReturn;
        bool ok;
    }

    struct Flip {
        uint256 victimIn;
        uint256 alone;
        uint256 frontIn;
        uint256 there;
        uint256 got;
        uint256 backIn;
        uint256 back;
        bool okVictim;
        bool okBack;
    }

    struct Scan {
        string tag;
        bool isToken0Out;
        uint256 push;
        uint256 minimum;
        uint8 kind;
        uint256 victimIn;
        uint256 alone;
        uint256 market;
    }

    function _roundTripsInOneBlock(string memory what) internal returns (uint256 ran_) {
        uint256[3] memory sizes = [uint256(10), 100, 2000];
        uint256[2][4] memory pieces = [[uint256(1), 1], [uint256(1), 50], [uint256(50), 1], [uint256(50), 50]];
        for (uint256 code; code < 24; ++code) {
            uint256 k = (code / 2) % 4;
            Trip memory t = _sameBlock(code % 2 == 0, pieces[k][0], pieces[k][1], false);
            if (_assertTripReturnsLess(what, sizes[code / 8], 0, t)) ++ran_;
            if (k != 3) continue;
            t.oneTransaction = true;
            if (_assertTripReturnsLess(what, sizes[code / 8], code / 8, t)) ++ran_;
        }
    }

    function test_split_roundTripInOneBlock_returnsLessThanItPaid_everyCurve() public {
        uint256[3] memory moods = [AS_CREATED, FEE_FLOOR, FEE_FLOOR_EAGER_RECENTERING];
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 k; k < 3; ++k) {
                uint256 root = vm.snapshotState();
                Shape memory s = _shapeAt(i);
                _openShape(s);
                _setMood(_moodAt(moods[k]));
                _rest();
                ran += _roundTripsInOneBlock(string.concat(_shapeName(s), ", ", _moodName(moods[k])));
                vm.revertToStateAndDelete(root);
            }
        }
        assertEq(ran, 900, "every round trip lands");
    }

    function testFuzz_split_roundTripInOneBlock_returnsLessThanItPaid_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        uint256 tripSeed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openDrawn(s, settingsSeed, true);
        if (_mix(tripSeed, 2) % 4 != 0) _rest();
        _assertTripReturnsLess(
            _shapeName(s), _drawnSize(tripSeed), _mix(tripSeed, 13) % 3, _drawnTrip(tripSeed, 0, true)
        );
    }

    function _roundTripsAcrossBlocks(string memory what) internal returns (uint256 ran_) {
        uint256 decay = _p().getPriceDecay();
        uint256[4] memory waits = [uint256(1), decay / 2 + 1, decay + 1, 2 * decay];
        uint256[2] memory sizes = [uint256(100), 2000];
        for (uint256 code; code < 32; ++code) {
            Trip memory t = (code / 16) % 2 == 0
                ? _sameBlock(code % 2 == 0, 1, 1, false)
                : _sameBlock(code % 2 == 0, 20, 20, false);
            t.wait = waits[(code / 4) % 4];
            if (_assertTripReturnsLess(what, sizes[(code / 2) % 2], 0, t)) ++ran_;
        }
        for (uint256 code; code < 8; ++code) {
            Trip memory t = _sameBlock(code % 2 == 0, (code / 4) % 2 == 0 ? 1 : 20, 20, false);
            (t.wait, t.blocksBack, t.gap) = (12, (code / 4) % 2 == 0 ? 20 : 5, 12);
            if (_assertTripReturnsLess(what, sizes[(code / 2) % 2], 0, t)) ++ran_;
        }
    }

    function _roundTripsAcrossBlocksEveryCurve(uint256 mood) internal {
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shapeAt(i);
            _openShape(s);
            _setMood(_moodAt(mood));
            _rest();
            ran += _roundTripsAcrossBlocks(string.concat(_shapeName(s), ", ", _moodName(mood)));
            vm.revertToStateAndDelete(root);
        }
        assertEq(ran, 400, "every round trip lands");
    }

    function test_split_roundTripAcrossBlocks_noRecentering_returnsLessThanItPaid_everyCurve() public {
        _roundTripsAcrossBlocksEveryCurve(FEE_FLOOR_NO_RECENTERING);
    }

    function test_split_roundTripAcrossBlocks_fivePerCentFee_returnsLessThanItPaid_everyCurve() public {
        _roundTripsAcrossBlocksEveryCurve(AS_CREATED);
    }

    function testFuzz_split_roundTripAcrossBlocks_noRecentering_returnsLessThanItPaid_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        uint256 tripSeed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openDrawn(s, settingsSeed, false);
        if (_mix(tripSeed, 2) % 4 != 0) _rest();
        _assertTripReturnsLess(
            _shapeName(s),
            _drawnSize(tripSeed),
            _mix(tripSeed, 13) % 3,
            _drawnTrip(tripSeed, _p().getPriceDecay(), false)
        );
    }

    struct RoundTripLedger {
        bool ok;
        uint256 paid;
        uint256 back;
        uint256 liquidations;
        LiquidationCommittedData liquidation;
        uint256 reserve0Before;
        uint256 reserve1Before;
        uint256 reserve0After;
        uint256 reserve1After;
    }

    function _repayTheFarLoan(LoanInfo memory loan) internal {
        token0.mint(borrower, loan.amount);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool repaid,) = LoanBook.repay(
            _p(),
            RepayParams({
                loanId: LoanId.wrap(1),
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(repaid, "the far loan is repaid before the push");
    }

    function _counterexampleRoundTrip(LoanInfo memory loan, bool loanRepaid)
        internal
        returns (RoundTripLedger memory l_)
    {
        uint256 snap = vm.snapshotState();
        if (loanRepaid) _repayTheFarLoan(loan);
        Trip memory t = _drawnTrip(COUNTEREXAMPLE_TRIP, _p().getPriceDecay(), false);
        _pushedBefore(_mix(COUNTEREXAMPLE_TRIP, 13) % 3, t.isToken0Out);
        t.amountIn = _reserveIn(t.isToken0Out) * _drawnSize(COUNTEREXAMPLE_TRIP) / 10_000;
        (l_.reserve0Before, l_.reserve1Before) = _p().getReserves();
        vm.recordLogs();
        Tally memory y = _trip(t);
        (l_.liquidations, l_.liquidation) = _liquidations(vm.getRecordedLogs());
        (l_.reserve0After, l_.reserve1After) = _p().getReserves();
        (l_.ok, l_.paid, l_.back) = (y.ok, t.amountIn, y.back);
        if (y.ok) _check(loanRepaid ? "the suite's counterexample, loan repaid" : "the suite's counterexample");
        vm.revertToStateAndDelete(snap);
    }

    function test_split_roundTripAcrossBlocks_liquidationAfterTheBandDecay_returnsMoreThanItPaid_outOfTheSeizedCollateral_loanRepaidReturnsLess()
        public
    {
        _openDrawn(_seededShape(COUNTEREXAMPLE_SHAPE), COUNTEREXAMPLE_SETTINGS, false);
        if (_mix(COUNTEREXAMPLE_TRIP, 2) % 4 != 0) _rest();
        Trip memory t = _drawnTrip(COUNTEREXAMPLE_TRIP, _p().getPriceDecay(), false);
        assertTrue(t.isToken0Out, "the round trip buys token0 and sells it back");
        assertGt(t.wait, _p().getPriceDecay(), "the way back starts once the band's decay is over");
        LoanInfo memory loan = LoanBook.getLoan(_p(), LoanId.wrap(1));
        assertEq(loan.owner, borrower, "the fixture's far loan");
        assertTrue(loan.isToken0, "the far loan borrows token0 against token1");
        assertEq(_p().getTotalBorrowed0(), loan.amount, "the far loan is the only token0 loan");
        assertEq(_p().getTotalBorrowed1(), 0, "no token1 loan");
        assertEq(loan.collateral, 37_581_109_773, "the far loan's collateral, as measured");

        RoundTripLedger memory l = _counterexampleRoundTrip(loan, false);
        assertTrue(l.ok, "the round trip lands");
        assertEq(l.paid, 217_274_285_433, "the way there pays what was measured");
        assertEq(l.back, 217_382_122_227, "the way back returns what was measured");
        assertEq(l.back - l.paid, 107_836_794, "the round trip returns more than it paid");
        assertEq(l.liquidations, 1, "one liquidation during the round trip");
        assertTrue(l.liquidation.isToken0, "the liquidation closes the token0 loan");
        assertEq(l.liquidation.principalWrittenOff, loan.amount, "the far loan's principal is written off whole");
        assertEq(l.liquidation.collateralSeized, loan.collateral, "the far loan's collateral is seized whole");
        assertEq(
            l.reserve0Before - l.reserve0After,
            l.liquidation.principalWrittenOff,
            "the token0 reserve loses the written-off principal and nothing else"
        );
        assertEq(
            l.reserve1After - l.reserve1Before,
            l.liquidation.collateralSeized - (l.back - l.paid),
            "the token1 reserve keeps the seized collateral less the round trip's gain"
        );
        assertEq(l.reserve1After - l.reserve1Before, 37_473_272_979, "what the token1 reserve keeps, as measured");

        RoundTripLedger memory r = _counterexampleRoundTrip(loan, true);
        assertTrue(r.ok, "loan repaid: the round trip lands");
        assertEq(r.liquidations, 0, "loan repaid: no liquidation");
        assertEq(r.paid, l.paid, "loan repaid: the same push and the same way there");
        assertEq(r.back, 217_273_890_369, "loan repaid: the way back returns what was measured");
        assertEq(r.paid - r.back, 395_064, "loan repaid: the round trip returns less than it paid");
        assertEq(r.reserve0After, r.reserve0Before, "loan repaid: the token0 reserve is back where it was");
        assertEq(r.reserve1After - r.reserve1Before, r.paid - r.back, "loan repaid: the loss stays in the pool");
    }

    function _squeezesInOneBlock(string memory what) internal returns (uint256 ran_) {
        uint256[2] memory sizes = [uint256(100), 1000];
        for (uint256 code; code < 16; ++code) {
            Squeeze memory q = Squeeze({
                isToken0Out: code % 2 == 0,
                attackIn: 0,
                piecesThere: (code / 8) % 2 == 0 ? 1 : 20,
                victimIn: 0,
                piecesBack: (code / 8) % 2 == 0 ? 1 : 20,
                wait: 0
            });
            if (_assertSqueezeReturnsLess(what, [sizes[(code / 2) % 2], sizes[(code / 4) % 2]], q)) ++ran_;
        }
    }

    function test_split_sandwichInOneBlock_onTheCurve_attackerReturnsWithLess_everyCurve() public {
        uint256[3] memory moods = [AS_CREATED, FEE_FLOOR, FEE_FLOOR_EAGER_RECENTERING];
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 k; k < 3; ++k) {
                uint256 root = vm.snapshotState();
                Shape memory s = _shapeAt(i);
                _openShape(s);
                _setMood(_moodAt(moods[k]));
                _rest();
                ran += _squeezesInOneBlock(string.concat(_shapeName(s), ", ", _moodName(moods[k])));
                vm.revertToStateAndDelete(root);
            }
        }
        assertEq(ran, 480, "every sandwich lands");
    }

    function testFuzz_split_sandwichInOneBlock_onTheCurve_attackerReturnsWithLess_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        uint256 seed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openDrawn(s, settingsSeed, true);
        if (_mix(seed, 2) % 4 != 0) _rest();
        Squeeze memory q = Squeeze({
            isToken0Out: _mix(seed, 3) % 2 == 0,
            attackIn: 0,
            piecesThere: _mix(seed, 4) % 50 + 1,
            victimIn: 0,
            piecesBack: _mix(seed, 5) % 50 + 1,
            wait: 0
        });
        _assertSqueezeReturnsLess(_shapeName(s), [_drawnSize(seed), _drawnSize(_mix(seed, 6))], q);
    }

    function _wayBackInsideTheBand(string memory what, bool isToken0Out, uint256 amountIn)
        internal
        returns (uint256 ran_)
    {
        if (!_bandIsOpenAgainst(isToken0Out)) return 0;
        (bool closed, uint256 raw) = _outOnceTheBandHasClosed(isToken0Out, amountIn);
        if (!closed) return 0;
        uint256[3] memory counts = [uint256(1), 5, 20];
        for (uint256 k; k < 3; ++k) {
            (bool ran, uint256 out) = _assertNoPieceBeatsTheBand(what, isToken0Out, amountIn, counts[k]);
            if (!ran) continue;
            assertLe(out, raw, string.concat(what, ": the pieces receive no more than one swap at the raw price"));
            ++ran_;
        }
    }

    function test_split_wayBackInsideTheBand_noPieceBeatsTheBandPrice_piecesStayUnderTheRawPrice_everyCurve() public {
        uint256[3] memory percents = [uint256(1), 5, 10];
        uint256 ran;
        for (uint256 code; code < 60; ++code) {
            uint256 root = vm.snapshotState();
            bool isToken0Out = code % 2 == 0;
            if (_stage(BAND, (code / 2) % 10, isToken0Out)) {
                string memory what = _label(_plainShape((code / 2) % 10), isToken0Out);
                ran += _wayBackInsideTheBand(what, isToken0Out, _reserveIn(isToken0Out) * percents[code / 20] / 100);
            }
            vm.revertToStateAndDelete(root);
        }
        assertEq(ran, 180, "every way back runs inside an open band");
    }

    function testFuzz_split_wayBackInsideTheBand_noPieceBeatsTheBandPrice_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        uint256 seed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openDrawn(s, settingsSeed, true);
        _rest();
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        if (!_otherSwap(uint128(_reserveIn(!isToken0Out) * _drawnSize(seed) / 10_000), !isToken0Out)) return;
        _assertNoPieceBeatsTheBand(
            _shapeName(s),
            isToken0Out,
            _reserveIn(isToken0Out) * _drawnSize(_mix(seed, 6)) / 10_000,
            _mix(seed, 4) % 50 + 1
        );
    }

    function testFuzz_split_wayBackInsideTheBand_piecesStayUnderTheRawPrice_fixedFeeNoRecentering(
        uint256 shapeSeed,
        uint256 seed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openFixedFeeDrawn(s, seed);
        _rest();
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        if (!_otherSwap(uint128(_reserveIn(!isToken0Out) * _drawnSize(seed) / 10_000), !isToken0Out)) return;
        if (!_bandIsOpenAgainst(isToken0Out)) return;
        uint256 amountIn = _reserveIn(isToken0Out) * _drawnSize(_mix(seed, 6)) / 10_000;
        (bool closed, uint256 raw) = _outOnceTheBandHasClosed(isToken0Out, amountIn);
        (bool ran, uint256 out) =
            _assertNoPieceBeatsTheBand(_shapeName(s), isToken0Out, amountIn, _mix(seed, 4) % 50 + 1);
        if (closed && ran) assertLe(out, raw, "the pieces receive no more than one swap at the raw price");
    }

    function _piecesPayNoMore(string memory what, bool isToken0Out, uint256 amountIn) internal returns (uint256 ran_) {
        (bool ok, uint256 one) = _outInPieces(what, isToken0Out, amountIn, 1, false);
        assertTrue(ok, string.concat(what, ": one swap lands"));
        uint256[4] memory counts = [uint256(2), 5, 20, 100];
        for (uint256 k; k < 4; ++k) {
            uint256 split;
            (ok, split) = _outInPieces(what, isToken0Out, amountIn, counts[k], false);
            assertTrue(ok, string.concat(what, ": the pieces land"));
            assertLe(split, one, string.concat(what, ": the pieces pay no more than one swap"));
            ++ran_;
        }
    }

    function _piecesPayNoMoreEveryCurve(uint8 mechanism) internal {
        uint256[3] memory percents = [uint256(1), 5, 10];
        uint256 ran;
        for (uint256 code; code < 60; ++code) {
            uint256 root = vm.snapshotState();
            bool isToken0Out = code % 2 == 0;
            assertTrue(_stage(mechanism, (code / 2) % 10, isToken0Out), "the pool is staged");
            string memory what = _label(_plainShape((code / 2) % 10), isToken0Out);
            ran += _piecesPayNoMore(what, isToken0Out, _reserveIn(isToken0Out) * percents[code / 20] / 100);
            vm.revertToStateAndDelete(root);
        }
        assertEq(ran, 240, "every split is measured");
    }

    function test_split_restedBandFixedFeeNoRecentering_piecesPayNoMoreThanOneSwap_everyCurve() public {
        _piecesPayNoMoreEveryCurve(PLAIN);
    }

    function test_split_restedBandFeeFloorNoRecentering_piecesPayNoMoreThanOneSwap_everyCurve() public {
        _piecesPayNoMoreEveryCurve(PLAIN_AT_THE_FEE_FLOOR);
    }

    function testFuzz_split_restedBandFixedFeeNoRecentering_piecesPayNoMoreThanOneSwap_anyMatrixPair(
        uint256 shapeSeed,
        uint256 seed
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openFixedFeeDrawn(s, seed);
        _rest();
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        uint256 amountIn = _reserveIn(isToken0Out) * _drawnSize(seed) / 10_000;
        (bool okOne, uint256 one) = _outInPieces("one swap", isToken0Out, amountIn, 1, false);
        (bool okSplit, uint256 split) = _outInPieces("the pieces", isToken0Out, amountIn, _mix(seed, 4) % 99 + 2, false);
        if (okOne && okSplit) assertLe(split, one, "the pieces pay no more than one swap");
    }

    function _plansReturnLess(string memory what, Market memory k) internal returns (uint256 ran_) {
        uint256 market = pair.spotWad();
        for (uint256 code; code < 24; ++code) {
            uint256 snap = vm.snapshotState();
            Outing memory a = _plan(_guidePlan(code, k), market);
            if (a.ok) {
                assertLt(a.back, a.paid, string.concat(what, ": the round trip returns less than it paid"));
                _check(what);
                ++ran_;
            }
            vm.revertToStateAndDelete(snap);
        }
    }

    function test_split_roundTripAcrossBlocks_newMajorPairOnTheDefaultCurve_guardOn_returnsLessThanItPaid() public {
        uint256 ran;
        for (uint256 code; code < 4; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _guideMarket(MAJOR, HIGH_A + HIGH_GAMMA + (code % 2) * HIGH_FEE + (code / 2) * SLOW_BAND);
            _openMarket(k);
            ran += _plansReturnLess("new major pair on the default curve", k);
            vm.revertToStateAndDelete(root);
        }
        assertEq(ran, 96, "every round trip lands");
    }

    function test_split_roundTripAcrossBlocks_peggedPairAtTenThousand_guardOn_returnsLessThanItPaid() public {
        uint256 ran;
        for (uint256 code; code < 8; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _guideMarket(PEGGED, HIGH_A + (code % 2) * HIGH_GAMMA + ((code / 2) % 2) * HIGH_FEE);
            _openMarket(k);
            if (code / 4 == 1) _liveUntil(LIVED);
            ran += _plansReturnLess("pegged pair at A 10000", k);
            vm.revertToStateAndDelete(root);
        }
        assertEq(ran, 192, "every round trip lands");
    }

    function _attackerLosesToAnArbitrageur(string memory what, Market memory k, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        uint256 snap = vm.snapshotState();
        uint256 market = pair.spotWad();
        uint256 wealthBefore = _wealth(market);
        Plan memory p = _guidePlan(isToken0Out ? 8 : 9, k);
        p.arbitrageFrom = BLOCK_TIME;
        Outing memory a = _plan(p, market);
        if (arbitrageTrades != 0) {
            uint256 paidValue = isToken0Out ? a.paid * market / 1e18 : a.paid;
            uint256 heldValue = isToken0Out ? a.there : a.there * market / 1e18;
            if (a.ok) assertLt(a.back, a.paid, string.concat(what, ": the attacker returns with less than it paid"));
            else assertLt(heldValue, paidValue, string.concat(what, ": the attacker holds less than it paid"));
            assertGe(_wealth(market), wealthBefore, string.concat(what, ": the pool holds no less than before"));
            _check(what);
            ran_ = true;
        }
        vm.revertToStateAndDelete(snap);
    }

    function test_split_roundTripAcrossBlocks_arbitrageurFromTheNextBlock_attackerReturnsWithLess_majorAndLongTailPairs()
        public
    {
        uint256 ran;
        for (uint256 code; code < 16; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _guideMarket(code < 8 ? MAJOR : LONG_TAIL, code % 8);
            _openMarket(k);
            _liveUntil(LIVED);
            string memory what = code < 8 ? "major pair with an arbitrageur" : "long tail pair with an arbitrageur";
            if (_attackerLosesToAnArbitrageur(what, k, true)) ++ran;
            if (_attackerLosesToAnArbitrageur(what, k, false)) ++ran;
            vm.revertToStateAndDelete(root);
        }
        assertEq(ran, 32, "the arbitrageur trades in every case");
    }

    function test_split_guardOn_pushOfTwentyPerCent_refusedAtTwoPerCentTolerance_admittedOneWayAtTenPerCent() public {
        uint16[3] memory tolerances = [uint16(100), 200, 1000];
        for (uint256 code; code < 6; ++code) {
            uint256 root = vm.snapshotState();
            _openQuietPool(4, 500, RECENTERING_AS_CREATED);
            _setGuard(GUIDE_TIER, tolerances[code / 2]);
            bool isToken0Out = code % 2 == 0;
            Run memory push = this.recordSwap(isToken0Out, uint128(_reserveIn(isToken0Out) / 5), 0, false, 0);
            if (tolerances[code / 2] == 1000 && isToken0Out) {
                assertTrue(push.ok, "at ten per cent the push of a fifth of the reserve lands one way");
            } else {
                assertFalse(push.ok, "the push of a fifth of the reserve is refused");
                assertEq(
                    bytes4(push.ret),
                    IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
                    "the price guard refuses the push"
                );
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _passedWalls(bool isToken0Out) internal view returns (uint256 n_) {
        uint256 spot = pair.spotWad();
        for (uint256 k; k < orderIds.length; ++k) {
            if (_value(orderIds[k]).closed) continue;
            uint256 b = TickMath._calcPriceAtTick(wallTicks[k], grid);
            if (isToken0Out ? spot < b : spot > b) ++n_;
        }
    }

    function _tickLimitedSwap(bool isToken0Out, uint256 size, string memory what)
        internal
        returns (bool ok_, uint256 out_, uint256 fills_)
    {
        uint256 limit = uint256(tickLimit);
        uint256 passed = _passedWalls(isToken0Out);
        vm.recordLogs();
        (ok_, out_) = _pieces(attacker, isToken0Out, size, 1, false);
        Flow memory f = _decode(vm.getRecordedLogs());
        if (!ok_) return (false, 0, 0);
        fills_ = f.fills;
        assertLe(f.fills, limit, string.concat(what, ": a swap fills at most the tick limit"));
        for (uint256 i; i < f.fills; ++i) {
            _assertPaidTheTickPrice(isToken0Out, f.ticks[i], f.each[i], what);
        }
        if (f.d.residualNetIn != 0) {
            assertGe(
                f.fills,
                passed < limit ? passed : limit,
                string.concat(what, ": the orders the price already passed are taken before the curve, up to the limit")
            );
        }
        _check(what);
    }

    function _closedWalls() internal view returns (uint256 n_) {
        for (uint256 k; k < orderIds.length; ++k) {
            if (_value(orderIds[k]).closed) ++n_;
        }
    }

    function _tickLimitedPieces(bool isToken0Out, uint256 amountIn, string memory what)
        internal
        returns (TickLimited memory t_)
    {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        bool ok;
        (ok, t_.one, t_.oneFills) = _tickLimitedSwap(isToken0Out, amountIn, string.concat(what, ", one swap"));
        assertTrue(ok, string.concat(what, ": one swap lands"));
        t_.closedByOne = _closedWalls();
        vm.revertToState(snap);
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        uint256 piece = amountIn / 5;
        for (uint256 k; k < 5; ++k) {
            uint256 out;
            (ok, out, t_.fills[k]) =
                _tickLimitedSwap(isToken0Out, k == 4 ? amountIn - 4 * piece : piece, string.concat(what, ", a piece"));
            assertTrue(ok, string.concat(what, ": every piece lands"));
            t_.split += out;
        }
        t_.closedByPieces = _closedWalls();
        vm.revertToStateAndDelete(snap);
    }

    function test_split_tickLimit_fivePieces_eachSwapFillsItsOwnTicks_theTicksLeftComeBeforeTheCurve_everyCurve()
        public
    {
        uint256 ran;
        uint256 piecesTookMore;
        for (uint256 code; code < 20; ++code) {
            uint256 root = vm.snapshotState();
            bool isToken0Out = code % 2 == 0;
            assertTrue(_stage(TICK_LIMIT, code / 2, isToken0Out), "the pool is staged");
            string memory what = _label(_plainShape(code / 2), isToken0Out);
            TickLimited memory t = _tickLimitedPieces(isToken0Out, _reserveIn(isToken0Out) / 10, what);
            console2.log(string.concat("TICKLIMIT|", what, "|one swap: out, fills, orders closed"), t.one, t.oneFills);
            console2.log(string.concat("TICKLIMIT|", what, "|orders closed by one swap"), t.closedByOne);
            console2.log(
                string.concat("TICKLIMIT|", what, "|five pieces: out, orders closed"), t.split, t.closedByPieces
            );
            if (t.oneFills == uint256(tickLimit)) {
                assertGe(t.closedByPieces, t.closedByOne, string.concat(what, ": the pieces take what one swap takes"));
                if (t.split > t.one) ++piecesTookMore;
                ++ran;
            }
            if (code == 0) {
                assertEq(t.closedByOne, 3, "curve 0, token0 out: one swap takes three ticks of orders, the limit");
                assertEq(t.closedByPieces, 8, "curve 0, token0 out: the five pieces take all eight ticks of orders");
                assertEq(t.one, 194_087_520_814_430_654_957_526, "curve 0, token0 out: one swap pays 194087.52");
                assertEq(t.split, 202_021_045_773_479_295_912_614, "curve 0, token0 out: five swaps pay 202021.05");
            }
            vm.revertToStateAndDelete(root);
        }
        console2.log("TICKLIMIT|cases where the pieces received more than one swap", piecesTookMore);
        assertGe(ran, 8, "one swap reaches the tick limit on the first four curves, both ways");
        assertGe(piecesTookMore, 8, "the pieces receive more than one swap wherever the limit binds");
    }

    function _sandwichWayBackAfter(uint256 wait) internal returns (uint256 back_, uint256 sell_, uint256 victimOut_) {
        uint256 snap = vm.snapshotState();
        uint256 attackIn = _reserveIn(false) / 100;
        uint256 victimIn = _reserveIn(false) / 10;
        _tokenIn(false).mint(address(attacker), attackIn);
        (bool ok, uint256 there) = _pieces(attacker, false, attackIn, 1, false);
        assertTrue(ok, "the push lands");
        _tokenIn(false).mint(address(victim), victimIn);
        (ok, victimOut_) = _pieces(victim, false, victimIn, 1, false);
        assertTrue(ok, "the victim's swap lands");
        if (wait != 0) {
            _nextBlock(wait);
            pair.updateState();
        }
        (, sell_) = _p().getPriceBand();
        (ok, back_) = _pieces(attacker, true, there, 1, false);
        assertTrue(ok, "the way back lands");
        _check("sandwich across blocks");
        vm.revertToStateAndDelete(snap);
    }

    function _rampOf(uint24 lp) internal returns (uint256 attackIn_, uint256[6] memory back_, uint256[6] memory sell_) {
        uint256[6] memory waits = [uint256(0), 1, 12, 60, 120, 121];
        uint256 root = vm.snapshotState();
        _openQuietPool(4, lp, RECENTERING_AS_CREATED);
        assertEq(_p().getPriceDecay(), 120, "the band closes in 120 s");
        attackIn_ = _reserveIn(false) / 100;
        for (uint256 w; w < 6; ++w) {
            (back_[w], sell_[w],) = _sandwichWayBackAfter(waits[w]);
            console2.log(
                string.concat("RAMP|lp pips ", vm.toString(uint256(lp)), "|wait ", vm.toString(waits[w])),
                attackIn_,
                back_[w],
                sell_[w]
            );
        }
        vm.revertToStateAndDelete(root);
    }

    function _assertTheRamp(uint256 attackIn, uint256[6] memory back, uint256[6] memory sell) internal pure {
        for (uint256 w = 1; w < 6; ++w) {
            assertGe(back[w], back[w - 1], "the later the way back, the more it receives");
            assertGe(sell[w], sell[w - 1], "the band's sell price climbs back toward the pool price");
        }
        assertLt(back[0], attackIn, "in the block of the victim the way back returns less than the push paid");
        assertEq(back[5], back[4], "once the band has closed, waiting longer changes nothing");
        assertEq(sell[5], sell[4], "the band is closed after its delay");
        assertGt(back[4], attackIn, "once the band has closed the way back returns more than the push paid");
    }

    function test_split_sandwichOnTheCurve_bandHoldsInTheBlock_thenOpensAsARampUntilItCloses() public {
        (uint256 inLow, uint256[6] memory backLow, uint256[6] memory sellLow) = _rampOf(500);
        (uint256 inHigh, uint256[6] memory backHigh, uint256[6] memory sellHigh) = _rampOf(2500);
        _assertTheRamp(inLow, backLow, sellLow);
        _assertTheRamp(inHigh, backHigh, sellHigh);
        assertLt(backHigh[1], inHigh, "fee 0.25 %: one second later the way back still returns less");
        assertLt(backHigh[2], inHigh, "fee 0.25 %: twelve seconds later the way back still returns less");
        assertGt(backHigh[3], inHigh, "fee 0.25 %: halfway through the band the way back returns more");
        assertEq(inLow, 21_373_560_607_869_289_069_290, "the push pays 21373.56 token0, a hundredth of the reserve");
        assertEq(inHigh, inLow, "the same push at both fees");
        uint256[6] memory low = [
            uint256(21_349_239_206_199_648_628_250),
            21_351_991_380_206_217_651_200,
            21_381_423_387_782_386_129_165,
            21_514_660_098_964_446_593_805,
            21_686_121_871_054_635_043_157,
            21_686_121_871_054_635_043_157
        ];
        uint256[6] memory high = [
            uint256(21_263_893_661_177_709_568_654),
            21_266_626_831_923_201_238_870,
            21_295_858_058_819_342_024_566,
            21_428_159_897_747_674_732_857,
            21_598_397_309_496_892_898_591,
            21_598_397_309_496_892_898_591
        ];
        for (uint256 w; w < 6; ++w) {
            assertEq(backLow[w], low[w], "fee 0.05 %: the way back after 0, 1, 12, 60, 120, 121 s, as measured");
            assertEq(backHigh[w], high[w], "fee 0.25 %: the way back after 0, 1, 12, 60, 120, 121 s, as measured");
        }
    }

    function test_split_guideSettings_majorPair_flippedLiquidityOrdersBoughtBack_makersPaidTheirTickPriceBothWays()
        public
    {
        _openMarket(_guideMarket(MAJOR, 0));
        _liveUntil(LIVED);
        uint256 market = pair.spotWad();
        _liquidityWalls(10, UNITS, true);
        uint256 makersBefore = _makersValue(market);
        uint256 victimIn = _largestPush(true, _reserveIn(true) / 10);
        token1.mint(address(victim), victimIn);
        vm.recordLogs();
        (bool swapped, uint256 got) = _pieces(victim, true, victimIn, 1, false);
        Flow memory there = _decode(vm.getRecordedLogs());
        assertTrue(swapped, "the victim's swap lands");
        _assertEveryCellPaidItsTickPrice(there, true, "the victim's swap");
        uint256 makersAfterTheVictim = _makersValue(market);
        uint256 paid = _allFromOrders(false, got);
        token0.mint(address(attacker), paid);
        vm.recordLogs();
        (bool bought, uint256 received) = _pieces(attacker, false, paid, 1, false);
        Flow memory back = _decode(vm.getRecordedLogs());
        assertTrue(bought, "the flipped orders are bought back in the same block");
        assertEq(back.d.residualNetIn, 0, "the buyer is served by the flipped orders alone");
        _assertEveryCellPaidItsTickPrice(back, false, "the buyer's swap");
        for (uint256 i; i < back.fills; ++i) {
            bool flipped;
            for (uint256 j; j < there.fills; ++j) {
                if (there.ticks[j] == back.ticks[i]) flipped = true;
            }
            assertTrue(flipped, "the buyer fills the cells the victim flipped, at the same tick");
        }
        _check("flipped liquidity orders");
        uint256 makersAfter = _makersValue(market);
        assertGt(makersAfter, makersBefore, "the makers end above where they started: their prices plus their fees");
        assertEq(victimIn, 100_398_758_132_628_641_768_480, "the victim pays 100398.76 token1");
        assertEq(got, 191_944_138_202_515_778_016_550, "and receives 191944.14 token0");
        assertEq(paid, 104_357_735_907_566_443_104_382, "the buyer pays 104357.74 token0");
        assertEq(received, 54_585_689_344_847_787_846_584, "and receives 54585.69 token1");
        assertEq(makersBefore, 200_000e18, "the makers' ten orders are worth 200000 at the market price");
        assertEq(makersAfterTheVictim, 203_369_943_662_762_303_988_760, "203369.94 after the victim");
        assertEq(makersAfter, 200_467_910_037_533_367_896_025, "200467.91 after the buyer");
        assertEq(there.fills, 6, "the victim fills six cells");
        assertEq(there.makerFee, 122_542_087_473_534_666_329, "the victim's fee to the makers: 122.54 token1");
        assertEq(there.d.lpFee, 128_454_807_858_036_938_093, "the victim's fee to the LPs: 128.45 token1");
        assertEq(back.fills, 6, "the buyer fills the same six cells");
        assertEq(back.makerFee, 234_217_893_527_544_435_737, "the buyer's fee to the makers: 234.22 token0");
        assertEq(back.d.lpFee, 26_676_446_241_371_672_024, "the buyer's fee to the LPs: 26.68 token0");
        assertEq(there.d.protocolFee + back.d.protocolFee, 0, "no protocol fee at the guide's settings");
    }

    function _assertEveryCellPaidItsTickPrice(Flow memory f, bool isToken0Out, string memory what) internal view {
        assertGt(f.fills, 0, string.concat(what, ": it fills liquidity orders"));
        uint256 makerFee;
        for (uint256 i; i < f.fills; ++i) {
            _assertPaidTheTickPrice(isToken0Out, f.ticks[i], f.each[i], what);
            _assertMakerFeeIsItsShareOfTheBaseFee(f.each[i], what);
            makerFee += f.each[i].makerFee;
        }
        assertEq(f.d.makerFee, makerFee, string.concat(what, ": the makers' fee is the sum of their fills' fees"));
    }

    function _swapAndFee(bool isToken0Out, uint256 amountIn)
        internal
        returns (uint256 out_, uint256 rate_, uint256 fee_)
    {
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        vm.recordLogs();
        bool ok;
        (ok, out_) = _pieces(attacker, isToken0Out, amountIn, 1, false);
        Flow memory f = _decode(vm.getRecordedLogs());
        assertTrue(ok, "the swap lands");
        (rate_, fee_) = (f.d.totalSwapFeePips, uint256(f.d.lpFee) + f.d.makerFee + f.d.protocolFee);
    }

    function _feeSplit(bool isToken0Out, uint256 amountIn) internal returns (FeeSplit memory s_) {
        {
            (uint24 lp, uint24 protocol,) = _p().getFeesPips();
            s_.base = uint256(lp) + protocol;
        }
        uint256 snap = vm.snapshotState();
        (, s_.startRate,) = _swapAndFee(isToken0Out, amountIn / 1e6);
        vm.revertToState(snap);
        (s_.one, s_.oneRate, s_.oneFee) = _swapAndFee(isToken0Out, amountIn);
        _check("one swap");
        vm.revertToState(snap);
        uint256 piece = amountIn / 5;
        for (uint256 k; k < 5; ++k) {
            (uint256 out, uint256 rate, uint256 fee) = _swapAndFee(isToken0Out, k == 4 ? amountIn - 4 * piece : piece);
            (s_.split, s_.splitFee, s_.rates[k]) = (s_.split + out, s_.splitFee + fee, rate);
            assertGe(rate, s_.base, "every piece pays at least the base fee");
        }
        _check("the pieces");
        vm.revertToStateAndDelete(snap);
        console2.log("FEESPLIT|one swap: out, rate, fee", s_.one, s_.oneRate, s_.oneFee);
        console2.log("FEESPLIT|five pieces: out, fee, starting rate", s_.split, s_.splitFee, s_.startRate);
        console2.log("FEESPLIT|rates of the pieces", s_.rates[0], s_.rates[1], s_.rates[2]);
        console2.log("FEESPLIT|rates of the pieces", s_.rates[3], s_.rates[4], s_.base);
    }

    function _assertPiecesAwayFromThePegPayLessFee(FeeSplit memory s, string memory what) internal pure {
        assertGt(s.split, s.one, string.concat(what, ": the five pieces receive more than one swap"));
        assertLt(s.splitFee, s.oneFee, string.concat(what, ": the five pieces pay less fee than one swap"));
        assertGe(s.startRate, s.base, string.concat(what, ": the starting rate is at least the base fee"));
        for (uint256 k; k < 5; ++k) {
            assertGe(s.rates[k], s.startRate, string.concat(what, ": every piece pays at least the starting rate"));
            if (k != 0) {
                assertGe(s.rates[k], s.rates[k - 1], string.concat(what, ": the rate rises piece after piece"));
            }
        }
    }

    function _assertFeeSplitAsMeasured(FeeSplit memory s, uint256[11] memory n, string memory what) internal pure {
        assertEq(s.one, n[0], string.concat(what, ": one swap receives what was measured"));
        assertEq(s.split, n[1], string.concat(what, ": the five pieces receive what was measured"));
        assertEq(s.oneRate, n[2], string.concat(what, ": the rate of one swap, in pips, as measured"));
        assertEq(s.oneFee, n[3], string.concat(what, ": the fee of one swap, as measured"));
        assertEq(s.splitFee, n[4], string.concat(what, ": the fee of the five pieces, as measured"));
        assertEq(s.startRate, n[5], string.concat(what, ": the starting rate, in pips, as measured"));
        for (uint256 k; k < 5; ++k) {
            assertEq(s.rates[k], n[6 + k], string.concat(what, ": the rate of each piece, in pips, as measured"));
        }
    }

    function _assertNoFeeGainWhenSwitchedOff(FeeSplit memory s, string memory what) internal pure {
        assertEq(s.oneRate, s.base, string.concat(what, ": switched off, one swap pays the base fee"));
        for (uint256 k; k < 5; ++k) {
            assertEq(s.rates[k], s.base, string.concat(what, ": switched off, every piece pays the base fee"));
        }
        assertLe(s.split, s.one, string.concat(what, ": switched off, the pieces receive no more than one swap"));
        assertGe(s.splitFee, s.oneFee, string.concat(what, ": switched off, the pieces pay no less fee"));
        assertLe(s.splitFee - s.oneFee, 5, string.concat(what, ": switched off, under one unit of rounding a piece"));
    }

    function _assertPiecesTowardThePegPayMoreFee(FeeSplit memory s, string memory what) internal pure {
        assertLt(s.split, s.one, string.concat(what, ": the five pieces receive less than one swap"));
        assertGt(s.splitFee, s.oneFee, string.concat(what, ": the five pieces pay more fee than one swap"));
        for (uint256 k; k < 5; ++k) {
            assertLe(s.rates[k], s.startRate, string.concat(what, ": no piece pays more than the starting rate"));
            assertGe(s.rates[k], s.oneRate, string.concat(what, ": every piece pays at least the rate of one swap"));
            if (k != 0) {
                assertLe(s.rates[k], s.rates[k - 1], string.concat(what, ": the rate falls piece after piece"));
            }
        }
    }

    function _toThePeg() internal {
        uint256 scale = _scale();
        uint256 spot = pair.spotWad();
        if (spot != scale) {
            (bool found, uint256 amountIn) = _amountToReach(spot > scale, scale);
            assertTrue(found && _otherSwap(uint128(amountIn), spot > scale), "the pool is brought to its peg");
        }
        _rest();
    }

    function _dynamicFeeSplits(uint8 mechanism, uint256 percent, uint256[11][5] memory pinned, string memory what)
        internal
    {
        assertTrue(_stage(mechanism, 4, true), "the pool is staged");
        FeeSplit memory s = _feeSplit(true, _reserveIn(true) * percent / 100);
        assertGt(s.split, s.one, string.concat(what, ": the five pieces receive more than one swap"));
        assertLt(s.splitFee, s.oneFee, string.concat(what, ": the five pieces pay less fee than one swap"));
        _assertFeeSplitAsMeasured(s, pinned[0], string.concat(what, ", as staged"));
        _toThePeg();
        uint256 peg = vm.snapshotState();
        for (uint256 d; d < 2; ++d) {
            string memory away = string.concat(what, ", away from the peg, ", _dirName(d == 0));
            s = _feeSplit(d == 0, _reserveIn(d == 0) * percent / 100);
            _assertPiecesAwayFromThePegPayLessFee(s, away);
            _assertFeeSplitAsMeasured(s, pinned[1 + d], away);
        }
        assertTrue(_otherSwap(uint128(_reserveIn(false) * percent / 100), false), "the pool is pushed from its peg");
        _rest();
        s = _feeSplit(true, _reserveIn(true) * percent / 200);
        _assertPiecesTowardThePegPayMoreFee(s, string.concat(what, ", back toward the peg"));
        _assertFeeSplitAsMeasured(s, pinned[3], string.concat(what, ", back toward the peg"));
        vm.revertToState(peg);
        factory.setDynamicFee(0, 0, _pairList());
        s = _feeSplit(true, _reserveIn(true) * percent / 100);
        _assertNoFeeGainWhenSwitchedOff(s, string.concat(what, ", dynamic fee switched off"));
        _assertFeeSplitAsMeasured(s, pinned[4], string.concat(what, ", dynamic fee switched off"));
        vm.revertToStateAndDelete(peg);
    }

    function _flat(uint256 one, uint256 split, uint256 oneFee, uint256 splitFee, uint256 base)
        internal
        pure
        returns (uint256[11] memory n_)
    {
        n_ = [one, split, base, oneFee, splitFee, base, base, base, base, base, base];
    }

    function test_split_dynamicFee_fivePieces_payLessFeeThanOneSwap_awayFromThePegNoLessThanTheStartingRate() public {
        uint256[11][5] memory pinned;
        pinned[0] = [
            uint256(95_016_489_180_494_954_194_655),
            97_070_843_712_754_106_629_099,
            80_654,
            4_168_187_419_960_197_583_051,
            3_140_295_678_595_350_881_738,
            60_530,
            51_952,
            50_306,
            55_955,
            66_623,
            78_986
        ];
        pinned[1] = [
            uint256(94_525_211_392_296_994_777_546),
            97_074_395_847_280_032_256_746,
            100_772,
            5_298_192_185_551_655_339_302,
            4_021_751_211_066_450_239_400,
            50_001,
            54_063,
            64_061,
            76_523,
            88_663,
            99_160
        ];
        pinned[2] = [
            uint256(47_262_605_696_148_449_299_359),
            48_537_197_923_639_965_408_240,
            100_772,
            10_596_384_371_103_299_631_740,
            8_043_502_422_132_892_093_345,
            50_001,
            54_063,
            64_061,
            76_523,
            88_663,
            99_160
        ];
        pinned[3] = [
            uint256(46_791_580_332_611_462_246_999),
            46_146_299_112_974_160_155_593,
            68_682,
            1_724_361_356_234_696_792_478,
            2_046_683_012_034_066_123_035,
            97_948,
            92_786,
            87_453,
            81_756,
            75_809,
            69_797
        ];
        pinned[4] = _flat(
            99_859_128_082_654_583_183_358,
            99_858_017_391_711_151_970_288,
            2_628_801_743_317_417_208_799,
            2_628_801_743_317_417_208_800,
            50_000
        );
        _dynamicFeeSplits(DYNAMIC_FEE_OF_THE_TESTS, 5, pinned, "dynamic fee 4.25 to 14 %, a twentieth of the reserve");
    }

    function test_split_realisticDynamicFee_fivePieces_payLessFeeThanOneSwap_awayFromThePegNoLessThanTheStartingRate()
        public
    {
        uint256[11][5] memory pinned;
        pinned[0] = [
            uint256(205_740_046_759_237_566_932_179),
            206_059_245_010_695_036_901_734,
            3845,
            397_418_122_591_488_573_582,
            236_983_165_533_879_064_114,
            986,
            518,
            1321,
            2469,
            3313,
            3843
        ];
        pinned[1] = [
            uint256(208_953_911_842_002_954_926_149),
            209_206_060_250_036_587_720_924,
            4158,
            437_064_527_562_886_635_784,
            309_477_003_860_185_385_543,
            501,
            1167,
            2346,
            3244,
            3808,
            4156
        ];
        pinned[2] = [
            uint256(104_476_955_921_001_062_982_119),
            104_603_030_125_017_878_834_892,
            4158,
            874_129_055_125_769_499_578,
            618_954_007_720_368_100_209,
            501,
            1167,
            2346,
            3244,
            3808,
            4156
        ];
        pinned[3] = [
            uint256(94_729_258_603_979_874_877_855),
            94_677_569_785_583_317_589_198,
            3040,
            143_892_971_169_365_146_362,
            169_528_639_980_328_357_966,
            4154,
            4016,
            3846,
            3634,
            3370,
            3042
        ];
        pinned[4] = _flat(
            209_717_152_099_927_279_457_452,
            209_716_920_787_587_233_043_114,
            52_557_061_996_499_114_453,
            52_557_061_996_499_114_455,
            500
        );
        _dynamicFeeSplits(DYNAMIC_FEE_REALISTIC, 10, pinned, "dynamic fee 0.05 to 0.5 %, a tenth of the reserve");
    }

    function test_split_utilizationSurcharge_fivePiecesTakingTheBorrowedTokenOut_payLessFeeThanOneSwap_noLessThanTheStartingRate()
        public
    {
        assertTrue(_stage(SURCHARGE, 4, true), "the pool is staged");
        uint256 root = vm.snapshotState();
        FeeSplit memory s = _feeSplit(true, _reserveIn(true) / 10);
        string memory what = "surcharge 9 %, the borrowed token taken out";
        _assertPiecesAwayFromThePegPayLessFee(s, what);
        _assertFeeSplitAsMeasured(
            s,
            [
                uint256(192_658_685_070_858_894_978_052),
                194_198_392_889_863_747_254_579,
                67_346,
                6_960_863_688_958_748_888_539,
                6_183_825_987_523_562_204_933,
                50_000,
                50_000,
                50_645,
                56_001,
                66_072,
                76_423
            ],
            what
        );
        assertGt(s.rates[4], s.oneRate, "surcharge: the last piece pays more than the average rate of one swap");
        s = _feeSplit(false, _reserveIn(false) / 10);
        _assertNoFeeGainWhenSwitchedOff(s, "surcharge, the borrowed token brought back");
        _assertFeeSplitAsMeasured(
            s,
            _flat(
                101_190_550_026_040_198_691_787,
                101_175_790_005_891_671_672_139,
                10_686_780_303_934_644_534_646,
                10_686_780_303_934_644_534_650,
                50_000
            ),
            "surcharge, the borrowed token brought back"
        );
        vm.revertToState(root);
        (, uint16 kink) = _p().getUtilizationFee();
        factory.setUtilizationFee(0, kink, _pairList());
        s = _feeSplit(true, _reserveIn(true) / 10);
        _assertNoFeeGainWhenSwitchedOff(s, "surcharge switched off");
        _assertFeeSplitAsMeasured(
            s,
            _flat(
                196_233_063_052_732_524_877_036,
                196_224_050_217_317_203_498_519,
                5_167_985_989_486_197_315_757,
                5_167_985_989_486_197_315_760,
                50_000
            ),
            "surcharge switched off"
        );
        vm.revertToStateAndDelete(root);
    }

    function test_split_piecesInOneTransaction_payWhatSeparateTransactionsPay_everyMechanism() public {
        uint8[6] memory mechanisms = [PLAIN, BAND, DYNAMIC_FEE_OF_THE_TESTS, RECENTERING, SURCHARGE, TICK_LIMIT];
        uint256 ran;
        for (uint256 code; code < 120; ++code) {
            uint256 root = vm.snapshotState();
            bool isToken0Out = code % 2 == 0;
            if (_stage(mechanisms[code / 20], (code / 2) % 10, isToken0Out)) {
                uint256 amountIn = _reserveIn(isToken0Out) / 20;
                (bool okApart, uint256 apart) = _outInPieces("separate transactions", isToken0Out, amountIn, 20, false);
                (bool okTogether, uint256 together) = _outInPieces("one transaction", isToken0Out, amountIn, 20, true);
                assertEq(okTogether, okApart, "both ways land or neither does");
                assertEq(together, apart, "twenty pieces pay the same in one transaction as in twenty");
                if (okApart) ++ran;
            }
            vm.revertToStateAndDelete(root);
        }
        assertGe(ran, 100, "the pieces land across the mechanisms");
    }

    function _assertSpreadLands(SpreadTally memory y, string memory what) internal pure {
        assertTrue(y.ok, string.concat(what, ": the push and every piece of the way back land"));
        assertLe(y.mostStepsInABlock, 1, string.concat(what, ": at most one recentering step per block"));
        assertGt(y.afterwards.virtualPrice, 1e18, string.concat(what, ": the LP virtual price stays above 1"));
    }

    function _baseCasePins() internal pure returns (BaseCasePin[4] memory p_) {
        p_[0] = BaseCasePin({
            back: 207_855_298_679_388_703_475_889,
            steps: 6,
            virtualPrice: 1_000_675_226_103_123_109,
            reserveIn: 1_032_461_338_797_298_652_305_669
        });
        p_[1] = BaseCasePin({
            back: 428_733_157_058_627_254_567_402,
            steps: 4,
            virtualPrice: 1_000_677_181_833_117_907,
            reserveIn: 2_136_094_115_885_687_433_747_506
        });
        p_[2] = BaseCasePin({
            back: 207_862_450_915_162_778_961_801,
            steps: 6,
            virtualPrice: 1_000_672_864_095_530_918,
            reserveIn: 1_032_454_186_561_524_576_819_757
        });
        p_[3] = BaseCasePin({
            back: 428_816_246_954_405_896_255_962,
            steps: 4,
            virtualPrice: 1_000_657_058_870_282_749,
            reserveIn: 2_136_011_025_989_908_792_058_946
        });
    }

    function _assertBaseCase(SpreadTally memory y, bool token0Out, BaseCasePin memory pin, string memory what)
        internal
        pure
    {
        _assertSpreadLands(y, what);
        uint256[2] memory paid = [uint256(206_719_439_579_447_892_630_259), 427_471_212_157_385_781_385_818];
        assertEq(y.paid, paid[token0Out ? 0 : 1], string.concat(what, ": the push pays a fifth of the reserve"));
        assertEq(y.back, pin.back, string.concat(what, ": the way back returns what was measured"));
        assertGt(y.back, y.paid, string.concat(what, ": the way back returns more than the push paid"));
        assertEq(y.pushSteps, 0, string.concat(what, ": the push itself does not recenter"));
        assertEq(y.steps, pin.steps, string.concat(what, ": the curve recenters on as many blocks as measured"));
        assertEq(
            y.before.virtualPrice, 1_001_082_709_664_195_344, string.concat(what, ": the LP virtual price at rest")
        );
        assertEq(y.afterwards.virtualPrice, pin.virtualPrice, string.concat(what, ": the LP virtual price after"));
        assertLt(
            y.afterwards.virtualPrice,
            y.before.virtualPrice,
            string.concat(what, ": the gain comes out of the profit the LPs had accrued")
        );
        (uint256 inBefore, uint256 inAfter, uint256 outBefore, uint256 outAfter) = token0Out
            ? (y.before.reserve1, y.afterwards.reserve1, y.before.reserve0, y.afterwards.reserve0)
            : (y.before.reserve0, y.afterwards.reserve0, y.before.reserve1, y.afterwards.reserve1);
        assertEq(inAfter, pin.reserveIn, string.concat(what, ": the reserve of the token paid in, as measured"));
        assertEq(inBefore - inAfter, y.back - y.paid, string.concat(what, ": the gain leaves that reserve"));
        assertEq(outAfter, outBefore, string.concat(what, ": the other reserve is back where it was"));
    }

    function _assertBaseCaseContrasts(Spread memory p, uint256 paid) internal {
        uint256[2] memory off = [uint256(206_516_139_691_207_302_262_689), 427_057_272_070_782_155_139_407];
        uint256[2] memory oneSwap = [uint256(206_516_749_639_773_158_183_637), 427_060_223_737_493_770_357_250];
        uint256 d = p.isToken0Out ? 0 : 1;
        SpreadTally memory y = _spreadWithRecenteringOff(p);
        assertTrue(y.ok, "recentering switched off: the round trip lands");
        assertEq(y.steps + y.pushSteps, 0, "recentering switched off: no step");
        assertEq(y.back, off[d], "recentering switched off: the same pieces return what was measured");
        assertLt(y.back, paid, "recentering switched off: the same pieces return less than the push paid");
        p.pieces = 1;
        y = _spreadAlone(p);
        assertTrue(y.ok, "one swap back: the round trip lands");
        assertEq(y.back, oneSwap[d], "one swap back after 240 s returns what was measured");
        assertLt(y.back, paid, "one swap back after 240 s returns less than the push paid");
    }

    function test_split_wayBackOnePiecePerBlock_baseCase_curveRecentersAStepPerBlock_returnsMoreThanItPaid() public {
        _openQuietPool(4, 500, RECENTERING_AS_CREATED);
        BaseCasePin[4] memory pins = _baseCasePins();
        for (uint256 code; code < 4; ++code) {
            Spread memory p = _baseSpread(code % 2 == 0, code < 2 ? 1 : 12);
            string memory what = string.concat(_dirName(p.isToken0Out), ", pieces ", vm.toString(p.gap), " s apart");
            SpreadTally memory y = _spreadAlone(p);
            _assertBaseCase(y, p.isToken0Out, pins[code], what);
            if (code < 2) _assertBaseCaseContrasts(p, y.paid);
        }
    }

    function _arbitragePins() internal pure returns (ArbitragePin[6] memory p_) {
        p_[0] = ArbitragePin({
            from: 12,
            back: 202_141_716_583_440_264_022_069,
            gain: 277_345_912_988_847_121_562,
            wealth: 4_213_812_333_131_293_618_952_596
        });
        p_[1] = ArbitragePin({
            from: 12,
            back: 395_832_981_153_806_469_517_961,
            gain: 879_226_929_131_558_561_416,
            wealth: 4_235_691_544_904_777_576_080_062
        });
        p_[2] = ArbitragePin({
            from: 120,
            back: 189_131_417_814_000_651_695_248,
            gain: 5_461_355_889_411_835_539_307,
            wealth: 4_234_653_730_140_063_840_107_334
        });
        p_[3] = ArbitragePin({
            from: 120,
            back: 373_486_140_959_010_382_537_261,
            gain: 13_410_768_421_384_128_272_982,
            wealth: 4_245_506_843_607_321_093_349_211
        });
        p_[4] = ArbitragePin({
            from: 250,
            back: 204_152_525_998_252_394_109_804,
            gain: 3_354_423_831_485_313_343_506,
            wealth: 4_206_712_893_058_203_990_943_948
        });
        p_[5] = ArbitragePin({
            from: 250,
            back: 420_818_547_508_984_628_045_657,
            gain: 3_610_722_618_083_058_279_179,
            wealth: 4_207_974_482_860_647_917_834_588
        });
    }

    function _assertPusherLosesToAnArbitrageur(SpreadTally memory y, string memory what) internal pure {
        assertTrue(y.ok, string.concat(what, ": the round trip lands"));
        assertLt(y.back, y.paid, string.concat(what, ": the pusher returns with less than it paid"));
        assertGe(
            y.afterwards.wealth,
            y.before.wealth,
            string.concat(what, ": the LP reserves, valued at the market price, end no lower than they started")
        );
    }

    function test_split_wayBackOnePiecePerBlock_baseCase_anArbitrageurInTheBlocks_pusherLosesAndLpWealthRises() public {
        _openQuietPool(4, 500, RECENTERING_AS_CREATED);
        ArbitragePin[6] memory pins = _arbitragePins();
        for (uint256 code; code < 6; ++code) {
            Spread memory p = _baseSpread(code % 2 == 0, 1);
            p.arbitrageFrom = pins[code].from;
            string memory what =
                string.concat(_dirName(p.isToken0Out), ", arbitrageur from ", vm.toString(p.arbitrageFrom), " s");
            (SpreadTally memory y, uint256 gain) = _spreadWithArbitrage(p);
            _assertPusherLosesToAnArbitrageur(y, what);
            assertEq(y.back, pins[code].back, string.concat(what, ": the pusher's way back returns what was measured"));
            assertEq(gain, pins[code].gain, string.concat(what, ": the arbitrageur earns what was measured"));
            assertEq(
                y.before.wealth, 4_204_932_540_830_329_822_773_554, string.concat(what, ": the LP reserves at rest")
            );
            assertEq(y.afterwards.wealth, pins[code].wealth, string.concat(what, ": the LP reserves after"));
            assertGt(y.afterwards.wealth, y.before.wealth, string.concat(what, ": the LPs end richer"));
        }
    }

    function _curveGains() internal pure returns (int256[20] memory g_) {
        g_ = [
            int256(-868_982),
            -867_908,
            -809_565,
            -759_347,
            3_906_109,
            7_134_063,
            9_709_438,
            4_376_218,
            5_494_689,
            2_952_116,
            -998_980,
            -998_067,
            -998_980,
            -998_067,
            -999_595,
            -999_509,
            -999_734,
            -999_725,
            -999_738,
            -999_735
        ];
    }

    function _everyCurveCase(Spread memory p, string memory what) internal returns (SpreadTally memory y_) {
        y_ = _spreadAlone(p);
        _assertSpreadLands(y_, what);
        SpreadTally memory off = _spreadWithRecenteringOff(p);
        assertTrue(off.ok, string.concat(what, ", recentering switched off: the round trip lands"));
        assertLt(off.back, off.paid, string.concat(what, ", recentering switched off: it returns less than it paid"));
        if (y_.steps + y_.pushSteps == 0) {
            assertEq(y_.back, off.back, string.concat(what, ": no step taken, it returns what it returns switched off"));
        }
        p.arbitrageFrom = BLOCK_TIME;
        (SpreadTally memory a,) = _spreadWithArbitrage(p);
        _assertPusherLosesToAnArbitrageur(a, string.concat(what, ", an arbitrageur from the next block"));
    }

    function test_split_wayBackOnePiecePerBlock_everyCurve_gainsOnlyThroughRecentering_pusherLosesToAnArbitrageur()
        public
    {
        int256[20] memory gains = _curveGains();
        uint8[20] memory steps = [14, 17, 14, 17, 13, 9, 14, 8, 6, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        uint256 wins;
        for (uint256 code; code < 20; ++code) {
            uint256 root = vm.snapshotState();
            _openQuietPool(code / 2, 500, RECENTERING_AS_CREATED);
            Spread memory p = _baseSpread(code % 2 == 0, 1);
            string memory what = string.concat("curve ", vm.toString(code / 2), ", ", _dirName(p.isToken0Out));
            SpreadTally memory y = _everyCurveCase(p, what);
            assertEq(y.gainPpb, gains[code], string.concat(what, ": the round trip's result, in ppb, as measured"));
            assertEq(
                y.steps + y.pushSteps, uint256(steps[code]), string.concat(what, ": the recentering steps, as measured")
            );
            if (y.back > y.paid) ++wins;
            vm.revertToStateAndDelete(root);
        }
        assertEq(wins, 6, "the way back returns more than the push on the curves 2, 3 and 4, both ways");
    }

    function _repegAt(uint256 k) internal pure returns (Repeg memory r_) {
        r_ = _defaultRepeg();
        if (k == 1) r_.time = uint64(FactoryConstants.MIN_MA_TIME);
        if (k == 2) r_.time = uint64(FactoryConstants.MAX_MA_TIME);
        if (k == 3) r_.step = 0;
        if (k == 4) r_.step = uint64(1e18 - 1);
        if (k == 5) r_.extra = 0;
        if (k == 6) r_.extra = uint64(1e18 - 1);
    }

    function _repegName(uint256 k) internal pure returns (string memory name_) {
        string[7] memory names = [
            "as created (maTime 866 s, adjustmentStep 0.2 %, allowedExtraProfit 2e-6)",
            "maTime at its floor, 1 s",
            "maTime at its ceiling, 7 days",
            "adjustmentStep at its floor, 0",
            "adjustmentStep at its ceiling, 1 - 1e-18",
            "allowedExtraProfit at its floor, 0",
            "allowedExtraProfit at its ceiling, 1 - 1e-18"
        ];
        name_ = names[k];
    }

    function _settingsPins() internal pure returns (SettingsPin[14] memory p_) {
        SettingsPin memory off0 = SettingsPin({
            back: 206_516_139_691_207_302_262_689, steps: 0, arbitraged: 202_141_716_583_440_264_022_069
        });
        SettingsPin memory off1 = SettingsPin({
            back: 427_057_272_070_782_155_139_407, steps: 0, arbitraged: 412_330_001_068_077_186_488_610
        });
        p_[0] = SettingsPin({
            back: 207_855_298_679_388_703_475_889, steps: 6, arbitraged: 202_141_716_583_440_264_022_069
        });
        p_[1] = SettingsPin({
            back: 428_733_157_058_627_254_567_402, steps: 4, arbitraged: 395_832_981_153_806_469_517_961
        });
        p_[2] = SettingsPin({
            back: 207_873_688_667_266_341_956_435, steps: 2, arbitraged: 181_201_714_644_601_546_192_659
        });
        p_[3] = SettingsPin({
            back: 429_181_626_793_717_804_652_579, steps: 1, arbitraged: 361_903_068_054_599_863_186_813
        });
        (p_[4], p_[5]) = (off0, off1);
        p_[6] = SettingsPin({
            back: 207_817_417_603_339_342_290_681, steps: 10, arbitraged: 197_784_208_839_482_329_926_959
        });
        p_[7] = SettingsPin({
            back: 428_743_671_451_037_709_124_241, steps: 5, arbitraged: 395_725_541_937_245_887_223_402
        });
        (p_[8], p_[9], p_[10], p_[11], p_[12], p_[13]) = (off0, off1, p_[0], p_[1], off0, off1);
    }

    function _assertSettingsCase(uint256 code, SettingsPin memory pin) internal {
        uint256 root = vm.snapshotState();
        _setRepeg(_repegAt(code / 2));
        Spread memory p = _baseSpread(code % 2 == 0, 1);
        string memory what = string.concat(_repegName(code / 2), ", ", _dirName(p.isToken0Out));
        SpreadTally memory y = _spreadAlone(p);
        _assertSpreadLands(y, what);
        assertEq(y.back, pin.back, string.concat(what, ": the way back returns what was measured"));
        assertEq(y.steps + y.pushSteps, pin.steps, string.concat(what, ": the recentering steps, as measured"));
        if (pin.steps == 0) {
            assertLt(y.back, y.paid, string.concat(what, ": no step, the way back returns less than the push paid"));
        } else {
            assertGt(y.back, y.paid, string.concat(what, ": the curve recenters, the way back returns more"));
        }
        p.arbitrageFrom = BLOCK_TIME;
        (SpreadTally memory a,) = _spreadWithArbitrage(p);
        _assertPusherLosesToAnArbitrageur(a, string.concat(what, ", an arbitrageur from the next block"));
        assertEq(a.back, pin.arbitraged, string.concat(what, ", an arbitrageur from the next block: as measured"));
        vm.revertToStateAndDelete(root);
    }

    function test_split_wayBackOnePiecePerBlock_followsTheRecenteringSettings_boundsAndDefaultOfEach() public {
        _openQuietPool(4, 500, RECENTERING_AS_CREATED);
        SettingsPin[14] memory pins = _settingsPins();
        for (uint256 code; code < 14; ++code) {
            _assertSettingsCase(code, pins[code]);
        }
    }

    function _assertDrawnAloneAndOff(Spread memory p, string memory what) internal returns (bool ran_) {
        SpreadTally memory y = _spreadAlone(p);
        if (!y.ok) return false;
        _assertSpreadLands(y, what);
        SpreadTally memory off = _spreadWithRecenteringOff(p);
        assertTrue(off.ok, string.concat(what, ", recentering switched off: the round trip lands"));
        assertEq(off.steps + off.pushSteps, 0, string.concat(what, ", recentering switched off: no step"));
        assertLt(off.back, off.paid, string.concat(what, ", recentering switched off: it returns less than it paid"));
        if (y.steps + y.pushSteps == 0) {
            assertEq(y.back, off.back, string.concat(what, ": no step taken, it returns what it returns switched off"));
        }
        ran_ = true;
    }

    function testFuzz_split_wayBackOnePiecePerBlock_anyRecenteringSettings_noStepNoGain_pusherLosesToAnArbitrageur(uint256 seed)
        public
    {
        Shape memory s = _openDrawnSpreadPool(seed);
        Spread memory p = _drawnSpread(seed);
        string memory what = _label(s, p.isToken0Out);
        if (!_assertDrawnAloneAndOff(p, what) || s.decimals0 != s.decimals1) return;
        p.arbitrageFrom = BLOCK_TIME;
        (SpreadTally memory a,) = _spreadWithArbitrage(p);
        if (a.ok) _assertPusherLosesToAnArbitrageur(a, string.concat(what, ", an arbitrageur from the next block"));
    }

    function _assertPlanAsMeasured(Outing memory a, Ledger memory l, PlanPin memory pin, string memory what)
        internal
        pure
    {
        assertTrue(a.ok, string.concat(what, ": the round trip lands"));
        assertEq(a.paid, pin.paid, string.concat(what, ": the push pays what was measured"));
        assertEq(a.back, pin.back, string.concat(what, ": the way back returns what was measured"));
        assertEq(l.virtualPrice, pin.virtualPrice, string.concat(what, ": the LP virtual price after, as measured"));
        assertEq(l.reserve0, pin.reserve0, string.concat(what, ": the token0 reserve after, as measured"));
        assertEq(l.reserve1, pin.reserve1, string.concat(what, ": the token1 reserve after, as measured"));
        assertGt(l.virtualPrice, 1e18, string.concat(what, ": the LP virtual price stays above 1"));
    }

    function _spreadPlan(Plan memory p, PlanPin memory pin, string memory what) internal returns (Outing memory a_) {
        p.blocksBack = p.piecesBack;
        uint256 market = pair.spotWad();
        uint256 virtualPriceBefore = _virtualPrice();
        a_ = _plan(p, market);
        _check(what);
        _assertPlanAsMeasured(a_, _ledger(market), pin, what);
        assertLt(
            _virtualPrice(), virtualPriceBefore, string.concat(what, ": the gain comes out of the LPs' accrued profit")
        );
    }

    function test_split_guideSettings_majorPairOnTheDefaultCurve_wayBackOnePiecePerBlock_returnsMoreThanItPaid()
        public
    {
        Market memory k = _guideMarket(MAJOR, HIGH_A + HIGH_GAMMA);
        _openMarket(k);
        _liveUntil(LIVED);
        string memory what = "major pair, A 100, a fifth of the reserve, 240 s, twenty pieces 12 s apart";
        PlanPin memory pin = PlanPin({
            paid: 200_800_467_662_950_982_103_721,
            back: 202_183_590_201_119_678_386_695,
            virtualPrice: 1_001_360_322_033_195_595,
            reserve0: 2_000_000e18,
            reserve1: 1_002_619_215_776_586_214_235_631
        });
        Outing memory a = _spreadPlan(_guidePlan(8, k), pin, what);
        assertGt(a.back, a.paid, string.concat(what, ": the way back returns more than the push paid, +0.69 %"));
    }

    function test_split_guideSettings_majorPairOnASteepCurve_smallPush_wayBackOnePiecePerBlock_returnsMoreThanItPaid()
        public
    {
        Market memory k = _guideMarket(MAJOR, 0);
        _openMarket(k);
        _liveUntil(LIVED);
        Plan memory p = _guidePlan(13, k);
        p.pushBps = 200;
        string memory what = "major pair, A 10, two per cent of the reserve, 986 s, twenty pieces 12 s apart";
        PlanPin memory pin = PlanPin({
            paid: 40_000e18,
            back: 40_161_275_220_091_359_052_241,
            virtualPrice: 1_001_961_064_826_264_075,
            reserve0: 1_999_838_724_779_908_640_947_759,
            reserve1: 1_003_987_581_326_286_417_684_807
        });
        Outing memory a = _spreadPlan(p, pin, what);
        assertGt(a.back, a.paid, string.concat(what, ": the way back returns more than the push paid, +0.40 %"));
    }

    function test_split_guideSettings_newMajorPair_wayBackOnePiecePerBlockThenMarketCorrection_lpWealthEndsAboveItsStart()
        public
    {
        Market memory k = _guideMarket(MAJOR, HIGH_A + HIGH_GAMMA + SLOW_BAND);
        _openMarket(k);
        uint256 market = pair.spotWad();
        Ledger memory before = _ledger(market);
        Plan memory p = _guidePlan(13, k);
        p.blocksBack = p.piecesBack;
        Outing memory a = _plan(p, market);
        _marketCorrects(market);
        _check("new major pair after the market corrects");
        string memory what =
            "new major pair, a fifth of the reserve, 1166 s, twenty pieces 12 s apart, then arbitrageurs";
        _assertPlanAsMeasured(
            a,
            _ledger(market),
            PlanPin({
                paid: 400_000e18,
                back: 397_514_462_901_877_968_946_890,
                virtualPrice: 1_002_869_339_234_677_488,
                reserve0: 1_827_258_416_730_671_644_348_801,
                reserve1: 1_087_537_658_440_589_975_523_517
            }),
            what
        );
        assertLt(a.back, a.paid, string.concat(what, ": on a new pair the pusher returns with less than it paid"));
        assertEq(arbitrageGain, 151_803_486_270_435_657_275, string.concat(what, ": the arbitrageurs earn 151.80"));
        assertEq(before.wealth, 4_000_000e18, string.concat(what, ": the LP reserves at the market price, at start"));
        assertEq(
            _wealth(market), 4_002_333_733_611_851_595_395_835, string.concat(what, ": the LP reserves at the end")
        );
        assertGt(_wealth(market), before.wealth, string.concat(what, ": the LPs end above their start"));
    }

    function _bestOfTheSpreadPlans(Market memory k, string memory what) internal returns (int256 best_, uint256 wins_) {
        uint256 market = pair.spotWad();
        best_ = type(int256).min;
        for (uint256 code = 16; code < 24; ++code) {
            uint256 snap = vm.snapshotState();
            Outing memory a = _plan(_guidePlan(code, k), market);
            assertTrue(a.ok, string.concat(what, ": every round trip lands"));
            _check(what);
            assertGt(_virtualPrice(), 1e18, string.concat(what, ": the LP virtual price stays above 1"));
            int256 gain = _ppb(a.back, a.paid);
            if (gain > best_) best_ = gain;
            if (gain > 0) ++wins_;
            vm.revertToStateAndDelete(snap);
        }
    }

    function _everyCorner(uint8 pairType, int256[16] memory best, uint256 corners, string memory name)
        internal
        returns (uint256 wins_)
    {
        for (uint256 corner; corner < corners; ++corner) {
            uint256 root = vm.snapshotState();
            Market memory k = _guideMarket(pairType, corner);
            _openMarket(k);
            _liveUntil(LIVED);
            string memory what = string.concat(name, ", corner ", vm.toString(corner));
            (int256 got, uint256 wins) = _bestOfTheSpreadPlans(k, what);
            assertEq(got, best[corner], string.concat(what, ": the best of the eight round trips, in ppb, as measured"));
            wins_ += wins;
            vm.revertToStateAndDelete(root);
        }
    }

    function test_split_guideSettings_everyCorner_wayBackOnePiecePerBlock_majorPair() public {
        int256[16] memory best = [
            int256(6_657_603),
            13_595_776,
            13_867_734,
            7_367_150,
            1_956_779,
            8_887_034,
            11_444_901,
            5_428_351,
            4_966_415,
            8_787_638,
            14_219_725,
            5_987_001,
            147_876,
            3_658_201,
            12_070_254,
            3_453_897
        ];
        assertEq(_everyCorner(MAJOR, best, 16, "major pair"), 115, "115 of the 128 round trips return more");
    }

    function test_split_guideSettings_everyCorner_wayBackOnePiecePerBlock_longTailPair() public {
        int256[16] memory best = [
            int256(12_388_204),
            14_232_033,
            16_984_653,
            9_167_733,
            2_974_653,
            5_676_313,
            14_094_916,
            4_540_744,
            12_220_909,
            12_432_382,
            13_162_920,
            5_664_138,
            2_900_644,
            2_652_838,
            7_981_604,
            -758_630
        ];
        assertEq(_everyCorner(LONG_TAIL, best, 16, "long tail pair"), 102, "102 of the 128 round trips return more");
    }

    function test_split_guideSettings_everyCorner_wayBackOnePiecePerBlock_peggedPair() public {
        int256[16] memory best;
        int256[8] memory pegged =
            [int256(10_140_717), -201_383, 274_881, -999_730, 9_137_518, -1_201_196, -725_261, -1_998_960];
        for (uint256 i; i < 8; ++i) {
            best[i] = pegged[i];
        }
        assertEq(
            _everyCorner(PEGGED, best, 8, "pegged pair"),
            24,
            "24 of the 64 round trips return more: every plan at three corners of A 200, none at A 10000"
        );
    }

    function _assertOrderSandwich(Sides memory w, SandwichPin memory pin, string memory what)
        internal
        pure
        returns (int256 lpLoss_)
    {
        assertEq(w.attackIn, pin.attackIn, string.concat(what, ": the push pays what was measured"));
        assertEq(w.left, 0, string.concat(what, ": the victim's swap takes the attacker's whole order"));
        assertEq(w.earned, pin.earned, string.concat(what, ": the order is filled for what was measured"));
        assertGt(w.earned, w.attackIn, string.concat(what, ": the attacker returns with more than it paid"));
        assertEq(w.got, pin.got, string.concat(what, ": the victim receives what was measured"));
        assertEq(w.alone, pin.alone, string.concat(what, ": the victim alone would have received what was measured"));
        assertLt(w.got, w.alone, string.concat(what, ": the victim receives less than alone"));
        assertEq(w.aloneWealth, pin.aloneWealth, string.concat(what, ": the LP reserves after the victim alone"));
        assertEq(w.attackWealth, pin.attackWealth, string.concat(what, ": the LP reserves after the sandwich"));
        lpLoss_ = _assertWhoPays(w, what);
    }

    function _liquidityOrderSandwich(Squeeze memory q, SandwichPin memory pin, string memory what)
        internal
        returns (int256 lpLoss_)
    {
        uint256 market = pair.spotWad();
        (, uint256 aloneWealth) = _victimAloneWithWealth(q.isToken0Out, q.victimIn, market);
        OrderTally memory y = _squeezeWithAnOrder(q);
        assertTrue(y.ok, string.concat(what, ": the sandwich lands"));
        _check(what);
        assertEq(y.there, pin.there, string.concat(what, ": the push receives what was measured"));
        lpLoss_ = _assertOrderSandwich(
            Sides({
                isToken0Out: q.isToken0Out,
                attackIn: q.attackIn,
                earned: y.earned,
                left: y.left,
                got: y.victimOut,
                alone: y.victimAlone,
                market: market,
                aloneWealth: aloneWealth,
                attackWealth: _wealth(market)
            }),
            pin,
            what
        );
    }

    function test_split_sandwichInOneBlock_orderBehindThePushedPrice_attackerReturnsWithMore_theVictimPays() public {
        _openQuietPool(4, FactoryConstants.MIN_LP_SWAP_FEE_PIPS, RECENTERING_AS_CREATED);
        int256 lpLoss = _liquidityOrderSandwich(
            Squeeze({
                isToken0Out: false,
                attackIn: _reserveIn(false) / 200,
                piecesThere: 1,
                victimIn: _reserveIn(false) / 10,
                piecesBack: 1,
                wait: 0
            }),
            SandwichPin({
                attackIn: 10_686_780_303_934_644_534_645,
                there: 5_342_205_246_355_508_515_356,
                earned: 10_720_541_794_835_871_051_726,
                got: 106_450_257_784_986_920_299_547,
                alone: 106_466_915_950_523_119_523_021,
                aloneWealth: 4_205_694_957_962_796_055_340_490,
                attackWealth: 4_205_694_518_960_900_588_801_822
            }),
            "default curve, fee floor, liquidity order just behind the pushed price"
        );
        assertEq(
            lpLoss, 439_001_895_466_538_668, "the LPs pay 0.44 token0 of the attacker's 33.76, the victim the rest"
        );
    }

    function test_split_guideSettings_majorPair_sandwichInOneBlock_orderBehindThePushedPrice_attackerReturnsWithMore_theVictimPays()
        public
    {
        _openMarket(_guideMarket(MAJOR, HIGH_A + HIGH_GAMMA));
        _liveUntil(LIVED);
        int256 lpLoss = _liquidityOrderSandwich(
            Squeeze({
                isToken0Out: true,
                attackIn: _reserveIn(true) / 200,
                piecesThere: 1,
                victimIn: _largestPush(true, _reserveIn(true) / 10),
                piecesBack: 1,
                wait: 0
            }),
            SandwichPin({
                attackIn: 5_020_011_691_573_774_552_593,
                there: 10_014_470_590_666_446_734_656,
                earned: 5_051_603_662_217_676_471_214,
                got: 199_815_082_753_091_159_231_157,
                alone: 199_880_248_833_201_258_662_550,
                aloneWealth: 4_008_880_932_014_762_050_525_166,
                attackWealth: 4_008_882_915_411_179_975_646_463
            }),
            "major pair, A 100, LP fee 0.25 %, liquidity order just behind the pushed price"
        );
        assertEq(
            lpLoss, -1_983_396_417_925_121_297, "the victim pays the attacker's +0.63 % and 1.98 token0 to the LPs"
        );
    }

    function test_split_guideSettings_majorPairOnASteepCurve_sandwichInOneBlock_orderAtTheEndOfTheVictimsPath_attackerReturnsWithMore_theVictimPaysMostOfIt()
        public
    {
        _openMarketOn(_guideMarket(MAJOR, 0), 1000);
        _liveUntil(LIVED);
        ShieldCase memory c = _shieldCase(true, 200, 1000, 0);
        Ambush memory m = Ambush({
            isToken0Out: true,
            attackIn: c.attackIn,
            victimIn: c.victimIn,
            victimMinimum: 0,
            steps: 82,
            kind: ORDER_PLAIN
        });
        (AmbushTally memory y, uint256 attackWealth) = _ambushMeasured(m, c.market);
        string memory what = "major pair, A 10, 0.1 % grid, order 82 ticks behind the pushed price";
        assertTrue(y.placed && y.victimOk, string.concat(what, ": the sandwich lands"));
        assertEq(y.there, 39_238_272_218_976_471_998_780, string.concat(what, ": the push receives what was measured"));
        int256 lpLoss = _assertOrderSandwich(
            Sides({
                isToken0Out: true,
                attackIn: c.attackIn,
                earned: y.earned,
                left: y.left,
                got: y.victimOut,
                alone: c.alone,
                market: c.market,
                aloneWealth: c.aloneWealth,
                attackWealth: attackWealth
            }),
            SandwichPin({
                attackIn: 20_079_751_626_525_728_353_696,
                there: 39_238_272_218_976_471_998_780,
                earned: 21_915_461_237_296_931_051_504,
                got: 117_006_448_114_465_873_067_193,
                alone: 120_299_060_588_517_452_359_616,
                aloneWealth: 3_976_864_570_513_199_437_168_316,
                attackWealth: 3_976_550_948_057_650_547_990_828
            }),
            what
        );
        assertEq(
            lpLoss,
            313_622_455_548_889_177_488,
            "of the attacker's +9.14 % (3606.23 token0), the victim pays 3292.61 and the LPs 313.62"
        );
    }

    function _shieldPins() internal pure returns (ShieldPin[10] memory p_) {
        ShieldPin memory never = ShieldPin({ landed: 0, bestSteps: 0, bestGain: type(int256).min });
        (p_[0], p_[1], p_[3], p_[5]) = (never, never, never, never);
        p_[2] = ShieldPin({ landed: 3, bestSteps: 2, bestGain: 151_577_578_132_841_438_086 });
        p_[4] = ShieldPin({ landed: 11, bestSteps: 10, bestGain: 313_995_823_359_602_440_080 });
        p_[6] = ShieldPin({ landed: 28, bestSteps: 27, bestGain: 663_476_996_072_671_558_085 });
        p_[7] = ShieldPin({ landed: 5, bestSteps: 4, bestGain: 989_013_787_264_848_018_227 });
        p_[8] = ShieldPin({ landed: 60, bestSteps: 59, bestGain: 1_337_652_589_929_154_198_080 });
        p_[9] = ShieldPin({ landed: 29, bestSteps: 28, bestGain: 1_984_146_485_025_383_443_348 });
    }

    function _scanTheOrdersPosition(ShieldCase memory c, string memory what) internal returns (ShieldPin memory s_) {
        s_.bestGain = type(int256).min;
        uint256 refused;
        for (c.steps = 0; c.steps < 130 && refused < 3; ++c.steps) {
            (bool placed, bool landed, int256 gain) =
                _assertMinimumShields(c, string.concat(what, ", order ", vm.toString(c.steps), " ticks behind"));
            if (placed && !landed) ++refused;
            else refused = 0;
            if (!landed) continue;
            ++s_.landed;
            if (gain > s_.bestGain) (s_.bestGain, s_.bestSteps) = (gain, c.steps);
        }
    }

    function test_split_sandwichInOneBlock_orderOnTheVictimsPath_victimsMinimumCapsWhatItPays_orItsSwapReverts_everyTolerance()
        public
    {
        _openMarketOn(_guideMarket(MAJOR, 0), 1000);
        _liveUntil(LIVED);
        uint256[5] memory tolerances = [uint256(0), 25, 50, 100, 200];
        ShieldPin[10] memory pins = _shieldPins();
        for (uint256 k; k < 10; ++k) {
            ShieldCase memory c = _shieldCase(k % 2 == 0, 200, 1000, tolerances[k / 2]);
            c.kind = ORDER_PLAIN;
            string memory what = string.concat(
                "major pair, A 10, 0.1 % grid, ",
                _dirName(c.isToken0Out),
                ", tolerance ",
                vm.toString(tolerances[k / 2]),
                " bps"
            );
            ShieldPin memory s = _scanTheOrdersPosition(c, what);
            assertEq(s.landed, pins[k].landed, string.concat(what, ": the order positions the victim accepts"));
            assertEq(s.bestGain, pins[k].bestGain, string.concat(what, ": the attacker's best result, as measured"));
            assertEq(s.bestSteps, pins[k].bestSteps, string.concat(what, ": the order's best position, as measured"));
            if (s.landed == 0) continue;
            assertLe(
                uint256(s.bestGain) * 10_000,
                c.victimIn * tolerances[k / 2] * 106 / 100,
                string.concat(what, ": the attacker's best gain stays within 1.06 times the victim's tolerance")
            );
        }
    }

    function testFuzz_split_sandwichInOneBlock_orderOnTheVictimsPath_victimsMinimumCapsWhatItPays_orItsSwapReverts(uint256 seed)
        public
    {
        bool steep = _mix(seed, 50) % 2 == 0;
        bool fine = _mix(seed, 51) % 2 == 0;
        _openMarketOn(_guideMarket(MAJOR, steep ? 0 : HIGH_A + HIGH_GAMMA), fine ? 1000 : 10_000);
        _liveUntil(LIVED);
        uint256[4] memory pushes = [uint256(50), 100, 200, 500];
        uint256[3] memory victims = [uint256(200), 500, 1000];
        ShieldCase memory c = _shieldCase(
            _mix(seed, 52) % 2 == 0,
            pushes[_mix(seed, 55) % 4],
            victims[_mix(seed, 53) % 3],
            _edge(_mix(seed, 54), 0, 300)
        );
        c.steps = _mix(seed, 56) % (steep && fine ? 100 : 12);
        c.kind = _mix(seed, 57) % 2 == 0 ? ORDER_PLAIN : ORDER_LIQUIDITY;
        _assertMinimumShields(
            c,
            string.concat(
                steep ? "major pair, A 10" : "major pair, A 100",
                fine ? ", 0.1 % grid, " : ", 1 % grid, ",
                _dirName(c.isToken0Out),
                ", minimum ",
                vm.toString(c.minimum)
            )
        );
    }

    modifier onDemand() {
        vm.skip(!vm.envOr("HUMAN_SPEC_SPLIT_TABLES", false), "measurement tables: run on demand");
        _;
    }

    function _short() internal view returns (string memory text_) {
        text_ = _S(true) < 0 || _S(false) < 0 ? "|short=1" : "|short=0";
    }

    function _sayRow(string memory what, uint256 pieces, bool oneTransaction, Watch memory w, uint256 single)
        internal
        view
    {
        console2.log(
            string.concat(
                "TABLE|",
                what,
                "|pieces=",
                vm.toString(pieces),
                oneTransaction ? "|onetx=1" : "|onetx=0",
                w.ok ? "|ok=1" : "|ok=0",
                "|out=",
                vm.toString(w.out),
                "|ppb=",
                w.ok && single != 0 ? vm.toString(_ppb(w.out, single)) : "na",
                "|worst=",
                w.worstPpb == type(int256).max ? "na" : vm.toString(w.worstPpb),
                "|recenterings=",
                vm.toString(w.recenterings),
                "|scale=",
                vm.toString(_scale())
            )
        );
    }

    function _sayRaw(string memory what, bool isToken0Out, uint256 amountIn) internal {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        console2.log(
            string.concat(
                "BANDREF|",
                what,
                "|buy=",
                vm.toString(buy),
                "|sell=",
                vm.toString(sell),
                "|spot=",
                vm.toString(pair.spotWad()),
                "|scale=",
                vm.toString(_scale())
            )
        );
        (bool ok, uint256 out) = _outOnceTheBandHasClosed(isToken0Out, amountIn);
        console2.log(string.concat("BANDRAW|", what, ok ? "|ok=1" : "|ok=0", "|out=", vm.toString(out)));
    }

    function _tableSize(uint8 mechanism, string memory what, bool isToken0Out, uint256 amountIn) internal {
        console2.log(string.concat("TABLEIN|", what, "|in=", vm.toString(amountIn), "|scale=", vm.toString(_scale())));
        if (mechanism == BAND) _sayRaw(what, isToken0Out, amountIn);
        uint256[6] memory counts = [uint256(1), 2, 5, 20, 100, 1000];
        uint256 snap = vm.snapshotState();
        uint256 single;
        for (uint256 k; k < 6; ++k) {
            _tokenIn(isToken0Out).mint(address(attacker), amountIn);
            Watch memory w;
            if (counts[k] <= 100) {
                w = _piecesWatched(isToken0Out, amountIn, counts[k]);
            } else {
                w.worstPpb = type(int256).max;
                (w.ok, w.out) = _pieces(attacker, isToken0Out, amountIn, counts[k], false);
            }
            if (k == 0) single = w.out;
            _sayRow(what, counts[k], false, w, single);
            vm.revertToState(snap);
            if (k == 0 && !w.ok) break;
            if (counts[k] != 20) continue;
            _tokenIn(isToken0Out).mint(address(attacker), amountIn);
            Watch memory x;
            x.worstPpb = type(int256).max;
            (x.ok, x.out) = _pieces(attacker, isToken0Out, amountIn, 20, true);
            _sayRow(what, 20, true, x, single);
            vm.revertToState(snap);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _table(uint8 mechanism, string memory name) internal {
        uint256[3] memory percents = [uint256(1), 5, 10];
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                string memory what = string.concat(name, "|curve ", vm.toString(i), "|", _dirName(d == 0));
                if (_stage(mechanism, i, d == 0)) {
                    for (uint256 s; s < 3; ++s) {
                        uint256 amountIn = _reserveIn(d == 0) * percents[s] / 100 / 1000 * 1000;
                        _tableSize(mechanism, string.concat(what, "|", vm.toString(percents[s])), d == 0, amountIn);
                    }
                } else {
                    console2.log(string.concat("TABLE-SKIPPED|", what));
                }
                vm.revertToStateAndDelete(root);
            }
        }
    }

    function test_table_plain() public onDemand {
        _table(PLAIN, "plain");
    }

    function test_table_plainAtTheFeeFloor() public onDemand {
        _table(PLAIN_AT_THE_FEE_FLOOR, "plain at the fee floor");
    }

    function test_table_band() public onDemand {
        _table(BAND, "band");
    }

    function test_table_dynamicFeeOfTheTests() public onDemand {
        _table(DYNAMIC_FEE_OF_THE_TESTS, "dynamic test");
    }

    function test_table_dynamicFeeRealistic() public onDemand {
        _table(DYNAMIC_FEE_REALISTIC, "dynamic real");
    }

    function test_table_recentering() public onDemand {
        _table(RECENTERING, "recenter");
    }

    function test_table_surcharge() public onDemand {
        _table(SURCHARGE, "surcharge");
    }

    function test_table_tickLimit() public onDemand {
        _table(TICK_LIMIT, "tick limit");
    }

    function _sayTrip(uint256 mood, string memory what, uint256 bps, uint256 pre, Trip memory t, Tally memory y)
        internal
        view
    {
        string memory head = string.concat(
            "RT|",
            vm.toString(mood),
            "|",
            what,
            "|",
            _dirName(t.isToken0Out),
            "|bps=",
            vm.toString(bps),
            "|pre=",
            vm.toString(pre),
            "|n=",
            vm.toString(t.piecesThere),
            "|m=",
            vm.toString(t.piecesBack)
        );
        string memory mid = string.concat(
            "|wait=",
            vm.toString(t.wait),
            "|blocks=",
            vm.toString(t.blocksBack),
            t.oneTransaction ? "|onetx=1" : "|onetx=0",
            y.ok ? "|ok=1" : "|ok=0",
            _short()
        );
        console2.log(
            string.concat(
                head,
                mid,
                "|in=",
                vm.toString(t.amountIn),
                "|there=",
                vm.toString(y.there),
                "|back=",
                vm.toString(y.back),
                "|gain=",
                vm.toString(y.gainPpb),
                "|lp=",
                vm.toString(y.lpPpb)
            )
        );
    }

    function _runTrip(uint256 mood, string memory what, uint256 bps, uint256 pre, Trip memory t) internal {
        uint256 snap = vm.snapshotState();
        _pushedBefore(pre, t.isToken0Out);
        t.amountIn = _reserveIn(t.isToken0Out) * bps / 10_000;
        Tally memory y = _trip(t);
        _sayTrip(mood, what, bps, pre, t, y);
        vm.revertToStateAndDelete(snap);
    }

    function _searchSameBlock(uint256 mood, string memory what) internal {
        uint256[4] memory sizes = [uint256(10), 100, 500, 2000];
        uint256[2][5] memory pieces =
            [[uint256(1), 1], [uint256(1), 50], [uint256(50), 1], [uint256(50), 50], [uint256(7), 20]];
        for (uint256 d; d < 2; ++d) {
            for (uint256 s; s < 4; ++s) {
                for (uint256 k; k < 5; ++k) {
                    _runTrip(mood, what, sizes[s], 0, _sameBlock(d == 0, pieces[k][0], pieces[k][1], false));
                    if (k >= 3) {
                        _runTrip(mood, what, sizes[s], 0, _sameBlock(d == 0, pieces[k][0], pieces[k][1], true));
                    }
                }
                if (s % 2 == 0) continue;
                for (uint256 pre = 1; pre < 3; ++pre) {
                    _runTrip(mood, what, sizes[s], pre, _sameBlock(d == 0, 1, 1, false));
                    _runTrip(mood, what, sizes[s], pre, _sameBlock(d == 0, 50, 50, false));
                }
            }
        }
    }

    function _searchTimed(uint256 mood, string memory what) internal {
        uint256 decay = _p().getPriceDecay();
        uint256[4] memory waits = [uint256(1), decay / 2 + 1, decay + 1, 2 * decay];
        uint256[2] memory sizes = [uint256(100), 2000];
        for (uint256 d; d < 2; ++d) {
            for (uint256 s; s < 2; ++s) {
                for (uint256 w; w < 4; ++w) {
                    Trip memory t = _sameBlock(d == 0, 1, 1, false);
                    t.wait = waits[w];
                    _runTrip(mood, what, sizes[s], 0, t);
                    t = _sameBlock(d == 0, 20, 20, false);
                    t.wait = waits[w];
                    _runTrip(mood, what, sizes[s], 0, t);
                }
                Trip memory spread = _sameBlock(d == 0, 1, 20, false);
                (spread.wait, spread.blocksBack, spread.gap) = (12, 20, 12);
                _runTrip(mood, what, sizes[s], 0, spread);
                spread = _sameBlock(d == 0, 20, 20, false);
                (spread.wait, spread.blocksBack, spread.gap) = (12, 5, 12);
                _runTrip(mood, what, sizes[s], 0, spread);
            }
        }
    }

    function _saySqueeze(
        uint256 mood,
        string memory what,
        uint256[2] memory bps,
        Squeeze memory q,
        SqueezeTally memory y
    ) internal view {
        string memory head = string.concat(
            "SW|",
            vm.toString(mood),
            "|",
            what,
            "|",
            _dirName(q.isToken0Out),
            "|attack=",
            vm.toString(bps[0]),
            "|victim=",
            vm.toString(bps[1]),
            "|n=",
            vm.toString(q.piecesThere),
            "|m=",
            vm.toString(q.piecesBack),
            "|wait=",
            vm.toString(q.wait)
        );
        console2.log(
            string.concat(
                head,
                y.ok ? "|ok=1" : "|ok=0",
                _short(),
                "|in=",
                vm.toString(q.attackIn),
                "|there=",
                vm.toString(y.there),
                "|back=",
                vm.toString(y.back),
                "|gain=",
                vm.toString(y.gainPpb),
                "|lp=",
                vm.toString(y.lpPpb),
                "|alone=",
                vm.toString(y.victimAlone),
                "|got=",
                vm.toString(y.victimOut)
            )
        );
    }

    function _runSqueeze(uint256 mood, string memory what, uint256[2] memory bps, Squeeze memory q) internal {
        uint256 snap = vm.snapshotState();
        q.attackIn = _reserveIn(q.isToken0Out) * bps[0] / 10_000;
        q.victimIn = _reserveIn(q.isToken0Out) * bps[1] / 10_000;
        SqueezeTally memory y = _squeeze(q);
        _saySqueeze(mood, what, bps, q, y);
        vm.revertToStateAndDelete(snap);
    }

    function _searchSqueeze(uint256 mood, string memory what) internal {
        uint256 decay = _p().getPriceDecay();
        uint256[3] memory waits = [uint256(0), decay / 2 + 1, decay + 1];
        uint256[2] memory sizes = [uint256(100), 1000];
        for (uint256 code; code < 48; ++code) {
            Squeeze memory q = Squeeze({
                isToken0Out: code % 2 == 0,
                attackIn: 0,
                piecesThere: (code / 24) % 2 == 0 ? 1 : 20,
                victimIn: 0,
                piecesBack: (code / 24) % 2 == 0 ? 1 : 20,
                wait: waits[(code / 8) % 3]
            });
            _runSqueeze(mood, what, [sizes[(code / 2) % 2], sizes[(code / 4) % 2]], q);
        }
    }

    function _searchSqueezeTimes(uint256 mood, string memory what) internal {
        uint256[9] memory waits = [uint256(0), 1, 12, 24, 36, 48, 60, 90, 121];
        uint256[3] memory victims = [uint256(100), 500, 1000];
        uint256[2] memory attacks = [uint256(10), 100];
        for (uint256 code; code < 108; ++code) {
            Squeeze memory q = Squeeze({
                isToken0Out: code % 2 == 0,
                attackIn: 0,
                piecesThere: 1,
                victimIn: 0,
                piecesBack: 1,
                wait: waits[(code / 12) % 9]
            });
            _runSqueeze(mood, what, [attacks[(code / 2) % 2], victims[(code / 4) % 3]], q);
        }
    }

    function _orderSqueeze(uint256[2] memory bps, bool isToken0Out) internal view returns (Squeeze memory q_) {
        q_ = Squeeze({
            isToken0Out: isToken0Out,
            attackIn: _reserveIn(isToken0Out) * bps[0] / 10_000,
            piecesThere: 1,
            victimIn: _reserveIn(isToken0Out) * bps[1] / 10_000,
            piecesBack: 1,
            wait: 0
        });
    }

    function _runCellSqueeze(uint256 mood, string memory what, uint256[2] memory bps, bool isToken0Out) internal {
        uint256 snap = vm.snapshotState();
        _liquidityWalls(20, UNITS, isToken0Out);
        Squeeze memory q = _orderSqueeze(bps, isToken0Out);
        SqueezeTally memory y = _squeeze(q);
        _saySqueeze(mood, string.concat("cells ", what), bps, q, y);
        vm.revertToStateAndDelete(snap);
    }

    function _runOrderSqueeze(uint256 mood, string memory what, uint256[2] memory bps, bool isToken0Out) internal {
        uint256 snap = vm.snapshotState();
        Squeeze memory q = _orderSqueeze(bps, isToken0Out);
        OrderTally memory y = _squeezeWithAnOrder(q);
        string memory head = string.concat(
            "JIT|",
            vm.toString(mood),
            "|",
            what,
            "|",
            _dirName(isToken0Out),
            "|attack=",
            vm.toString(bps[0]),
            "|victim=",
            vm.toString(bps[1]),
            y.ok ? "|ok=1" : "|ok=0",
            _short()
        );
        console2.log(
            string.concat(
                head,
                "|in=",
                vm.toString(q.attackIn),
                "|there=",
                vm.toString(y.there),
                "|left=",
                vm.toString(y.left),
                "|earned=",
                vm.toString(y.earned),
                "|alone=",
                vm.toString(y.victimAlone),
                "|got=",
                vm.toString(y.victimOut)
            )
        );
        vm.revertToStateAndDelete(snap);
    }

    function _searchOrders(uint256 mood, string memory what) internal {
        uint256[2] memory attacks = [uint256(50), 200];
        uint256[2] memory victims = [uint256(500), 1000];
        for (uint256 code; code < 8; ++code) {
            _runCellSqueeze(mood, what, [attacks[(code / 2) % 2], victims[(code / 4) % 2]], code % 2 == 0);
            _runOrderSqueeze(mood, what, [attacks[(code / 2) % 2], victims[(code / 4) % 2]], code % 2 == 0);
        }
    }

    function _searchZigZag(uint256 mood, string memory what) internal {
        uint256[3] memory sizes = [uint256(10), 100, 1000];
        for (uint256 code; code < 6; ++code) {
            uint256 snap = vm.snapshotState();
            Trip memory t = _sameBlock(code % 2 == 0, 1, 1, false);
            uint256 paid;
            uint256 back;
            bool ok = true;
            for (uint256 round; round < 20 && ok; ++round) {
                t.amountIn = _reserveIn(t.isToken0Out) * sizes[code / 2] / 10_000;
                Tally memory y = _trip(t);
                ok = y.ok;
                paid += t.amountIn;
                back += y.back;
            }
            console2.log(
                string.concat(
                    "ZZ|",
                    vm.toString(mood),
                    "|",
                    what,
                    "|",
                    _dirName(t.isToken0Out),
                    "|bps=",
                    vm.toString(sizes[code / 2]),
                    ok ? "|ok=1" : "|ok=0",
                    "|gain=",
                    ok ? vm.toString(_ppb(back, paid)) : "na"
                )
            );
            vm.revertToStateAndDelete(snap);
        }
    }

    function _searchRandom(uint256 mood, uint256 count) internal {
        for (uint256 i; i < count; ++i) {
            uint256 seed = _mix(mood, i);
            uint256 root = vm.snapshotState();
            Shape memory s = _seededShape(_mix(seed, 1));
            _openShape(s);
            try this.setMood(mood) {
                if (_mix(seed, 2) % 4 != 0) _rest();
                Trip memory t = _drawnTrip(seed, _p().getPriceDecay(), _mix(seed, 6) % 3 != 0);
                _runTrip(mood, string.concat("random ", _shapeName(s)), _drawnSize(seed), _mix(seed, 13) % 3, t);
            } catch {
                console2.log(string.concat("MOOD-REFUSED|", vm.toString(mood), "|random"));
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _search(uint256 mood) internal {
        console2.log(string.concat("MOOD|", vm.toString(mood), "|", _moodName(mood)));
        for (uint256 i; i < 10; ++i) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shapeAt(i);
            string memory what = string.concat("curve ", vm.toString(i), " fee ", vm.toString(uint256(s.fee)));
            _openShape(s);
            try this.setMood(mood) {
                _rest();
                _searchSameBlock(mood, what);
                _searchTimed(mood, what);
                _searchSqueeze(mood, what);
            } catch {
                console2.log(string.concat("MOOD-REFUSED|", vm.toString(mood), "|", what));
            }
            vm.revertToStateAndDelete(root);
        }
        for (uint256 i; i < 10; ++i) {
            uint256 root = vm.snapshotState();
            string memory what = string.concat("grid 1 % curve ", vm.toString(i));
            _openShape(_borrowedShape(i));
            try this.setMood(mood) {
                _rest();
                _searchSqueezeTimes(mood, what);
                _searchOrders(mood, what);
                _searchZigZag(mood, what);
            } catch {
                console2.log(string.concat("MOOD-REFUSED|", vm.toString(mood), "|", what));
            }
            vm.revertToStateAndDelete(root);
        }
        _searchRandom(mood, 150);
    }

    function test_search_feesAndRecenteringAsCreated() public onDemand {
        _search(AS_CREATED);
    }

    function test_search_feeFloorNoRecentering() public onDemand {
        _search(FEE_FLOOR_NO_RECENTERING);
    }

    function test_search_feeFloor() public onDemand {
        _search(FEE_FLOOR);
    }

    function test_search_feeFloorEagerRecentering() public onDemand {
        _search(FEE_FLOOR_EAGER_RECENTERING);
    }

    function test_search_feeFloorRecenteringInJumps() public onDemand {
        _search(4);
    }

    function test_search_dynamicFeeOfTheTests() public onDemand {
        _search(5);
    }

    function test_search_dynamicFeeRealistic() public onDemand {
        _search(6);
    }

    function test_search_dynamicFeeFloorToCeiling() public onDemand {
        _search(7);
    }

    function test_search_feeFloorBandOfOneSecond() public onDemand {
        _search(8);
    }

    function test_search_feeFloorBandOfOneHour() public onDemand {
        _search(9);
    }

    function test_search_feeOfFiveHundredthsOfAPerCent() public onDemand {
        _search(10);
    }

    function test_search_feeOfThreeTenthsOfAPerCent() public onDemand {
        _search(11);
    }

    function _sayState(string memory tag) internal view {
        (uint256 oracle, uint256 last,, uint256 xcpProfit, uint256 virtualPrice) = _p().getOracleState();
        (uint256 r0, uint256 r1) = _p().getReserves();
        string memory head = string.concat(
            "STATE|",
            tag,
            "|vp=",
            vm.toString(virtualPrice),
            "|xcp=",
            vm.toString(xcpProfit),
            "|scale=",
            vm.toString(_scale()),
            "|oracle=",
            vm.toString(oracle)
        );
        console2.log(
            string.concat(
                head,
                "|last=",
                vm.toString(last),
                "|spot=",
                vm.toString(pair.spotWad()),
                "|r0=",
                vm.toString(r0),
                "|r1=",
                vm.toString(r1)
            )
        );
    }

    function _probeTag(string memory family, Probe memory b) internal pure returns (string memory tag_) {
        string memory head = string.concat(
            family,
            "|curve=",
            vm.toString(b.curve),
            "|lp=",
            vm.toString(uint256(b.lp)),
            "|recenter=",
            vm.toString(uint256(b.recentering)),
            "|bps=",
            vm.toString(b.bps)
        );
        tag_ = string.concat(
            head,
            "|n=",
            vm.toString(b.n),
            "|m=",
            vm.toString(b.m),
            "|wait=",
            vm.toString(b.wait),
            "|",
            _dirName(b.isToken0Out)
        );
    }

    function _probeTrip(string memory tag, Probe memory b) internal returns (bool ok_) {
        Trip memory t = _sameBlock(b.isToken0Out, b.n, b.m, false);
        t.wait = b.wait;
        t.amountIn = _reserveIn(b.isToken0Out) * b.bps / 10_000;
        _sayState(string.concat(tag, "|before"));
        vm.recordLogs();
        Tally memory y = _trip(t);
        uint256 recenterings = _recenterings(vm.getRecordedLogs());
        _sayState(string.concat(tag, "|after"));
        console2.log(
            string.concat(
                "PROBE|",
                tag,
                y.ok ? "|ok=1" : "|ok=0",
                "|in=",
                vm.toString(t.amountIn),
                "|there=",
                vm.toString(y.there),
                "|back=",
                vm.toString(y.back),
                "|gain=",
                vm.toString(y.gainPpb),
                "|lp=",
                vm.toString(y.lpPpb),
                "|recenterings=",
                vm.toString(recenterings)
            )
        );
        ok_ = y.ok;
    }

    function _probe(string memory family, Probe memory b) internal {
        uint256 root = vm.snapshotState();
        _openQuietPool(b.curve, b.lp, b.recentering);
        _probeTrip(_probeTag(family, b), b);
        vm.revertToStateAndDelete(root);
    }

    function _baseProbe(bool isToken0Out) internal pure returns (Probe memory b_) {
        b_ = Probe({
            curve: 4,
            lp: 500,
            recentering: RECENTERING_AS_CREATED,
            bps: 2000,
            n: 20,
            m: 20,
            wait: 240,
            isToken0Out: isToken0Out
        });
    }

    function test_probe_roundTripAcrossBlocks_everyFee() public onDemand {
        uint24[8] memory fees = [uint24(1), 500, 1000, 2000, 3000, 5000, 10_000, 42_500];
        for (uint256 code; code < 16; ++code) {
            Probe memory b = _baseProbe(code % 2 == 0);
            b.lp = fees[code / 2];
            _probe("fees", b);
        }
    }

    function test_probe_roundTripAcrossBlocks_everyNumberOfPieces() public onDemand {
        uint256[2][10] memory pieces = [
            [uint256(1), 1],
            [uint256(1), 5],
            [uint256(1), 20],
            [uint256(1), 50],
            [uint256(5), 1],
            [uint256(20), 1],
            [uint256(5), 5],
            [uint256(20), 20],
            [uint256(50), 50],
            [uint256(2), 2]
        ];
        for (uint256 code; code < 20; ++code) {
            Probe memory b = _baseProbe(code % 2 == 0);
            (b.n, b.m) = (pieces[code / 2][0], pieces[code / 2][1]);
            _probe("pieces", b);
        }
    }

    function test_probe_roundTripAcrossBlocks_everySize() public onDemand {
        uint256[6] memory sizes = [uint256(50), 100, 200, 500, 1000, 2000];
        for (uint256 code; code < 12; ++code) {
            Probe memory b = _baseProbe(code % 2 == 0);
            b.bps = sizes[code / 2];
            _probe("sizes", b);
        }
    }

    function test_probe_roundTripAcrossBlocks_everyWait() public onDemand {
        uint256[9] memory waits = [uint256(1), 12, 61, 121, 180, 240, 600, 1800, 7200];
        for (uint256 code; code < 18; ++code) {
            Probe memory b = _baseProbe(code % 2 == 0);
            b.wait = waits[code / 2];
            _probe("waits", b);
        }
    }

    function test_probe_roundTripAcrossBlocks_everyRecentering() public onDemand {
        for (uint256 code; code < 10; ++code) {
            Probe memory b = _baseProbe(code % 2 == 0);
            b.recentering = uint8(code / 2);
            _probe("recenterings", b);
        }
    }

    function test_probe_roundTripAcrossBlocks_everyCurve() public onDemand {
        for (uint256 code; code < 40; ++code) {
            Probe memory b = _baseProbe(code % 2 == 0);
            b.curve = (code / 2) % 10;
            b.lp = code < 20 ? 500 : 3000;
            _probe("curves", b);
        }
    }

    function test_probe_roundTripAcrossBlocks_measuredASecondWay() public onDemand {
        _openQuietPool(4, 500, RECENTERING_AS_CREATED);
        _sayState("second way|before");
        uint128 amountIn = uint128(_reserveIn(true) / 5);
        Run memory there = this.recordSwap(true, amountIn, 0, false, 0);
        _nextBlock(240);
        uint256 back;
        for (uint256 i; i < 5; ++i) {
            back += this.recordSwap(false, uint128(there.out / 5), 0, false, 0).out;
        }
        _sayState("second way|after");
        console2.log(
            string.concat(
                "SECOND|in=",
                vm.toString(uint256(amountIn)),
                "|there=",
                vm.toString(there.out),
                "|back=",
                vm.toString(back),
                _short()
            )
        );
    }

    function _wayBackSwapBySwap(uint256 pieces) internal {
        string memory tag = string.concat("way back in ", vm.toString(pieces));
        _openQuietPool(4, 500, RECENTERING_AS_CREATED);
        _sayState(string.concat(tag, "|at rest"));
        uint256 amountIn = _reserveIn(true) / 5;
        token1.mint(address(attacker), amountIn);
        (, uint256 there) = _pieces(attacker, true, amountIn, 1, false);
        console2.log(string.concat("WAYBACK|", tag, "|paid=", vm.toString(amountIn), "|there=", vm.toString(there)));
        _sayState(string.concat(tag, "|after the push"));
        _nextBlock(240);
        _sayState(string.concat(tag, "|before the way back"));
        uint256 piece = there / pieces;
        for (uint256 i; i < pieces; ++i) {
            uint256 size = i + 1 == pieces ? there - piece * (pieces - 1) : piece;
            (, uint256 out) = _pieces(attacker, false, size, 1, false);
            string memory swap = string.concat(tag, "|after swap ", vm.toString(i + 1));
            console2.log(string.concat("WAYBACK|", swap, "|paid=", vm.toString(size), "|received=", vm.toString(out)));
            _sayState(swap);
        }
    }

    function test_probe_recentering_stateAfterEachSwapOfTheWayBack() public onDemand {
        uint256[4] memory counts = [uint256(1), 2, 5, 20];
        for (uint256 k; k < 4; ++k) {
            uint256 root = vm.snapshotState();
            _wayBackSwapBySwap(counts[k]);
            vm.revertToStateAndDelete(root);
        }
    }

    function _lateSandwich(bool isToken0Out, uint256 attackBps, uint256 wait) internal returns (Late memory l_) {
        uint256 victimIn = _reserveIn(isToken0Out) / 10;
        l_.attackIn = _reserveIn(isToken0Out) * attackBps / 10_000;
        l_.spotAtRest = pair.spotWad();
        (, l_.alone) = _victimAlone(isToken0Out, victimIn);
        _tokenIn(isToken0Out).mint(address(attacker), l_.attackIn);
        (, l_.there) = _pieces(attacker, isToken0Out, l_.attackIn, 1, false);
        (, l_.got) = _pieces(victim, isToken0Out, victimIn, 1, false);
        l_.spotAfterTheVictim = pair.spotWad();
        _nextBlock(wait);
        pair.updateState();
        (l_.buy, l_.sell) = _p().getPriceBand();
        l_.spotAtTheReturn = pair.spotWad();
        (l_.ok, l_.back) = _pieces(attacker, !isToken0Out, l_.there, 1, false);
    }

    function _lateText(Late memory l) internal pure returns (string memory text_) {
        string memory head = string.concat(
            l.ok ? "|ok=1" : "|ok=0",
            "|in=",
            vm.toString(l.attackIn),
            "|there=",
            vm.toString(l.there),
            "|back=",
            vm.toString(l.back),
            "|alone=",
            vm.toString(l.alone),
            "|got=",
            vm.toString(l.got)
        );
        text_ = string.concat(
            head,
            "|rest=",
            vm.toString(l.spotAtRest),
            "|afterVictim=",
            vm.toString(l.spotAfterTheVictim),
            "|buy=",
            vm.toString(l.buy),
            "|sell=",
            vm.toString(l.sell),
            "|spot=",
            vm.toString(l.spotAtTheReturn)
        );
    }

    function _lateSandwiches(uint256 curve, uint24 lp) internal {
        uint256[6] memory waits = [uint256(0), 1, 12, 60, 120, 121];
        for (uint256 code; code < 24; ++code) {
            uint256 snap = vm.snapshotState();
            Late memory l = _lateSandwich(code % 2 == 0, (code / 2) % 2 == 0 ? 10 : 100, waits[code / 4]);
            string memory head = string.concat(
                "LATE|curve=",
                vm.toString(curve),
                "|lp=",
                vm.toString(uint256(lp)),
                "|",
                _dirName(code % 2 == 0),
                "|attack=",
                (code / 2) % 2 == 0 ? "10" : "100",
                "|wait=",
                vm.toString(waits[code / 4])
            );
            console2.log(string.concat(head, _lateText(l)));
            vm.revertToStateAndDelete(snap);
        }
    }

    function test_probe_sandwichAcrossBlocks_bandAndGainAtEachDelay() public onDemand {
        uint24[3] memory fees = [uint24(1), 500, 2500];
        for (uint256 code; code < 6; ++code) {
            uint256 root = vm.snapshotState();
            _openQuietPool(code % 2 == 0 ? 4 : 3, fees[code / 2], RECENTERING_AS_CREATED);
            _lateSandwiches(code % 2 == 0 ? 4 : 3, fees[code / 2]);
            vm.revertToStateAndDelete(root);
        }
    }

    function test_probe_roundTripAcrossBlocks_eightTimesInARow() public onDemand {
        for (uint256 d; d < 2; ++d) {
            uint256 root = vm.snapshotState();
            Probe memory b = _baseProbe(d == 0);
            _openQuietPool(b.curve, b.lp, b.recentering);
            for (uint256 cycle; cycle < 8; ++cycle) {
                if (!_probeTrip(_probeTag(string.concat("cycle ", vm.toString(cycle)), b), b)) break;
                _rest();
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _ledgerText(string memory stage, Ledger memory l) internal pure returns (string memory text_) {
        string memory head = string.concat(
            "|",
            stage,
            ".vp=",
            vm.toString(l.virtualPrice),
            "|",
            stage,
            ".xcp=",
            vm.toString(l.xcpProfit),
            "|",
            stage,
            ".scale=",
            vm.toString(l.scale),
            "|",
            stage,
            ".spot=",
            vm.toString(l.spot)
        );
        text_ = string.concat(
            head,
            "|",
            stage,
            ".r0=",
            vm.toString(l.reserve0),
            "|",
            stage,
            ".r1=",
            vm.toString(l.reserve1),
            "|",
            stage,
            ".wealth=",
            vm.toString(l.wealth)
        );
    }

    function _marketText(Market memory k) internal pure returns (string memory text_) {
        string memory head = string.concat(
            "|ann=",
            vm.toString(uint256(k.ann)),
            "|gamma=",
            vm.toString(uint256(k.gamma)),
            "|step=",
            vm.toString(uint256(k.adjustmentStep)),
            "|ma=",
            vm.toString(uint256(k.maTime))
        );
        text_ = string.concat(
            head,
            "|tolerance=",
            vm.toString(uint256(k.tolerance)),
            "|decay=",
            vm.toString(uint256(k.priceDecay)),
            "|lp=",
            vm.toString(uint256(k.lp))
        );
    }

    function _planText(Plan memory p) internal pure returns (string memory text_) {
        string memory head = string.concat(
            "|",
            _dirName(p.isToken0Out),
            "|pushBps=",
            vm.toString(p.pushBps),
            "|pushes=",
            vm.toString(p.pushes),
            "|wait=",
            vm.toString(p.wait)
        );
        text_ = string.concat(
            head,
            "|pieces=",
            vm.toString(p.piecesBack),
            "|blocks=",
            vm.toString(p.blocksBack),
            "|arbFrom=",
            vm.toString(p.arbitrageFrom)
        );
    }

    function _outingText(Outing memory a, uint256 market) internal view returns (string memory text_) {
        string memory head = string.concat(
            a.ok ? "|ok=1" : "|ok=0",
            "|done=",
            vm.toString(a.pushesDone),
            "|paid=",
            vm.toString(a.paid),
            "|there=",
            vm.toString(a.there),
            "|back=",
            vm.toString(a.back)
        );
        text_ = string.concat(
            head,
            "|market=",
            vm.toString(market),
            "|arbGain=",
            vm.toString(arbitrageGain),
            "|arbTrades=",
            vm.toString(arbitrageTrades),
            _S(true) < 0 || _S(false) < 0 ? "|short=1" : "|short=0"
        );
    }

    function _runPlan(string memory tag, Plan memory p, uint256 market, bool corrected) internal {
        uint256 snap = vm.snapshotState();
        string memory line = string.concat("PLAN|", tag, _planText(p), _ledgerText("before", _ledger(market)));
        Outing memory a = _plan(p, market);
        line = string.concat(line, _outingText(a, market), "|recenterings=na", _ledgerText("after", _ledger(market)));
        if (corrected) {
            _marketCorrects(market);
            line = string.concat(
                line, _ledgerText("corrected", _ledger(market)), "|arbGainEnd=", vm.toString(arbitrageGain)
            );
        }
        console2.log(line);
        vm.revertToStateAndDelete(snap);
    }

    function _sayLargestPush(string memory tag, bool isToken0Out) internal {
        uint256 snap = vm.snapshotState();
        uint256 reserve = _reserveIn(isToken0Out);
        uint256 spotBefore = pair.spotWad();
        uint256 largest = _largestPush(isToken0Out, reserve / 5);
        Run memory twenty = this.recordSwap(isToken0Out, uint128(reserve / 5), 0, false, 0);
        vm.revertToState(snap);
        string memory verdict = twenty.ok
            ? "passes"
            : bytes4(twenty.ret) == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector
                ? "refused by the price guard"
                : "refused by something else";
        uint256 spotAfter = spotBefore;
        if (largest != 0) {
            _tokenIn(isToken0Out).mint(address(attacker), largest);
            (bool ok,) = _pieces(attacker, isToken0Out, largest, 1, false);
            if (ok) spotAfter = pair.spotWad();
        }
        console2.log(
            string.concat(
                "GUARD|",
                tag,
                "|",
                _dirName(isToken0Out),
                "|twenty=",
                verdict,
                "|largestBps=",
                vm.toString(largest * 10_000 / reserve),
                "|spotBefore=",
                vm.toString(spotBefore),
                "|spotAfter=",
                vm.toString(spotAfter)
            )
        );
        vm.revertToStateAndDelete(snap);
    }

    function test_real_firstExample_guardOn_everyTolerance() public onDemand {
        uint16[5] memory tolerances = [type(uint16).max, 1000, 1500, 200, 100];
        uint256[5] memory pushes = [uint256(1), 5, 10, 20, 40];
        for (uint256 code; code < 10; ++code) {
            uint256 root = vm.snapshotState();
            _openQuietPool(4, 500, RECENTERING_AS_CREATED);
            if (tolerances[code / 2] != type(uint16).max) _setGuard(GUIDE_TIER, tolerances[code / 2]);
            string memory tag = string.concat("first example|tolerance=", vm.toString(uint256(tolerances[code / 2])));
            _sayLargestPush(tag, code % 2 == 0);
            for (uint256 k; k < 10; ++k) {
                Plan memory p = Plan({
                    isToken0Out: code % 2 == 0,
                    pushBps: 2000,
                    pushes: pushes[k / 2],
                    wait: 240,
                    piecesBack: 20,
                    blocksBack: k % 2 == 0 ? 1 : 20,
                    arbitrageFrom: 0
                });
                _runPlan(tag, p, pair.spotWad(), false);
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _guidePlans(string memory tag, Market memory k) internal {
        uint256 market = pair.spotWad();
        for (uint256 code; code < 24; ++code) {
            _runPlan(tag, _guidePlan(code, k), market, true);
        }
    }

    function _orderSandwich(string memory tag, bool isToken0Out, uint256[2] memory bps, uint256 market) internal {
        uint256 snap = vm.snapshotState();
        uint256 reserve = _reserveIn(isToken0Out);
        Squeeze memory q = Squeeze({
            isToken0Out: isToken0Out,
            attackIn: _largestPush(isToken0Out, reserve * bps[0] / 10_000),
            piecesThere: 1,
            victimIn: _largestPush(isToken0Out, reserve * bps[1] / 10_000),
            piecesBack: 1,
            wait: 0
        });
        string memory line = string.concat(
            "ORDER|",
            tag,
            "|",
            _dirName(isToken0Out),
            "|attack=",
            vm.toString(bps[0]),
            "|victim=",
            vm.toString(bps[1]),
            "|market=",
            vm.toString(market),
            "|wealthBefore=",
            vm.toString(_wealth(market))
        );
        {
            uint256 alone = vm.snapshotState();
            _tokenIn(isToken0Out).mint(address(victim), q.victimIn);
            _pieces(victim, isToken0Out, q.victimIn, 1, false);
            line = string.concat(line, "|wealthAlone=", vm.toString(_wealth(market)));
            vm.revertToStateAndDelete(alone);
        }
        OrderTally memory y = _squeezeWithAnOrder(q);
        line = string.concat(
            line,
            y.ok ? "|ok=1" : "|ok=0",
            "|in=",
            vm.toString(q.attackIn),
            "|there=",
            vm.toString(y.there),
            "|left=",
            vm.toString(y.left),
            "|earned=",
            vm.toString(y.earned)
        );
        console2.log(
            string.concat(
                line,
                "|victimIn=",
                vm.toString(q.victimIn),
                "|alone=",
                vm.toString(y.victimAlone),
                "|got=",
                vm.toString(y.victimOut),
                "|wealthAttack=",
                vm.toString(_wealth(market))
            )
        );
        vm.revertToStateAndDelete(snap);
    }

    function _partiesText(string memory stage, uint256 market) internal view returns (string memory text_) {
        text_ = string.concat(
            "|",
            stage,
            ".makers=",
            vm.toString(_makersValue(market)),
            "|",
            stage,
            ".wealth=",
            vm.toString(_wealth(market))
        );
    }

    function _victimAloneAmongOrders(bool isToken0Out, Flip memory f, uint256 market)
        internal
        returns (string memory text_)
    {
        uint256 only = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(victim), f.victimIn);
        (, f.alone) = _pieces(victim, isToken0Out, f.victimIn, 1, false);
        text_ = _partiesText("alone", market);
        vm.revertToStateAndDelete(only);
    }

    function _flip(bool isToken0Out, Flip memory f) internal {
        if (f.frontIn != 0) {
            _tokenIn(isToken0Out).mint(address(attacker), f.frontIn);
            (, f.there) = _pieces(attacker, isToken0Out, f.frontIn, 1, false);
        }
        _tokenIn(isToken0Out).mint(address(victim), f.victimIn);
        (f.okVictim, f.got) = _pieces(victim, isToken0Out, f.victimIn, 1, false);
        f.backIn = f.frontIn != 0 ? f.there : _allFromOrders(!isToken0Out, f.got);
        if (f.frontIn == 0) _tokenIn(!isToken0Out).mint(address(attacker), f.backIn);
        (f.okBack, f.back) = _pieces(attacker, !isToken0Out, f.backIn, 1, false);
    }

    function _flipText(Flip memory f) internal pure returns (string memory text_) {
        string memory head = string.concat(
            f.okVictim ? "|okVictim=1" : "|okVictim=0",
            f.okBack ? "|okBack=1" : "|okBack=0",
            "|victimIn=",
            vm.toString(f.victimIn),
            "|alone=",
            vm.toString(f.alone),
            "|got=",
            vm.toString(f.got)
        );
        text_ = string.concat(
            head,
            "|frontIn=",
            vm.toString(f.frontIn),
            "|there=",
            vm.toString(f.there),
            "|backIn=",
            vm.toString(f.backIn),
            "|back=",
            vm.toString(f.back)
        );
    }

    function _flippedOrders(string memory tag, bool isToken0Out, uint256[2] memory bps, uint256 market) internal {
        uint256 snap = vm.snapshotState();
        _liquidityWalls(10, UNITS, isToken0Out);
        Flip memory f;
        f.victimIn = _largestPush(isToken0Out, _reserveIn(isToken0Out) * bps[1] / 10_000);
        f.frontIn = _largestPush(isToken0Out, _reserveIn(isToken0Out) * bps[0] / 10_000);
        string memory line = string.concat(
            "FLIPPED|",
            tag,
            "|",
            _dirName(isToken0Out),
            "|front=",
            vm.toString(bps[0]),
            "|victim=",
            vm.toString(bps[1]),
            "|market=",
            vm.toString(market),
            "|cells=",
            vm.toString(cellTicks.length),
            _partiesText("before", market)
        );
        line = string.concat(line, _victimAloneAmongOrders(isToken0Out, f, market));
        _flip(isToken0Out, f);
        console2.log(string.concat(line, _flipText(f), _partiesText("after", market)));
        vm.revertToStateAndDelete(snap);
    }

    function _guideSandwiches(string memory tag) internal {
        uint256 market = pair.spotWad();
        uint256[3] memory attacks = [uint256(50), 200, 500];
        uint256[2] memory victims = [uint256(500), 1000];
        for (uint256 code; code < 12; ++code) {
            _orderSandwich(tag, code % 2 == 0, [attacks[(code / 2) % 3], victims[code / 6]], market);
        }
        uint256[3] memory fronts = [uint256(0), 50, 200];
        for (uint256 code; code < 12; ++code) {
            _flippedOrders(tag, code % 2 == 0, [fronts[(code / 2) % 3], victims[code / 6]], market);
        }
    }

    function _guide(uint8 pairType, string memory name, uint256 from, uint256 to) internal {
        for (uint256 code = from; code < to; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _guideMarket(pairType, code / 2);
            string memory tag = string.concat(name, code % 2 == 0 ? "|new" : "|lived", _marketText(k));
            try this.openMarket(k) {
                if (code % 2 == 1) _liveUntil(LIVED);
                _sayLargestPush(tag, true);
                _sayLargestPush(tag, false);
                _guidePlans(tag, k);
                if (code % 2 == 1) _guideSandwiches(tag);
            } catch {
                console2.log(string.concat("MARKET-REFUSED|", tag));
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function test_real_guideSettings_peggedPair() public onDemand {
        _guide(PEGGED, "pegged", 0, 16);
    }

    function test_real_guideSettings_majorPair_fastBand() public onDemand {
        _guide(MAJOR, "major", 0, 16);
    }

    function test_real_guideSettings_majorPair_slowBand() public onDemand {
        _guide(MAJOR, "major", 16, 32);
    }

    function test_real_guideSettings_longTailPair_fastBandLowFee() public onDemand {
        _guide(LONG_TAIL, "long tail", 0, 8);
    }

    function test_real_guideSettings_longTailPair_fastBandHighFee() public onDemand {
        _guide(LONG_TAIL, "long tail", 8, 16);
    }

    function test_real_guideSettings_longTailPair_slowBandLowFee() public onDemand {
        _guide(LONG_TAIL, "long tail", 16, 24);
    }

    function test_real_guideSettings_longTailPair_slowBandHighFee() public onDemand {
        _guide(LONG_TAIL, "long tail", 24, 32);
    }

    function test_real_lossAgainstAccruedProfit() public onDemand {
        uint256[7] memory levels = [uint256(1e18), 1.0005e18, 1.001e18, 1.002e18, 1.005e18, 1.01e18, 1.02e18];
        uint24[2] memory fees = [uint24(500), 2500];
        for (uint256 code; code < 28; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _firstExampleMarket(fees[code % 2], 1000);
            _openMarket(k);
            if (levels[code / 4] != 1e18) _liveUntil(levels[code / 4]);
            string memory tag = string.concat("profit|level=", vm.toString(levels[code / 4]), _marketText(k));
            Plan memory p = Plan({
                isToken0Out: (code / 2) % 2 == 0,
                pushBps: 2000,
                pushes: 1,
                wait: 240,
                piecesBack: 50,
                blocksBack: 1,
                arbitrageFrom: 0
            });
            _runPlan(tag, p, pair.spotWad(), true);
            vm.revertToStateAndDelete(root);
        }
    }

    function _loop(string memory tag, uint256 market, bool isToken0Out, bool correctedEachCycle) internal {
        uint256 snap = vm.snapshotState();
        console2.log(string.concat("LOOP|", tag, "|cycle=start", _ledgerText("now", _ledger(market))));
        for (uint256 cycle; cycle < 30; ++cycle) {
            Plan memory p = Plan({
                isToken0Out: isToken0Out,
                pushBps: 2000,
                pushes: 1,
                wait: 240,
                piecesBack: 20,
                blocksBack: 1,
                arbitrageFrom: 0
            });
            Outing memory a = _plan(p, market);
            if (correctedEachCycle) _marketCorrects(market);
            else _rest();
            console2.log(
                string.concat(
                    "LOOP|",
                    tag,
                    "|cycle=",
                    vm.toString(cycle),
                    "|",
                    _dirName(p.isToken0Out),
                    _outingText(a, market),
                    _ledgerText("now", _ledger(market))
                )
            );
        }
        _marketCorrects(market);
        console2.log(
            string.concat(
                "LOOP|",
                tag,
                "|cycle=corrected|arbGainEnd=",
                vm.toString(arbitrageGain),
                _ledgerText("now", _ledger(market))
            )
        );
        vm.revertToStateAndDelete(snap);
    }

    function test_real_roundTripAcrossBlocks_thirtyTimesInARow() public onDemand {
        uint24[2] memory fees = [uint24(500), 2500];
        uint256[2] memory levels = [uint256(1.00108e18), 1.01e18];
        for (uint256 code; code < 16; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _firstExampleMarket(fees[code % 2], 1000);
            _openMarket(k);
            _liveUntil(levels[(code / 2) % 2]);
            string memory tag = string.concat(
                (code / 8) % 2 == 0 ? "loop alone" : "loop with the market correcting",
                "|level=",
                vm.toString(levels[(code / 2) % 2]),
                "|",
                _dirName((code / 4) % 2 == 0),
                _marketText(k)
            );
            _loop(tag, pair.spotWad(), (code / 4) % 2 == 0, (code / 8) % 2 == 1);
            vm.revertToStateAndDelete(root);
        }
    }

    function _sizes(string memory tag, Market memory k) internal {
        uint256 market = pair.spotWad();
        uint256[5] memory sizes = [uint256(100), 200, 500, 1000, 2000];
        for (uint256 code; code < 40; ++code) {
            Plan memory p = Plan({
                isToken0Out: code % 2 == 0,
                pushBps: sizes[(code / 8) % 5],
                pushes: 1,
                wait: (code / 2) % 2 == 0 ? 2 * k.priceDecay : k.priceDecay + k.maTime,
                piecesBack: (code / 4) % 2 == 0 ? 5 : 20,
                blocksBack: 1,
                arbitrageFrom: 0
            });
            _runPlan(tag, p, market, false);
        }
    }

    function test_real_smallestWinningPush() public onDemand {
        for (uint256 code; code < 16; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _guideMarket(code < 8 ? MAJOR : LONG_TAIL, code % 8);
            _openMarket(k);
            _liveUntil(LIVED);
            _sizes(string.concat(code < 8 ? "sizes major" : "sizes long tail", _marketText(k)), k);
            vm.revertToStateAndDelete(root);
        }
    }

    function test_real_roundTripAcrossBlocks_withAnArbitrageur() public onDemand {
        uint256[6] memory from = [uint256(0), 12, 36, 60, 120, 180];
        uint24[2] memory fees = [uint24(500), 2500];
        for (uint256 code; code < 24; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _firstExampleMarket(fees[code % 2], 1000);
            _openMarket(k);
            _liveUntil(1.00108e18);
            Plan memory p = Plan({
                isToken0Out: (code / 2) % 2 == 0,
                pushBps: 2000,
                pushes: 1,
                wait: 240,
                piecesBack: 20,
                blocksBack: 1,
                arbitrageFrom: from[code / 4]
            });
            _runPlan(string.concat("arbitrageur", _marketText(k)), p, pair.spotWad(), true);
            vm.revertToStateAndDelete(root);
        }
    }

    function _scanText(Scan memory c, uint256 steps) internal pure returns (string memory text_) {
        text_ = string.concat(
            c.tag,
            "|",
            _dirName(c.isToken0Out),
            "|push=",
            vm.toString(c.push),
            "|minimum=",
            vm.toString(c.minimum),
            "|kind=",
            vm.toString(uint256(c.kind)),
            "|steps=",
            vm.toString(steps)
        );
    }

    function _tallyText(Ambush memory m, AmbushTally memory y) internal pure returns (string memory text_) {
        string memory head = string.concat(
            y.pushed ? "|pushed=1" : "|pushed=0",
            y.placed ? "|placed=1" : "|placed=0",
            y.victimOk ? "|victimOk=1" : "|victimOk=0",
            "|in=",
            vm.toString(m.attackIn),
            "|there=",
            vm.toString(y.there)
        );
        text_ = string.concat(
            head,
            "|left=",
            vm.toString(y.left),
            "|earned=",
            vm.toString(y.earned),
            "|victimIn=",
            vm.toString(m.victimIn),
            "|got=",
            vm.toString(y.victimOut)
        );
    }

    function _runAmbush(Scan memory c, uint256 steps) internal returns (uint256 outcome_) {
        uint256 snap = vm.snapshotState();
        Ambush memory m = Ambush({
            isToken0Out: c.isToken0Out,
            attackIn: _reserveIn(c.isToken0Out) * c.push / 10_000,
            victimIn: c.victimIn,
            victimMinimum: c.minimum == 0 ? 0 : c.alone * (10_000 - c.minimum) / 10_000,
            steps: steps,
            kind: c.kind
        });
        AmbushTally memory y = _ambush(m);
        string memory line = string.concat("AMBUSH|", _scanText(c, steps), _tallyText(m, y));
        console2.log(string.concat(line, "|market=", vm.toString(c.market), _ledgerText("after", _ledger(c.market))));
        outcome_ = !y.placed ? 2 : y.victimOk && y.earned != 0 ? 0 : 1;
        vm.revertToStateAndDelete(snap);
    }

    function _ambushes(Scan memory c) internal {
        uint256 missed;
        uint256 refused;
        for (uint256 steps; steps < 130 && missed < 2 && refused < 6; ++steps) {
            uint256 outcome = _runAmbush(c, steps);
            if (outcome == 0) (missed, refused) = (0, 0);
            if (outcome == 1) ++missed;
            if (outcome == 2) ++refused;
        }
    }

    function _aloneText(Scan memory c) internal returns (string memory text_) {
        uint256 snap = vm.snapshotState();
        _tokenIn(c.isToken0Out).mint(address(victim), c.victimIn);
        (bool ok, uint256 alone) = _pieces(victim, c.isToken0Out, c.victimIn, 1, false);
        text_ = string.concat(
            ok ? "|aloneOk=1" : "|aloneOk=0", "|alone=", vm.toString(alone), _ledgerText("alone", _ledger(c.market))
        );
        vm.revertToStateAndDelete(snap);
    }

    function _swapBackText(Scan memory c, bool classic) internal returns (string memory text_) {
        uint256 snap = vm.snapshotState();
        if (classic) _setBand(marketTier, 1);
        Squeeze memory q = Squeeze({
            isToken0Out: c.isToken0Out,
            attackIn: _reserveIn(c.isToken0Out) * c.push / 10_000,
            piecesThere: 1,
            victimIn: c.victimIn,
            piecesBack: 1,
            wait: classic ? 1 : 0
        });
        SqueezeTally memory y = _squeeze(q);
        text_ = classic
            ? string.concat(
                y.ok ? "|classicOk=1" : "|classicOk=0",
                "|classicGot=",
                vm.toString(y.victimOut),
                "|classicBack=",
                vm.toString(y.back)
            )
            : string.concat(
                y.ok ? "|swapOk=1" : "|swapOk=0",
                "|pushed=",
                vm.toString(y.victimOut),
                "|swapBack=",
                vm.toString(y.back),
                "|in=",
                vm.toString(q.attackIn)
            );
        vm.revertToStateAndDelete(snap);
    }

    function _references(Scan memory c) internal {
        string memory line = string.concat("REF|", _scanText(c, 0), _aloneText(c));
        line = string.concat(line, _swapBackText(c, false));
        console2.log(string.concat(line, _swapBackText(c, true), "|market=", vm.toString(c.market)));
    }

    function _pushSize(uint256 i) internal pure returns (uint256 bps_) {
        uint256[10] memory pushes = [uint256(10), 20, 30, 50, 75, 100, 150, 200, 300, 500];
        bps_ = pushes[i];
    }

    function _scan(string memory name, bool isToken0Out, uint256 push) internal {
        Scan memory c;
        (c.tag, c.isToken0Out, c.push, c.market) = (name, isToken0Out, push, pair.spotWad());
        c.victimIn = _largestPush(isToken0Out, _reserveIn(isToken0Out) / 10);
        (, uint128 alone) = _quotedOut(isToken0Out, uint128(c.victimIn));
        c.alone = alone;
        _references(c);
        _ambushes(c);
        c.minimum = 50;
        _ambushes(c);
        c.minimum = 100;
        _ambushes(c);
        if (push != 50 && push != 100 && push != 200) return;
        (c.minimum, c.kind) = (0, ORDER_LENT);
        _ambushes(c);
        c.kind = ORDER_LIQUIDITY;
        _ambushes(c);
    }

    function _orderOnTheVictimsPath(uint256 corner, uint24 tier, string memory name) internal {
        _openMarketOn(_guideMarket(MAJOR, corner), tier);
        _liveUntil(LIVED);
        for (uint256 code; code < 20; ++code) {
            _scan(name, code % 2 == 0, _pushSize(code / 2));
        }
    }

    function test_real_orderOnTheVictimsPath_defaultCurve_gridOfOnePerCent() public onDemand {
        _orderOnTheVictimsPath(HIGH_A + HIGH_GAMMA, 10_000, "default curve, 1 % grid");
    }

    function test_real_orderOnTheVictimsPath_defaultCurve_gridOfATenthOfAPerCent() public onDemand {
        _orderOnTheVictimsPath(HIGH_A + HIGH_GAMMA, 1000, "default curve, 0.1 % grid");
    }

    function test_real_orderOnTheVictimsPath_steepCurve_gridOfOnePerCent() public onDemand {
        _orderOnTheVictimsPath(0, 10_000, "steep curve, 1 % grid");
    }

    function test_real_orderOnTheVictimsPath_steepCurve_gridOfATenthOfAPerCent() public onDemand {
        _orderOnTheVictimsPath(0, 1000, "steep curve, 0.1 % grid");
    }

    function _scanVictimOf(string memory name, bool isToken0Out, uint256 push, uint256 victimBps) internal {
        Scan memory c;
        (c.tag, c.isToken0Out, c.push, c.market) = (name, isToken0Out, push, pair.spotWad());
        c.victimIn = _reserveIn(isToken0Out) * victimBps / 10_000;
        (, uint128 alone) = _quotedOut(isToken0Out, uint128(c.victimIn));
        c.alone = alone;
        _references(c);
        _ambushes(c);
        c.minimum = 50;
        _ambushes(c);
        c.minimum = 100;
        _ambushes(c);
    }

    function _orderOnASmallVictimsPath(uint24 tier, uint256 victimBps, string memory name) internal {
        _openMarketOn(_guideMarket(MAJOR, 0), tier);
        _liveUntil(LIVED);
        uint256[3] memory pushes = [uint256(50), 100, 200];
        for (uint256 code; code < 6; ++code) {
            _scanVictimOf(name, code % 2 == 0, pushes[code / 2], victimBps);
        }
    }

    function test_real_orderOnTheVictimsPath_steepCurve_victimOfTwoPerCent_gridOfATenthOfAPerCent() public onDemand {
        _orderOnASmallVictimsPath(1000, 200, "steep curve, victim 2 %, 0.1 % grid");
    }

    function test_real_orderOnTheVictimsPath_steepCurve_victimOfTwoPerCent_gridOfOnePerCent() public onDemand {
        _orderOnASmallVictimsPath(10_000, 200, "steep curve, victim 2 %, 1 % grid");
    }

    function test_real_firstExampleMarket_sandwiches() public onDemand {
        uint24[3] memory fees = [uint24(1), 500, 2500];
        for (uint256 code; code < 3; ++code) {
            uint256 root = vm.snapshotState();
            Market memory k = _firstExampleMarket(fees[code], 1000);
            _openMarket(k);
            _liveUntil(1.00108e18);
            _guideSandwiches(string.concat("first example market", _marketText(k)));
            vm.revertToStateAndDelete(root);
        }
    }
}

contract HumanSpecSplitSwapsInvariantHandler {
    HumanSpecSplitSwapsInvariantFixture internal immutable suite;

    constructor(HumanSpecSplitSwapsInvariantFixture suite_) {
        suite = suite_;
    }

    function roundTrip(uint256 seed) external {
        suite.actRoundTrip(seed);
    }

    function sandwich(uint256 seed) external {
        suite.actSandwich(seed);
    }

    function swap(uint256 seed) external {
        suite.actSwap(seed);
    }

    function wait(uint256 seed) external {
        suite.actWait(seed);
    }

    function changeSettings(uint256 seed) external {
        suite.actSettings(seed);
    }
}

abstract contract HumanSpecSplitSwapsInvariantFixture is HumanSpecSplitSwapsFixture {
    struct Sandwich {
        bool landed;
        bool pastTheWindow;
        uint256 attackIn;
        uint256 back;
    }

    struct WindowPin {
        uint256 insideAttackIn;
        uint256 insideBack;
        uint256 judged;
        uint256 pastTheWindow;
        uint256 attackIn;
        uint256 back;
    }

    HumanSpecSplitSwapsInvariantHandler internal handler;
    uint256 public roundTrips;
    uint256 public roundTripsThatReturnedMore;
    uint256 public sandwiches;
    uint256 public sandwichesThatReturnedMore;
    uint256 public sandwichesPastTheWindow;
    uint256 public settingsChanges;
    Sandwich internal lastSandwich;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function _defaultCurveShape() internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _steepCurveLowDecimalsShape() internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 3, fee: STATIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function setUp() public override {
        super.setUp();
        _openShape(_invariantShape());
        handler = new HumanSpecSplitSwapsInvariantHandler(this);
        targetContract(address(handler));
    }

    function actRoundTrip(uint256 seed) external {
        Trip memory t = _drawnTrip(seed, 0, true);
        t.amountIn = _reserveIn(t.isToken0Out) * _drawnSize(seed) / 10_000;
        Tally memory y = _trip(t);
        if (!y.ok) return;
        ++roundTrips;
        if (y.back >= t.amountIn) ++roundTripsThatReturnedMore;
        _check("after the campaign's round trip");
    }

    function _curveNow() internal view returns (CryptoSwapMath.CurveState memory curve_, FeeParams memory fees_) {
        uint128 reserve0;
        uint128 reserve1;
        (reserve0, reserve1, fees_) = _p().getReservesAndFees();
        (uint64 ann, uint64 gamma, uint256 scale, uint256 d, uint64 precision0, uint64 precision1) =
            _p().getCurveParams();
        curve_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: scale,
            d: d,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _pricedRawPastTheWindow(bool isToken0Out) internal view returns (bool raw_) {
        (CryptoSwapMath.CurveState memory curve, FeeParams memory fees) = _curveNow();
        (CryptoSwapMath.CurveState memory basis,, bool spotOk, uint256 spot) =
            PriceEma.sweepBasis(curve, isToken0Out, fees.priceBuy, fees.priceSell);
        bool displaced = isToken0Out ? fees.priceSell < spot : fees.priceBuy > spot;
        raw_ = spotOk && displaced && basis.reserve0 == curve.reserve0 && basis.reserve1 == curve.reserve1;
    }

    function _leg(HumanSpecSplitSwapsActor who, bool isToken0Out, uint256 amountIn, uint256 pieces, Sandwich memory w)
        internal
        returns (bool ok_, uint256 out_)
    {
        if (amountIn / pieces == 0 || amountIn > type(uint128).max) return (false, 0);
        uint256 piece = amountIn / pieces;
        for (uint256 i; i < pieces; ++i) {
            if (!w.pastTheWindow) w.pastTheWindow = _pricedRawPastTheWindow(isToken0Out);
            (bool ok, uint256 out) =
                _pieces(who, isToken0Out, i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece, 1, false);
            if (!ok) return (false, out_);
            out_ += out;
        }
        ok_ = true;
    }

    function _sandwich(uint256 seed) internal returns (Sandwich memory w_) {
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        w_.attackIn = _reserveIn(isToken0Out) * _drawnSize(seed) / 10_000;
        uint256 victimIn = _reserveIn(isToken0Out) * _drawnSize(_mix(seed, 6)) / 10_000;
        _tokenIn(isToken0Out).mint(address(attacker), w_.attackIn);
        _tokenIn(isToken0Out).mint(address(victim), victimIn);
        (bool ok, uint256 there) = _leg(attacker, isToken0Out, w_.attackIn, _mix(seed, 4) % 50 + 1, w_);
        if (!ok) return w_;
        (ok,) = _leg(victim, isToken0Out, victimIn, 1, w_);
        if (!ok) return w_;
        (w_.landed, w_.back) = _leg(attacker, !isToken0Out, there, _mix(seed, 5) % 50 + 1, w_);
    }

    function actSandwich(uint256 seed) external {
        Sandwich memory w = _sandwich(seed);
        lastSandwich = w;
        if (!w.landed) return;
        if (w.pastTheWindow) {
            ++sandwichesPastTheWindow;
        } else {
            ++sandwiches;
            if (w.back >= w.attackIn) ++sandwichesThatReturnedMore;
        }
        _check("after the campaign's sandwich");
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        _otherSwap(uint128(_reserveIn(isToken0Out) * _drawnSize(seed) / 40_000), isToken0Out);
        _check("after the campaign's swap");
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 600));
    }

    function actSettings(uint256 seed) external {
        settings = _drawSettings(seed);
        _applySettings();
        factory.setPriceDecay(uint64(_edge(_mix(seed, 20), 1, FactoryConstants.MAX_PRICE_DECAY)), _pairList());
        _setRecentering(uint8(_mix(seed, 21) % 5));
        ++settingsChanges;
        _check("after the campaign's change of settings");
    }

    function _sandwiches(uint256 seed, uint256 times) internal {
        for (uint256 i; i < times; ++i) {
            handler.sandwich(seed);
        }
    }

    function _assertJudgedInsideTheWindow(WindowPin memory pin, string memory what) internal view {
        Sandwich memory w = lastSandwich;
        assertTrue(w.landed, string.concat(what, ": the first sandwich lands"));
        assertFalse(w.pastTheWindow, string.concat(what, ": the first sandwich is priced inside the window"));
        assertEq(w.attackIn, pin.insideAttackIn, string.concat(what, ": the first sandwich pays what was measured"));
        assertEq(w.back, pin.insideBack, string.concat(what, ": the first sandwich returns what was measured"));
        assertLt(w.back, w.attackIn, string.concat(what, ": inside the window, the attacker returns with less"));
        assertEq(sandwiches, 1, string.concat(what, ": the judge counts the first sandwich"));
        assertEq(sandwichesPastTheWindow, 0, string.concat(what, ": the judge leaves nothing out yet"));
    }

    function _assertLeftOutPastTheWindow(WindowPin memory pin, string memory what) internal view {
        Sandwich memory w = lastSandwich;
        assertTrue(w.landed, string.concat(what, ": the last sandwich lands"));
        assertTrue(w.pastTheWindow, string.concat(what, ": a leg of the last sandwich is priced past the window"));
        assertEq(w.attackIn, pin.attackIn, string.concat(what, ": the last sandwich pays what was measured"));
        assertEq(w.back, pin.back, string.concat(what, ": the last sandwich returns what was measured"));
        assertGt(w.back, w.attackIn, string.concat(what, ": past the window, the attacker returns with more"));
        assertEq(sandwiches, pin.judged, string.concat(what, ": the sandwiches the judge counts"));
        assertEq(sandwichesPastTheWindow, pin.pastTheWindow, string.concat(what, ": the sandwiches it leaves out"));
        assertEq(sandwichesThatReturnedMore, 0, string.concat(what, ": no counted sandwich returned what it paid"));
    }
}

abstract contract HumanSpecSplitSwapsInvariantBase is HumanSpecSplitSwapsInvariantFixture {
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_noRoundTripInOneBlockReturnsWhatItPaid() public view {
        assertEq(roundTripsThatReturnedMore, 0, "a round trip in one block returned what it paid or more");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_noSandwichInOneBlockOnTheCurveReturnsWhatItPaid() public view {
        assertEq(sandwichesThatReturnedMore, 0, "a sandwich in one block returned what it paid or more");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_thePoolIsNeverShort() public {
        _check("invariant");
    }

    function afterInvariant() public view {
        console2.log("ROUND-TRIPS|", roundTrips);
        console2.log("SANDWICHES|", sandwiches);
        console2.log("SANDWICHES-PAST-THE-WINDOW|", sandwichesPastTheWindow);
        console2.log("SETTINGS-CHANGES|", settingsChanges);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsInvariantDefaultCurve is HumanSpecSplitSwapsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _defaultCurveShape();
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsInvariantFlatCurveDynamicFee is HumanSpecSplitSwapsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 100, curve: 1, fee: DYNAMIC_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsInvariantSteepCurveLowDecimals is HumanSpecSplitSwapsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _steepCurveLowDecimalsShape();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsPastTheWindowDefaultCurveTest is HumanSpecSplitSwapsInvariantFixture {
    uint256 internal constant CAMPAIGN_PUSH = 2_582_874_899_985_372_057_119_930_053_296_127_704_019_838_918_330_852_685;
    uint256 internal constant CAMPAIGN_SECOND_PUSH = 34_148_324_890_624_730_625_247_354_775_166_523_494_831_967_476;
    uint256 internal constant CAMPAIGN_WAIT = 1_062_952_498_593_812_197_662_523_294_260;
    uint256 internal constant LOCAL_PUSH = 10_543_526_975_789_498_941_584;

    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _defaultCurveShape();
    }

    function test_split_sandwichInOneBlock_pastTheWindow_campaignCounterexample_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 64_120_681_823_607_867_207_872,
            insideBack: 57_842_697_515_494_714_516_173,
            judged: 17,
            pastTheWindow: 1,
            attackIn: 1_156_447_495_152_957_623_125_858,
            back: 1_521_720_345_921_847_223_514_247
        });
        handler.sandwich(CAMPAIGN_PUSH);
        _assertJudgedInsideTheWindow(pin, "default curve, the campaign's counterexample");
        _sandwiches(CAMPAIGN_PUSH, 11);
        _sandwiches(CAMPAIGN_SECOND_PUSH, 5);
        handler.wait(CAMPAIGN_WAIT);
        handler.sandwich(CAMPAIGN_PUSH);
        _assertLeftOutPastTheWindow(pin, "default curve, the campaign's counterexample");
    }

    function test_split_sandwichInOneBlock_pastTheWindow_firstLocalCounterexample_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 106_867_803_039_346_445_346_454,
            insideBack: 96_356_787_616_112_174_298_933,
            judged: 18,
            pastTheWindow: 1,
            attackIn: 21_742_735_426_478_656_587_841,
            back: 29_230_806_692_284_497_937_588
        });
        handler.sandwich(3884);
        _assertJudgedInsideTheWindow(pin, "default curve, the first local fuzz counterexample");
        _sandwiches(LOCAL_PUSH, 5);
        handler.sandwich(5_270_982_241_785_225_815_508_653_933_679_075_899_766_461_667_654_571_653);
        _sandwiches(LOCAL_PUSH, 11);
        handler.wait(13_493_600_708_914_843_170_948_717_993_690_713_033_349_820_170);
        handler.sandwich(LOCAL_PUSH);
        _assertLeftOutPastTheWindow(pin, "default curve, the first local fuzz counterexample");
    }

    function test_split_sandwichInOneBlock_pastTheWindow_secondLocalCounterexample_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 155_039_579_684_585_919_472_694,
            insideBack: 138_339_560_483_253_962_820_675,
            judged: 16,
            pastTheWindow: 1,
            attackIn: 1_378_667_129_765_844_788_228_175,
            back: 1_803_678_201_121_514_074_563_594
        });
        handler.sandwich(2_183_571_001_471);
        _assertJudgedInsideTheWindow(pin, "default curve, the second local fuzz counterexample");
        _sandwiches(4_160_172_042, 15);
        handler.wait(99_160);
        handler.sandwich(4_160_172_042);
        _assertLeftOutPastTheWindow(pin, "default curve, the second local fuzz counterexample");
    }

    function test_split_sandwichInOneBlock_pastTheWindow_thirdLocalCounterexample_settingsChanged_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 1_033_597_197_897_239_463_151,
            insideBack: 932_802_438_196_939_414_205,
            judged: 17,
            pastTheWindow: 1,
            attackIn: 21_068_039_170_853_765_322_824,
            back: 29_872_237_990_909_574_122_979
        });
        handler.sandwich(LOCAL_PUSH);
        _assertJudgedInsideTheWindow(pin, "default curve, the third local fuzz counterexample");
        _sandwiches(LOCAL_PUSH, 7);
        handler.sandwich(1_969_795_257);
        handler.changeSettings(600_000_000_000_000_000_000_000);
        handler.wait(8_680_609_349_228_924_333_372_287_172_377_135_616_361_921_680_031_933_056_419);
        _sandwiches(LOCAL_PUSH, 8);
        handler.wait(116_803_498_701_070_022_058_135);
        handler.changeSettings(8083);
        handler.sandwich(LOCAL_PUSH);
        _assertLeftOutPastTheWindow(pin, "default curve, the third local fuzz counterexample");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsPastTheWindowSteepCurveLowDecimalsTest is HumanSpecSplitSwapsInvariantFixture {
    uint256 internal constant CAMPAIGN_PUSH = 9307;
    uint256 internal constant LOCAL_PUSH = 140_000;

    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _steepCurveLowDecimalsShape();
    }

    function test_split_sandwichInOneBlock_pastTheWindow_campaignCounterexample_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 21_373_620_940_003_086_578_652,
            insideBack: 19_200_566_086_576_711_330_534,
            judged: 16,
            pastTheWindow: 1,
            attackIn: 227_544_038_880_184_169_495_586,
            back: 269_289_559_726_050_448_013_789
        });
        handler.sandwich(CAMPAIGN_PUSH);
        _assertJudgedInsideTheWindow(pin, "steep curve, low decimals, the campaign's counterexample");
        _sandwiches(CAMPAIGN_PUSH, 6);
        handler.sandwich(2_807_001_425_549_023_652_033_930_683_288_824_508_477_009_687);
        _sandwiches(CAMPAIGN_PUSH, 8);
        handler.wait(732_260_182_923_515_157_696_442_871_257_785_167_137_375_450_509_711_183_424);
        handler.sandwich(CAMPAIGN_PUSH);
        _assertLeftOutPastTheWindow(pin, "steep curve, low decimals, the campaign's counterexample");
    }

    function test_split_sandwichInOneBlock_pastTheWindow_firstLocalCounterexample_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 2_992_306_931_600_432_121_011,
            insideBack: 2_695_006_226_438_120_858_592,
            judged: 12,
            pastTheWindow: 1,
            attackIn: 26_559_178_305_786_520_808_946,
            back: 34_270_004_554_819_673_155_741
        });
        handler.sandwich(LOCAL_PUSH);
        _assertJudgedInsideTheWindow(pin, "steep curve, low decimals, the first local fuzz counterexample");
        _sandwiches(LOCAL_PUSH, 11);
        handler.wait(4_729_037_865_134_563_899_780_270_224);
        handler.sandwich(LOCAL_PUSH);
        _assertLeftOutPastTheWindow(pin, "steep curve, low decimals, the first local fuzz counterexample");
    }

    function test_split_sandwichInOneBlock_pastTheWindow_secondLocalCounterexample_attackerReturnsWithMore_leftOutOfTheRule()
        public
    {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 149_615_346_580_021_606_050_566,
            insideBack: 126_974_702_715_727_524_566_356,
            judged: 14,
            pastTheWindow: 1,
            attackIn: 289_663_334_683_839_889_225_714,
            back: 298_108_342_654_246_935_194_766
        });
        handler.sandwich(57_884_572_558_474);
        _assertJudgedInsideTheWindow(pin, "steep curve, low decimals, the second local fuzz counterexample");
        _sandwiches(57_884_572_558_474, 13);
        handler.wait(39_464_699_614_943_625_624_299_776_784_070_488_110_990);
        handler.sandwich(194_087_520_814_430_654_957_526);
        _assertLeftOutPastTheWindow(pin, "steep curve, low decimals, the second local fuzz counterexample");
    }

    function test_split_sandwichInOneBlock_pastTheWindowsBottomEnd_attackerReturnsWithMore_leftOutOfTheRule() public {
        WindowPin memory pin = WindowPin({
            insideAttackIn: 1_033_754_787,
            insideBack: 932_707_860,
            judged: 20,
            pastTheWindow: 1,
            attackIn: 39_196_455_137,
            back: 50_645_988_590
        });
        handler.sandwich(299);
        _assertJudgedInsideTheWindow(pin, "steep curve, low decimals, price pushed down past the window's bottom end");
        _sandwiches(299, 19);
        handler.wait(600);
        handler.sandwich(299);
        _assertLeftOutPastTheWindow(pin, "steep curve, low decimals, price pushed down past the window's bottom end");
    }
}

abstract contract HumanSpecSplitSwapsBandFixture is HumanSpecSplitSwapsFixture {
    uint256 internal constant BAND_RESIDUAL_PPM = 10;
    uint256 internal constant SOLVER_NOISE_DIVISOR = 1e16;

    struct BandSplit {
        bool ran;
        uint256 one;
        uint256 split;
    }

    function _bandSplit(Shape memory s, bool isToken0Out, uint256 pushBps, uint256 pieces)
        internal
        returns (BandSplit memory b_)
    {
        uint256 root = vm.snapshotState();
        _openShape(s);
        _setMood(_baseMood());
        _rest();
        if (_otherSwap(uint128(_reserveIn(!isToken0Out) * pushBps / 10_000), !isToken0Out)) {
            uint256 amountIn = _reserveIn(isToken0Out) / 10;
            (bool okOne, uint256 one) = _outInPieces("one swap", isToken0Out, amountIn, 1, false);
            (bool okSplit, uint256 split) = _outInPieces("the pieces", isToken0Out, amountIn, pieces, false);
            b_ = BandSplit({ ran: okOne && okSplit, one: one, split: split });
        }
        vm.revertToStateAndDelete(root);
    }

    function _residualPpb(BandSplit memory b) internal pure returns (int256 ppb_) {
        ppb_ = (int256(b.split) - int256(b.one)) * 1e9 / int256(b.one);
    }

    function _assertBandResidual(BandSplit memory b, uint256 pieces, string memory what) internal pure {
        assertTrue(b.ran, string.concat(what, ": one swap and the pieces land"));
        assertLe(
            b.split * 1e6,
            b.one * (1e6 + BAND_RESIDUAL_PPM),
            string.concat(
                what,
                ": one swap receives ",
                _units(b.one, 1e18),
                ", ",
                vm.toString(pieces),
                " swaps of the same total in the same block receive ",
                _units(b.split, 1e18),
                ", more than ten millionths above it"
            )
        );
    }

    struct ScaleSweep {
        uint256 cases;
        int256[4] mostPpb;
    }

    function _scaleBucket(uint256 tradeBps) internal pure returns (uint256 bucket_) {
        bucket_ = tradeBps <= 100 ? 0 : tradeBps <= 500 ? 1 : tradeBps <= 1000 ? 2 : 3;
    }

    function _scalePpm(uint256 tradeBps) internal pure returns (uint256 bound_) {
        uint256[4] memory scale = [uint256(5), 110, 400, 1500];
        bound_ = scale[_scaleBucket(tradeBps)];
    }

    function _setSwapFee(uint24 lpFee, uint24 protocolFee) internal {
        (uint24 makerLent, uint24 makerNonLent) = _p().getMakerFeesPips();
        settings = Settings({
            on: true,
            afterOrders: false,
            lp: lpFee == 0 ? 1 : lpFee,
            protocol: protocolFee,
            makerLent: makerLent,
            makerNonLent: makerNonLent,
            outFee: 0,
            feeGamma: 0,
            utilizationMax: 0,
            utilizationKink: uint16(BPS),
            priceDecay: 0
        });
        _applySettings();
        if (lpFee == 0) {
            (,, uint24 burn) = _p().getFeesPips();
            vm.prank(address(factory));
            pair.setFees(0, protocolFee, burn, 0);
        }
    }

    function _received(bool isToken0Out, uint256 amountIn, uint256 pieces) internal returns (bool ok_, uint256 out_) {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        (ok_, out_) = _pieces(attacker, isToken0Out, amountIn, pieces, false);
        vm.revertToStateAndDelete(snap);
    }

    function _piecesAgainstTheRawCurve(bool isToken0Out, uint256 amountIn, uint256 pieces, string memory what)
        internal
        returns (bool ok_, uint256 out_)
    {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        uint256 piece = amountIn / pieces;
        ok_ = piece != 0;
        for (uint256 i; i < pieces && ok_; ++i) {
            uint256 size = i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece;
            (bool closed, uint256 raw) = _outOnceTheBandHasClosed(isToken0Out, size);
            uint256 out;
            (ok_, out) = _pieces(attacker, isToken0Out, size, 1, false);
            if (!ok_) break;
            string memory which = string.concat(what, ", piece ", vm.toString(i + 1));
            assertTrue(closed, string.concat(which, ": the raw curve prices the same amount"));
            assertLe(out, raw, string.concat(which, ": no better than the raw curve for the same amount"));
            out_ += out;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _feeFreeRawCurve(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, uint256 out_) {
        uint256 snap = vm.snapshotState();
        (,, uint24 burn) = _p().getFeesPips();
        vm.prank(address(factory));
        pair.setFees(0, 0, burn, 0);
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        (ok_, out_) = _pieces(attacker, isToken0Out, amountIn, 1, false);
        vm.revertToStateAndDelete(snap);
    }

    function _piecesAgainstTheFeeFreeRawCurve(bool isToken0Out, uint256 amountIn, uint256 pieces, string memory what)
        internal
        returns (bool ok_, uint256 out_)
    {
        uint256 snap = vm.snapshotState();
        _tokenIn(isToken0Out).mint(address(attacker), amountIn);
        uint256 piece = amountIn / pieces;
        ok_ = piece != 0;
        for (uint256 i; i < pieces && ok_; ++i) {
            uint256 size = i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece;
            (bool priced, uint256 raw) = _feeFreeRawCurve(isToken0Out, size);
            uint256 out;
            (ok_, out) = _pieces(attacker, isToken0Out, size, 1, false);
            if (!ok_) break;
            string memory which = string.concat(what, ", piece ", vm.toString(i + 1));
            assertTrue(priced, string.concat(which, ": the fee-free raw curve prices the same amount"));
            assertLe(out, raw, string.concat(which, ": no better than the fee-free raw curve for the same amount"));
            out_ += out;
        }
        vm.revertToStateAndDelete(snap);
    }

    struct RestedScale {
        uint256 cases;
        uint256 outOfDomain;
        int256[5] mostPpb;
    }

    function _restedCase(RestedScale memory w, bool isToken0Out, uint256 tradeBps, uint256 pieces, string memory what)
        internal
    {
        uint256 amountIn = _reserveIn(isToken0Out) * tradeBps / 10_000;
        (bool okOne, uint256 one) = _received(isToken0Out, amountIn, 1);
        (bool priced, uint256 raw) = _feeFreeRawCurve(isToken0Out, amountIn);
        if (!okOne || !priced) {
            assertGt(
                tradeBps, 5000, string.concat(what, ": only a trade past half the reserve leaves the curve's domain")
            );
            ++w.outOfDomain;
            return;
        }
        assertLe(one, raw, string.concat(what, ": one swap is no better than the fee-free raw curve"));
        (bool ok, uint256 split) = _piecesAgainstTheFeeFreeRawCurve(isToken0Out, amountIn, pieces, what);
        assertTrue(ok, string.concat(what, ": the pieces land"));
        assertLe(split, raw, string.concat(what, ": the split as a whole is no better than the fee-free raw curve"));
        uint256 bound = _scalePpm(tradeBps);
        assertLe(
            split * 1e6,
            one * (1e6 + bound),
            string.concat(
                what,
                ": the split's gain over one swap stays within ",
                vm.toString(bound),
                " ppm of the trade; one swap ",
                _units(one, 1e18),
                ", the split ",
                _units(split, 1e18)
            )
        );
        int256 ppb = (int256(split) - int256(one)) * 1e9 / int256(one);
        uint256 bucket = tradeBps > 2000 ? 4 : _scaleBucket(tradeBps);
        if (ppb > w.mostPpb[bucket]) w.mostPpb[bucket] = ppb;
        ++w.cases;
    }

    function _restedTradesAndPieces(RestedScale memory w, bool isToken0Out, string memory what) internal {
        uint256[6] memory trades = [uint256(100), 500, 1000, 2000, 5000, 9900];
        uint256[4] memory counts = [uint256(2), 5, 10, 20];
        for (uint256 t; t < 24; ++t) {
            _restedCase(
                w,
                isToken0Out,
                trades[t / 4],
                counts[t % 4],
                string.concat(
                    what, ", trade ", vm.toString(trades[t / 4]), " bps, ", vm.toString(counts[t % 4]), " pieces"
                )
            );
        }
    }

    function _restedFeesAndTokens(RestedScale memory w, Shape memory s) internal {
        uint24[3] memory lpFees =
            [FactoryConstants.MIN_LP_SWAP_FEE_PIPS, DefaultPairConfig.LP_SWAP_FEE_PIPS, uint24(_feeEnvelope())];
        uint24[3] memory protocolFees = [uint24(0), DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS, 0];
        for (uint256 f; f < 3; ++f) {
            uint256 snap = vm.snapshotState();
            _setSwapFee(lpFees[f], protocolFees[f]);
            _rest();
            for (uint256 d; d < 2; ++d) {
                string memory what = string.concat(
                    _label(s, d == 0),
                    ", band closed, LP fee ",
                    vm.toString(uint256(lpFees[f])),
                    " pips, recentering off"
                );
                assertFalse(_bandIsOpenAgainst(d == 0), string.concat(what, ": the band is closed"));
                _restedTradesAndPieces(w, d == 0, what);
            }
            vm.revertToStateAndDelete(snap);
        }
    }

    function _restedScale() internal pure returns (RestedScale memory w_) {
        for (uint256 b; b < 5; ++b) {
            w_.mostPpb[b] = type(int256).min;
        }
    }

    function _restedEveryCurveFeeAndToken() internal {
        RestedScale memory w = _restedScale();
        uint256 curves = CurvePresets.every().length;
        for (uint256 curve; curve < curves; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _plainShape(curve);
            _openShape(s);
            _setMood(_baseMood());
            _restedFeesAndTokens(w, s);
            vm.revertToStateAndDelete(root);
        }
        for (uint256 b; b < 5; ++b) {
            console2.log("BAND-RESTED-SCALE|bucket (1, 5, 10, 20, 99 %), most gain in ppb of the trade", b);
            console2.logInt(w.mostPpb[b]);
        }
        console2.log("BAND-RESTED-SCALE|cases, then trades out of the curve's domain", w.cases, w.outOfDomain);
        assertEq(w.cases + w.outOfDomain, curves * 3 * 2 * 24, "every curve, fee, token, trade size and piece count");
        assertLe(w.outOfDomain * 10, w.cases, "the curve's domain refuses only a few of the largest trades");
    }

    struct AgainstTheRawCurve {
        uint256 one;
        uint256 raw;
        uint256 split;
    }

    function _measureAgainstTheRawCurve(bool isToken0Out, uint256 tradeBps, uint256 pieces, string memory what)
        internal
        returns (AgainstTheRawCurve memory m_)
    {
        uint256 amountIn = _reserveIn(isToken0Out) * tradeBps / 10_000;
        bool ok;
        (ok, m_.one) = _received(isToken0Out, amountIn, 1);
        assertTrue(ok, string.concat(what, ": one swap lands"));
        (ok, m_.raw) = _outOnceTheBandHasClosed(isToken0Out, amountIn);
        assertTrue(ok, string.concat(what, ": the raw curve prices the same amount"));
        assertLe(m_.one, m_.raw, string.concat(what, ": one swap is no better than the raw curve"));
        (ok, m_.split) = _piecesAgainstTheRawCurve(isToken0Out, amountIn, pieces, what);
        assertTrue(ok, string.concat(what, ": the pieces land"));
        assertLe(m_.split, m_.raw, string.concat(what, ": the split as a whole is no better than the raw curve"));
    }

    function _assertNeverBeatsTheRawCurveAndGainWithinTheScale(
        ScaleSweep memory w,
        bool isToken0Out,
        uint256 tradeBps,
        uint256 pieces,
        string memory what
    ) internal {
        AgainstTheRawCurve memory m = _measureAgainstTheRawCurve(isToken0Out, tradeBps, pieces, what);
        uint256 bound = _scalePpm(tradeBps);
        assertLe(
            m.split * 1e6,
            m.one * (1e6 + bound),
            string.concat(
                what,
                ": the split's gain over one swap stays within ",
                vm.toString(bound),
                " ppm of the trade; one swap ",
                _units(m.one, 1e18),
                ", the split ",
                _units(m.split, 1e18)
            )
        );
        int256 ppb = (int256(m.split) - int256(m.one)) * 1e9 / int256(m.one);
        uint256 bucket = _scaleBucket(tradeBps);
        if (ppb > w.mostPpb[bucket]) w.mostPpb[bucket] = ppb;
        ++w.cases;
    }

    function _everyTradeAndPieceCount(ScaleSweep memory w, bool isToken0Out, string memory what) internal {
        uint256[4] memory trades = [uint256(100), 500, 1000, 2000];
        for (uint256 t; t < 8; ++t) {
            uint256 pieces = t % 2 == 0 ? 2 : 20;
            _assertNeverBeatsTheRawCurveAndGainWithinTheScale(
                w,
                isToken0Out,
                trades[t / 2],
                pieces,
                string.concat(what, ", trade ", vm.toString(trades[t / 2]), " bps, ", vm.toString(pieces), " pieces")
            );
        }
    }

    function _everyPushAndToken(ScaleSweep memory w, Shape memory s, uint24 lpFee) internal {
        uint256[4] memory pushes = [uint256(100), 500, 1000, 2000];
        for (uint256 k; k < 8; ++k) {
            uint256 snap = vm.snapshotState();
            bool isToken0Out = k % 2 == 0;
            string memory what = string.concat(
                _label(s, isToken0Out),
                ", LP fee ",
                vm.toString(uint256(lpFee)),
                " pips, push ",
                vm.toString(pushes[k / 2]),
                " bps"
            );
            assertTrue(
                _otherSwap(uint128(_reserveIn(!isToken0Out) * pushes[k / 2] / 10_000), !isToken0Out),
                string.concat(what, ": the push lands")
            );
            _everyTradeAndPieceCount(w, isToken0Out, what);
            vm.revertToStateAndDelete(snap);
        }
    }

    function _everyFeePushAndToken(ScaleSweep memory w, Shape memory s) internal {
        uint24[3] memory lpFees = [uint24(0), DefaultPairConfig.LP_SWAP_FEE_PIPS, uint24(_feeEnvelope())];
        uint24[3] memory protocolFees = [uint24(0), DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS, 0];
        for (uint256 f; f < 3; ++f) {
            uint256 snap = vm.snapshotState();
            _setSwapFee(lpFees[f], protocolFees[f]);
            _rest();
            _everyPushAndToken(w, s, lpFees[f]);
            vm.revertToStateAndDelete(snap);
        }
    }

    function _everyCurveFeeAndPush() internal {
        ScaleSweep memory w;
        uint256 curves = CurvePresets.every().length;
        for (uint256 curve; curve < curves; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _plainShape(curve);
            _openShape(s);
            _setMood(_baseMood());
            _everyFeePushAndToken(w, s);
            vm.revertToStateAndDelete(root);
        }
        for (uint256 b; b < 4; ++b) {
            console2.log("BAND-SCALE|bucket, most gain in ppb of the trade", b);
            console2.logInt(w.mostPpb[b]);
        }
        assertEq(w.cases, curves * 3 * 8 * 8, "every curve, fee, push, token, trade size and piece count");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSplitSwapsBandWalkTest is HumanSpecSplitSwapsBandFixture {
    function test_wayBackInsideTheBand_fivePieces_gainAtMostTenMillionthsOverOneSwap() public {
        BandSplit memory b = _bandSplit(_plainShape(4), false, 1000, 5);
        console2.log("BAND-RESIDUAL|default pair, token1 out, five pieces", b.one, b.split);
        console2.logInt(_residualPpb(b));
        _assertBandResidual(b, 5, "default pair, token1 out");
    }

    function testFuzz_wayBackInsideTheBand_anyPushAndPieceCount_gainAtMostTenMillionthsOverOneSwap(uint256 seed)
        public
    {
        uint256 pushBps = _edge(_mix(seed, 1), 100, 2000);
        uint256 pieces = _edge(_mix(seed, 2), 2, 20);
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        BandSplit memory b = _bandSplit(_plainShape(4), isToken0Out, pushBps, pieces);
        string memory what = string.concat(
            "default pair, ",
            _dirName(isToken0Out),
            ", push of ",
            vm.toString(pushBps),
            " bps, ",
            vm.toString(pieces),
            " pieces"
        );
        console2.log(string.concat("BAND-FUZZ|", what), b.one, b.split);
        console2.logInt(b.ran ? _residualPpb(b) : int256(0));
        _assertBandResidual(b, pieces, what);
    }

    function test_wayBackInsideTheBand_noPieceNorSplitBeatsTheRawCurve_gainOverOneSwapWithinTheScale_everyCurveFeeAndPush_curveModel()
        public
    {
        _everyCurveFeeAndPush();
    }

    function testFuzz_wayBackInsideTheBand_noPieceNorSplitBeatsTheRawCurve_gainOverOneSwapWithinTheScale_anyShape(uint256 seed)
        public
    {
        uint256 curve = _mix(seed, 1) % CurvePresets.every().length;
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        uint24 lpFee = uint24(_edge(_mix(seed, 4), 0, _feeEnvelope()));
        uint256 pushBps = _edge(_mix(seed, 5), 100, 2000);
        uint256 tradeBps = _edge(_mix(seed, 6), 1, 2000);
        uint256 pieces = _edge(_mix(seed, 7), 2, 20);
        _openShape(_plainShape(curve));
        _setMood(_baseMood());
        _setSwapFee(lpFee, 0);
        _rest();
        string memory what = string.concat(
            _label(_plainShape(curve), isToken0Out),
            ", LP fee ",
            vm.toString(uint256(lpFee)),
            " pips, push ",
            vm.toString(pushBps),
            " bps, trade ",
            vm.toString(tradeBps),
            " bps, ",
            vm.toString(pieces),
            " pieces"
        );
        assertTrue(
            _otherSwap(uint128(_reserveIn(!isToken0Out) * pushBps / 10_000), !isToken0Out),
            string.concat(what, ": the push lands")
        );
        ScaleSweep memory w;
        _assertNeverBeatsTheRawCurveAndGainWithinTheScale(w, isToken0Out, tradeBps, pieces, what);
        console2.log(string.concat("BAND-SCALE-FUZZ|", what));
        console2.logInt(w.mostPpb[_scaleBucket(tradeBps)]);
    }

    struct RestedTally {
        int256 mostWei;
        uint256 mostShareOfTheNoisePpm;
    }

    function _oneAndSplit(bool isToken0Out, uint256 amountIn, uint256 pieces, string memory which)
        internal
        returns (uint256 one_, uint256 split_)
    {
        bool okOne;
        bool okSplit;
        (okOne, one_) = _received(isToken0Out, amountIn, 1);
        (okSplit, split_) = _received(isToken0Out, amountIn, pieces);
        assertTrue(okOne && okSplit, string.concat(which, ": one swap and the pieces land"));
    }

    function _restedSplitGain(
        RestedTally memory r,
        bool isToken0Out,
        uint256 tradeBps,
        uint256 pieces,
        bool noiseAllowed,
        string memory what
    ) internal {
        uint256 noise = noiseAllowed ? _reserveOut(isToken0Out) / SOLVER_NOISE_DIVISOR : 0;
        string memory which =
            string.concat(what, ", trade ", vm.toString(tradeBps), " bps, ", vm.toString(pieces), " pieces");
        (uint256 one, uint256 split) =
            _oneAndSplit(isToken0Out, _reserveIn(isToken0Out) * tradeBps / 10_000, pieces, which);
        assertLe(
            split, one + noise, string.concat(which, ": the split gets no more than one swap but the allowed noise")
        );
        int256 gain = int256(split) - int256(one);
        if (gain > r.mostWei) r.mostWei = gain;
        if (gain > 0 && noise != 0 && uint256(gain) * 1e6 / noise > r.mostShareOfTheNoisePpm) {
            r.mostShareOfTheNoisePpm = uint256(gain) * 1e6 / noise;
        }
    }

    function _restedSplits(RestedTally memory r, Shape memory s, bool isToken0Out, uint24 lpFee) internal {
        uint256[4] memory trades = [uint256(100), 500, 1000, 2000];
        uint256[4] memory counts = [uint256(2), 5, 10, 20];
        uint256 root = vm.snapshotState();
        _openShape(s);
        _setMood(_baseMood());
        _setSwapFee(lpFee, 0);
        _rest();
        string memory what = string.concat(
            _label(s, isToken0Out), ", band closed, LP fee ", vm.toString(uint256(lpFee)), " pips, recentering off"
        );
        assertFalse(_bandIsOpenAgainst(isToken0Out), string.concat(what, ": the band is closed"));
        for (uint256 t; t < 16; ++t) {
            _restedSplitGain(r, isToken0Out, trades[t / 4], counts[t % 4], lpFee == 0, what);
        }
        vm.revertToStateAndDelete(root);
    }

    function _restedEveryCurveBothTokens(uint24 lpFee) internal returns (RestedTally memory r_) {
        r_.mostWei = type(int256).min;
        uint256 curves = CurvePresets.every().length;
        for (uint256 k; k < curves * 2; ++k) {
            _restedSplits(r_, _plainShape(k / 2), k % 2 == 0, lpFee);
        }
    }

    function test_restedBandFeeZeroNoRecentering_splitGetsNoMoreThanOneSwapButTheSolversNoise_everyCurveBothTokens()
        public
    {
        RestedTally memory r = _restedEveryCurveBothTokens(0);
        console2.log("BAND-RESTED|fee 0, most gain of the split over one swap in wei, then in ppm of the allowed noise");
        console2.logInt(r.mostWei);
        console2.log(r.mostShareOfTheNoisePpm);
    }

    function test_restedBandAtTheFactoryMinimumFeeNoRecentering_splitNeverGetsMoreThanOneSwap_everyCurveBothTokens()
        public
    {
        RestedTally memory r = _restedEveryCurveBothTokens(FactoryConstants.MIN_LP_SWAP_FEE_PIPS);
        console2.log("BAND-RESTED|fee 1 pip, most gain of the split over one swap in wei");
        console2.logInt(r.mostWei);
        assertLe(r.mostWei, 0, "at the factory's minimum fee the split never gets more than one swap");
    }

    function test_restedBand_noPieceNorSplitBeatsTheRawCurve_reinvestedFeeGainWithinTheScale_everyCurveFeeAndToken_curveModel()
        public
    {
        _restedEveryCurveFeeAndToken();
    }

    function testFuzz_restedBand_noPieceNorSplitBeatsTheRawCurve_reinvestedFeeGainWithinTheScale_anyShapeFeeTradeAndPieceCount(uint256 seed)
        public
    {
        uint256 curve = _mix(seed, 1) % CurvePresets.every().length;
        bool isToken0Out = _mix(seed, 3) % 2 == 0;
        uint24 lpFee = uint24(_edge(_mix(seed, 4), FactoryConstants.MIN_LP_SWAP_FEE_PIPS, _feeEnvelope()));
        uint256 tradeBps = _edge(_mix(seed, 5), 1, 9900);
        uint256 pieces = _edge(_mix(seed, 6), 2, 20);
        Shape memory s = _plainShape(curve);
        _openShape(s);
        _setMood(_baseMood());
        _setSwapFee(lpFee, 0);
        _rest();
        string memory what = string.concat(
            _label(s, isToken0Out),
            ", band closed, LP fee ",
            vm.toString(uint256(lpFee)),
            " pips, trade ",
            vm.toString(tradeBps),
            " bps, ",
            vm.toString(pieces),
            " pieces"
        );
        assertFalse(_bandIsOpenAgainst(isToken0Out), string.concat(what, ": the band is closed"));
        RestedScale memory w = _restedScale();
        _restedCase(w, isToken0Out, tradeBps, pieces, what);
        console2.log(string.concat("BAND-RESTED-FUZZ|", what), w.cases);
        console2.logInt(w.mostPpb[tradeBps > 2000 ? 4 : _scaleBucket(tradeBps)]);
    }

    function _target(uint256 price, uint256 ppm, bool up) internal pure returns (uint256 target_) {
        target_ = up ? price * (1e6 + ppm) / 1e6 : price * (1e6 - ppm) / 1e6;
    }

    function _price(uint256 x) internal pure returns (string memory s_) {
        uint256 frac = (x % 1e18) / 1e12;
        string memory pad = frac < 10
            ? "00000"
            : frac < 100 ? "0000" : frac < 1000 ? "000" : frac < 10_000 ? "00" : frac < 100_000 ? "0" : "";
        s_ = string.concat(vm.toString(x / 1e18), ".", pad, vm.toString(frac));
    }

    function _ppm(uint256 a, uint256 b) internal pure returns (string memory s_) {
        uint256 low = a < b ? a : b;
        s_ = string.concat(vm.toString((a > b ? a - b : b - a) * 1e6 / low), " ppm");
    }

    function _amountWithTheGuardOff(bool isToken0Out, uint256 target, uint16 tolerance)
        internal
        returns (bool found_, uint256 amountIn_)
    {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        (found_, amountIn_) = _amountToReach(isToken0Out, target);
        factory.setSwapPriceToleranceBps(tolerance, _pairList());
    }

    function _moveTo(bool isToken0Out, uint256 target, uint16 tolerance) internal returns (bool moved_) {
        (bool found, uint256 amountIn) = _amountWithTheGuardOff(isToken0Out, target, tolerance);
        moved_ = found && _otherSwap(uint128(amountIn), isToken0Out);
    }

    struct Guarded {
        bool down;
        uint16 tolerance;
        uint256 rest;
        uint256 firstSpot;
        uint256 backSpot;
        uint256 anchorAfter;
        uint256 saleTarget;
        bool refused;
        bytes4 refusal;
        uint256 saleSpot;
    }

    function _guardedShape(uint256 i, uint256 d) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        s_ = _shapeAt(i);
        (s_.decimals0, s_.decimals1) = (decimals[(i + d) % 5][0], decimals[(i + d) % 5][1]);
    }

    function _openGuarded(Shape memory s, uint16 tolerance) internal {
        _openShape(s);
        _setRecentering(RECENTERING_OFF);
        _setGuard(s.tier, tolerance);
        _rest();
    }

    function _swapsFromThePoolPriceThenASale(bool down, uint16 tolerance, uint256 rest)
        internal
        returns (bool found_, uint256 amountIn_)
    {
        uint256 t = uint256(tolerance) * 100;
        uint256 high = _target(rest, 3 * t / 10, down);
        if (!_moveTo(!down, (rest + high) / 2, tolerance) || !_moveTo(!down, high, tolerance)) return (false, 0);
        (found_, amountIn_) = _amountWithTheGuardOff(down, _target(rest, 85 * t / 100, !down), tolerance);
    }

    function _buysFromThePoolPriceWriteNothing(bool down, uint16 tolerance, string memory what)
        internal
        returns (bool ran_)
    {
        uint256 snap = vm.snapshotState();
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        (bool found, uint256 amountIn) = _swapsFromThePoolPriceThenASale(down, tolerance, pair.spotWad());
        if (found) {
            {
                (uint256 buyAfter, uint256 sellAfter) = _p().getPriceBand();
                assertEq(buyAfter, buy, string.concat(what, ": swaps priced on the pool price write no buy price"));
                assertEq(sellAfter, sell, string.concat(what, ": swaps priced on the pool price write no sell price"));
            }
            Run memory sale = this.recordSwap(down, uint128(amountIn), 0, false, 0);
            assertTrue(sale.ok, string.concat(what, ": after swaps priced on the pool price, the sale is not blocked"));
            _check(what);
            ran_ = true;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _guardedAfterBuybacks(Guarded memory g) internal returns (bool ran_) {
        uint256 t = uint256(g.tolerance) * 100;
        g.rest = pair.spotWad();
        if (!_moveTo(g.down, _target(g.rest, 4 * t / 10, !g.down), g.tolerance)) return false;
        g.firstSpot = pair.spotWad();
        uint256 high = _target(g.rest, 3 * t / 10, g.down);
        if (!_moveTo(!g.down, (g.firstSpot + high) / 2, g.tolerance)) return false;
        if (!_moveTo(!g.down, high, g.tolerance)) return false;
        g.backSpot = pair.spotWad();
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        g.anchorAfter = g.down ? buy : sell;
        g.saleTarget = _target(g.rest, 85 * t / 100, !g.down);
        (bool found, uint256 amountIn) = _amountWithTheGuardOff(g.down, g.saleTarget, g.tolerance);
        if (!found) return false;
        Run memory sale = this.recordSwap(g.down, uint128(amountIn), 0, false, 0);
        (g.refused, g.refusal) = (!sale.ok, bytes4(sale.ret));
        if (sale.ok) g.saleSpot = pair.spotWad();
        ran_ = true;
    }

    function _guardedStory(Guarded memory g, string memory what) internal pure returns (string memory story_) {
        string memory head = string.concat(
            what,
            ", price guard ",
            vm.toString(uint256(g.tolerance)),
            " bps: band at rest ",
            _price(g.rest),
            "; a swap took the pool price to ",
            _price(g.firstSpot),
            ", two swaps back paid on the band took it to ",
            _price(g.backSpot),
            " and left the band's opposite price at ",
            _price(g.anchorAfter)
        );
        story_ = string.concat(
            head,
            "; a last swap like the first took the pool price to ",
            _price(g.saleSpot),
            ", ",
            _ppm(g.saleSpot, g.rest),
            " from the band at rest and ",
            _ppm(g.saleSpot, g.backSpot),
            " from the pool price before it: it was accepted"
        );
    }

    function test_sameBlock_afterSwapsBackPaidOnTheBand_aSwapIsGuardedAgainstTheBandTheyAdvanced_everyCurve() public {
        uint16[2] memory tolerances = [uint16(200), 1000];
        uint256 ran;
        for (uint256 code; code < 40; ++code) {
            uint256 root = vm.snapshotState();
            Guarded memory g;
            (g.down, g.tolerance) = (code % 2 == 0, tolerances[(code / 2) % 2]);
            Shape memory s = _guardedShape(code / 4, code % 2);
            _openGuarded(s, g.tolerance);
            string memory what = _label(s, g.down);
            bool control = _buysFromThePoolPriceWriteNothing(g.down, g.tolerance, what);
            bool reached = _guardedAfterBuybacks(g);
            console2.log(string.concat(reached ? "GUARD|" : "GUARD-SKIPPED|", what), g.tolerance, control);
            if (reached) {
                console2.log(string.concat("GUARD-PRICES|", what), g.rest, g.anchorAfter, g.saleTarget);
                assertTrue(g.refused, g.refused ? what : _guardedStory(g, what));
                assertEq(
                    g.refusal,
                    IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
                    string.concat(what, ": the price guard refuses it")
                );
                assertTrue(
                    g.down ? g.anchorAfter >= g.backSpot : g.anchorAfter <= g.backSpot,
                    string.concat(what, ": the swaps back moved the band at least to the pool price they left")
                );
                ++ran;
            }
            vm.revertToStateAndDelete(root);
        }
        assertGe(ran, 20, "the scenario is reached on half the cases");
    }

    struct Pushed {
        bool long;
        uint64 decay;
        LoanId id;
        uint256 loanPrice;
        uint256 rest;
        uint256 dropSpot;
        uint256 safeFor;
        uint256 bandAtTheBuyback;
        uint256 backSpot;
        uint256 legPrice;
        uint256 bandAfter;
        uint256 later;
        bool liquidated;
    }

    function _openPosition(bool long) internal returns (bool ok_, LoanId id_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        MockERC20Flex collateral = long ? token1 : token0;
        collateral.mint(borrower, long ? r1 : r0);
        uint128 amount = uint128((long ? r0 : r1) / 400);
        for (int24 margin; margin < 6 && !ok_; ++margin) {
            BorrowParams memory bp = _borrowParams(long, amount, margin);
            vm.startPrank(borrower);
            collateral.approve(address(pair), type(uint256).max);
            try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                (ok_, id_) = (true, id);
            } catch { }
            vm.stopPrank();
        }
    }

    function _loanPrice(LoanId id) internal view returns (uint256 price_) {
        LoanInfo memory loan = LoanBook.getLoan(_p(), id);
        uint256 multiplier = loan.isToken0
            ? _p().previewInterestMultiplier0(vm.getBlockTimestamp())
            : _p().previewInterestMultiplier1(vm.getBlockTimestamp());
        uint256 tickPrice = _p().calcPriceAtTick(loan.tick, multiplier, 0, false);
        price_ = loan.isToken0 ? 1e36 / tickPrice : tickPrice;
    }

    function _liquidatedAfter(LoanId id, uint256 secs) internal returns (bool gone_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(secs);
        pair.liquidate(1000);
        gone_ = !LoanBook.getIsLoanActive(_p(), id);
        vm.revertToStateAndDelete(snap);
    }

    function _firstDueSecond(LoanId id, uint256 within) internal returns (bool found_, uint256 secs_) {
        if (!_liquidatedAfter(id, within)) return (false, 0);
        uint256 lo;
        uint256 hi = within;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_liquidatedAfter(id, mid)) hi = mid;
            else lo = mid;
        }
        (found_, secs_) = (true, hi);
    }

    function _gapOf(uint256 a, uint256 b) internal pure returns (uint256 gap_) {
        gap_ = a > b ? a - b : b - a;
    }

    function _decisiveSecond(Pushed memory q) internal pure returns (bool ok_, uint256 secs_) {
        bool ordered = q.long
            ? q.backSpot < q.loanPrice && q.loanPrice < q.bandAtTheBuyback && q.bandAtTheBuyback < q.legPrice
            : q.backSpot > q.loanPrice && q.loanPrice > q.bandAtTheBuyback && q.bandAtTheBuyback > q.legPrice;
        if (!ordered) return (false, 0);
        uint256 unmoved =
            uint256(q.decay) * _gapOf(q.bandAtTheBuyback, q.loanPrice) * 1e18 / _gapOf(q.bandAtTheBuyback, q.backSpot);
        uint256 moved = uint256(q.decay) * _gapOf(q.legPrice, q.loanPrice) * 1e18 / _gapOf(q.legPrice, q.backSpot);
        secs_ = (unmoved + moved) / 2e18;
        ok_ = secs_ * 1e18 > unmoved && secs_ * 1e18 < moved && secs_ != 0;
    }

    function _buybackAfterADrop(Pushed memory q) internal returns (bool ran_) {
        bool ok;
        (ok, q.id) = _openPosition(q.long);
        if (!ok) return false;
        q.loanPrice = _loanPrice(q.id);
        q.rest = pair.spotWad();
        (bool found, uint256 amountIn) =
            _amountToReach(q.long, q.long ? q.loanPrice * 80 / 100 : q.loanPrice * 100 / 80);
        if (!found || !_otherSwap(uint128(amountIn), q.long)) return false;
        q.dropSpot = pair.spotWad();
        uint256 due;
        (found, due) = _firstDueSecond(q.id, q.decay);
        if (!found || due < 2) return false;
        q.safeFor = due - 1;
        _nextBlock(q.safeFor);
        pair.updateState();
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        q.bandAtTheBuyback = q.long ? buy : sell;
        (found, amountIn) = _amountToReach(!q.long, q.long ? q.loanPrice * 95 / 100 : q.loanPrice * 100 / 95);
        if (!found) return false;
        (Run memory u, Vm.Log[] memory logs) = _swapRunLogged(!q.long, uint128(amountIn), 0, false, 0);
        if (!u.ok) return false;
        Flow memory f = _decode(logs);
        q.legPrice = _curvePriceWad(!q.long, f.d.residualNetIn, f.d.residualOut);
        q.backSpot = pair.spotWad();
        (buy, sell) = _p().getPriceBand();
        q.bandAfter = q.long ? buy : sell;
        assertTrue(LoanBook.getIsLoanActive(_p(), q.id), "the position lives through the block of the buyback");
        (ok, q.later) = _decisiveSecond(q);
        if (!ok) return false;
        _nextBlock(q.later);
        pair.liquidate(1000);
        q.liquidated = !LoanBook.getIsLoanActive(_p(), q.id);
        _check("buyback after a drop");
        ran_ = true;
    }

    function _pushedStory(Pushed memory q, string memory what) internal pure returns (string memory story_) {
        string memory head = string.concat(
            what,
            q.long ? ", long: liquidation price " : ", short: liquidation price ",
            _price(q.loanPrice),
            ", pool price at rest ",
            _price(q.rest),
            "; a swap took it to ",
            _price(q.dropSpot),
            "; ",
            vm.toString(q.safeFor),
            " s later the band's price was ",
            _price(q.bandAtTheBuyback),
            " and the position lived"
        );
        story_ = string.concat(
            head,
            "; a swap back paid on the band took the pool price to ",
            _price(q.backSpot),
            ", its curve leg paid ",
            _price(q.legPrice),
            " on average, the band's price stayed at ",
            _price(q.bandAfter),
            "; ",
            vm.toString(q.later),
            " s later (band delay ",
            vm.toString(uint256(q.decay)),
            " s) the position was liquidated"
        );
    }

    function test_bandPricesThatDecideLiquidations_advanceWithTheBlocksSwapsPaidOnTheBand_everyCurve() public {
        uint64[2] memory decays = [uint64(120), FactoryConstants.MAX_PRICE_DECAY];
        uint256 ran;
        for (uint256 code; code < 40; ++code) {
            uint256 root = vm.snapshotState();
            Pushed memory q;
            (q.long, q.decay) = (code % 2 == 0, decays[(code / 2) % 2]);
            Shape memory s = _guardedShape(code / 4, code % 2);
            _openShape(s);
            _setRecentering(RECENTERING_OFF);
            if (_p().getPriceDecay() != q.decay) _setBand(s.tier, q.decay);
            _rest();
            string memory what = _label(s, q.long);
            bool reached = _buybackAfterADrop(q);
            console2.log(string.concat(reached ? "BANDLIQ|" : "BANDLIQ-SKIPPED|", what), q.decay, q.safeFor);
            if (reached) {
                assertFalse(q.liquidated, _pushedStory(q, what));
                assertTrue(
                    q.long ? q.bandAfter >= q.legPrice : q.bandAfter <= q.legPrice,
                    string.concat(what, ": the band moved at least to the average price of the swap back")
                );
                ++ran;
            }
            vm.revertToStateAndDelete(root);
        }
        assertGe(ran, 20, "the scenario is reached on half the cases");
    }
}

